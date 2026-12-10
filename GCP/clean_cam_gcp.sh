#!/bin/bash
# Preview the cleanup across active, visible projects with DRY_RUN=1.
# Requires gcloud and Python 3.

PREFIX="v1-avtd"
REGION="us-east4" 
DRY_RUN="${DRY_RUN:-0}"

run_cleanup() {
    if [[ "$DRY_RUN" == 1 ]]; then
        printf '[DRY-RUN]'
        printf ' %q' "$@"
        printf '\n'
    else
        "$@"
    fi
}

cleanup_cam_iam() {
    local project="$1" bindings role member accounts email account_id
    local cam_account_id='visionone-cam-sa[a-z0-9-]*'
    local account_domain='@[a-z][a-z0-9-]*\.iam\.gserviceaccount\.com'
    local active_member_pattern="^serviceAccount:${cam_account_id}${account_domain}$"
    local deleted_member_pattern="^deleted:serviceAccount:(${cam_account_id}|vision-one-service-account)${account_domain}"'\?uid=[0-9]+$'
    local status=0

    if bindings=$(gcloud projects get-iam-policy "$project" \
        --flatten='bindings[].members' --format='value(bindings.role,bindings.members)'); then
        while IFS=$'\t' read -r role member; do
            [[ -n "$role" && ( "$member" =~ $active_member_pattern || "$member" =~ $deleted_member_pattern ) ]] || continue
            run_cleanup gcloud projects remove-iam-policy-binding "$project" \
                --member="$member" --role="$role" --all --quiet || status=1
        done <<< "$(printf '%s\n' "$bindings" | sort -u)"
    else
        printf 'Could not read IAM policy for project %s.\n' "$project" >&2
        status=1
    fi

    local status=0
    while IFS=$'\t' read -r role member; do
        printf 'IAM match in %s: %s %s\n' "$project" "$role" "$member"
        if ! run_cleanup gcloud projects remove-iam-policy-binding "$project" \
            --member="$member" --role="$role" --all --quiet; then
            printf 'Could not remove IAM binding in %s: %s %s\n' "$project" "$role" "$member" >&2
            status=1
        fi
    done <<< "$bindings"

    if [[ "$DRY_RUN" != 1 ]]; then
        if ! remaining=$(list_cam_project_bindings "$project"); then
            printf 'Could not verify IAM cleanup in %s.\n' "$project" >&2
            return 1
        fi
        if [[ -n "$remaining" ]]; then
            printf 'Matching IAM bindings remain in %s:\n%s\n' "$project" "$remaining" >&2
            return 1
        fi
        printf 'Verified no matching deleted CAM bindings remain in %s.\n' "$project"
    fi
    return "$status"
}

cleanup_cam_service_accounts() {
    local project="$1" accounts email
    local status=0
    if ! accounts=$(gcloud iam service-accounts list --project="$project" --format='value(email)'); then
        printf 'Could not list service accounts for project %s.\n' "$project" >&2
        return 1
    fi
    while IFS= read -r email; do
        account_id=${email%%@*}
        if [[ "$account_id" == *"$PREFIX"* || "$account_id" =~ ^${cam_account_id}$ ]]; then
            run_cleanup gcloud iam service-accounts delete "$email" --project="$project" --quiet || status=1
        fi
    done <<< "$accounts"
    return "$status"
}

if ! command -v python3 >/dev/null 2>&1; then
    printf 'Python 3 is required to read project IAM policies.\n' >&2
    exit 1
fi

PROJECTS=$(gcloud projects list --filter="lifecycleState=ACTIVE" --format="value(projectId)") || exit 1
cleanup_status=0

echo "The cleanup process start execution for next projects: "
echo "$PROJECTS"
echo "--------------------------------------------------------"

for PROJECT_ID in $PROJECTS; do
    echo ">> Project: $PROJECT_ID"
    cleanup_cam_service_accounts "$PROJECT_ID" || cleanup_status=1

    if role_ids=$(gcloud iam roles list --project="$PROJECT_ID" \
        --filter="name~'/roles/[^/]*($PREFIX|Vision_One_CAM)' OR title~'^Trend Vision One Auto-Detect Scan Role$'" \
        --format='value(name.segment(-1))'); then
        while IFS= read -r role_id; do
            [[ -n "$role_id" ]] || continue
            run_cleanup gcloud iam roles delete "$role_id" --project="$PROJECT_ID" --quiet || cleanup_status=1
        done <<< "$role_ids"
    else
        printf 'Could not list custom roles for project %s.\n' "$PROJECT_ID" >&2
        cleanup_status=1
    fi

    TAG_KEY_NAME="vision-one-deployment-version"
    TAG_KEY_ID=$(gcloud resource-manager tags keys list --parent="projects/$PROJECT_ID" --format="value(name)" --filter="shortName=$TAG_KEY_NAME")

    if [ ! -z "$TAG_KEY_ID" ]; then
        TAG_VALUES=$(gcloud resource-manager tags values list --parent=$TAG_KEY_ID --format="value(name)")
        for val in $TAG_VALUES; do
            run_cleanup gcloud resource-manager tags values delete "$val" --quiet
        done
        run_cleanup gcloud resource-manager tags keys delete "$TAG_KEY_ID" --quiet
    else
        echo "Don't existe el Tag $TAG_KEY_NAME in the project $PROJECT_ID."
    fi

    while IFS= read -r pool; do
        run_cleanup gcloud iam workload-identity-pools delete "$pool" --project="$PROJECT_ID" --location="global" --quiet
    done < <(gcloud iam workload-identity-pools list --project="$PROJECT_ID" --location="global" --filter="name:v1-workload-identity" --format="value(name)")

    echo ">> Cleanup finish $PROJECT_ID"
done

# Sweep every project after deleting accounts, which can leave IAM entries with a UID in other projects.
for PROJECT_ID in $PROJECTS; do
    cleanup_cam_project_bindings "$PROJECT_ID" || cleanup_status=1
done

echo "Finish."
exit "$cleanup_status"

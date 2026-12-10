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

list_cam_project_bindings() {
    local policy
    policy=$(gcloud projects get-iam-policy "$1" --format=json) || return 1
    python3 -c '
import json
import re
import sys

deleted_cam = re.compile(
    r"deleted:serviceAccount:(?:vision-one-service-account|visionone-cam-sa)"
    r"@[a-z][a-z0-9-]*\.iam\.gserviceaccount\.com\?uid=[0-9]+"
)
policy = json.load(sys.stdin)
matches = {
    (binding["role"], member)
    for binding in policy.get("bindings", [])
    for member in binding["members"]
    if deleted_cam.fullmatch(member)
}
for role, member in sorted(matches):
    print(f"{role}\t{member}")
' <<< "$policy"
}

cleanup_cam_project_bindings() {
    local project="$1" bindings role member remaining
    if ! bindings=$(list_cam_project_bindings "$project"); then
        printf 'Could not read IAM bindings for project %s.\n' "$project" >&2
        return 1
    fi
    if [[ -z "$bindings" ]]; then
        printf 'No matching deleted CAM service accounts in the IAM policy of %s.\n' "$project"
        return 0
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
        [[ -n "$email" ]] || continue
        if [[ "$email" == *"$PREFIX"* || "$email" == "visionone-cam-sa@$project.iam.gserviceaccount.com" ]]; then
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

    while IFS= read -r role; do
        run_cleanup gcloud iam roles delete "$role" --project="$PROJECT_ID" --quiet
    done < <(gcloud iam roles list --project="$PROJECT_ID" --format="value(name)" | grep -E "v1-avtd|Vision_One_CAM")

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

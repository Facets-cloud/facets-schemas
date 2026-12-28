#!/usr/bin/env bash
# Lets the clusters of a Google project pull from one Artifact Registry repository, without a key.
# Usage: gar-allow-project.sh <repository uri> <project id>... [--yes]
#   <repository uri>  as Facets shows it: https://<location>-docker.pkg.dev/<project>/<repository>
#   <project id>      the Google project the clusters run in
# Run it once per Google project: it covers present and future clusters and node pools there.
# Nothing is sent to Facets. Safe to run again.
# Before changing anything the script shows what it will do and asks for a typed "yes";
# --yes (or FACETS_ASSUME_YES=1) skips that prompt.
set -euo pipefail

ASSUME_YES=${FACETS_ASSUME_YES:-0}
_args=()
for _a in "$@"; do case "$_a" in -y|--yes) ASSUME_YES=1 ;; *) _args+=("$_a") ;; esac; done
set -- ${_args[@]+"${_args[@]}"}
die() { echo "ERROR: $*" >&2; exit 1; }

# --- Copied from link-gar.sh, which is downloaded on its own. Keep the two the same.
PROJECT_RE='^[a-z][a-z0-9-]{4,28}[a-z0-9]$'
# parse_repository <uri>: sets LOCATION, PROJECT_ID and REPOSITORY.
parse_repository() {
    local re='^(https://)?([a-z][a-z0-9-]*)-docker[.]pkg[.]dev/([a-z][a-z0-9-]{4,28}[a-z0-9])/([a-z][a-z0-9-]{0,62}|((us|eu|asia)[.])?gcr[.]io)/?$'
    [[ "$1" =~ $re ]] || die "the repository must be https://<location>-docker.pkg.dev/<project>/<repository>, got: $1"
    LOCATION=${BASH_REMATCH[2]}; PROJECT_ID=${BASH_REMATCH[3]}; REPOSITORY=${BASH_REMATCH[4]}
}
# project_number <project id>: its number, or nothing when it cannot be read.
project_number() {
    local n
    n=$(gcloud projects describe "$1" --format='value(projectNumber)' 2>/dev/null) || n=""
    if [[ "$n" =~ ^[0-9]+$ ]]; then echo "$n"; fi
}
# Every service account of a Google project, which includes those its cluster nodes run as.
project_members() { echo "principalSet://cloudresourcemanager.googleapis.com/projects/$1/type/ServiceAccount"; }
# allow_project <project number>: lets that project's service accounts read the repository.
allow_project() {
    gcloud artifacts repositories add-iam-policy-binding "$REPOSITORY" --location "$LOCATION" --project "$PROJECT_ID" \
        --member "$(project_members "$1")" --role roles/artifactregistry.reader >/dev/null
}
# --- end of copied block

[ "$#" -ge 2 ] || { echo "Usage: $0 <repository uri> <project id>... [--yes]" >&2; exit 1; }
parse_repository "$1"; shift

numbers=(); plan=()
for p in "$@"; do
    [[ "$p" =~ $PROJECT_RE ]] || die "invalid project id: $p"
    n=$(project_number "$p")
    [ -n "$n" ] || die "could not read the number of Google project $p. Check the id, and that you can view that project"
    numbers+=("$n")
    plan+=("let every service account of Google project $p ($n) read repository $REPOSITORY in $LOCATION, project $PROJECT_ID (roles/artifactregistry.reader)")
done

{
    echo; echo "This will:"; printf '  - %s\n' "${plan[@]}"
    echo; echo "Anything in those projects that runs as one of their service accounts can then read this repository, not only cluster nodes."; echo
} >&2
if [ "$ASSUME_YES" != 1 ]; then
    reply=""
    printf "Type 'yes' to continue: " >&2
    # The terminal, not stdin, so this still asks when the script is piped in.
    if ! read -r reply 2>/dev/null < "${FACETS_PROMPT_IN:-/dev/tty}"; then
        echo >&2; die "no terminal to confirm on; re-run with --yes to skip the confirmation"
    fi
    [ "$reply" = yes ] || { echo "Aborted. Nothing was changed." >&2; exit 1; }
fi

for n in "${numbers[@]}"; do
    allow_project "$n" || die "Google refused the grant for project number $n. You need permission to change access on repository $REPOSITORY"
done
echo "Done. The grant can take a few minutes to apply."

#!/usr/bin/env bash
# Usage: gcp-account-link-reader.sh <CP_URL> <PRINCIPAL_NAME> <WEBHOOK_ID> [--yes]
# No set -e: each step's status is checked below.

# --- Shared by the link scripts. Each one is downloaded on its own, so this block is copied, not sourced.
ASSUME_YES=${FACETS_ASSUME_YES:-0}
_args=()
for _a in "$@"; do case "$_a" in -y|--yes) ASSUME_YES=1 ;; *) _args+=("$_a") ;; esac; done
set -- ${_args[@]+"${_args[@]}"}
die() { echo "ERROR: $*" >&2; exit 1; }
check_host() { [[ "$1" =~ ^[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || die "invalid control plane host: $1"; }
# confirm <cp host> <line>...: show what will change and where the result goes, then require a typed "yes".
confirm() {
    local host=$1 reply=""; shift
    {
        echo; echo "This will:"; printf '  - %s\n' "$@"
        echo "  - send the result to the Facets control plane at https://$host"
        case "${host%:*}" in
            *.facets.cloud|*.facetsapp.cloud) ;;
            *) echo; echo "WARNING: $host is not a Facets-hosted control plane (*.facets.cloud, *.facetsapp.cloud)."
               echo "Continue only if it is your own Facets control plane and you copied this command from it." ;;
        esac
        echo
    } >&2
    [ "$ASSUME_YES" = 1 ] && return 0
    printf "Type 'yes' to continue: " >&2
    # The terminal, not stdin, so this still asks when the script is piped in.
    if ! read -r reply 2>/dev/null < "${FACETS_PROMPT_IN:-/dev/tty}"; then
        echo >&2; die "no terminal to confirm on; re-run with --yes to skip the confirmation"
    fi
    [ "$reply" = yes ] || { echo "Aborted. Nothing was changed." >&2; exit 1; }
}
# --- end of shared block

if [ "$#" -ne 3 ]; then
    echo "Usage: $0 <CP_URL> <PRINCIPAL_NAME> <WEBHOOK_ID> [--yes]"
    exit 1
fi

CP_URL=$1
ACCOUNT_NAME="$2"
PRINCIPAL_NAME="facets-$2"
WEBHOOK_ID=$3
check_host "$CP_URL"
[[ "$ACCOUNT_NAME" =~ ^[A-Za-z0-9_.-]+$ ]] || die "invalid account name: $ACCOUNT_NAME"
[ -n "$WEBHOOK_ID" ] || die "webhook id is required"
command -v jq >/dev/null || die "jq not found"

# Fetch all projects in JSON format, excluding sys- projects
echo "Fetching available projects..."
PROJECTS_JSON=$(gcloud projects list --filter="NOT projectId:sys-*" --format=json)

if [ $? -ne 0 ]; then
    echo "Failed to fetch projects. Ensure you're logged in and try again."
    exit 1
fi

# Convert JSON to "CSV"
PROJECTS=$(echo "$PROJECTS_JSON" | jq -r '.[] | "\(.projectId):\(.projectId)"')

if [ -z "$PROJECTS" ]; then
    echo "No projects are available."
    exit 1
fi

# Display projects and prompt for choice
echo "Please select a project by number:"
PROJECT_ID=""
IFS=$'\n' # Ensure we split lines on newlines
# shellcheck disable=SC2086 # split on the newlines set just above
select PROJECT_LINE in $PROJECTS; do
    PROJECT_ID=$(echo "$PROJECT_LINE" | cut -d":" -f2)
    if [ -n "$PROJECT_ID" ]; then
        echo "You have selected project '$PROJECT_ID'"
        break
    else
        echo "Invalid selection. Please select a number from the list."
    fi
done
[ -n "$PROJECT_ID" ] || die "no project selected"
IFS=$' \t\n'

confirm "$CP_URL" \
    "create service account $PRINCIPAL_NAME@$PROJECT_ID.iam.gserviceaccount.com (or reuse it) in GCP project $PROJECT_ID" \
    "grant it read-only roles on the project: viewer, container.viewer, container.clusterViewer, iam.securityReviewer, secretmanager.viewer (metadata only), cloudasset.viewer, compute.networkViewer, cloudkms.viewer" \
    "create a key for that service account and send it to Facets (it is not shown here)"

# Set the project context
gcloud config set project "$PROJECT_ID" &>/dev/null

if [ $? -ne 0 ]; then
    echo "Failed to set the project context."
    exit 1
fi

# Check if the service account already exists
SA_EMAIL="$PRINCIPAL_NAME@$PROJECT_ID.iam.gserviceaccount.com"
EXISTING_SA=$(gcloud iam service-accounts list --filter="email:$SA_EMAIL" --format="value(email)")

if [ -z "$EXISTING_SA" ]; then
    echo "Creating Service Account '$PRINCIPAL_NAME'..."
    gcloud iam service-accounts create "$PRINCIPAL_NAME" --display-name="Facets Reader ($PRINCIPAL_NAME)"

    if [ $? -ne 0 ]; then
        echo "Failed to create Service Account."
        exit 1
    fi

    # Wait for a short period to ensure the service account is fully created
    sleep 5
else
    echo "Service Account $SA_EMAIL already exists."
fi

# Assign Read-Only IAM roles to the service account
echo "Assigning read-only IAM policy bindings..."

READ_ONLY_ROLES=(
    "roles/viewer"
    "roles/container.viewer"
    "roles/container.clusterViewer"
    "roles/iam.securityReviewer"
    "roles/secretmanager.viewer"
    "roles/cloudasset.viewer"
    "roles/compute.networkViewer"
    "roles/cloudkms.viewer"
)

KEY_DIR=$(mktemp -d)
trap 'rm -rf "$KEY_DIR"' EXIT
ROLE_ERROR_FILE="$KEY_DIR/role-error"

for role in "${READ_ONLY_ROLES[@]}"; do
    gcloud projects add-iam-policy-binding "$PROJECT_ID" \
        --member="serviceAccount:$SA_EMAIL" \
        --role="$role" \
        --condition=None --quiet >/dev/null 2>"$ROLE_ERROR_FILE"

    if [ $? -eq 0 ]; then
        echo "  ✓ Attached $role"
    else
        echo "  ✗ Warning: Failed to attach $role. Proceeding with remaining roles..."
        cat "$ROLE_ERROR_FILE"
    fi
done

echo "Read-only policy bindings attached successfully."

# Generate key for the Service Account.
KEY_FILE="$KEY_DIR/key.json"
KEY_ERROR_FILE="$KEY_DIR/key-error"
gcloud iam service-accounts keys create "$KEY_FILE" --iam-account="$SA_EMAIL" >/dev/null 2>"$KEY_ERROR_FILE"

if [ $? -ne 0 ]; then
    echo "Failed to generate key for Service Account."
    cat "$KEY_ERROR_FILE"
    rm -f "$KEY_ERROR_FILE"
    exit 1
fi
rm -f "$KEY_ERROR_FILE"

echo "Service Account key generated successfully."

# A freshly created service account key is not usable immediately: GCP propagates
# the key to its auth backend asynchronously, and until that lands, signing a JWT
# with the key is rejected by oauth2.googleapis.com with
# "invalid_grant: Invalid JWT Signature". The control plane validates the key by
# minting a token the instant it receives it, so posting too early fails the link
# with a 400 even though the key, the project and the IAM bindings are all correct.
#
# So exercise the key here exactly the way the control plane will, and only post
# once it works. Note that `gcloud auth activate-service-account` changes the
# active gcloud account, so it runs against a throwaway CLOUDSDK_CONFIG to leave
# the caller's own gcloud configuration and active account untouched.
wait_for_key_to_become_usable() {
    local attempts=12
    local delay=5
    local probe_config
    probe_config=$(mktemp -d)

    local attempt
    for ((attempt = 1; attempt <= attempts; attempt++)); do
        if CLOUDSDK_CONFIG="$probe_config" gcloud auth activate-service-account --key-file="$KEY_FILE" &>/dev/null \
            && CLOUDSDK_CONFIG="$probe_config" gcloud auth print-access-token --account="$SA_EMAIL" &>/dev/null; then
            rm -rf "$probe_config"
            echo "Service Account key verified as active."
            return 0
        fi
        echo "Waiting for the Service Account key to propagate (attempt $attempt/$attempts)..."
        sleep "$delay"
    done

    rm -rf "$probe_config"
    return 1
}

echo "Verifying that the Service Account key is active..."
if ! wait_for_key_to_become_usable; then
    echo "The Service Account key did not become usable in time."
    echo "Google is still rejecting it, so linking would fail. Please re-run the script."
    exit 1
fi

# The request body (with the base64 key) goes in a file in the private temp dir and reaches
# curl as --data-binary @file: the key is never in any process's argv.
BODY_FILE="$KEY_DIR/body.json"
base64 < "$KEY_FILE" | tr -d '\n' | jq -Rc --arg n "$ACCOUNT_NAME" --arg p "$PROJECT_ID" --arg w "$WEBHOOK_ID" \
    '{payload:{name:$n,serviceAccountKey:.,project:$p},webhookId:$w}' > "$BODY_FILE" || die "could not build the request body"

# Retrying the post is safe: the control plane accepts a callback for a webhook
# that is still WAITING or already FAILED, so a rejected attempt does not consume
# the webhook and the same WEBHOOK_ID can be reused.
POST_ATTEMPTS=3
for ((post_attempt = 1; post_attempt <= POST_ATTEMPTS; post_attempt++)); do
    CURL_OUTPUT=$(curl --silent --show-error --proto '=https' --tlsv1.2 -w $'\n%{http_code}' -X POST "https://$CP_URL/public/v1/link-gcp" \
        -H "accept: */*" -H "Content-Type: application/json; charset=utf-8" --data-binary "@$BODY_FILE")
    CURL_RESPONSE=$(echo "$CURL_OUTPUT" | tail -n 1)
    CURL_BODY=$(echo "$CURL_OUTPUT" | sed '$d')

    if [ "$CURL_RESPONSE" = "200" ]; then
        echo "Data successfully sent to the specified URL."
        exit 0
    fi

    echo "Failed to send data to the specified URL. HTTP response code: $CURL_RESPONSE"
    if [ -n "$CURL_BODY" ]; then
        echo "Response: $CURL_BODY"
    fi

    if [ "$post_attempt" -lt "$POST_ATTEMPTS" ]; then
        echo "Retrying in 10 seconds (attempt $post_attempt/$POST_ATTEMPTS)..."
        sleep 10
    fi
done

exit 1

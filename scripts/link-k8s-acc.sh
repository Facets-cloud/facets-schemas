#!/usr/bin/env bash
# Usage: link-k8s-acc.sh <CP_URL> <SERVICE_ACCOUNT_NAME> <WEBHOOK_ID> [--yes]
# Before changing anything the script shows what it will do and asks for a typed "yes";
# --yes (or FACETS_ASSUME_YES=1) skips that prompt.
set -euo pipefail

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

# Check if required arguments are provided
if [ "$#" -ne 3 ]; then
    echo "Usage: $0 CP_URL SERVICE_ACCOUNT_NAME WEBHOOK_ID [--yes]"
    exit 1
fi

# Assign arguments to variables
CP_URL="${1}"
SERVICE_ACCOUNT_NAME="${2}"
WEBHOOK_ID="${3}"
NAMESPACE="facets"  # You can change this if you want to create the service account in a different namespace
check_host "$CP_URL"
# ponytail: + not {0,61}: macOS regex caps repeat counts at 255 anyway; length checked apart
[[ "$SERVICE_ACCOUNT_NAME" =~ ^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$ ]] && [ "${#SERVICE_ACCOUNT_NAME}" -le 63 ] \
    || die "invalid service account name (lowercase letters, digits, '-', '.'): $SERVICE_ACCOUNT_NAME"
[ -n "$WEBHOOK_ID" ] || die "webhook id is required"
command -v jq >/dev/null || die "jq not found"

# Get the current Kubernetes context and the API server it points at
CURRENT_CONTEXT=$(kubectl config current-context)
APISERVER=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')

echo "Current Kubernetes context: $CURRENT_CONTEXT"

confirm "$CP_URL" \
    "in Kubernetes context $CURRENT_CONTEXT (API server $APISERVER): create namespace $NAMESPACE if missing and service account $NAMESPACE/$SERVICE_ACCOUNT_NAME" \
    "bind it to cluster-admin (full control of the cluster) as clusterrolebinding ${SERVICE_ACCOUNT_NAME}-admin-binding" \
    "create a long-lived token for it (secret ${SERVICE_ACCOUNT_NAME}-token) and send the token to Facets (it is not shown here)"

# Ensure the target namespace exists (idempotent)
kubectl create namespace "${NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f -

# Create the service account in the specified namespace
kubectl create serviceaccount "${SERVICE_ACCOUNT_NAME}" --namespace "${NAMESPACE}"

# Create a cluster role binding for the service account, granting it cluster-admin access
kubectl create clusterrolebinding "${SERVICE_ACCOUNT_NAME}-admin-binding" --clusterrole=cluster-admin --serviceaccount="${NAMESPACE}:${SERVICE_ACCOUNT_NAME}"

# Create a secret of type service account token for the service account
SECRET_NAME="${SERVICE_ACCOUNT_NAME}-token"

# Applied from stdin: no manifest file is left in the working directory.
kubectl apply -n "${NAMESPACE}" -f - <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: $SECRET_NAME
  namespace: $NAMESPACE
  annotations:
    kubernetes.io/service-account.name: "$SERVICE_ACCOUNT_NAME"
type: kubernetes.io/service-account-token
EOF

# Wait for the token controller to populate the secret (it runs asynchronously after apply)
TOKEN_RAW=""
for _ in $(seq 1 10); do
    TOKEN_RAW=$(kubectl get secret -n "${NAMESPACE}" "$SECRET_NAME" -o jsonpath='{.data.token}' 2>/dev/null || true)
    [ -n "$TOKEN_RAW" ] && break
    sleep 1
done
if [ -z "$TOKEN_RAW" ]; then
    echo "Failed to retrieve token from secret $SECRET_NAME in namespace $NAMESPACE after 10 attempts" >&2
    exit 1
fi
TOKEN=$(printf %s "$TOKEN_RAW" | base64 --decode)

# Read the CA certificate from the Kubernetes secret
CA_CERT=$(kubectl get secret -n "${NAMESPACE}" "$SECRET_NAME" -o jsonpath='{.data.ca\.crt}')

# The token is a cluster-admin credential: never print it.
echo "Cluster information:"
echo "Token: (hidden, ${#TOKEN} characters)"
echo "CA certificate : ${CA_CERT}"
echo "HOST: ${APISERVER}"

# The token reaches jq through its environment and curl on stdin, never through argv (visible in ps).
# No --fail: the status and body are reported below.
CURL_RESPONSE=$(FACETS_K8S_TOKEN=$TOKEN jq -cn \
  --arg ca "$CA_CERT" \
  --arg host "$APISERVER" \
  --arg name "$SERVICE_ACCOUNT_NAME" \
  --arg webhookId "$WEBHOOK_ID" \
  '{payload: {token: $ENV.FACETS_K8S_TOKEN, certificateAuthority: $ca, host: $host, name: $name}, webhookId: $webhookId}' |
  curl --silent --show-error --proto '=https' --tlsv1.2 -w "\n%{http_code}" -X POST "https://${CP_URL}/public/v1/link-kubernetes" \
    -H "accept: */*" \
    -H "Content-Type: application/json; charset=utf-8" \
    --data-binary @-)

HTTP_CODE=$(echo "$CURL_RESPONSE" | tail -n1)
RESPONSE_BODY=$(echo "$CURL_RESPONSE" | sed '$d')

if [ "$HTTP_CODE" != 200 ]; then
    echo "Failed to send data to the specified URL. HTTP response code: $HTTP_CODE"
    echo "Response body: $RESPONSE_BODY"
    exit 1
fi

echo "Data successfully sent to the specified URL."

#!/usr/bin/env bash
# Keyless GCP link. No service account keys. The mode comes from the grants file only:
#  - grants has oidcIssuer (control plane on Kubernetes, e.g. EKS): Workload Identity Federation.
#    The pool gets an OIDC provider trusting that cluster's service account token issuer, and
#    facets-<name> trusts only the Kubernetes service accounts in k8sSubjects (the tenant's release pods).
#  - grants has impersonatorServiceAccount (GCP-hosted control plane): that service account impersonates
#    facets-<name> (roles/iam.serviceAccountTokenCreator on it); no pool or provider.
# When grants has a praxis block, a second service account praxis-<name> gets only that block's
# roles and is trusted the same way.
# Usage: bash gcp-wif-link.sh <CP_HOST> '<ACCOUNT_NAME>' <WEBHOOK_ID> --grants grants.json [--project <id>] [--yes]
# Before changing anything the script shows what it will do and asks for a typed "yes";
# --yes (or FACETS_ASSUME_YES=1) skips that prompt.
# Without --project the script asks which project to use, offering the shell's current one as the default.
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
usage() { echo "Usage: $0 <CP_HOST> <ACCOUNT_NAME> <WEBHOOK_ID> --grants grants.json [--project <id>] [--yes]" >&2; exit 1; }
# A just-created service account takes a while to show up in IAM ("does not exist"), so
# bindings on it are retried for up to a minute before giving up.
iam_retry() {
  local i
  for i in 1 2 3 4 5 6; do
    "$@" && return 0
    [ "$i" = 6 ] || { echo "IAM not ready yet, retrying in 10s..." >&2; sleep 10; }
  done
  return 1
}

[ "$#" -ge 5 ] || usage
CP_HOST=$1; ACCOUNT_NAME=$2; WEBHOOK_ID=$3; shift 3
GRANTS=""; PROJECT_ID=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --grants) [ "$#" -ge 2 ] || usage; GRANTS=$2; shift 2 ;;
    --project) [ "$#" -ge 2 ] || usage; PROJECT_ID=$2; shift 2 ;;
    *) usage ;;
  esac
done

[[ "$CP_HOST" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:[0-9]{1,5})?$ ]] || die "invalid CP_HOST: $CP_HOST"
[[ "$ACCOUNT_NAME" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || die "ACCOUNT_NAME must be lowercase letters, digits and hyphens"
[ -n "$WEBHOOK_ID" ] || die "WEBHOOK_ID is empty"
[ -r "$GRANTS" ] || die "grants file not readable: ${GRANTS:-<missing --grants>}"
[ -z "$PROJECT_ID" ] || [[ "$PROJECT_ID" =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]] || die "invalid --project: $PROJECT_ID"

# JSON helpers: python3, else jq.
if command -v python3 >/dev/null 2>&1; then
  # jlist <key>: one array element per line; jstr <key>: string or empty
  jlist() { python3 -c 'import json,sys;[print(x) for x in json.load(open(sys.argv[1])).get(sys.argv[2]) or []]' "$GRANTS" "$1"; }
  jstr() { python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get(sys.argv[2]) or "")' "$GRANTS" "$1"; }
  # jpraxis: "yes" when there is a praxis block, then one of its roles per line
  jpraxis() { python3 -c 'import json,sys;p=json.load(open(sys.argv[1])).get("praxis");p is None or [print(x) for x in ["yes"]+(p.get("projectRoles") or [])]' "$GRANTS"; }
  # The last argument of jbody and jbody_imp, the Praxis service account, is optional.
  jbody_imp() { python3 -c 'import json,sys;k=["name","project","projectNumber","serviceAccountEmail","impersonatorServiceAccount","praxisServiceAccountEmail"];v=sys.argv[1:];print(json.dumps({"webhookId":v[0],"payload":dict([("authType","IMPERSONATION")]+list(zip(k,v[1:])))},separators=(",",":")))' "$@"; }
  jbody() { python3 -c 'import json,sys;k=["webhookId","name","project","projectNumber","serviceAccountEmail","workloadIdentityPool","workloadIdentityProvider","praxisServiceAccountEmail"];v=sys.argv[1:];print(json.dumps({"webhookId":v[0],"payload":dict([("authType","WORKLOAD_IDENTITY")]+list(zip(k[1:],v[1:])))},separators=(",",":")))' "$@"; }
elif command -v jq >/dev/null 2>&1; then
  jlist() { jq -r --arg k "$1" '.[$k] // [] | .[]' "$GRANTS"; }
  jstr() { jq -r --arg k "$1" '.[$k] // ""' "$GRANTS"; }
  jpraxis() { jq -r '.praxis // empty | "yes", (.projectRoles // [] | .[])' "$GRANTS"; }
  jbody_imp() { jq -nc --args '{webhookId:$ARGS.positional[0],payload:{authType:"IMPERSONATION",name:$ARGS.positional[1],project:$ARGS.positional[2],projectNumber:$ARGS.positional[3],serviceAccountEmail:$ARGS.positional[4],impersonatorServiceAccount:$ARGS.positional[5]}} | if $ARGS.positional[6] then .payload.praxisServiceAccountEmail=$ARGS.positional[6] else . end' "$@"; }
  jbody() { jq -nc --args '{webhookId:$ARGS.positional[0],payload:{authType:"WORKLOAD_IDENTITY",name:$ARGS.positional[1],project:$ARGS.positional[2],projectNumber:$ARGS.positional[3],serviceAccountEmail:$ARGS.positional[4],workloadIdentityPool:$ARGS.positional[5],workloadIdentityProvider:$ARGS.positional[6]}} | if $ARGS.positional[7] then .payload.praxisServiceAccountEmail=$ARGS.positional[7] else . end' "$@"; }
else
  die "python3 or jq is required"
fi

IMPERSONATOR=$(jstr impersonatorServiceAccount)
ISSUER=$(jstr oidcIssuer)
if [ -n "$IMPERSONATOR" ]; then
  MODE=impersonation
  [[ "$IMPERSONATOR" =~ ^[a-z0-9-]+@[a-z0-9-]+\.iam\.gserviceaccount\.com$ ]] || die "invalid impersonatorServiceAccount in grants: $IMPERSONATOR"
  [ -z "$ISSUER" ] || die "grants file has both oidcIssuer and impersonatorServiceAccount; pick one mode"
else
  MODE=wif
  [ -n "$ISSUER" ] || die "grants file names neither oidcIssuer nor impersonatorServiceAccount; get a fresh setup link"
  # Google fetches the issuer's keys itself, so it must be public https.
  [[ "$ISSUER" =~ ^https://[A-Za-z0-9.-]+(/[A-Za-z0-9._~/-]*)?$ ]] || die "invalid oidcIssuer in grants: $ISSUER"
  AUDIENCE=$(jstr oidcAudience)
  [[ "$AUDIENCE" =~ ^[A-Za-z0-9._:/-]{1,128}$ ]] || die "invalid oidcAudience in grants: $AUDIENCE"
  PROVIDER=$(jstr workloadIdentityProvider)
  [[ "$PROVIDER" =~ ^[a-z][a-z0-9-]{2,30}[a-z0-9]$ ]] || die "invalid workloadIdentityProvider in grants: $PROVIDER"
  # Only the tenant's release pods' Kubernetes service accounts are trusted, never the whole cluster.
  SUBJECTS=()
  while IFS= read -r sub; do
    [ -n "$sub" ] || continue
    [[ "$sub" =~ ^system:serviceaccount:[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?:[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])?$ ]] || die "invalid k8sSubjects entry in grants: $sub"
    case " ${SUBJECTS[*]-} " in *" $sub "*) ;; *) SUBJECTS+=("$sub") ;; esac
  done < <(jlist k8sSubjects)
  [ "${#SUBJECTS[@]}" -gt 0 ] || die "grants file has no k8sSubjects"
fi
ROLES=(); while IFS= read -r l; do ROLES+=("$l"); done < <(jlist projectRoles)
APIS=();  while IFS= read -r l; do APIS+=("$l");  done < <(jlist apis)
PRAXIS=$(jpraxis) || die "invalid praxis block in grants"
PRAXIS_ROLES=()
if [ -n "$PRAXIS" ]; then
  while IFS= read -r l; do
    [[ "$l" =~ ^roles/[A-Za-z0-9._]+$ ]] || die "invalid praxis role in grants: $l"
    PRAXIS_ROLES+=("$l")
  done < <(printf '%s\n' "$PRAXIS" | tail -n +2)
  [ "${#PRAXIS_ROLES[@]}" -gt 0 ] || die "praxis block in grants has no projectRoles"
fi

# Project: --project wins; otherwise ask, defaulting to the shell's current project.
# Answers come from the terminal (FACETS_PROMPT_IN overrides it for tests).
if [ -z "$PROJECT_ID" ]; then
  CURRENT=$(gcloud config get-value project 2>/dev/null || true)
  [ "$CURRENT" = "(unset)" ] && CURRENT=""
  PROMPT_IN=${FACETS_PROMPT_IN:-/dev/tty}
  if [ -n "${FACETS_PROMPT_IN:-}" ] || { [ -t 1 ] && { : < /dev/tty; } 2>/dev/null; }; then
    echo "Fetching available projects..."
    PLIST=(); while IFS= read -r l; do PLIST+=("$l"); done < <(gcloud projects list --filter="NOT projectId:sys-*" --format='value(projectId)')
    [ "${#PLIST[@]}" -gt 0 ] || die "No projects are available. Ensure you're logged in."
    exec 3< "$PROMPT_IN"
    echo "Which project should Facets use?"
    for i in "${!PLIST[@]}"; do
      mark=""; [ "${PLIST[$i]}" = "$CURRENT" ] && mark="  (current)"
      printf '  %2d) %s%s\n' "$((i + 1))" "${PLIST[$i]}" "$mark"
    done
    while :; do
      if [ -n "$CURRENT" ]; then printf 'Number, or Enter for %s: ' "$CURRENT"; else printf 'Number: '; fi
      IFS= read -r -u 3 ans || die "no project chosen"
      if [ -z "$ans" ] && [ -n "$CURRENT" ]; then PROJECT_ID=$CURRENT; break; fi
      if [[ "$ans" =~ ^[0-9]+$ ]] && [ "$ans" -ge 1 ] && [ "$ans" -le "${#PLIST[@]}" ]; then PROJECT_ID=${PLIST[$((ans - 1))]}; break; fi
      echo "Enter a number from 1 to ${#PLIST[@]}."
    done
    exec 3<&-
  else
    [ -n "$CURRENT" ] || die "no project set; pass --project <id> or run: gcloud config set project <id>"
    echo "Using the current gcloud project $CURRENT (pass --project to choose another)."
    PROJECT_ID=$CURRENT
  fi
fi
[ -n "$PROJECT_ID" ] || die "no project selected"
PROJECT_NUMBER=$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)')
[[ "$PROJECT_NUMBER" =~ ^[0-9]+$ ]] || die "could not get project number for $PROJECT_ID"
echo "Project: $PROJECT_ID ($PROJECT_NUMBER)"

if [ "$MODE" = impersonation ]; then
  TRUST="only the Facets control plane service account $IMPERSONATOR (impersonation)"
else
  TRUST="only the Kubernetes service accounts ${SUBJECTS[*]} of the cluster with OIDC issuer $ISSUER (workload identity pool facets-cp-pool)"
fi
# Service account ids: 6-30 chars, lowercase, no trailing hyphen.
SA_ID=$(printf 'facets-%s' "$ACCOUNT_NAME" | cut -c1-30)
SA_ID=${SA_ID%-}
PRAXIS_ID=""; PRAXIS_EMAIL=""; PRAXIS_PLAN=()
if [ -n "$PRAXIS" ]; then
  PRAXIS_ID=$(printf 'praxis-%s' "$ACCOUNT_NAME" | cut -c1-30)
  PRAXIS_ID=${PRAXIS_ID%-}
  PRAXIS_EMAIL="$PRAXIS_ID@$PROJECT_ID.iam.gserviceaccount.com"
  [ "$PRAXIS_EMAIL" != "$IMPERSONATOR" ] || die "account name '$ACCOUNT_NAME' maps to $PRAXIS_EMAIL, the control plane's own service account; pick another name"
  PRAXIS_PLAN=("create a second service account $PRAXIS_ID (or reuse it) for Praxis, used by the same identities; no keys are created"
    "grant $PRAXIS_ID ${#PRAXIS_ROLES[@]} project role(s): ${PRAXIS_ROLES[*]}")
fi
confirm "$CP_HOST" \
  "in GCP project $PROJECT_ID: enable ${#APIS[@]} APIs and the IAM APIs, create service account facets-$ACCOUNT_NAME (or reuse it)" \
  "grant it ${#ROLES[@]} project role(s): ${ROLES[*]-none}" \
  "let it be used by $TRUST; no keys are created" \
  ${PRAXIS_PLAN[@]+"${PRAXIS_PLAN[@]}"}

# APIs
if [ "${#APIS[@]}" -gt 0 ]; then
  echo "Enabling ${#APIS[@]} APIs..."
  # Service Usage accepts at most 20 services per enable call.
  for ((i = 0; i < ${#APIS[@]}; i += 20)); do
    gcloud services enable "${APIS[@]:i:20}" --project "$PROJECT_ID"
  done
fi
if [ "$MODE" = wif ]; then
  gcloud services enable iam.googleapis.com iamcredentials.googleapis.com sts.googleapis.com --project "$PROJECT_ID"
else
  gcloud services enable iam.googleapis.com iamcredentials.googleapis.com --project "$PROJECT_ID"
fi

# Service account
SA_EMAIL="$SA_ID@$PROJECT_ID.iam.gserviceaccount.com"
# Same-project linking (the control plane's own project) is supported, but the account
# name must not resolve to the control plane's impersonator: that SA would be reused and
# granted the roles above.
if [ "$MODE" = impersonation ] && [ "$SA_EMAIL" = "$IMPERSONATOR" ]; then
  die "account name '$ACCOUNT_NAME' maps to $SA_EMAIL, the control plane's own service account; pick another name"
fi
if gcloud iam service-accounts describe "$SA_EMAIL" --project "$PROJECT_ID" >/dev/null 2>&1; then
  echo "Service account exists: $SA_EMAIL"
else
  gcloud iam service-accounts create "$SA_ID" --display-name "Facets $ACCOUNT_NAME" --project "$PROJECT_ID"
fi
for r in "${ROLES[@]}"; do
  iam_retry gcloud projects add-iam-policy-binding "$PROJECT_ID" --member "serviceAccount:$SA_EMAIL" --role "$r" --condition=None >/dev/null || die "could not grant $r to $SA_EMAIL"
done

if [ -n "$PRAXIS" ]; then
  if gcloud iam service-accounts describe "$PRAXIS_EMAIL" --project "$PROJECT_ID" >/dev/null 2>&1; then
    echo "Service account exists: $PRAXIS_EMAIL"
  else
    gcloud iam service-accounts create "$PRAXIS_ID" --display-name "Praxis $ACCOUNT_NAME" --project "$PROJECT_ID"
  fi
  for r in "${PRAXIS_ROLES[@]}"; do
    iam_retry gcloud projects add-iam-policy-binding "$PROJECT_ID" --member "serviceAccount:$PRAXIS_EMAIL" --role "$r" --condition=None >/dev/null || die "could not grant $r to $PRAXIS_EMAIL"
  done
fi

# Callback setup
URL="${CP_SCHEME:-https}://$CP_HOST/public/v1/link-gcp"
if [ "$MODE" = impersonation ]; then
  # Only the control plane's service account may impersonate this SA; no pool or provider.
  iam_retry gcloud iam service-accounts add-iam-policy-binding "$SA_EMAIL" --project "$PROJECT_ID" --role roles/iam.serviceAccountTokenCreator --member "serviceAccount:$IMPERSONATOR" >/dev/null     || die "could not let $IMPERSONATOR impersonate $SA_EMAIL"
  if [ -n "$PRAXIS" ]; then
    iam_retry gcloud iam service-accounts add-iam-policy-binding "$PRAXIS_EMAIL" --project "$PROJECT_ID" --role roles/iam.serviceAccountTokenCreator --member "serviceAccount:$IMPERSONATOR" >/dev/null || die "could not let $IMPERSONATOR impersonate $PRAXIS_EMAIL"
  fi
  BODY=$(jbody_imp "$WEBHOOK_ID" "$ACCOUNT_NAME" "$PROJECT_ID" "$PROJECT_NUMBER" "$SA_EMAIL" "$IMPERSONATOR" ${PRAXIS_EMAIL:+"$PRAXIS_EMAIL"})
  SUMMARY="impersonation mode, service account $SA_EMAIL (impersonated by $IMPERSONATOR), ${#ROLES[@]} roles, ${#APIS[@]} APIs."
else
# Pool + this cluster's OIDC provider (one provider per Facets cluster, so links from
# two clusters to one project don't overwrite each other).
POOL=facets-cp-pool
LOC=(--project "$PROJECT_ID" --location global)
STATE=$(gcloud iam workload-identity-pools describe "$POOL" "${LOC[@]}" --format='value(state)' 2>/dev/null || true)
case "$STATE" in
  "") gcloud iam workload-identity-pools create "$POOL" "${LOC[@]}" --display-name "Facets control plane pool" ;;
  DELETED) gcloud iam workload-identity-pools undelete "$POOL" "${LOC[@]}" ;;
  *) echo "Pool exists: $POOL" ;;
esac
if gcloud iam workload-identity-pools providers describe "$PROVIDER" --workload-identity-pool "$POOL" "${LOC[@]}" >/dev/null 2>&1; then
  verb=update-oidc
else
  verb=create-oidc
fi
gcloud iam workload-identity-pools providers "$verb" "$PROVIDER" --workload-identity-pool "$POOL" "${LOC[@]}"   --issuer-uri "$ISSUER" --allowed-audiences "$AUDIENCE" --attribute-mapping "google.subject=assertion.sub"

# Let only those Kubernetes service accounts impersonate the SA.
POOL_PATH="iam.googleapis.com/projects/$PROJECT_NUMBER/locations/global/workloadIdentityPools/$POOL"
# Drop AWS-based trust left by earlier versions of this script.
while IFS= read -r old; do
  case "$old" in
    "principalSet://$POOL_PATH/attribute.aws_"*)
      echo "Removing old AWS-based binding $old"
      gcloud iam service-accounts remove-iam-policy-binding "$SA_EMAIL" --project "$PROJECT_ID"         --role roles/iam.workloadIdentityUser --member "$old" >/dev/null ;;
  esac
done < <(gcloud iam service-accounts get-iam-policy "$SA_EMAIL" --project "$PROJECT_ID" --flatten=bindings[].members --format='value(bindings.members)' 2>/dev/null || true)
for sub in "${SUBJECTS[@]}"; do
  MEMBER="principal://$POOL_PATH/subject/$sub"
  iam_retry gcloud iam service-accounts add-iam-policy-binding "$SA_EMAIL" --project "$PROJECT_ID"     --role roles/iam.workloadIdentityUser --member "$MEMBER" >/dev/null || die "could not bind $MEMBER on $SA_EMAIL"
  if [ -n "$PRAXIS" ]; then
    iam_retry gcloud iam service-accounts add-iam-policy-binding "$PRAXIS_EMAIL" --project "$PROJECT_ID" --role roles/iam.workloadIdentityUser --member "$MEMBER" >/dev/null || die "could not bind $MEMBER on $PRAXIS_EMAIL"
  fi
done

BODY=$(jbody "$WEBHOOK_ID" "$ACCOUNT_NAME" "$PROJECT_ID" "$PROJECT_NUMBER" "$SA_EMAIL" "$POOL" "$PROVIDER" ${PRAXIS_EMAIL:+"$PRAXIS_EMAIL"})
SUMMARY="WIF mode, service account $SA_EMAIL, pool $POOL, provider $PROVIDER (trusts ${SUBJECTS[*]}), ${#ROLES[@]} roles, ${#APIS[@]} APIs."
fi

# Callback
RESP=$(mktemp); trap 'rm -f "$RESP"' EXIT
# The control plane verifies the account by impersonating the SA, and the
# IAM grant above (workloadIdentityUser or tokenCreator) takes up to ~2 minutes to propagate in IAM.
# A rejected callback leaves the link usable, so retry while verification fails.
for attempt in 1 2 3 4 5 6 7 8 9; do
  # No -f: curl drops the response body on an HTTP error with -f, and that body carries the reason.
  CODE=$(printf '%s' "$BODY" | curl -sS --proto "=${CP_SCHEME:-https}" --tlsv1.2 --retry 3 -X POST -H 'Content-Type: application/json' --data-binary @- -o "$RESP" -w '%{http_code}' "$URL") \
    || { echo "ERROR: could not reach the control plane at $CP_HOST" >&2; exit 1; }
  if [[ "$CODE" == 2* || $attempt -eq 9 ]] || ! grep -q "Invalid credentials" "$RESP"; then break; fi
  echo "Waiting for the IAM grant to propagate (attempt $attempt of 9)..."
  sleep 15
done
if [[ "$CODE" != 2* ]]; then
  echo "ERROR: control plane rejected the link (HTTP $CODE):" >&2; cat "$RESP" >&2; echo >&2
  echo "The project is set up; fix the issue above and run the same command again." >&2
  exit 1
fi
echo "Linked '$ACCOUNT_NAME': $SUMMARY"
if [ -n "$PRAXIS" ]; then echo "Praxis uses its own service account $PRAXIS_EMAIL, ${#PRAXIS_ROLES[@]} roles."; fi

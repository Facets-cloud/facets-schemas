#!/bin/bash
# Stub-based test of link-gar.sh and gar-allow-project.sh: no real gcloud or curl.
set -uo pipefail
D="$(cd "$(dirname "$0")/.." && pwd)"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir "$T/bin"
cat > "$T/bin/gcloud" <<'S'
#!/bin/bash
printf 'gcloud %s\n' "$*" >> "$LOG"
case "$*" in
  "projects describe hidden-proj"*) exit 1 ;;
  "projects describe"*) echo 123456 ;;
  "projects list"*) printf '%s\n' acme-prod other-proj ;;
  "config get-value"*) echo acme-prod ;;
  "artifacts locations list"*) echo us-central1 ;;
  *"repositories list"*"--format=json"*) echo '[{"name":"projects/acme-prod/locations/us-central1/repositories/payments"}]' ;;
  *"repositories list"*"value(name.segment(1),name.segment(3),name.segment(5))"*) echo acme-prod us-central1 payments ;;
  *"repositories list"*) echo payments ;; # gcloud lists short names unless asked for the parts
  *"repositories describe"*) echo "${FORMAT:-DOCKER}" ;;
  *"repositories add-iam-policy-binding"*principalSet*) [ -z "${REFUSE:-}" ] || exit 1 ;;
  *"service-accounts describe"*) exit 1 ;;
  *"keys create"*) echo '{"k":1}' > "$5" ;;
esac
exit 0
S
cat > "$T/bin/curl" <<'S'
#!/bin/bash
printf 'curl %s <<< %s\n' "$*" "$(cat)" >> "$LOG"
out=""; prev=""; for a in "$@"; do [ "$prev" = -o ] && out=$a; prev=$a; done
[ -n "$out" ] || exit 0
if [ "$(grep -c '^curl' "$LOG")" -le "${LAG:-0}" ]; then
  echo '{"message":"Unable to add artifactory: Google refused access to x"}' > "$out"; printf 400; exit 0
fi
if [ -n "${REJECT:-}" ]; then echo '{"message":"name taken"}' > "$out"; printf 400; else echo '{}' > "$out"; printf 200; fi
S
printf '#!/bin/bash\nexit 0\n' > "$T/bin/sleep"
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH" LOG="$T/log"
fail=0
check() { if [ "$2" = 0 ]; then echo "ok   $1"; else echo "FAIL $1"; cat "$T/out" "$LOG"; fail=1; fi; }
has() { grep -qF -- "$2" "$LOG"; check "$1" $?; }
hasnt() { ! grep -qF -- "$2" "$LOG"; check "$1" $?; }
says() { grep -qF -- "$2" "$T/out"; check "$1" $?; }
run() { : > "$LOG"; FACETS_PROMPT_IN="${IN:-/nonexistent}" bash "$@" > "$T/out" 2>&1 < "${STDIN:-/dev/null}"; rc=$?; }
G="$D/link-gar.sh"; U=https://us-central1-docker.pkg.dev/acme-prod/payments
WIF="principal://iam.googleapis.com/projects/99/locations/global/workloadIdentityPools/facets-cp-pool/subject/system:serviceaccount:default:release-pod-sa-1"
SET=principalSet://cloudresourcemanager.googleapis.com/projects/123456/type/ServiceAccount

# Today's call: same commands and body as before keyless mode existed.
printf '1\nN\n1\n' > "$T/stdin"
STDIN="$T/stdin" run "$G" payments cp.example hook1 --yes
[ $rc = 0 ]; check "key: exit 0" $?
has "key: project roles" "projects add-iam-policy-binding acme-prod --member=serviceAccount:payments-sa@acme-prod.iam.gserviceaccount.com --role=roles/artifactregistry.writer"
has "key: key created" "keys create"
has "key: exact body and URL" 'https://cp.example/public/v1/link-docker-registries -H Content-Type: application/json --data-binary @- <<< {"payload":{"artifactoryName":"payments","artifactoryType":"GOOGLE_ARTIFACT_REGISTRY","password":"eyJrIjoxfQo=","uri":"'$U'","username":"_json_key_base64"},"webhookId":"hook1"}'
hasnt "key: no keyless grant" principalSet
run "$G" payments cp.example --yes; [ $rc != 0 ] && [ ! -s "$LOG" ]; check "key: two arguments refused" $?

# Keyless move.
run "$G" payments cp.example hook1 --trust "$WIF" --repository "$U" --pull-project acme-prod --pull-project other-proj --yes
[ $rc = 0 ]; check "move: exit 0" $?
[ "$(grep -cF -- "--member $SET --role roles/artifactregistry.reader" "$LOG")" = 2 ]; check "move: both pull projects granted" $?
has "move: reader on the repository only" "repositories add-iam-policy-binding payments --location us-central1 --project acme-prod --member serviceAccount:gar-ro-payments@acme-prod.iam.gserviceaccount.com --role roles/artifactregistry.reader"
has "move: trust" "--member $WIF --role roles/iam.workloadIdentityUser"
has "move: exact body" '/public/v1/link-gar <<< {"webhookId":"hook1","payload":{"uri":"'$U'","serviceAccountEmail":"gar-ro-payments@acme-prod.iam.gserviceaccount.com"}}'
hasnt "move: no key" "keys create"
hasnt "move: no project-wide role" "projects add-iam-policy-binding"
says "move: plan states the trade-off" "not only cluster nodes"

REFUSE=1 run "$G" payments cp.example hook1 --trust "$WIF" --repository "$U" --pull-project acme-prod --yes
[ $rc != 0 ] && ! grep -qE '^curl|service-accounts create' "$LOG"; check "move: stops when the pull grant is refused" $?
says "move: prints the grant" "--member \"$SET\""
run "$G" payments cp.example hook1 --trust "$WIF" --repository "$U" --pull-project hidden-proj --yes
[ $rc != 0 ] && ! grep -qE '^curl|add-iam|create' "$LOG"; check "move: unreadable project changes nothing" $?
says "move: printed command looks the number up" "projects/\$(gcloud projects describe hidden-proj --format='value(projectNumber)')/type"

# Keyless, new registry, choosing on the terminal: project, repository, pull projects.
printf '1\n1\n\n' > "$T/in"
IN="$T/in" run "$G" payments cp.example hook1 --trust serviceAccount:root@cp-proj.iam.gserviceaccount.com --yes
[ $rc = 0 ]; check "new: exit 0" $?
has "new: impersonation role" "--member serviceAccount:root@cp-proj.iam.gserviceaccount.com --role roles/iam.serviceAccountTokenCreator"
has "new: chosen repository" "\"uri\":\"$U\""
has "new: own project may pull by default" "$SET"
REFUSE=1 IN="$T/in" run "$G" payments cp.example hook1 --trust "$WIF" --yes
[ $rc = 0 ] && grep -q '^curl' "$LOG"; check "new: still linked when the pull grant is refused" $?
says "new: warns and prints the grant" "cannot pull until"

K=(cp.example hook1 --trust "$WIF" --repository "$U" --pull-project acme-prod --yes)
LAG=2 run "$G" payments "${K[@]}"
[ $rc = 0 ] && [ "$(grep -c '^curl' "$LOG")" = 3 ]; check "retries while the grant applies" $?
REJECT=1 run "$G" payments "${K[@]}"
[ $rc != 0 ] && [ "$(grep -c '^curl' "$LOG")" = 1 ]; check "other refusals are not retried" $?
says "shows the reason" "name taken"
FORMAT=NPM run "$G" payments "${K[@]}"; [ $rc != 0 ] && ! grep -q 'add-iam' "$LOG"; check "non-Docker refused" $?
for n in "My Registry" a-very-long-registry-name-one a-very-long-registry-name-two; do
  run "$G" "$n" "${K[@]}"; grep -o 'service-accounts create [^ ]*' "$LOG" | cut -d' ' -f3
done > "$T/ids"
[ "$(sort -u "$T/ids" | grep -cE '^[a-z][a-z0-9-]{4,28}[a-z0-9]$')" = 3 ]; check "odd and long names get distinct valid ids" $?
for bad in "" "allUsers" "${WIF/principal:/principalSet:}" "$WIF x"; do
  run "$G" payments cp.example hook1 --trust "$bad" --repository "$U" --yes
  [ $rc != 0 ] && [ ! -s "$LOG" ]; check "trust refused: '$bad'" $?
done
echo no > "$T/no"
IN="$T/no" run "$G" payments cp.example hook1 --trust "$WIF" --repository "$U" --pull-project acme-prod
[ $rc != 0 ] && ! grep -qE 'add-iam|create|enable|^curl' "$LOG"; check "anything but yes changes nothing" $?

A="$D/gar-allow-project.sh"
run "$A" "$U" acme-prod other-proj --yes
[ $rc = 0 ] && [ "$(grep -cF "$SET" "$LOG")" = 2 ] && ! grep -q '^curl' "$LOG"; check "allow-project: grants, no callback" $?
run "$A" "$U" hidden-proj --yes; [ $rc != 0 ] && ! grep -q add-iam "$LOG"; check "allow-project: unreadable project refused" $?
IN="$T/no" run "$A" "$U" acme-prod; [ $rc != 0 ] && ! grep -q add-iam "$LOG"; check "allow-project: asks first" $?
run "$A" https://us-docker.pkg.dev/acme-prod/us.gcr.io acme-prod --yes
[ $rc = 0 ] && grep -qF "add-iam-policy-binding us.gcr.io --location us --project acme-prod" "$LOG"; check "allow-project: a gcr.io repository" $?
run "$A" https://us-docker.pkg.dev/acme-prod/evil.io acme-prod --yes; [ $rc != 0 ] && [ ! -s "$LOG" ]; check "allow-project: other names with dots refused" $?
block() { sed -n '/^PROJECT_RE=/,/^# --- end of copied block/p' "$1"; }
[ -n "$(block "$G")" ] && [ "$(block "$G")" = "$(block "$A")" ]; check "copied block is the same in both" $?
exit $fail

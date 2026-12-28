#!/usr/bin/env bash
# Stub test for the setup-link path of aws-account-link.sh (--policy). Stub aws, curl and
# sleep log their argv to $LOG; nothing reaches AWS or the network.
S="$(cd "$(dirname "$0")/.." && pwd)/aws-account-link.sh"
ECRP="$(dirname "$S")/aws-ecr-policy.json"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"
cat > "$T/bin/aws" <<'STUB'
#!/usr/bin/env bash
echo "aws $*" >> "$LOG"
case "$*" in
  "iam get-role --role-name praxis-"*) [ -n "${PEXISTS:-}" ] && echo '{"Role":{"Arn":"arn:aws:iam::444455556666:role/praxis-acme"}}' && exit 0; exit 254 ;;
  "iam list-role-tags --role-name praxis-"*) echo "{\"Tags\":[{\"Key\":\"facets-setup-link\",\"Value\":\"${POWNER:-}\"}]}" ;;
  "iam create-role --role-name praxis-"*) echo "{\"Role\":{\"Arn\":\"arn:${PART:-aws}:iam::444455556666:role/$4\"}}" ;;
  "iam put-role-policy --role-name praxis-"*) [ -z "${DENY_FAIL:-}" ] || exit 254 ;;
  "iam attach-role-policy"*) [ -z "${ATTACH_FAIL:-}" ] || exit 254 ;;
  "iam get-role"*) [ -n "${EXISTS:-}" ] && echo '{"Role":{"Arn":"arn:aws:iam::444455556666:role/acme"}}' && exit 0; exit 254 ;;
  "iam list-role-tags"*) echo "{\"Tags\":[{\"Key\":\"facets-setup-link\",\"Value\":\"${OWNER:-}\"}]}" ;;
  "iam create-role"*) echo '{"Role":{"Arn":"arn:aws:iam::444455556666:role/acme"}}' ;;
  "iam put-role-policy"*) f="${@: -1}"; cp "${f#file://}" "$ATTACHED" ;;
esac
STUB
cat > "$T/bin/curl" <<'STUB'
#!/usr/bin/env bash
# The body comes on stdin (--data-binary @-); it is logged after "<<<" so argv and body can be told apart.
body=""; case " $* " in *" @- "*) body=$(cat) ;; esac
echo "curl $* <<< $body" >> "$LOG"
out=""; prev=""; failflag=""; for a in "$@"; do [ "$prev" = "-o" ] && out=$a; case "$a" in -f|-fsS|-fsSL|-fs|--fail) failflag=1;; esac; prev=$a; done
# Like real curl: with -f an HTTP error drops the body and exits 22; without -f the
# body is written and -w '%{http_code}' prints the status.
if [ -n "${CURL_FAIL:-}" ]; then
  [ -n "$failflag" ] && exit 22
  [ -n "$out" ] && echo '{"message":"bad link"}' > "$out"; printf 400; exit 0
fi
[ -n "$out" ] && echo '{}' > "$out"; printf 200; exit 0
STUB
printf '#!/usr/bin/env bash\necho "sleep $*" >> "$LOG"\n' > "$T/bin/sleep"
chmod +x "$T/bin/"*
echo '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:*"],"Resource":"*"}]}' > "$T/policy.json"
echo '{"Version":"2012-10-17"}' > "$T/bad-policy.json"

fail=0
ok() { grep -qF -- "$1" "$LOG" && echo "ok   $2" || { echo "FAIL $2"; fail=1; }; }
no() { grep -qF -- "$1" "$LOG" && { echo "FAIL $2"; fail=1; } || echo "ok   $2"; }
run() { LOG="$T/log"; : > "$LOG"; export LOG PATH="$T/bin:$PATH" CP_SCHEME=http ATTACHED="$T/attached.json" FACETS_ASSUME_YES="${YES-1}"; bash "$S" "$@" <"${STDIN:-/dev/null}" >"$T/out" 2>&1; }

run cp.example:8080 acme hook1 111122223333 --policy "$T/policy.json"; rc=$?
[ $rc = 0 ] && echo "ok   new role exit 0" || { echo "FAIL new role exit $rc"; cat "$T/out"; fail=1; }
ok "iam create-role --role-name acme" "role created"
ok "Key=facets-setup-link,Value=hook1" "role tagged with the link"
ok 'arn:aws:iam::111122223333:root' "trust names the Facets account"
ok '"sts:ExternalId":' "trust requires an external id"
ok "iam put-role-policy --role-name acme --policy-name acme-Policy --policy-document file://$T/policy.json" "policy from --policy attached"
no "facets-schemas/scripts/aws-policy.json" "hosted policy not downloaded"
ok "http://cp.example:8080/public/v1/link-aws" "callback URL"
no " -k " "no curl -k"
grep '^curl' "$LOG" | grep -qE '"webhookId":"hook1","payload":\{"externalId":"[0-9a-f-]{36}","iamRole":"arn:aws:iam::444455556666:role/acme","name":"acme"\}' \
  && echo "ok   exact callback body" || { echo "FAIL exact callback body"; grep '^curl' "$LOG"; fail=1; }
ext_trust=$(grep -o '"sts:ExternalId":"[^"]*"' "$LOG" | head -1 | cut -d'"' -f4)
grep '^curl' "$LOG" | grep -qF "\"externalId\":\"$ext_trust\"" && echo "ok   same external id in trust and callback" || { echo "FAIL external id mismatch"; fail=1; }

EXISTS=1 OWNER=hook1 run cp.example acme hook1 111122223333 --policy "$T/policy.json"; rc=$?
[ $rc = 0 ] && echo "ok   rerun exit 0" || { echo "FAIL rerun exit $rc"; cat "$T/out"; fail=1; }
ok "iam update-assume-role-policy --role-name acme" "rerun: trust updated"
no "iam create-role" "rerun: role not recreated"

EXISTS=1 OWNER=someone-else run cp.example acme hook1 111122223333 --policy "$T/policy.json"; rc=$?
[ $rc != 0 ] && grep -q "was not created by this setup link" "$T/out" && echo "ok   foreign role refused" || { echo "FAIL foreign role rc=$rc"; fail=1; }
no "update-assume-role-policy" "foreign role: trust untouched"
no "put-role-policy" "foreign role: policy untouched"
no "^curl" "foreign role: no callback"

CURL_FAIL=1 run cp.example acme hook1 111122223333 --policy "$T/policy.json"; rc=$?
[ $rc != 0 ] && grep -q "bad link" "$T/out" && echo "ok   rejected callback fails with the server message" || { echo "FAIL callback failure rc=$rc"; fail=1; }

for bad in "cp.example acme hook1 12 --policy $T/policy.json" "cp.example 'bad name' hook1 111122223333 --policy $T/policy.json" "cp.example acme '' 111122223333 --policy $T/policy.json" "cp.example acme hook1 111122223333 --policy /nonexistent" "cp.example acme hook1 111122223333 --policy $T/bad-policy.json" "'cp.example/x' acme hook1 111122223333 --policy $T/policy.json"; do
  eval "run $bad"; rc=$?
  [ $rc != 0 ] && ! grep -q '^aws iam create-role' "$LOG" && ! grep -q '^curl' "$LOG" && echo "ok   bad args rejected: $bad" || { echo "FAIL bad args: $bad"; fail=1; }
done

# Without --trusted-role the trust is unchanged: no aws:PrincipalArn condition.
run cp.example acme hook1 111122223333 --policy "$T/policy.json"
no 'aws:PrincipalArn' "no trusted roles: account-wide trust as before"

# --trusted-role limits the trust to those Facets roles (duplicates once), external id kept.
R1=arn:aws:iam::111122223333:role/example-cp-role R2=arn:aws:iam::111122223333:role/team/example-release-role
run cp.example acme hook1 111122223333 --policy "$T/policy.json" --trusted-role "$R1" --trusted-role "$R2" --trusted-role "$R1"; rc=$?
[ $rc = 0 ] && echo "ok   trusted roles exit 0" || { echo "FAIL trusted roles exit $rc"; cat "$T/out"; fail=1; }
grep '^aws iam create-role' "$LOG" | grep -qF "\"aws:PrincipalArn\":[\"$R1\",\"$R2\"]" && echo "ok   trust lists exactly the trusted roles" || { echo "FAIL PrincipalArn condition"; grep '^aws iam create-role' "$LOG"; fail=1; }
ok '"sts:ExternalId":' "trusted roles: external id still required"
ok 'arn:aws:iam::111122223333:root' "trusted roles: principal stays the Facets account"
grep -q "trusted only by" "$T/out" && echo "ok   summary names the trusted roles" || { echo "FAIL summary"; fail=1; }
EXISTS=1 OWNER=hook1 run cp.example acme hook1 111122223333 --policy "$T/policy.json" --trusted-role "$R1"
grep '^aws iam update-assume-role-policy' "$LOG" | grep -qF "\"aws:PrincipalArn\":[\"$R1\"]" && echo "ok   rerun narrows an existing role's trust" || { echo "FAIL rerun PrincipalArn"; fail=1; }

for bad in "--trusted-role arn:aws:iam::999999999999:role/x" "--trusted-role arn:aws:iam::111122223333:user/x" "--trusted-role 'arn:aws:iam::111122223333:role/a b'" "--trusted-role" "--bogus x"; do
  eval "run cp.example acme hook1 111122223333 --policy $T/policy.json $bad"; rc=$?
  [ $rc != 0 ] && ! grep -q '^aws iam' "$LOG" && ! grep -q '^curl' "$LOG" && echo "ok   bad trusted role refused before any change: $bad" || { echo "FAIL bad trusted role: $bad"; fail=1; }
done

# --praxis-trusted-role adds a second, read-only role that only Praxis's roles can assume.
no "praxis" "without the flag: nothing about Praxis"
P1=arn:aws:iam::999988887777:role/example-praxis
prax() { run cp.example acme hook1 111122223333 --policy "$T/policy.json" --trusted-role "$R1" --praxis-trusted-role "$P1" "$@"; }
t() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; cat "$T/out" "$LOG"; fail=1; fi; }
line() { grep -nF -- "$1" "$LOG" | head -1 | cut -d: -f1; }
prax --praxis-trusted-role "$P1"; rc=$?
t "praxis: exit 0" '[ $rc = 0 ]'
PCREATE=$(grep '^aws iam create-role --role-name praxis-acme ' "$LOG"); MCREATE=$(grep '^aws iam create-role --role-name acme ' "$LOG")
PTRUST=$(echo "$PCREATE" | grep -o '{"Version".*}]}'); MTRUST=$(echo "$MCREATE" | grep -o '{"Version".*}]}')
PEXT=$(echo "$PTRUST" | jq -r '.Statement[0].Condition.StringEquals["sts:ExternalId"]'); MEXT=$(echo "$MTRUST" | jq -r '.Statement[0].Condition.StringEquals["sts:ExternalId"]')
WANT='{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"AWS":["arn:aws:iam::999988887777:root"]},"Action":"sts:AssumeRole","Condition":{"StringEquals":{"sts:ExternalId":"'$PEXT'","aws:PrincipalArn":["'$P1'"]}}}]}'
t "praxis: trust is exactly Praxis's role, in its own account, with an external id" '[ "$PTRUST" = "$WANT" ]'
t "praxis: main role does not trust Praxis" '[ -n "$MTRUST" ] && ! echo "$MTRUST" | grep -qE "999988887777|praxis"'
t "praxis: external ids differ" '[ ${#PEXT} = 36 ] && [ "$PEXT" != "$MEXT" ]'
t "praxis: role tagged with the link" 'echo "$PCREATE" | grep -qF "Key=facets-setup-link,Value=hook1"'
DENY=$(grep '^aws iam put-role-policy --role-name praxis-acme ' "$LOG" | sed 's/.*--policy-document //')
t "praxis: inline policy only denies the four Parameter Store reads" '[ "$(echo "$DENY" | jq -c .Statement)" = "[{\"Effect\":\"Deny\",\"Action\":[\"ssm:GetParameter\",\"ssm:GetParameters\",\"ssm:GetParametersByPath\",\"ssm:GetParameterHistory\"],\"Resource\":\"*\"}]" ]'
t "praxis: deny is attached before ReadOnlyAccess" '[ "$(line "put-role-policy --role-name praxis-acme")" -lt "$(line "attach-role-policy --role-name praxis-acme --policy-arn arn:aws:iam::aws:policy/ReadOnlyAccess")" ]'
t "praxis: one managed policy, none on the main role" '[ "$(grep -c attach-role-policy "$LOG")" = 1 ]'
t "praxis: exact callback body" 'grep "^curl" "$LOG" | sed "s/.* <<< //" | jq -e --arg m "$MEXT" --arg p "$PEXT" ". == {webhookId:\"hook1\",payload:{externalId:\$m,iamRole:\"arn:aws:iam::444455556666:role/acme\",name:\"acme\",praxisIamRole:\"arn:aws:iam::444455556666:role/praxis-acme\",praxisExternalId:\$p}}" >/dev/null'
YES=0 FACETS_PROMPT_IN="$T/none" prax
t "praxis: plan lists the role, the deny and ReadOnlyAccess, and nothing changes unconfirmed" 'grep -q "second IAM role praxis-acme" "$T/out" && grep -q "denies reading Parameter Store values" "$T/out" && grep -q "managed policy ReadOnlyAccess" "$T/out" && ! grep -qE "create-role|put-role|attach-role|^curl" "$LOG"'
DENY_FAIL=1 prax; rc=$?
t "praxis: a failed deny stops before ReadOnlyAccess and the callback" '[ $rc != 0 ] && grep -q "could not block Parameter Store" "$T/out" && ! grep -qE "attach-role-policy|^curl" "$LOG"'
ATTACH_FAIL=1 prax; rc=$?
t "praxis: a failed ReadOnlyAccess sends no callback" '[ $rc != 0 ] && grep -q "could not attach ReadOnlyAccess" "$T/out" && ! grep -q "^curl" "$LOG"'
EXISTS=1 OWNER=hook1 PEXISTS=1 POWNER=hook1 prax; rc=$?
t "praxis: rerun updates both roles" '[ $rc = 0 ] && ! grep -q create-role "$LOG" && grep -q "update-assume-role-policy --role-name praxis-acme" "$LOG" && [ "$(line "put-role-policy --role-name praxis-acme")" -lt "$(line attach-role-policy)" ]'
PEXISTS=1 POWNER=other prax; rc=$?
t "praxis: a praxis role from elsewhere is refused before any change" '[ $rc != 0 ] && grep -q "praxis-acme already exists" "$T/out" && ! grep -qE "create-role|update-assume|put-role|attach-role|^curl" "$LOG"'
PART=aws-us-gov prax
t "praxis: managed policy follows the partition" 'grep -qF "arn:aws-us-gov:iam::aws:policy/ReadOnlyAccess" "$LOG"'
LONG=$(printf 'a%.0s' $(seq 64))
run cp.example "$LONG" hook1 111122223333 --policy "$T/policy.json" --trusted-role "$R1" --praxis-trusted-role "$P1"; rc=$?
t "praxis: a long name is cut to 64 characters" '[ $rc = 0 ] && grep -qE "create-role --role-name praxis-a{57} " "$LOG"'
LONG=$(printf 'praxis-%.0s' $(seq 10) | cut -c1-64)
run cp.example "$LONG" hook1 111122223333 --policy "$T/policy.json" --trusted-role "$R1" --praxis-trusted-role "$P1"; rc=$?
t "praxis: never the main role's own name" '[ $rc != 0 ] && ! grep -q "^aws iam" "$LOG"'
for bad in "--praxis-trusted-role $P1" "--trusted-role $R1 --praxis-trusted-role $R1" "--trusted-role $R1 --praxis-trusted-role arn:aws:iam::999988887777:root" "--trusted-role $R1 --praxis-trusted-role"; do
  run cp.example acme hook1 111122223333 --policy "$T/policy.json" $bad; rc=$?
  t "praxis: refused before any change: $bad" '[ $rc != 0 ] && ! grep -qE "^aws iam|^curl" "$LOG"'
done
echo 1 > "$T/mode1"
POLICY_FILE="$T/policy.json" STDIN="$T/mode1" run cp.example acme hook1 111122223333 --praxis-trusted-role "$P1"; rc=$?
t "praxis: only on setup links" '[ $rc != 0 ] && grep -q "unexpected argument: --praxis-trusted-role" "$T/out" && ! grep -q "^aws iam" "$LOG"'

# The original 4-argument flow keeps its usage line and still rejects a wrong argument count.
run a b c; rc=$?
[ $rc = 1 ] && grep -q "Usage: .*<ACCOUNT_ID> \[--policy" "$T/out" && echo "ok   legacy arg count unchanged" || { echo "FAIL legacy usage rc=$rc"; fail=1; }

# Confirmation gate. Every case above ran with FACETS_ASSUME_YES=1; these answer the prompt
# through FACETS_PROMPT_IN (the terminal stand-in) instead.
echo 1 > "$T/mode1"; echo no > "$T/no"; echo yes > "$T/yes"
argv_has() { grep '^curl' "$LOG" | sed 's/ <<< .*//' | grep -qF -- "$1"; }

# The spoof from the review: a foreign "Facets" account and host. Shown, then aborted on "no".
YES=0 STDIN="$T/mode1" FACETS_PROMPT_IN="$T/no" run evil-cp.attacker.example my-role 64b0c0ffee 999999999999; rc=$?
[ $rc != 0 ] && grep -q "Aborted. Nothing was changed." "$T/out" && echo "ok   spoof: aborted without yes" || { echo "FAIL spoof abort rc=$rc"; cat "$T/out"; fail=1; }
grep -q "AWS account 999999999999" "$T/out" && grep -q "https://evil-cp.attacker.example" "$T/out" && grep -q "WARNING: evil-cp.attacker.example is not a Facets-hosted" "$T/out" \
  && echo "ok   spoof: summary shows trusted account, host and warning" || { echo "FAIL spoof summary"; cat "$T/out"; fail=1; }
grep -q "admin-level, includes iam:\*" "$T/out" && echo "ok   spoof: summary names the permissions" || { echo "FAIL permission summary"; fail=1; }
no "iam create-role" "spoof: no role created"
grep -q '^curl' "$LOG" && { echo "FAIL spoof: curl called"; fail=1; } || echo "ok   spoof: no callback"

# No terminal to ask on: refuse, never assume yes.
YES=0 STDIN="$T/mode1" FACETS_PROMPT_IN=/nonexistent run cp.console.facets.cloud acme hook1 111122223333; rc=$?
[ $rc != 0 ] && grep -q "no terminal to confirm on" "$T/out" && ! grep -q '^aws iam create-role' "$LOG" && echo "ok   no terminal: refused" || { echo "FAIL no terminal rc=$rc"; fail=1; }

# Typed yes on a Facets host: no warning, legacy flow proceeds as before.
YES=0 STDIN="$T/mode1" FACETS_PROMPT_IN="$T/yes" run acme.console.facets.cloud acme hook1 111122223333; rc=$?
[ $rc = 0 ] && echo "ok   legacy: proceeds after yes" || { echo "FAIL legacy yes rc=$rc"; cat "$T/out"; fail=1; }
grep -q WARNING "$T/out" && { echo "FAIL facets host warned"; fail=1; } || echo "ok   legacy: no warning for *.console.facets.cloud"

# --yes (anywhere in the arguments) skips the prompt; spoof host still warned about.
YES=0 STDIN="$T/mode1" run evil-cp.attacker.example my-role 64b0c0ffee 999999999999 --yes; rc=$?
[ $rc = 0 ] && grep -q WARNING "$T/out" && echo "ok   --yes: proceeds, still warns" || { echo "FAIL --yes rc=$rc"; cat "$T/out"; fail=1; }
ok "iam create-role --role-name my-role" "--yes: role created"
ok "iam put-role-policy --role-name my-role --policy-name my-role-Policy --policy-document file://" "--yes: embedded policy attached"
no "aws-policy.json" "legacy: policy not downloaded"
ok "https://evil-cp.attacker.example/public/v1/link-aws" "legacy: callback over https"
no " -k " "legacy: no curl -k"
ok "--proto =https --tlsv1.2" "legacy: https only, TLS 1.2+"
argv_has "externalId" && { echo "FAIL legacy: body in curl argv"; fail=1; } || echo "ok   legacy: body not in curl argv"
grep '^curl' "$LOG" | grep -qE '<<< \{"payload":\{"externalId":"[0-9A-Fa-f-]{36}","iamRole":"arn:aws:iam::444455556666:role/acme","name":"my-role"\},"webhookId":"64b0c0ffee"\}' \
  && echo "ok   legacy: exact callback body on stdin" || { echo "FAIL legacy body"; grep '^curl' "$LOG"; fail=1; }

# Menu choice 3 attaches the embedded container-registry policy (no download) and reports
# the scope; choice 1 does neither.
echo 3 > "$T/mode3"
STDIN="$T/mode3" run acme.console.facets.cloud acme hook1 111122223333; rc=$?
[ $rc = 0 ] && echo "ok   choice 3 exit 0" || { echo "FAIL choice 3 exit $rc"; cat "$T/out"; fail=1; }
no "aws-ecr-policy.json" "choice 3 downloads no policy"
no "--tags" "choice 3 adds no tag"
ECR="$T/ecr-attached.json"; cp "$T/attached.json" "$ECR"
[ "$(jq -S . "$ECR")" = "$(jq -S . "$ECRP")" ] && echo "ok   choice 3 attaches the same policy as scripts/aws-ecr-policy.json" || { echo "FAIL choice 3 attached policy differs from aws-ecr-policy.json"; cat "$ECR"; fail=1; }
grep '^curl' "$LOG" | grep -qF '"name":"acme","accessScope":"CONTAINER_REGISTRY"}' && echo "ok   choice 3 reports the container-registry scope" || { echo "FAIL choice 3 scope"; grep '^curl' "$LOG"; fail=1; }
grep -q "ECR read-only: list repositories and images, no pull or push" "$T/out" && echo "ok   choice 3 summary names the read-only ECR permissions" || { echo "FAIL choice 3 summary"; fail=1; }
YES=0 STDIN="$T/mode3" FACETS_PROMPT_IN="$T/no" run evil-cp.attacker.example my-role 64b0c0ffee 999999999999; rc=$?
[ $rc != 0 ] && ! grep -q '^aws iam' "$LOG" && echo "ok   choice 3 aborts on no before any change" || { echo "FAIL choice 3 abort rc=$rc"; fail=1; }
export SCOPE_FIELD=', "accessScope": "FULL"' SCOPE=CONTAINER_REGISTRY; STDIN="$T/mode1" run acme.console.facets.cloud acme hook1 111122223333; unset SCOPE_FIELD SCOPE
no "aws-ecr-policy.json" "choice 1 does not download the registry policy"
no "accessScope" "choice 1 reports no scope, even with SCOPE/SCOPE_FIELD in the shell"
# The attached registry policy can only list repositories and images: no IAM, no pull, no push.
[ "$(jq -c '[.Statement[] | .Action] | flatten | sort' "$ECR")" = '["ecr:DescribeImages","ecr:DescribeRepositories","ecr:ListImages"]' ] && echo "ok   aws-ecr-policy.json: only DescribeRepositories, DescribeImages, ListImages" || { echo "FAIL aws-ecr-policy.json actions"; fail=1; }
[ "$(jq -c '[.Statement[] | select(.Effect != "Allow" or .Sid != null or .Condition != null or .NotAction != null or .NotResource != null)]' "$ECR")" = '[]' ] && echo "ok   aws-ecr-policy.json: plain Allow statements only" || { echo "FAIL aws-ecr-policy.json statement shape"; fail=1; }
grep -qiE '"(iam|sts):|SelfTrust|Put|Upload|Create|BatchGet|GetDownloadUrl|GetAuthorizationToken|BatchCheck|GetLifecyclePolicy' "$ECR" && { echo "FAIL aws-ecr-policy.json grants IAM, pull or push"; fail=1; } || echo "ok   aws-ecr-policy.json: no IAM, pull, auth or push action"
doc_policy=$(awk "/--policy-document '\\{\$/{p=1; print \"{\"; next} p && /^\\}'\$/{print \"}\"; exit} p" "$(dirname "$S")/aws-ecr-registry-role-migration.md")
[ "$(echo "$doc_policy" | jq -S .)" = "$(jq -S . "$ECRP")" ] && echo "ok   migration doc inlines the same policy" || { echo "FAIL migration doc policy differs"; fail=1; }
grep -q SelfTrust "$S" && { echo "FAIL aws-account-link.sh still handles SelfTrust"; fail=1; } || echo "ok   aws-account-link.sh: no SelfTrust step"

# Legacy flow now takes --trusted-role too; it lands in the trust policy.
STDIN="$T/mode1" run acme.console.facets.cloud acme hook1 111122223333 --trusted-role "$R1"; rc=$?
grep '^aws iam create-role' "$LOG" | grep -qF "\"aws:PrincipalArn\":[\"$R1\"]" && echo "ok   legacy: --trusted-role narrows trust" || { echo "FAIL legacy trusted role rc=$rc"; cat "$T/out"; fail=1; }
STDIN="$T/mode1" run acme.console.facets.cloud acme hook1 999999999999x; rc=$?
[ $rc != 0 ] && ! grep -q '^aws iam' "$LOG" && echo "ok   legacy: bad account id refused" || { echo "FAIL legacy account id"; fail=1; }

exit $fail

#!/usr/bin/env bash
# The retired GCP key scripts must refuse, point to setup links, and call neither gcloud nor curl.
S="$(cd "$(dirname "$0")/.." && pwd)"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir "$T/bin"
for c in gcloud curl; do printf '#!/bin/sh\necho "%s $*" >> "%s/calls"\n' "$c" "$T" > "$T/bin/$c"; done
chmod +x "$T/bin/"*

fail=0
check() { if [ "$1" = 0 ]; then echo "ok   $2"; else echo "FAIL $2"; fail=1; fi; }
for f in gcp-account-link.sh gcp-account-link-reader.sh; do
  # Older UIs run it with sh, raptor with bash; --yes used to skip the confirmation.
  for shell in sh bash; do
    for flag in "" --yes; do
      PATH="$T/bin:$PATH" "$shell" "$S/$f" cp.example acme hook-secret $flag > "$T/out" 2> "$T/err" </dev/null; rc=$?
      name="$shell $f ${flag:-(no flag)}"
      [ "$rc" -ne 0 ]; check $? "$name: non-zero exit"
      grep -q 'setup link' "$T/err"; check $? "$name: points to setup links on stderr"
      [ ! -s "$T/out" ]; check $? "$name: nothing on stdout"
      ! grep -q 'hook-secret' "$T/err"; check $? "$name: webhook id not echoed"
      [ ! -e "$T/calls" ]; check $? "$name: no gcloud or curl call"
    done
  done
done
exit $fail

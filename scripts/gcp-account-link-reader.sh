#!/bin/sh
# Retired: it created a service account key. Kept so old copies of the command get this message.
cat >&2 <<'MSG'
ERROR: this script is retired. Nothing was changed in your Google Cloud project.

Google Cloud projects are now linked to Facets with a setup link, which needs no service account key.
  - Facets UI: Settings > Accounts, then create a setup link for Google Cloud.
  - Raptor:    raptor create account --provider gcp --name <account name>
If someone sent you this command, ask them for a setup link.
MSG
exit 1

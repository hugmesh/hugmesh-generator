#!/usr/bin/env bash
# phpbb-install-config.sh SRC_YAML OUT_YAML PHPBB_DB_PASSWORD
#
# Render the phpBB headless-install config for the compose lane from the YAML the
# hugmesh-forum-api image ships (docker/install-config.compose.yml). That file is a dev
# literal: it carries `dbpasswd: phpbb` and an admin password published in the repo.
# The stack generates its DB passwords (gen-stack-db-env.sh), so with `PHPBB=1` the
# installer was refused ("password authentication failed for user phpbb") and the board
# never got a schema: every forum-bff call fell through to "seam is dark" and the forum
# had no categories at all. This writes a private copy with the generated DB password
# and a fresh random admin password (the board's own UI is locked down, the admin
# account exists for the installer only), mode 600, never printed.
set -euo pipefail
SRC=${1:?usage: phpbb-install-config.sh SRC_YAML OUT_YAML PHPBB_DB_PASSWORD}
OUT=${2:?}
DBPW=${3:?}
[ -f "$SRC" ] || { echo "phpbb-install-config: $SRC not found (run make stack-clone first)" >&2; exit 1; }
case "$DBPW" in *[\'\"\\\ ]*|'') echo "phpbb-install-config: the DB password is empty or has a character YAML would need quoting for" >&2; exit 1;; esac
ADMINPW=$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24)
umask 077
tmp=$(mktemp "$OUT.XXXXXX")
trap 'rm -f "$tmp"' EXIT
awk -v dbpw="$DBPW" -v adminpw="$ADMINPW" '
  /^[[:space:]]*admin:[[:space:]]*$/ { sect = "admin" }
  /^[[:space:]]*database:[[:space:]]*$/ { sect = "database" }
  /^[[:space:]]*board:[[:space:]]*$/ || /^[[:space:]]*email:[[:space:]]*$/ { sect = "" }
  sect == "admin" && /^[[:space:]]*password:/ { sub(/password:.*/, "password: " adminpw); done_admin++ }
  sect == "database" && /^[[:space:]]*dbpasswd:/ { sub(/dbpasswd:.*/, "dbpasswd: " dbpw); done_db++ }
  { print }
  END { if (done_admin != 1 || done_db != 1) exit 3 }
' "$SRC" > "$tmp" || { echo "phpbb-install-config: $SRC no longer has exactly one admin password and one dbpasswd line" >&2; exit 1; }
mv "$tmp" "$OUT"; trap - EXIT
# The image runs phpBB as uid 33 (www-data) and reads this through a bind mount, so owner-only
# mode 600 would be refused ("file_get_contents ... failed"). Grant that one uid read access by
# ACL when the filesystem has them, else fall back to 644 (the file holds the same secrets as
# tests/stack/.env, so keep the checkout in a private directory).
if command -v setfacl >/dev/null 2>&1 && setfacl -m u:33:r "$OUT" 2>/dev/null; then
  how="mode 600 plus a read ACL for uid 33"
else
  chmod 644 "$OUT"; how="mode 644 (no ACL support here; keep this checkout private)"
fi
echo "==> phpbb-install-config: wrote $OUT (generated DB and admin passwords, $how)"

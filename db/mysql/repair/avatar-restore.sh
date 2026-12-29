#!/bin/sh
# Prints SQL for the accounts database's client (as root), on MySQL or MariaDB (issue #31,
# docs/troubleshooting.md#a-profile-picture-goes-back-to-the-letter-avatar):
#   avatar-restore.sh --emails UID...                        the verified emails of each uid
#   avatar-restore.sh --uid UID --id ID --base FXA_PROFILE_URL   avatar-restore.sql: the
#                                                            picture ID back for that account
# UID and ID are 32 hex characters, as avatar-owners.sh prints them; BASE is http(s)://host,
# one line. Nothing else is taken, and the values reach the SQL as hex. On a mistake it prints
# the reason, nothing on stdout, and exits 2.
# bytes, not the locale's characters: in a UTF-8 locale bash's [a-f] can match an á
export LC_ALL=C
here=$(cd "$(dirname "$0")" && pwd)
die() { echo "avatar-restore: $*" >&2; exit 2; }
usage() { die "usage: avatar-restore.sh --emails UID..., or --uid UID --id ID --base FXA_PROFILE_URL"; }
# the whole value, not line by line (grep -x would pass "<32 hex>\n<anything>")
hex32() { case $1 in *[!0-9A-Fa-f]*) return 1 ;; esac; [ "${#1}" -eq 32 ]; }
nl='
'
url() { case $1 in *"${nl}"*) return 1 ;; esac; printf '%s' "$1" | grep -Eqx '[Hh][Tt][Tt][Pp][Ss]?://[^/[:space:]]+(/[^[:space:]]*)?'; }
# CONVERT(X'<hex>' USING utf8mb4): the value as a string, without quoting
sqlstr() { printf "CONVERT(X'%s' USING utf8mb4)" "$(printf '%s' "$1" | od -An -v -tx1 | tr -d ' \n')"; }

if [ "${1:-}" = --emails ]; then
  shift
  [ "$#" -gt 0 ] || usage
  list=""
  for u in "$@"; do
    hex32 "$u" || die "--emails: 32 hex characters, not $u"
    list="${list:+${list}, }X'$u'"
  done
  echo "SELECT LOWER(HEX(uid)) AS uid, email, IF(isPrimary, 'primary', 'secondary') AS kind FROM fxa.emails WHERE isVerified = 1 AND uid IN (${list}) ORDER BY uid, isPrimary DESC, email;"
  exit 0
fi

uid="" id="" base="" given=""
while [ "$#" -gt 0 ]; do
  [ "$#" -ge 2 ] || usage
  case "$1" in
    --uid) uid=$2 ;;
    --id) id=$2 ;;
    --base) base=$2 ;;
    *) usage ;;
  esac
  case "${given} " in *" $1 "*) die "$1 given twice" ;; esac
  given="${given} $1"
  shift 2
done
hex32 "${uid}" || die "--uid: 32 hex characters, the account's uid (avatar-owners.sh), not ${uid}"
hex32 "${id}" || die "--id: 32 hex characters, the name of the picture's file, not ${id}"
url "${base}" || die "--base: your FXA_PROFILE_URL, e.g. https://profile.example.com, not ${base}"
echo "SET @uid = $(sqlstr "${uid}"), @id = $(sqlstr "${id}"), @base = $(sqlstr "${base}");"
cat "${here}/avatar-restore.sql"

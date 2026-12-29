#!/bin/sh
# The uploaded profile pictures whose rows were deleted, and their accounts, from the accounts
# database's binary log on MySQL (issue #31, docs/troubleshooting.md#a-profile-picture-goes-back-to-the-letter-avatar).
# Runs in MariaDB's image (mariadb:lts: its mariadb-binlog reads MySQL 8 and 9 logs; the MySQL
# images have no mysqlbinlog), with the database's files, or a copy of its binary logs, in DIR:
#   avatar-owners.sh [DIR [BASENAME]]   (default /var/lib/mysql, binlog: binlog.000001...)
# Prints "<id> <uid>" per deleted upload, oldest first (avatar-owners.awk). Needs a log of
# binlog_format ROW and binlog_row_image FULL (the defaults of MySQL 8 and 9, and of the stack's
# fxa-db). Fails, saying why, when it can't read the log or the log isn't of that kind; says so
# when the log has no deleted upload.
dir=${1:-/var/lib/mysql} base=${2:-binlog}
here=$(cd "$(dirname "$0")" && pwd)
cd "${dir}" || exit 1
# its files: BASENAME.000001... (not MariaDB's BASENAME.000001.idx)
set --
for f in "${base}".[0-9]*; do
  case "${f#"${base}".}" in *[!0-9]*) ;; *) [ -e "${f}" ] && set -- "$@" "${f}" ;; esac
done
if [ "$#" = 0 ]; then
  echo "avatar-owners: no binary log ${dir}/${base}.NNNNNN: binary logging is off (FXA_DB=mariadb, or --disable-log-bin), or the logs were purged. Open the files instead." >&2
  exit 1
fi
out=$(mktemp) failed=$(mktemp) bad=$(mktemp)
trap 'rm -f "${out}" "${failed}" "${bad}"' EXIT
# -d, -T: only the rows of fxa_profile.avatars are decoded. On others, those of a JSON column
# (fxa.securityEvents'), mariadb-binlog stops without a word. Streamed into awk: nothing of the
# decoded log is written to disk (dash has no pipefail: each side's failure goes to a file; when
# awk fails, mariadb-binlog may fail too, writing into a closed pipe: awk's is the cause)
{ mariadb-binlog -d fxa_profile -T avatars --base64-output=DECODE-ROWS -v "$@" || echo binlog >> "${failed}"; } |
  LC_ALL=C awk -v bad="${bad}" -f "${here}/avatar-owners.awk" > "${out}" || echo awk >> "${failed}"
if grep -qx awk "${failed}"; then
  echo "avatar-owners: reading the decoded log failed (awk, above; /tmp full, for one): the list would miss uploads. Open the files instead." >&2
  exit 1
fi
if [ -s "${failed}" ]; then
  echo "avatar-owners: mariadb-binlog could not read ${dir}/${base}.* (above; binlog_transaction_compression on, for one): the list would miss uploads. Open the files instead." >&2
  exit 1
fi
if grep -qx statement "${bad}"; then
  echo "avatar-owners: the binary log has statements on fxa_profile.avatars, not its rows: binlog_format is not ROW (STATEMENT or MIXED), and it can't say whose a deleted picture was. Open the files instead." >&2
  exit 1
fi
if grep -qx minimal "${bad}"; then
  echo "avatar-owners: the binary log's deleted rows of fxa_profile.avatars are not whole: binlog_row_image is not FULL (MINIMAL), and it can't say whose a deleted picture was. Open the files instead." >&2
  exit 1
fi
if [ -s "${out}" ]; then
  cat "${out}"
else
  echo "avatar-owners: no deleted upload in the $# files of the binary log: none was deleted in the time it keeps (30 days by default)." >&2
fi

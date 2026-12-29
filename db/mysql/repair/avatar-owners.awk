# The uploaded profile pictures whose rows were deleted, and their accounts, from the accounts
# database's binary log on MySQL (issue #31, docs/troubleshooting.md#a-profile-picture-goes-back-to-the-letter-avatar).
# avatar-owners.sh runs it (-v bad=<file>) on the output of MariaDB's client (the MySQL images have no mysqlbinlog)
#   mariadb-binlog -d fxa_profile -T avatars --base64-output=DECODE-ROWS -v binlog.[0-9]*
# and it prints one line per deleted upload, oldest first: its id (its file's name) and the
# account's uid, both in hex. Run with LC_ALL=C. Not tried on MySQL's own mysqlbinlog.
# The log keeps a BINARY value without its trailing 0x00 bytes; they are put back. It prints a
# byte below 0x20 as \xNN, any other as itself, a backslash too: a \xNN with NN of 0x20 or more is
# a backslash then. "?" instead of the uid when it can't be read back without doubt: shorter
# than 16 bytes by 3 or more, with a \xNN that could be a backslash and 3 characters (1 uid in
# about 16 million, the last 3 bytes 0x00).
BEGIN { for (i = 0; i < 256; i++) ord[sprintf("%c", i)] = i; for (i = 0; i < 16; i++) hexval[sprintf("%x", i)] = i }
function byte(h) { return hexval[substr(h, 1, 1)] * 16 + hexval[substr(h, 2, 1)] }
# the value's bytes in hex, escapes the number of \xNN read as escapes
function hex(v,   out, i, c, h) {
  out = ""; escapes = 0
  for (i = 1; i <= length(v); i++) {
    c = substr(v, i, 1); h = tolower(substr(v, i + 2, 2))
    if (c == "\\" && substr(v, i + 1, 1) == "x" && h ~ /^[0-9a-f][0-9a-f]$/ && byte(h) < 32) { out = out h; i += 3; escapes++ }
    else out = out sprintf("%02x", ord[c])
  }
  return out
}
# a deleted row of fxa_profile.avatars: @1 id, @2 url, @3 userId, each in its own event's
# block (a row event's lines, "### …"). An owner is printed only from a whole row: a DELETE
# without @2 and @3 (binlog_row_image MINIMAL) or a statement on the table (binlog_format
# STATEMENT or MIXED) is written to the file named by -v bad=…, and avatar-owners.sh refuses.
function done_row() {
  if (row && !(got2 && got3)) print "minimal" > bad
  else if (row && url ~ /\/img\/a\/[0-9a-f]+$/) { sub(/.*\/img\/a\//, "", url); print url, uid }
  row = 0
}
/^### (INSERT INTO|UPDATE|DELETE FROM) / {
  done_row()
  if ($0 == "### DELETE FROM `fxa_profile`.`avatars`") { row = 1; url = ""; uid = ""; got2 = got3 = 0 }
  next
}
# a statement (a Query event, the first line of its SQL after its SET and use lines; not the
# lines of a procedure's body that a CREATE PROCEDURE has) that writes the table
/^#[0-9].*\tQuery\t/ { done_row(); query = 1; stmt = 0; next }
!/^###/ {
  done_row()
  low = tolower($0)
  if (query && !/^(SET |use |\/\*!|#)/) {
    # its verb alone on the line too (a statement over several lines): the table may come later
    if (low ~ /^(delete|insert|update|replace)([ \t]|$)/) stmt = 1
    query = 0
  }
  # up to the end of the statement (mariadb-binlog's /*!*/;, or the next event's # at)
  if (/^# at /) stmt = 0
  if (stmt) {
    if (low ~ /avatars/) { print "statement" > bad; stmt = 0 }
    if (low ~ /\/\*!\*\/;[ \t]*$/) stmt = 0
  }
  next
}
row && /^###   @2=/ { url = substr($0, 11, length($0) - 11); got2 = 1 }
row && /^###   @3=/ {
  uid = hex(substr($0, 11, length($0) - 11))
  if (length(uid) <= 26 && escapes) uid = "?"
  else while (length(uid) < 32) uid = uid "00"
  if (!(uid ~ /^[0-9a-f]+$/ && length(uid) == 32)) uid = "?"
  got3 = 1
}
END { done_row() }

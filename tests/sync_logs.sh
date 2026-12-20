# shellcheck shell=bash
# The errors in the Sync server's log, sourced by tests/e2e.sh and tests/migrate.sh: a panic, or
# an error its Sentry middleware reports. syncstorage-rs writes no access log, so a 5xx is in
# the log only as that report: with SENTRY_DSN unset (as here) the middleware logs the error
# it would send to Sentry, at level error with the field error_type. Errors it does not report
# (a 503 when a database is unreachable, the 4xx it counts as statsd metrics) are not logged.
# The report's line, by version and SYNC_HUMAN_LOGS (the examples of sync_logs_selftest; 0.26's
# as tests/e2e.sh's GET /__error__ got them):
#   0.26 (tracing), human  2026-12-20T05:29:00.283480Z ERROR Oh Noes! error_type=ApiError tags={} extra={} url= method=
#   0.26, MozLog JSON      {"Logger":"syncserver-0.26.0",...,"Severity":3,...,"Fields":{"msg":"Oh Noes!","error_type":"ApiError",...}}
#   0.25 (slog), human     Dec 15 05:10:45.244 ERRO Oh Noes!, method: GET, ..., error_type: ApiError
# (0.25's JSON is 0.26's: upstream kept the format.) A panic is Rust's own line on stderr,
# "thread '...' panicked at ...", in every version and format. Neither has the response's
# status: until 0.26.0 the check looked for "status":5xx, which no version writes.
#
# On 0.25 the combined server also reported the tokenserver's 401s (mozilla-services/syncstorage-rs#2821
# in 0.26.0 counts them as metrics): there a refused token is a line here too.

# a panic, an error reported (the field error_type in the three formats)
SYNC_LOG_ERRORS='panicked|error_type(=|: |":)'
# the errors the stack makes on purpose: a trigger refuses a new account, the Sync server answers
# 500 and reports "A database error occurred: <the trigger's message>". Those of SYNC_MAX_USERS
# and SYNC_ALLOWED_ACCOUNTS on MySQL and MariaDB (db/mysql/init), "User limit exceeded" of
# SYNC_MAX_USERS on PostgreSQL (db/postgres/init), "not on the allowlist of the other system" of
# tests/test_sync_allowlist.py (access managed elsewhere)
SYNC_LOG_EXPECTED='User limit exceeded|not on the allowlist'

# sync_log_errors [pattern windows]: the lines of a log of the Sync server (stdin) that are a
# panic or an error reported, without those the stack makes on purpose. Nor those of the pattern
# (ERE) logged in one of the windows: "start/end ..." in UTC, 2026-12-20T05:29:00/2026-12-20T05:31:10
# (date -u +%Y-%m-%dT%H:%M:%S, both included), by the line's first RFC 3339 time. A line of the
# pattern outside them, or without a time (0.25's human log, the JSON's nanoseconds), counts.
# No windows: the pattern leaves nothing out
sync_log_errors() {
  grep -iE "${SYNC_LOG_ERRORS}" | grep -vE "${SYNC_LOG_EXPECTED}" |
    awk -v pat="${1:-}" -v windows="${2:-}" '
      BEGIN { n = split(windows, w, " ") }
      pat == "" || n == 0 || $0 !~ pat { print; next }
      # no regex intervals: mawk (the runners'"'"' awk) has none
      match($0, /[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]/) {
        t = substr($0, RSTART, 19)
        for (i = 1; i <= n; i++) { split(w[i], se, "/"); if (t >= se[1] && t <= se[2]) next }
      }
      { print }'
}

# sync_logs_selftest: "ok" when sync_log_errors finds the lines of each format and leaves the
# others, else each line it got wrong. Run before the checks, so that a pattern no longer
# matching a format fails them instead of passing for good
sync_logs_selftest() {
  local bad=0 line want got
  while IFS='|' read -r want line; do
    [ -n "${line}" ] || continue
    got=$(printf '%s\n' "${line}" | sync_log_errors "" | wc -l | tr -d ' ')
    [ "${got}" = "${want}" ] || { echo "expected ${want}, got ${got}: ${line}"; bad=1; }
  done << 'EOF'
1|2026-12-20T05:29:00.283480Z ERROR Oh Noes! error_type=ApiError tags={} extra={} url= method=
1|{"Logger":"syncserver-0.26.0","Type":"syncserver:log","Hostname":"164a78a07098","Pid":1,"Severity":3,"Timestamp":1797744541981834725,"Fields":{"msg":"Oh Noes!","error_type":"ApiError","tags":"{}","extra":"{}","url":"","method":""}}
1|Dec 15 05:10:45.244 ERRO Oh Noes!, method: GET, url: http://localhost:8000/__error__, extra: {}, tags: {}, error_type: ApiError
1|thread 'actix-rt|system:0|arbiter:0' panicked at syncserver/src/web/handlers.rs:1171:9:
0|2026-12-19T17:39:29.419316Z  INFO Server running on http://0.0.0.0:8000 (mysql) Sync storage
0|2026-12-19T17:39:29.419316Z  WARN ⚠️ Bad Hawk Id: HawkError { kind: MissingHeader } user_agent=Firefox/146.0
0|{"Logger":"syncserver-0.26.0","Type":"syncserver:log","Hostname":"h","Pid":1,"Severity":6,"Timestamp":1,"Fields":{"msg":"Server running on http://0.0.0.0:8000 (mysql) Sync storage"}}
0|2026-12-20T05:28:17.769876Z ERROR A database error occurred: not on the allowlist of the other system error_type=TokenserverError tags={} extra={} url= method=
0|2026-12-20T05:28:17.769876Z ERROR A database error occurred: User limit exceeded error_type=TokenserverError tags={} extra={} url= method=
0|{"Logger":"syncserver-0.26.0","Type":"syncserver:log","Hostname":"h","Pid":1,"Severity":3,"Timestamp":1,"Fields":{"msg":"A database error occurred: Account not on the allowlist (SYNC_ALLOWED_ACCOUNTS)","error_type":"TokenserverError","tags":"{}","extra":"{}","url":"","method":""}}
1|2026-12-20T05:29:25.535343Z ERROR A database error occurred: Record not found error_type=TokenserverError tags={} extra={} url= method=
EOF
  # a pattern left out in its windows only (tests/e2e.sh: PostgreSQL's "Record not found" while
  # the allowlist's tests run), the time after docker compose's prefix
  line='syncstorage-1  | 2026-12-20T05:29:25.535343Z ERROR A database error occurred: Record not found error_type=TokenserverError tags={} extra={} url= method='
  while IFS='|' read -r want windows; do
    got=$(printf '%s\n' "${line}" | sync_log_errors 'Record not found' "${windows}" | wc -l | tr -d ' ')
    [ "${got}" = "${want}" ] || { echo "expected ${want}, got ${got} in the windows ${windows:-(none)}: ${line}"; bad=1; }
  done << 'EOF'
0|2026-12-20T05:29:00/2026-12-20T05:30:00
0|2026-12-20T05:00:00/2026-12-20T05:01:00 2026-12-20T05:29:25/2026-12-20T05:29:25
1|2026-12-20T05:30:00/2026-12-20T05:31:00
1|2026-12-20T05:28:00/2026-12-20T05:29:24
1|
EOF
  [ "${bad}" = 0 ] && echo ok
}

#!/bin/bash
# The MySQL/MariaDB init (db/mysql/init) and the admin UI's queries on databases whose collations
# differ from one another: the database's default, upstream's users and nodes, the allowlist's
# tables. A routine's parameters and variables are in the database's default collation, a table
# in the one it was made with, and two collations of utf8mb4 in one comparison are an error
# (1267, Illegal mix of collations). That is the case on a server with a collation-server of its
# own, a database made with COLLATE or in utf8mb4 before the server's upgrade, and a users table converted
# on the server it came from (docs/migrating.md, docs/databases.md#server-requirements).
#
# Usage: tests/collation.sh [image...]   (default: mariadb:lts mysql:lts; CI: also mysql:8.0, mysql:8)
# Each image is started as a server with --character-set-server=utf8mb4
# --collation-server=utf8mb4_general_ci, and in it, a database per case:
#   server    the database in the server's default (utf8mb4_general_ci), users converted to it
#   moved     a database COLLATE utf8mb4_unicode_ci, users and nodes converted to
#             utf8mb4_general_ci (tables moved from another server)
#   upstream  the database in the server's default, upstream's tables as its migrations make
#             them (users utf8mb3)
#   before    as upstream, with the allowlist's tables of before in utf8mb4_unicode_ci: kept as
#             they are
#   converted the allowlist's tables of before (utf8mb4_unicode_ci) and users converted to
#             utf8mb4_general_ci: an install from before that moved a converted users table in,
#             where only the admin UI's named LIKE avoids the 1267 (the new tables' utf8mb4_bin
#             would resolve it alone)
#   mixed     sync_allowed_accounts of before in utf8mb4_unicode_ci, sync_refused_accounts in
#             utf8mb4_general_ci (made on different starts), a refusal of the listed account:
#             db_init.sh's DELETE of the refusals of listed accounts compares the two, named
# with upstream's schema (tokenserver-db/migrations of syncstorage-rs) and a node. In each:
#   - db_init.sh of this checkout, in CLIENT_IMAGE (default mariadb:lts, the init image's base),
#     with SYNC_ALLOWED_ACCOUNTS=<one uid> and SYNC_MAX_USERS=10;
#   - an account not on the list signing up: refused (1644) and recorded as pending; the listed
#     one: in; its keys changed (a second row): in;
#   - db_init.sh again (the next start: the tables there, the routines made again, the DELETE of
#     the listed accounts' refusals with refusals there), and another account not on the list
#     refused, a keys change in;
#   - ffs_resync_node_load with the node's URL in another case and with a trailing /;
#   - the admin UI's calls (admin/collation_test.go): the allowlist's list (whether an account
#     syncs), the refusals, Approve, Reject, Remove, mark-reported, the node's load.
# Environment: SLOT (tests/slot.sh: the names), CASES (some of the cases above, by name; another
#   name stops it), CLIENT_IMAGE, INIT_SCRIPTS (the init's scripts, default db/mysql/init),
#   ADMIN_TEST_BIN (a test binary of admin/, go test -c: instead of go test), GO_TEST=0 (no admin
#   UI calls, when there is no Go: each case says NOT RUN, and so does the end; CI always runs
#   them), OFFLINE=1 (no pull: the images of this host), SKIP_PULL=1 (vm.sh's, as e2e.sh's: an
#   image of this host is used as it is, a missing one pulled; PULL=1 pulls anyway),
#   COLLATION_IMAGES (the images when none are given, by spaces or commas; only separators: exit 2)
set -u
TESTS=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
CODE=$(dirname "${TESTS}")
# shellcheck source=tests/slot.sh
source "${TESTS}/slot.sh"
CLIENT_IMAGE=${CLIENT_IMAGE:-mariadb:lts}
INIT_SCRIPTS=$(cd -- "${INIT_SCRIPTS:-${CODE}/db/mysql/init}" && pwd)
NAME=ffs-collation${SLOT_SUFFIX}
DOMAIN=https://sync.example
# (the node's URL as an admin may give it: another case, a trailing /)
NODE_AS_GIVEN=HTTPS://Sync.Example/
LISTED=0123456789abcdef0123456789abcdef
REFUSED=fedcba9876543210fedcba9876543210
# another account not on the list, at the second start
REFUSED2=aaaabbbbccccddddeeeeffff00001111
ALL_CASES="server moved upstream before converted mixed"
CASES=${CASES:-${ALL_CASES}}
for c in ${CASES}; do
  [[ " ${ALL_CASES} " == *" ${c} "* ]] || { echo "CASES: no case ${c} (${ALL_CASES})"; exit 2; }
done
[ -n "${CASES//[[:space:]]/}" ] || { echo "CASES: no case given (${ALL_CASES})"; exit 2; }
# (pull's cap on a pull that does not answer)
[ -n "${OFFLINE:-}" ] || command -v timeout > /dev/null || { echo "no timeout command here (coreutils): needed for the pulls (OFFLINE=1: none)"; exit 2; }
NOT_RUN=0
FAILED=0
LOG=""
cleanup() { docker rm -f "${NAME}" > /dev/null 2>&1; rm -f "${LOG}"; }
trap cleanup EXIT
LOG=$(mktemp)

check() {
  if [ "$1" = "$2" ]; then
    echo "PASS: $3"
  else
    echo "FAIL: $3 (expected '$2', got '$1')"
    FAILED=1
    [ ! -s "${LOG}" ] || { echo "---- the last output:"; tail -40 "${LOG}" | sed 's/^/    /'; }
  fi
}
rnd() { tr -dc '[:alnum:]' < /dev/urandom | head -c 20; }

# sql [database] <<< statements: as root, in the server's own client; the output in LOG
sql() {
  docker exec -i -e MYSQL_PWD="${ROOT_PW}" "${NAME}" "${CLI}" -uroot -h127.0.0.1 --protocol=tcp -sN ${1:+"$1"} > "${LOG}" 2>&1
}
# value <database> <query>: one value (not the warning of MariaDB's client that it does not
# verify the server's certificate, a test's own server)
value() { sql "$1" <<< "$2" && grep -v '^WARNING: ' "${LOG}"; }

# the tables of upstream's migrations (2021-07-16-001122_init and the later ones), as a
# database made by syncstorage-rs has them
upstream_schema() {
  cat << 'SQL'
CREATE TABLE services (id int NOT NULL AUTO_INCREMENT, service varchar(30) DEFAULT NULL, pattern varchar(128) DEFAULT NULL,
  PRIMARY KEY (id), UNIQUE KEY service (service));
CREATE TABLE nodes (id bigint NOT NULL AUTO_INCREMENT, service int NOT NULL, node varchar(64) NOT NULL, available int NOT NULL,
  current_load int NOT NULL, capacity int NOT NULL, downed int NOT NULL, backoff int NOT NULL,
  PRIMARY KEY (id), UNIQUE KEY unique_idx (service, node));
CREATE TABLE users (uid bigint NOT NULL AUTO_INCREMENT, service int NOT NULL, email varchar(255) NOT NULL, generation bigint NOT NULL,
  client_state varchar(32) NOT NULL, created_at bigint NOT NULL, replaced_at bigint DEFAULT NULL, nodeid bigint NOT NULL,
  keys_changed_at bigint DEFAULT NULL, PRIMARY KEY (uid), KEY lookup_idx (email, service, created_at),
  KEY replaced_at_idx (service, replaced_at), KEY node_idx (nodeid)) ENGINE=InnoDB DEFAULT CHARSET=utf8;
INSERT INTO services (service, pattern) VALUES ('sync-1.5', '{node}/1.5/{uid}');
SQL
  echo "INSERT INTO nodes (service, node, available, current_load, capacity, downed, backoff)
    SELECT id, '${DOMAIN}', 100, 0, 100, 0, 0 FROM services WHERE service = 'sync-1.5';"
}

# allowed_of_before, refused_of_before <collation>: the allowlist's tables as a release of before
# made them, in the server's default collation for utf8mb4 of then
allowed_of_before() {
  echo "CREATE TABLE sync_allowed_accounts (uid VARCHAR(32) PRIMARY KEY, note VARCHAR(255) NOT NULL DEFAULT '',
    added_at BIGINT NOT NULL, added_by VARCHAR(255) NOT NULL) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=$1;"
}
refused_of_before() {
  echo "CREATE TABLE sync_refused_accounts (uid VARCHAR(64) PRIMARY KEY, first_at BIGINT NOT NULL, last_at BIGINT NOT NULL,
    attempts INT NOT NULL DEFAULT 1, rejected_at BIGINT NULL, rejected_by VARCHAR(255) NULL, reported_at BIGINT NULL,
    id BIGINT NOT NULL AUTO_INCREMENT UNIQUE) DEFAULT CHARSET=utf8mb4 COLLATE=$1;"
}

# init_container <database>: the init container, as the stack runs it (your own server:
# SYNC_DB_CONTAINERS=0); its output in LOG
init_container() {
  docker run --rm --network "container:${NAME}" -v "${INIT_SCRIPTS}:/scripts:ro" \
    -e DOMAIN="${DOMAIN}" -e MAX_USERS=10 -e SYNC_ALLOWED_ACCOUNTS="${LISTED}" -e SYNC_DB_CONTAINERS=0 \
    -e MARIADB_SERVER=127.0.0.1 -e MARIADB_SERVER_PORT=3306 -e MARIADB_USER=root -e MARIADB_PASSWORD="${ROOT_PW}" \
    -e MARIADB_DATABASE="$1" -e MARIADB_TLS_VERIFY=false -e ADMIN_DB_SYNC_USER= \
    --entrypoint bash "${CLIENT_IMAGE}" /scripts/db_init.sh > "${LOG}" 2>&1
}

# signup <database> <uid> <client_state>: the tokenserver's INSERT of an account's row
signup() {
  sql "$1" <<< "INSERT INTO users (service, email, generation, client_state, created_at, nodeid, keys_changed_at)
    SELECT s.id, '$2@api.accounts.example', 0, '$3', 1700000000000, n.id, 1700000000000
    FROM services s JOIN nodes n ON n.service = s.id WHERE s.service = 'sync-1.5';"
}

# run_case <image> <case>
run_case() {
  local image=$1 case=$2 db what
  db=ffs_${case}
  what="${image} ${case}"
  {
    case "${case}" in
      moved) echo "CREATE DATABASE ${db} COLLATE utf8mb4_unicode_ci;" ;;
      *) echo "CREATE DATABASE ${db};" ;;
    esac
    echo "USE ${db};"
    upstream_schema
    case "${case}" in
      server) echo "ALTER TABLE users CONVERT TO CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;" ;;
      moved) echo "ALTER TABLE users CONVERT TO CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;"
        echo "ALTER TABLE nodes CONVERT TO CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;" ;;
      before) allowed_of_before utf8mb4_unicode_ci; refused_of_before utf8mb4_unicode_ci ;;
      converted) echo "ALTER TABLE users CONVERT TO CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;"
        allowed_of_before utf8mb4_unicode_ci; refused_of_before utf8mb4_unicode_ci ;;
      mixed) allowed_of_before utf8mb4_unicode_ci; refused_of_before utf8mb4_general_ci
        echo "INSERT INTO sync_refused_accounts (uid, first_at, last_at) VALUES ('${LISTED}', 1700000000000, 1700000000000);" ;;
    esac
  } | sql
  check "$?" 0 "${what}: upstream's tables"
  echo "  collations: database $(value "${db}" "SELECT @@collation_database;"), users.email $(value "${db}" \
    "SELECT COALESCE(collation_name, '') FROM information_schema.columns WHERE table_schema = DATABASE() AND table_name = 'users' AND column_name = 'email';")"

  init_container "${db}"
  check "$?" 0 "${what}: the init container"
  echo "  the allowlist's tables: $(value "${db}" "SELECT GROUP_CONCAT(CONCAT(table_name, ' ', table_collation) ORDER BY table_name SEPARATOR ', ')
    FROM information_schema.tables WHERE table_schema = DATABASE() AND table_name LIKE 'sync\\_%';")"
  case "${case}" in
    before | converted)
      check "$(value "${db}" "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = DATABASE()
        AND table_name IN ('sync_allowed_accounts', 'sync_refused_accounts') AND table_collation = 'utf8mb4_unicode_ci';")" 2 \
        "${what}: the allowlist's tables of before keep their collation" ;;
    mixed)
      check "$(value "${db}" "SELECT COUNT(*) FROM sync_refused_accounts WHERE uid = '${LISTED}';")" 0 \
        "${what}: the refusal of the listed account deleted (sync_refused_accounts against sync_allowed_accounts)" ;;
  esac

  signup "${db}" "${REFUSED}" aaaa
  check "$(grep -c '^ERROR 1644 .*Account not on the allowlist' "${LOG}")" 1 "${what}: an account not on the list is refused"
  check "$(value "${db}" "SELECT COUNT(*) FROM sync_refused_accounts WHERE uid = '${REFUSED}';")" 1 "${what}: and listed as pending"
  signup "${db}" "${LISTED}" aaaa
  check "$?" 0 "${what}: the listed account signs up"
  sql "${db}" <<< "UPDATE users SET replaced_at = 1700000000001 WHERE email = '${LISTED}@api.accounts.example';"
  signup "${db}" "${LISTED}" bbbb
  check "$?" 0 "${what}: its keys change (a second row)"
  check "$(value "${db}" "SELECT COUNT(*) FROM users;")" 2 "${what}: users has its two rows"

  # the next start: the tables there, the routines made again; the DELETE of the refusals of
  # the listed accounts runs with refusals there (mixed: the listed one's again)
  [ "${case}" != mixed ] || sql "${db}" <<< "INSERT INTO sync_refused_accounts (uid, first_at, last_at) VALUES ('${LISTED}', 1700000000000, 1700000000000);"
  init_container "${db}"
  check "$?" 0 "${what}: the init container, a second start"
  check "$(value "${db}" "SELECT COUNT(*) FROM sync_refused_accounts WHERE uid = '${REFUSED}';")" 1 "${what}: a second start keeps the pending refusal"
  check "$(value "${db}" "SELECT COUNT(*) FROM sync_refused_accounts WHERE uid = '${LISTED}';")" 0 "${what}: and no refusal of the listed account"
  signup "${db}" "${REFUSED2}" aaaa
  check "$(grep -c '^ERROR 1644 .*Account not on the allowlist' "${LOG}")" 1 "${what}: after it, another account not on the list is refused"
  sql "${db}" <<< "UPDATE users SET replaced_at = 1700000000002 WHERE email = '${LISTED}@api.accounts.example' AND replaced_at IS NULL;"
  signup "${db}" "${LISTED}" cccc
  check "$?" 0 "${what}: and a keys change goes in"

  # the load counted too high (refused tries), then counted again for the node as given
  sql "${db}" <<< "UPDATE nodes SET current_load = 7, available = 50; CALL ffs_resync_node_load('${NODE_AS_GIVEN}');"
  check "$?" 0 "${what}: ffs_resync_node_load('${NODE_AS_GIVEN}')"
  check "$(value "${db}" "SELECT current_load FROM nodes;")" 1 "${what}: the node's load counted again"

  # the admin UI's calls
  if [ "${GO_TEST:-1}" != 0 ]; then
    sql "${db}" <<< "UPDATE nodes SET current_load = 7;"
    local vars=(FFS_TEST_SYNC_DSN="root:${ROOT_PW}@tcp(127.0.0.1:${PORT})/${db}" FFS_TEST_SYNC_LISTED="${LISTED}"
      FFS_TEST_SYNC_REFUSED="${REFUSED}" FFS_TEST_SYNC_NODE="${NODE_AS_GIVEN}")
    if [ -n "${ADMIN_TEST_BIN:-}" ]; then
      env "${vars[@]}" "${ADMIN_TEST_BIN}" -test.run '^TestSyncDBCollations$' -test.count=1 -test.v > "${LOG}" 2>&1
    else
      (cd "${CODE}/admin" && env "${vars[@]}" go test -run '^TestSyncDBCollations$' -count=1 -v .) > "${LOG}" 2>&1
    fi
    local status=$?
    grep -q -- '--- SKIP' "${LOG}" && status=skipped
    # (a test renamed, or a binary of another checkout: "no tests to run" exits 0 too)
    [ "${status}" != 0 ] || grep -q -- '--- PASS: TestSyncDBCollations' "${LOG}" || status=not-run
    check "${status}" 0 "${what}: the admin UI's allowlist and node load (admin/collation_test.go)"
  else
    echo "NOT RUN: ${what}: the admin UI's allowlist and node load (GO_TEST=0)"
    NOT_RUN=1
  fi
}

# pull <image>: the newest of its tag, by default (lts moves on: a host that keeps images would
# otherwise test the first one it pulled; the local VM opts out with SKIP_PULL=1, below). A
# transient error (Docker Hub's 429 Too Many Requests to anonymous pulls, a timeout) is tried again, up to 3 times, 30 s more each time; each pull at
# most 240 s, so an image takes at most about 13 minutes. Another error (no such tag), or every
# try failed: the image of this host, when there is one, said; else a failure. OFFLINE=1: no
# pull, the image of this host. SKIP_PULL=1 without PULL (vm.sh's, for every suite: the e2e suites
# next to this one use the same tags, mariadb:lts and mysql:lts, which a pull here would change
# under them): the image of this host, a missing one pulled; CI sets neither, so pulls every time
pull() {
  local try here="" out
  docker image inspect "$1" > /dev/null 2>&1 && here=1
  if [ -n "${OFFLINE:-}" ]; then
    [ -n "${here}" ] || { echo "  OFFLINE: no $1 on this host"; return 1; }
    return 0
  fi
  [ -n "${SKIP_PULL:-}" ] && [ -z "${PULL:-}" ] && [ -n "${here}" ] && return 0
  for try in 1 2 3; do
    out=$(timeout 240 docker pull -q "$1" 2>&1 > /dev/null) && return 0
    echo "  pull of $1 failed (try ${try}): $(printf '%s' "${out:-timed out}" | tail -n 1)"
    printf '%s' "${out:-timeout}" | grep -qiE 'toomanyrequests|429|timeout|timed out|TLS handshake|connection reset|i/o timeout' || break
    [ "${try}" = 3 ] || sleep $((try * 30))
  done
  [ -n "${here}" ] || return 1
  echo "  WARNING: $1 could not be pulled: the one of this host, $(docker image inspect -f '{{.Created}}' "$1" 2> /dev/null | cut -c1-10)"
}

# run_image <image>
run_image() {
  local image=$1 c ready="" status
  case "${image}" in *mysql*) CLI=mysql ;; *) CLI=mariadb ;; esac
  ROOT_PW=$(rnd)
  echo "== ${image}"
  pull "${image}"
  status=$?
  check "${status}" 0 "${image}: the image is here"
  [ "${status}" = 0 ] || return
  docker rm -f "${NAME}" > /dev/null 2>&1
  # (no binary logging, as the stack's MySQL: with it and enforce_gtid_consistency, MySQL 9's
  # default, the refusals are kept in InnoDB, not listed; in MyISAM with myisam_recover_options)
  docker run -d --rm --name "${NAME}" --tmpfs /var/lib/mysql -p 127.0.0.1::3306 \
    -e MARIADB_ROOT_PASSWORD="${ROOT_PW}" -e MYSQL_ROOT_PASSWORD="${ROOT_PW}" "${image}" \
    --character-set-server=utf8mb4 --collation-server=utf8mb4_general_ci --skip-log-bin \
    --myisam-recover-options=BACKUP,FORCE > "${LOG}" 2>&1
  status=$?
  check "${status}" 0 "${image}: the server starts"
  [ "${status}" = 0 ] || return
  # over TCP: while the images initialize, a temporary server listens on the socket only
  for _ in $(seq 1 90); do
    sql <<< "SELECT 1;" && { ready=1; break; }
    sleep 2
  done
  check "${ready}" 1 "${image}: the server answers"
  [ -n "${ready}" ] || { docker logs "${NAME}" 2>&1 | tail -20; return; }
  PORT=$(docker port "${NAME}" 3306/tcp | head -n 1)
  PORT=${PORT##*:}
  echo "  $(value "" "SELECT CONCAT(VERSION(), ', collation_server ', @@collation_server);")"
  for c in ${CASES}; do
    run_case "${image}" "${c}"
  done
  docker rm -f "${NAME}" > /dev/null 2>&1
}

# (by spaces or commas, as vm.sh's job variable)
images=${COLLATION_IMAGES:-mariadb:lts mysql:lts}
# shellcheck disable=SC2086 # (one image per word)
[ "$#" -gt 0 ] || set -- ${images//,/ }
[ "$#" -gt 0 ] || { echo "COLLATION_IMAGES: no image given"; exit 2; }
pull "${CLIENT_IMAGE}" || { echo "FAIL: the client image ${CLIENT_IMAGE} could not be pulled"; exit 1; }
for image in "$@"; do
  run_image "${image}"
done
if [ "${FAILED}" != 0 ]; then
  echo "Some collation checks FAILED"
elif [ "${NOT_RUN}" != 0 ]; then
  echo "All collation checks passed, but the admin UI's calls were NOT RUN (GO_TEST=0)"
else
  echo "All collation checks passed"
fi
exit "${FAILED}"

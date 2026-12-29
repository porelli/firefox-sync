#!/bin/bash
# End-to-end test of the stack with self-hosted Mozilla accounts (compose/fxa.yml):
# sign-up, email verification, OAuth and sync through HTTPS, without any Mozilla service,
# and the admin UI (sign-up policy, accounts, max users), by default built from admin/.
#
# Usage: tests/e2e-fxa.sh
# Environment:
#   REPOSITORY, TAG  syncstorage images to test (default: ghcr.io/porelli/firefox-sync, latest)
#   FXA_IMAGE        accounts image (default: REPOSITORY, i.e. our builds)
#   FXA_VERSION      accounts image tag (default: fxa-mono-latest)
#   FXA_ARCH         amd64 or arm64 (default: this machine)
#   FXA_PAIRING_IMAGE pairing server image (default: none, it follows FXA_IMAGE: <FXA_IMAGE>:fxa-channelserver-latest)
#   ADMIN_IMAGE      admin UI and sign-up policy image, used as is (default: built from admin/)
#   KEEP             set to 1 to leave the stack running (its settings: KEPT_ENV)
#   RERUN            set to 1 to run only the Python tests again, against the stack left
#                    by KEEP=1 (seconds instead of minutes, while working on a test)
#   ONLY             with RERUN: flow,admin,browser (default: all three)
#   PYTEST_ARGS      with RERUN: passed to pytest, e.g. "-k sign_out"
#   SKIP_BROWSER     set to 1 to skip the real Firefox test
#   FXA_AVATAR_FIX   1 or 0: whether the accounts image keeps an uploaded profile picture
#                    (test_fxa_flow.py; default: tests/fxa_fix.sh decides, fxa_avatar_fix)
#   FXA_ACCOUNT_EVENTS true (default here, off for users) records the security history of the
#                    accounts: every test then also runs with it on, test_fxa_admin.py checks it
#   SKIP_PULL        set to 1 to use the local images (e.g. an init image built from this tree)
#   FXA_DB           mysql (default, FXA_MYSQL_IMAGE) or mariadb (FXA_MARIADB_IMAGE, compose/fxa-mariadb.yml)
#                    for the accounts database
#   FXA_MYSQL_IMAGE  with FXA_DB=mysql (default: mysql:lts, MySQL 9 today, when the accounts image has
#                    mozilla/fxa#21709, tests/fxa_fix.sh; else mysql:8 with
#                    FXA_MYSQL_ARGS, as for the installs from before, e.g. with Mozilla's images)
#   FXA_MYSQL_ARGS   with FXA_DB=mysql: fxa-db's extra options (default: none on lts; on mysql:8
#                    --mysql-native-password=ON --authentication-policy=mysql_native_password, the
#                    installs from before)
#   FXA_MARIADB_IMAGE with FXA_DB=mariadb (default: mariadb:lts, MariaDB 12 today, when the accounts image
#                    has mozilla/fxa#21494 (upstream-patches.yml, tests/fxa_fix.sh);
#                    else mariadb:11, as for the installs from before, e.g. with Mozilla's images)
#   EXTERNAL_DB      set to 1 for one server outside the stack for Sync and the accounts, FXA_MYSQL_IMAGE
#                    (FXA_MARIADB_IMAGE with FXA_DB=mariadb) (SYNC_DB_CONTAINERS=0, FXA_DB_CONTAINERS=0,
#                    docs/databases.md#your-own-server), container EXTDB, created with only the grants of
#                    db/mysql/; kept with KEEP, reused by RERUN. fxa: only the accounts
#                    there, with one user for the accounts and the sign-up policy. Its
#                    fxa-db-bootstrap checks them: a grant revoked stops it, naming the statement
#   DB_BOOTSTRAP     with EXTERNAL_DB, set to 1: the server has only the bootstrap accounts of
#                    db/mysql/bootstrap.sql and fxa-bootstrap.sql (docs/databases.md#the-bootstrap-account),
#                    SYNC_DB_BOOTSTRAP_USER and FXA_DB_BOOTSTRAP_USER in .env: db-bootstrap and
#                    fxa-db-bootstrap create everything, and give a revoked grant back
#   SLOT             runs next to each other on one host (tests/slot.sh): 0 (default) project
#                    ffs-e2e-fxa, port 28653 and the other ports of .env-example; 1, 2...: -s<SLOT>
#                    after the project, 1000 * SLOT added to 28653, the others at 28700-28706 + 1000 * SLOT
#   INIT_TAG         tag suffix of the init image (default: TAG), e.g. one built from this tree
#   TEST_PROXY       the reverse proxy in front of the public hosts, with the configuration
#                    prepare_environment.sh writes for this .env (proxy/, setup/proxy.sh):
#                    caddy (default: the bundled Caddy, compose/caddy.yml, its own CA), nginx
#                    (nginx:latest, proxy/nginx.conf) or traefik (traefik:latest, its Docker
#                    provider, the labels of proxy/traefik-compose.yml); nginx and Traefik with a
#                    test CA (tests/compose/proxy-<TEST_PROXY>.yml)
#   CLIENT_CERT      set to 1 for client certificates (a test CA) on the accounts pages and the
#                    admin UI; SSO=authelia for Authelia's forward auth on them instead
#                    (tests/caddy, its snippets in caddy.d/ of the Caddy, test_fxa_access.py,
#                    docs/development/testing.md#access-control); TEST_PROXY=caddy only
#   SKIP_SETUP       set to 1 to leave out the prepare_environment.sh checks
#   DEMO             set to 1 for the screenshot demo (docs/development/testing.md#the-screenshot-demo) instead of the tests: a fresh
#                    stack seeded by tests/demo_seed.py (a household, sign-ups on an allowlist,
#                    a backup run), kept running (KEEP=1); the admin UI on ADMIN_EXPORT_PORT
set -u

TESTS=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
CODE=$(dirname "${TESTS}")
# shellcheck source=tests/slot.sh
source "${TESTS}/slot.sh"
REPOSITORY=${REPOSITORY:-ghcr.io/porelli/firefox-sync}
TAG=${TAG:-latest}
INIT_TAG=${INIT_TAG:-${TAG}}
PROJECT=ffs-e2e-fxa${SLOT_SUFFIX}
WORK=$(mktemp -d)
ENV_FILE=${WORK}/fxa.env
KEPT_ENV=${KEPT_ENV:-${HOME}/.cache/${PROJECT}.env}
ONLY=${ONLY:-flow,admin,browser}
PYTEST_ARGS=${PYTEST_ARGS:-}
runs() { [ -z "${RERUN:-}" ] || [[ ",${ONLY}," == *",$1,"* ]]; }
[ -n "${DEMO:-}" ] && KEEP=1

rnd() { tr -dc '[:alnum:]' < /dev/urandom 2> /dev/null | head -c 32; }
# the admin UI signs in with these accounts too (@example.com): its OAuth client, public
# (PKCE, no secret: the accounts service refuses PKCE from a client with a secret)
ADMIN_FXA_CLIENT_ID=ad41a7e5f0c0ffee
sed -e "s|<REPLACE_WITH_SOMETHING_SECURE>|RANDOM|" "${CODE}/.env-example" | while IFS= read -r line; do
  case "${line}" in *=RANDOM) echo "${line%RANDOM}$(rnd)" ;; *) echo "${line}" ;; esac
done | sed -e "s|^SYNC_PUBLIC_URL=.*|SYNC_PUBLIC_URL=https://sync.fxa.test|" \
    -e "s|^SYNC_EXPORT_PORT=.*|SYNC_EXPORT_PORT=127.0.0.1:$((28653 + SLOT_PORTS))|" \
    -e "s|^SYNC_MAX_USERS=.*|SYNC_MAX_USERS=initial:10|" \
    -e "s|^IMAGE_REPOSITORY=.*|IMAGE_REPOSITORY=${REPOSITORY}|" \
    -e "s|^SYNC_IMAGE_TAG=.*|SYNC_IMAGE_TAG=${TAG}|" \
    -e "s|^SYNC_INIT_IMAGE_TAG=.*|SYNC_INIT_IMAGE_TAG=${INIT_TAG}|" \
    -e "s|^FXA_EMAIL_DOMAIN=.*|FXA_EMAIL_DOMAIN=api.fxa.test|" \
    -e "s|^FXA_OAUTH_SERVER_URL=.*|FXA_OAUTH_SERVER_URL=http://fxa-auth:9000/v1|" \
    -e "s|^FXA_CONTENT_URL=.*|FXA_CONTENT_URL=https://accounts.fxa.test|" \
    -e "s|^FXA_AUTH_URL=.*|FXA_AUTH_URL=https://api.fxa.test|" \
    -e "s|^FXA_PROFILE_URL=.*|FXA_PROFILE_URL=https://profile.fxa.test|" \
    -e "s|^FXA_SMTP_HOST=.*|FXA_SMTP_HOST=mailpit|" \
    -e "s|^FXA_SMTP_PORT=.*|FXA_SMTP_PORT=1025|" \
    -e "s|^FXA_SMTP_USER=.*|FXA_SMTP_USER=test|" \
    -e "s|^FXA_SMTP_PASS=.*|FXA_SMTP_PASS=test|" \
    -e "s|^FXA_SMTP_REQUIRE_TLS=.*|FXA_SMTP_REQUIRE_TLS=false|" \
    -e "s|^FXA_SMTP_SENDER=.*|FXA_SMTP_SENDER=\"Mozilla accounts <no-reply@fxa.test>\"|" \
    -e "s|^# COMPOSE_PROFILES=.*|COMPOSE_PROFILES=pairing,admin,backup|" \
    -e "s|^BACKUP_KEEP=.*|BACKUP_KEEP=1|" \
    -e "s|^ADMIN_DB_PASSWORD=.*|ADMIN_DB_PASSWORD=$(rnd)|" \
    -e "s|^FXA_SIGNUPS=.*|FXA_SIGNUPS=allowlist|" \
    -e "s|^FXA_SIGNUP_ALLOWLIST=.*|FXA_SIGNUP_ALLOWLIST=@example.com,invited@example.net|" \
    -e "s|^# FXA_PAIRING_URL=.*|FXA_PAIRING_URL=wss://pairing.fxa.test|" \
    -e "s|^ADMIN_FXA_CLIENT_ID=.*|ADMIN_FXA_CLIENT_ID=${ADMIN_FXA_CLIENT_ID}|" \
    -e "s|^ADMIN_OIDC_REDIRECT_URL=.*|ADMIN_OIDC_REDIRECT_URL=https://admin.fxa.test/auth/callback|" \
    -e "s|^ADMIN_ALLOWED_USERS=.*|ADMIN_ALLOWED_USERS=@example.com|" \
    -e "s|^ADMIN_OIDC_TRUST_UNVERIFIED_EMAIL=.*|ADMIN_OIDC_TRUST_UNVERIFIED_EMAIL=true|" \
    -e "s|^FXA_ACCOUNT_EVENTS=.*|FXA_ACCOUNT_EVENTS=${FXA_ACCOUNT_EVENTS:-true}|" \
    -e "/^COMPOSE_FILE=/d" > "${ENV_FILE}"
slot_fxa_ports "${ENV_FILE}"
# the demo: sign-ups for its household (dave@example.net gets invited)
[ -n "${DEMO:-}" ] && sed -i -e "s|^FXA_SIGNUP_ALLOWLIST=.*|FXA_SIGNUP_ALLOWLIST=@example.com,carol@example.org|" "${ENV_FILE}"
# by default the accounts images of the registry under test, for this machine
case "$(uname -m)" in aarch64|arm64) default_arch=arm64 ;; *) default_arch=amd64 ;; esac
sed -i -e "s|^FXA_IMAGE=.*|FXA_IMAGE=${REPOSITORY}|" -e "s|^FXA_ARCH=.*|FXA_ARCH=${default_arch}|" "${ENV_FILE}"
[ -n "${FXA_VERSION:-}" ] && sed -i "s|^FXA_VERSION=.*|FXA_VERSION=${FXA_VERSION}|" "${ENV_FILE}"
[ -n "${FXA_IMAGE:-}" ] && sed -i "s|^FXA_IMAGE=.*|FXA_IMAGE=${FXA_IMAGE}|" "${ENV_FILE}"
[ -n "${FXA_ARCH:-}" ] && sed -i "s|^FXA_ARCH=.*|FXA_ARCH=${FXA_ARCH}|" "${ENV_FILE}"
[ -n "${FXA_PAIRING_IMAGE:-}" ] && sed -i "s|^# FXA_PAIRING_IMAGE=.*|FXA_PAIRING_IMAGE=${FXA_PAIRING_IMAGE}|" "${ENV_FILE}"
case "${FXA_DB:-mysql}" in mysql|mariadb) sed -i "s|^FXA_DB=.*|FXA_DB=${FXA_DB:-mysql}|" "${ENV_FILE}" ;; *) echo "FXA_DB: mysql or mariadb"; exit 2 ;; esac
# MariaDB lts (12) needs mozilla/fxa#21494 in the accounts image (upstream-patches.yml, the
# label our builds set; not in Mozilla's images nor in ours built before): MariaDB 11 without
# it, what prepare_environment.sh warns about. MySQL lts (9) needs mozilla/fxa#21709 (mysql2):
# MySQL 8 with mysql_native_password without it, what prepare_environment.sh writes then
# (once Mozilla released it: an image of that release or later, config/fxa/fixed-in; tests/fxa_fix.sh)
fxa_tested=$(sed -n 's/^FXA_IMAGE=//p' "${ENV_FILE}"):$(sed -n 's/^FXA_VERSION=//p' "${ENV_FILE}")
# shellcheck source=tests/fxa_fix.sh
source "${TESTS}/fxa_fix.sh"
# (a missing image is pulled with SKIP_PULL too, as docker compose up would pull it later: else
# its labels would read as none, and the accounts would run on the older majors)
fxa_has() {
  docker image inspect "${fxa_tested}" > /dev/null 2>&1 ||
    docker pull -q --platform "linux/$(sed -n 's/^FXA_ARCH=//p' "${ENV_FILE}")" "${fxa_tested}" > /dev/null
  fxa_image_fixed "$1" "${fxa_tested}"
}
NATIVE_ARGS="--mysql-native-password=ON --authentication-policy=mysql_native_password"
if [ "${FXA_DB:-mysql}" = mariadb ] && [ -z "${FXA_MARIADB_IMAGE:-}" ] && [ -z "${RERUN:-}" ]; then
  if fxa_has mozilla/fxa#21494; then
    FXA_MARIADB_IMAGE=mariadb:lts
  else
    FXA_MARIADB_IMAGE=mariadb:11
    echo "== ${fxa_tested} without mozilla/fxa#21494 (its labels, config/fxa/fixed-in): the accounts on ${FXA_MARIADB_IMAGE}"
  fi
fi
if [ "${FXA_DB:-mysql}" = mysql ] && [ -z "${FXA_MYSQL_IMAGE:-}" ] && [ -z "${RERUN:-}" ]; then
  if fxa_has mozilla/fxa#21709; then
    FXA_MYSQL_IMAGE=mysql:lts
  else
    FXA_MYSQL_IMAGE=mysql:8 FXA_MYSQL_ARGS=${FXA_MYSQL_ARGS-${NATIVE_ARGS}}
    echo "== ${fxa_tested} without mozilla/fxa#21709 (its labels, config/fxa/fixed-in): the accounts on ${FXA_MYSQL_IMAGE} with mysql_native_password"
  fi
fi
# a pinned mysql:8 runs as the installs from before, with mysql_native_password
case "${FXA_MYSQL_IMAGE:-}" in *:8|*:8.*) FXA_MYSQL_ARGS=${FXA_MYSQL_ARGS-${NATIVE_ARGS}} ;; esac
# written out, as prepare_environment.sh does for a new install (unset it is lts too)
[ "${FXA_DB:-mysql}" = mariadb ] && sed -i "s|^# FXA_MARIADB_IMAGE=.*|FXA_MARIADB_IMAGE=${FXA_MARIADB_IMAGE:-mariadb:lts}|" "${ENV_FILE}"
if [ "${FXA_DB:-mysql}" = mysql ] && [ -z "${RERUN:-}" ]; then
  sed -i "s|^# FXA_MYSQL_IMAGE=.*|FXA_MYSQL_IMAGE=${FXA_MYSQL_IMAGE}|" "${ENV_FILE}"
  [ -z "${FXA_MYSQL_ARGS:-}" ] || sed -i "s|^# FXA_MYSQL_ARGS=.*|FXA_MYSQL_ARGS=${FXA_MYSQL_ARGS}|" "${ENV_FILE}"
fi
# EXTERNAL_DB=1: a server elsewhere, its own container and network, reached by name
EXTDB=${PROJECT}-extdb
if [ -n "${EXTERNAL_DB:-}" ]; then
  sed -i -e "s|^FXA_DB_CONTAINERS=.*|FXA_DB_CONTAINERS=0|" -e "s|^FXA_MYSQL_HOST=.*|FXA_MYSQL_HOST=${EXTDB}|" \
      -e "s|^FXA_MYSQL_USER=.*|FXA_MYSQL_USER=fxa|" "${ENV_FILE}"
  # the backup service is for the database containers
  sed -i "s|^COMPOSE_PROFILES=.*|COMPOSE_PROFILES=pairing,admin|" "${ENV_FILE}"
  if [ "${EXTERNAL_DB}" = fxa ]; then
    # one user for both (docs/reference/database-users.md#the-accounts): a policy password left in .env must not be used
    sed -i "s|^FXA_MYSQL_POLICY_PASSWORD=.*|FXA_MYSQL_POLICY_PASSWORD=unused|" "${ENV_FILE}"
  else
    sed -i -e "s|^SYNC_DB_CONTAINERS=.*|SYNC_DB_CONTAINERS=0|" -e "s|^SYNC_DB_TLS_VERIFY=.*|SYNC_DB_TLS_VERIFY=false|" \
        -e "s|^SYNC_TOKENSERVER_DB_HOST=.*|SYNC_TOKENSERVER_DB_HOST=${EXTDB}|" \
        -e "s|^SYNC_STORAGE_DB_HOST=.*|SYNC_STORAGE_DB_HOST=${EXTDB}|" \
        -e "s|^FXA_MYSQL_POLICY_USER=.*|FXA_MYSQL_POLICY_USER=ffs_policy|" \
        -e "s|^FXA_MYSQL_POLICY_PASSWORD=.*|FXA_MYSQL_POLICY_PASSWORD=$(rnd)|" "${ENV_FILE}"
  fi
  # the server's administrator, for the checks below
  echo "EXTDB_ROOT=$(rnd)" >> "${ENV_FILE}"
  # DB_BOOTSTRAP=1: the stack applies the SQL itself, as the bootstrap accounts
  if [ -n "${DB_BOOTSTRAP:-}" ]; then
    sed -i -e "s|^FXA_DB_BOOTSTRAP_USER=.*|FXA_DB_BOOTSTRAP_USER=ffs_fxa_bootstrap|" -e "s|^FXA_DB_BOOTSTRAP_PASSWORD=.*|FXA_DB_BOOTSTRAP_PASSWORD=$(rnd)|" "${ENV_FILE}"
    [ "${EXTERNAL_DB}" = fxa ] || sed -i -e "s|^SYNC_DB_BOOTSTRAP_USER=.*|SYNC_DB_BOOTSTRAP_USER=ffs_bootstrap|" \
      -e "s|^SYNC_DB_BOOTSTRAP_PASSWORD=.*|SYNC_DB_BOOTSTRAP_PASSWORD=$(rnd)|" "${ENV_FILE}"
  fi
elif [ -n "${DB_BOOTSTRAP:-}" ]; then
  echo "DB_BOOTSTRAP=1 is for EXTERNAL_DB"; exit 2
fi
# the access control in front of the public hosts (docs/single-sign-on.md), in Caddy:
# tests/caddy/<FFS_ACCESS>/, the snippets of its caddy.d/
if [ -n "${CLIENT_CERT:-}" ] && [ -n "${SSO:-}" ]; then echo "CLIENT_CERT or SSO, not both"; exit 2; fi
FFS_ACCESS=none
[ -n "${CLIENT_CERT:-}" ] && FFS_ACCESS=mtls
case "${SSO:-}" in "") ;; authelia) FFS_ACCESS=authelia ;; *) echo "SSO: authelia"; exit 2 ;; esac
FFS_CERTS=${HOME}/.cache/${PROJECT}-certs
echo "FFS_ACCESS=${FFS_ACCESS}" >> "${ENV_FILE}"
# (mounted into Caddy: only when there)
[ "${FFS_ACCESS}" = mtls ] && echo "FFS_CERTS=${FFS_CERTS}" >> "${ENV_FILE}"
# SSO=authelia: its container
[ "${FFS_ACCESS}" = authelia ] && sed -i 's|^COMPOSE_PROFILES=.*|&,authelia|' "${ENV_FILE}"
# the reverse proxy (TEST_PROXY): what prepare_environment.sh writes into proxy/ for this .env,
# in FFS_PROXY_DIR (kept with KEEP=1, for RERUN)
TEST_PROXY=${TEST_PROXY:-caddy}
case "${TEST_PROXY}" in caddy|nginx|traefik) ;; *) echo "TEST_PROXY: caddy, nginx or traefik"; exit 2 ;; esac
[ "${FFS_ACCESS}" = none ] || [ "${TEST_PROXY}" = caddy ] || { echo "CLIENT_CERT and SSO: with TEST_PROXY=caddy"; exit 2; }
FFS_PROXY_DIR=${HOME}/.cache/${PROJECT}-proxy
case "${TEST_PROXY}" in
  caddy) sed -i -e 's|^PROXY=.*|PROXY=caddy|' -e 's|^CADDY_ACME_CA=.*|CADDY_ACME_CA=internal|' "${ENV_FILE}" ;;
  # (a network of the stack's own, which the test makes, Traefik on it)
  traefik) sed -i -e 's|^PROXY=.*|PROXY=traefik|' -e "s|^TRAEFIK_NETWORK=.*|TRAEFIK_NETWORK=${PROJECT}-proxy|" "${ENV_FILE}" ;;
esac
# the admin UI's host from the test's containers: the proxy is on their network here and sees
# their own addresses (no published port in between)
sed -i 's|^PROXY_ADMIN_ALLOW=.*|PROXY_ADMIN_ALLOW=10.0.0.0/8,172.16.0.0/12,192.168.0.0/16|' "${ENV_FILE}"
printf 'FFS_TEST_PROXY=%s\nFFS_PROXY_DIR=%s\nFFS_PROJECT=%s\n' "${TEST_PROXY}" "${FFS_PROXY_DIR}" "${PROJECT}" >> "${ENV_FILE}"
# CLIENT_CERT=1: a test client CA, a client certificate of it (PEM, and PKCS#12 for Firefox),
# and one of another CA, which the hosts must refuse
client_certs() {
  local d=${FFS_CERTS} ca
  rm -rf "${d}" && mkdir -p "${d}" || return 1
  for ca in ca other-ca; do
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 30 -subj "/CN=ffs test ${ca}" \
      -keyout "${d}/${ca}.key" -out "${d}/${ca}.crt" 2> /dev/null || return 1
  done
  printf 'extendedKeyUsage=clientAuth\nkeyUsage=digitalSignature\n' > "${d}/client.ext"
  for c in client:ca other:other-ca; do
    openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=ffs ${c%%:*}@example.com" \
      -keyout "${d}/${c%%:*}.key" -out "${d}/${c%%:*}.csr" 2> /dev/null &&
      openssl x509 -req -in "${d}/${c%%:*}.csr" -CA "${d}/${c#*:}.crt" -CAkey "${d}/${c#*:}.key" -CAcreateserial -days 30 \
        -extfile "${d}/client.ext" -out "${d}/${c%%:*}.crt" 2> /dev/null || return 1
  done
  openssl pkcs12 -export -in "${d}/client.crt" -inkey "${d}/client.key" -name "ffs test client" -passout pass:ffs-test -out "${d}/client.p12" || return 1
  # (read by the containers, whatever their user)
  chmod 755 "${d}" && chmod 644 "${d}"/*
}
if [ -n "${RERUN:-}" ]; then
  [ -f "${KEPT_ENV}" ] || { echo "RERUN: no ${KEPT_ENV}, run with KEEP=1 first"; exit 2; }
  cp "${KEPT_ENV}" "${ENV_FILE}"
  KEEP=1
fi
# the database images and options as the env file has them: not empty ones of the caller's
# environment (CI passes its matrix values, empty for the defaults), which compose would
# prefer to the file and which would hide its pins from db/mysql/keep-major.sh
export -n FXA_MYSQL_IMAGE FXA_MYSQL_ARGS FXA_MARIADB_IMAGE SYNC_MYSQL_IMAGE SYNC_POSTGRES_IMAGE 2> /dev/null
load_env "${ENV_FILE}"
FXA_DB=${FXA_DB:-mysql}
# (RERUN: the proxy of the kept stack)
TEST_PROXY=${FFS_TEST_PROXY}
# the tests' containers with CLIENT_CERT=1: the client certificate, which their requests
# sessions present (tests/conftest.py); with SSO=authelia: Authelia's user, whose session
# cookie they send
ACCESS_RUN=()
[ "${FFS_ACCESS}" = mtls ] && ACCESS_RUN=(-v "${FFS_CERTS}:/client-certs:ro" -e FFS_CLIENT_CERT=/client-certs/client.crt -e FFS_CLIENT_KEY=/client-certs/client.key)
[ "${FFS_ACCESS}" = authelia ] && ACCESS_RUN=(-e FFS_SSO_USER=sso -e FFS_SSO_PASSWORD=ffs-sso-test)
# (RERUN: as the kept stack was started)
COMPOSE_EXTRA=()
if [ "${FXA_DB_CONTAINERS:-1}" = 0 ]; then
  export EXTDB_NETWORK=${EXTDB}
  COMPOSE_EXTRA+=(-f "${TESTS}/compose/external-db-fxa.yml")
  [ "${SYNC_DB_CONTAINERS:-1}" = 0 ] && COMPOSE_EXTRA+=(-f "${TESTS}/compose/external-db.yml")
fi
[ -n "${DEMO:-}" ] && COMPOSE_EXTRA+=(-f "${TESTS}/compose/demo.yml")
# the server's name and version as the admin UI shows them, its client
if [ "${FXA_DB}" = mariadb ]; then
  # a major (mariadb:11): MariaDB 11.x, a series (11.8): 11.8.x; lts or another name: any version
  FXA_MARIADB_IMAGE=${FXA_MARIADB_IMAGE:-mariadb:lts}
  case "${FXA_MARIADB_IMAGE##*:}" in
    [0-9]*.[0-9]*) FXA_DB_SERVER="MariaDB ${FXA_MARIADB_IMAGE##*:}" FXA_DB_SERVER=${FXA_DB_SERVER//./\\.} ;;
    [0-9]*) FXA_DB_SERVER="MariaDB ${FXA_MARIADB_IMAGE##*:}\\." ;;
    *) FXA_DB_SERVER='MariaDB [0-9]+\.[0-9]+' ;;
  esac
  DB_CLIENT=mariadb EXTDB_IMAGE=${FXA_MARIADB_IMAGE}
  # binary logging is off by default on MariaDB: on, as docs/databases.md#server-requirements expects it may be
  EXTDB_ARGS=(--log-bin --log-bin-trust-function-creators=ON)
else
  # a major (mysql:8): MySQL 8.x; lts or another name: any version
  FXA_MYSQL_IMAGE=${FXA_MYSQL_IMAGE:-mysql:lts}
  case "${FXA_MYSQL_IMAGE##*:}" in
    [0-9]*.[0-9]*) FXA_DB_SERVER="MySQL ${FXA_MYSQL_IMAGE##*:}" FXA_DB_SERVER=${FXA_DB_SERVER//./\\.} ;;
    [0-9]*) FXA_DB_SERVER="MySQL ${FXA_MYSQL_IMAGE##*:}\\." ;;
    *) FXA_DB_SERVER='MySQL [0-9]+\.[0-9]+' ;;
  esac
  DB_CLIENT=mysql EXTDB_IMAGE=${FXA_MYSQL_IMAGE}
  # your own server as docs/reference/database-users.md#the-accounts says: mysql_native_password=ON only for an accounts image
  # without mozilla/fxa#21709 (the accounts' user then on it, the "-- native:" lines)
  EXTDB_ARGS=(--log-bin-trust-function-creators=ON)
  [[ " ${FXA_MYSQL_ARGS:-} " == *" --mysql-native-password=ON "* ]] && EXTDB_ARGS=(--mysql-native-password=ON "${EXTDB_ARGS[@]}")
fi
# the admin UI under test: ADMIN_IMAGE as is (pulled when missing), or built from admin/
ADMIN_GIVEN=${ADMIN_IMAGE:-}
export ADMIN_IMAGE=${ADMIN_IMAGE:-ffs-admin:test}

# the reverse proxy's compose files: the bundled Caddy's (compose/caddy.yml), the labels for
# Traefik (proxy/traefik-compose.yml), and the test's of each (tests/compose/proxy-*.yml)
case "${TEST_PROXY}" in
  caddy) COMPOSE_EXTRA+=(-f "${CODE}/compose/caddy.yml" -f "${TESTS}/compose/proxy-caddy.yml") ;;
  nginx) COMPOSE_EXTRA+=(-f "${TESTS}/compose/proxy-nginx.yml") ;;
  traefik) COMPOSE_EXTRA+=(-f "${FFS_PROXY_DIR}/traefik-compose.yml" -f "${TESTS}/compose/proxy-traefik.yml") ;;
esac
dc() {
  # (Sync on MariaDB: tests/compose/fxa.yml has the healthchecks of its databases)
  docker compose -p "${PROJECT}" --env-file "${ENV_FILE}" -f "${CODE}/compose/sync.yml" -f "${CODE}/compose/sync-mariadb.yml" \
    -f "${CODE}/compose/fxa.yml" -f "${CODE}/compose/fxa-${FXA_DB}.yml" -f "${TESTS}/compose/fxa.yml" "${COMPOSE_EXTRA[@]}" "$@"
}
# the hosts of the stack's public URLs (the test CA's certificate has them)
PROXY_HOSTS="sync.fxa.test accounts.fxa.test api.fxa.test profile.fxa.test pairing.fxa.test admin.fxa.test"
# render_test_proxy: proxy/ of this .env, as prepare_environment.sh writes it (write_proxy), into
# FFS_PROXY_DIR, with the variants of nginx and the bundled Caddy on the stack's network, the
# containers by name (render_nginx network, render_caddy network bundled: the tests reach the
# proxy by the public host names, network aliases; the bundled Caddy itself is on the host's
# network, tests/proxy_render.sh runs it so); the snippets of FFS_ACCESS in caddy.d/; for nginx
# and Traefik a test CA and its certificate
render_test_proxy() {
  local d=${FFS_PROXY_DIR}/test-ca h
  # (again on a running stack: the files written again, the test CA kept)
  mkdir -p "${FFS_PROXY_DIR}" || return 1
  # (prepare_environment.sh sourced: its functions only)
  (source "${CODE}/prepare_environment.sh" && SCRIPT_DIR=${CODE} ENV_READ=${ENV_FILE} COMPOSE_PROJECT_NAME=${PROJECT} && ffs_temp_init &&
    write_proxy compose render "${FFS_PROXY_DIR}" && proxy_routes compose && render_nginx network > "${FFS_PROXY_DIR}/nginx-network.conf" &&
    render_caddy network bundled > "${FFS_PROXY_DIR}/Caddyfile.network") || return 1
  [ "${FFS_ACCESS}" = none ] || cp "${TESTS}/caddy/${FFS_ACCESS}"/*.caddy "${FFS_PROXY_DIR}/caddy.d/" || return 1
  if [ "${TEST_PROXY}" != caddy ] && [ ! -f "${d}/ca.crt" ]; then
    mkdir -p "${d}" "${FFS_PROXY_DIR}/traefik-test" || return 1
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 60 -subj "/CN=ffs test proxy CA" \
      -addext "keyUsage=critical,keyCertSign,cRLSign" -keyout "${d}/ca.key" -out "${d}/ca.crt" 2> /dev/null || return 1
    # (30 days, as Caddy's: tests/test_fxa_admin.py checks them)
    printf 'subjectAltName=%s\nextendedKeyUsage=serverAuth\nkeyUsage=critical,digitalSignature\nbasicConstraints=critical,CA:FALSE\nauthorityKeyIdentifier=keyid\nsubjectKeyIdentifier=hash\n' \
      "$(for h in ${PROXY_HOSTS}; do printf 'DNS:%s,' "${h}"; done | sed 's/,$//')" > "${d}/leaf.ext"
    openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=fxa.test" -keyout "${d}/leaf.key" -out "${d}/leaf.csr" 2> /dev/null &&
      openssl x509 -req -in "${d}/leaf.csr" -CA "${d}/ca.crt" -CAkey "${d}/ca.key" -CAcreateserial -days 30 -extfile "${d}/leaf.ext" -out "${d}/leaf.crt" 2> /dev/null || return 1
    # nginx: where proxy/nginx.conf has them (certbot's paths)
    for h in ${PROXY_HOSTS}; do
      mkdir -p "${FFS_PROXY_DIR}/letsencrypt/live/${h}" && cp "${d}/leaf.crt" "${FFS_PROXY_DIR}/letsencrypt/live/${h}/fullchain.pem" &&
        cp "${d}/leaf.key" "${FFS_PROXY_DIR}/letsencrypt/live/${h}/privkey.pem" || return 1
    done
    # Traefik: its default certificate, the routers having no resolver (TRAEFIK_CERTRESOLVER empty)
    cp "${d}/leaf.crt" "${FFS_PROXY_DIR}/traefik-test/cert.pem" && cp "${d}/leaf.key" "${FFS_PROXY_DIR}/traefik-test/key.pem" || return 1
    printf 'tls:\n  stores:\n    default:\n      defaultCertificate:\n        certFile: /test/cert.pem\n        keyFile: /test/key.pem\n' > "${FFS_PROXY_DIR}/traefik-test/tls.yml"
  fi
  # (read by the containers, whatever their user)
  chmod -R a+rX "${FFS_PROXY_DIR}"
}
FAILED=0
# compose_healthy, the healthchecks of the stack
# shellcheck source=tests/healthy.sh
source "${TESTS}/healthy.sh"
# compose prefers the environment to --env-file: change both
set_env() { sed -i "s|^$1=.*|$1=$2|" "${ENV_FILE}"; export "$1=$2"; }
check() { if [ "$1" = "$2" ]; then echo "PASS: $3"; else echo "FAIL: $3 (expected '$2', got '$1')"; FAILED=1; return 1; fi; }
# -f compose/... without --env-file .env (compose/.env: none): compose stops, compose/fxa.yml too
check "$(cd "${CODE}" && env -i PATH="${PATH}" HOME="${HOME}" ${DOCKER_HOST:+DOCKER_HOST="${DOCKER_HOST}"} SYNC_MASTER_SECRET=x docker compose -f compose/sync.yml -f compose/sync-mariadb.yml -f compose/fxa.yml -f compose/fxa-mysql.yml config -q > "${WORK}/no-env.log" 2>&1; echo $?) $(grep -q 'required variable FXA_OAUTH_SECRET is missing a value: set it in .env' "${WORK}/no-env.log" && echo 1)" \
  "1 1" "-f compose/fxa.yml without --env-file .env: docker compose stops, saying what to do"
state() { docker inspect -f "{{.State.$2}}" "$(dc ps -a -q "$1")" 2> /dev/null; }

teardown() {
  if [ -n "${KEEP:-}" ]; then
    # the stack's secrets: for this user only
    [ -n "${RERUN:-}" ] || (umask 077; mkdir -p "$(dirname "${KEPT_ENV}")"; install -m 600 "${ENV_FILE}" "${KEPT_ENV}")
    echo "keeping stack ${PROJECT} (env: ${KEPT_ENV}, run the tests again with RERUN=1)"
    return
  fi
  echo "== teardown"
  docker rm -f "${PROJECT}-browser" > /dev/null 2>&1
  dc down -v --remove-orphans > /dev/null 2>&1
  docker rm -f "${EXTDB}" > /dev/null 2>&1
  docker network rm "${EXTDB}" "${PROJECT}-proxy" > /dev/null 2>&1
  rm -f "${KEPT_ENV}"
  rm -rf "${WORK}" "${FFS_CERTS}" "${FFS_PROXY_DIR}"
}
trap teardown EXIT

if [ -z "${RERUN:-}" ]; then
if [ -z "${DEMO:-}" ] && [ -z "${SKIP_SETUP:-}" ]; then
echo "== prepare_environment.sh with self-hosted accounts"
SETUP=${WORK}/setup${SLOT_SUFFIX} && mkdir -p "${SETUP}" && cp -r "${CODE}/." "${SETUP}/" && rm -f "${SETUP}/.env"
# the answers by name (docs/install/compose.md#answers-by-name): set up again over the .env of
# the run before, the self-hosted accounts with an SMTP server, a sign-up allowlist, the admin
# UI signing in with them; docker compose on the Podman socket where Podman is (compose/podman.yml
# in COMPOSE_FILE too). The questions not answered take their defaults
answers=(existing=new "dir=${SETUP}" domain=example.org sync_url=sync.example.org sync_listen=5000 sync_max_users=2 sync_db=mariadb
  deploy=compose accounts=self-hosted smtp_host=smtp.example.org smtp_user=mailer "smtp_password='p@ss|w&rd\#1 \$x'"
  "fxa_signups=alice@example.org, @example.net" admin_signin=accounts admin_users=admin@example.org)
PODMAN_FILE=$(command -v podman > /dev/null && echo :compose/podman.yml)
# prepare <log> [id=value...]: prepare_environment.sh with the answers above and these (the last
# answer of an id counts), nothing else on its input
prepare() {
  local log=$1
  shift
  printf '%s\n' "${answers[@]}" "$@" > "${WORK}/setup.answers"
  (cd "${SETUP}" && ./prepare_environment.sh --answers "${WORK}/setup.answers" < /dev/null) > "${log}" 2>&1
}
# compose as configured by .env: only what prepare_environment.sh wrote, not this shell's
# stack settings (compose prefers the environment to .env)
setup_compose() { (cd "${SETUP}" && env -i PATH="${PATH}" HOME="${HOME}" ${DOCKER_HOST:+DOCKER_HOST="${DOCKER_HOST}"} docker compose "$@" 2> /dev/null); }
# and the most accounts
prepare "${WORK}/setup.log" fxa_max_accounts=5
check "$?" 0 "prepare_environment.sh with self-hosted accounts"
# the project as before compose/: the directory's name (compose/ first in COMPOSE_FILE would name it "compose")
setup_project=$(basename "${SETUP}" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9_-')
check "$(grep -cx "COMPOSE_PROJECT_NAME=${setup_project}" "${SETUP}/.env") $(setup_compose config | sed -n 's/^name: //p') $(setup_compose config | grep -c "name: ${setup_project}_fxa-db$")" \
  "1 ${setup_project} 1" "COMPOSE_PROJECT_NAME written: the project and its volumes named after the directory, as before"
password='p@ss|w&rd\#1 $x'
check "$(grep -cxF "FXA_SMTP_PASS='${password}'" "${SETUP}/.env")" 1 "SMTP password written as typed"
check "$(grep -cx 'FXA_SMTP_REQUIRE_TLS=' "${SETUP}/.env")" 1 "FXA_SMTP_REQUIRE_TLS left empty: STARTTLS required with the SMTP password (docs/accounts.md#email)"
check "$(sed -n 's/^SYNC_MARIADB_IMAGE=//p' "${SETUP}/.env")" mariadb:lts "the Sync MariaDB containers on mariadb:lts for a new install"
# the accounts on MySQL: lts when the accounts image of .env has mozilla/fxa#21709, else MySQL 8
# with mysql_native_password, as prepare_environment.sh reads its label (here, else the registry)
setup_image=$(sed -n 's/^FXA_IMAGE=//p' "${SETUP}/.env"):$(sed -n 's/^FXA_VERSION=//p' "${SETUP}/.env")
# (a local copy without it, the registry's with it: lts too, after a pull)
if fxa_image_fixed mozilla/fxa#21709 "${setup_image}" || fxa_registry_fixed mozilla/fxa#21709 "${setup_image}"; then
  SETUP_MYSQL_IMAGE=mysql:lts SETUP_MYSQL_ARGS="" SETUP_MYSQL2=yes
else
  SETUP_MYSQL_IMAGE=mysql:8 SETUP_MYSQL_ARGS=${NATIVE_ARGS} SETUP_MYSQL2=""
fi
SETUP_MYSQL="${SETUP_MYSQL_IMAGE} [${SETUP_MYSQL_ARGS}]"
check "$(sed -n 's/^FXA_MYSQL_IMAGE=//p' "${SETUP}/.env") [$(sed -n 's/^FXA_MYSQL_ARGS=//p' "${SETUP}/.env")] $(grep -cE 'does not have mozilla/fxa#21709|could not read the labels of' "${WORK}/setup.log")" \
  "${SETUP_MYSQL} $([ -n "${SETUP_MYSQL2}" ] && echo 0 || echo 1)" "the accounts on ${SETUP_MYSQL_IMAGE} for ${setup_image} ($([ -n "${SETUP_MYSQL2}" ] && echo with || echo without) mozilla/fxa#21709)"
check "$(sed -n '/SELF-HOSTED MOZILLA ACCOUNTS/,$p' "${SETUP}/.env" | grep -v '^#' | grep -c REPLACE)" 0 "no placeholders left for the accounts"
check "$(cd "${SETUP}" && docker compose config --services 2> /dev/null | grep -c '^fxa-')" 12 "compose stack with the accounts services (and the optional pairing server, fxa-db-bootstrap)"
check "$(grep -c '^COMPOSE_PROFILES=admin$' "${SETUP}/.env")" 1 "admin UI enabled"
check "$(grep -c '^SYNC_MAX_USERS=initial:2$' "${SETUP}/.env")" 1 "max users managed in the admin UI (SYNC_MAX_USERS=initial:2)"
check "$(grep -c '^FXA_SIGNUPS=allowlist$' "${SETUP}/.env") $(grep -c '^FXA_SIGNUP_ALLOWLIST=alice@example.org,@example.net$' "${SETUP}/.env")" "1 1" "sign-up allowlist"
check "$(grep -c '^FXA_MAX_ACCOUNTS=initial:5$' "${SETUP}/.env")" 1 "max accounts managed in the admin UI (FXA_MAX_ACCOUNTS=initial:5)"
# the security history: not answered, off (asked: its question said why, on no input the default)
check "$(grep -c '^FXA_ACCOUNT_EVENTS=false$' "${SETUP}/.env") $(grep -c 'kept with its IP address' "${WORK}/setup.log")" "1 1" "no security history by default, the question says why"
check "$(cd "${SETUP}" && env -i PATH="${PATH}" HOME="${HOME}" ${DOCKER_HOST:+DOCKER_HOST="${DOCKER_HOST}"} docker compose config 2> /dev/null | sed -n '/^  fxa-policy:/,/^  [a-z]/p' | grep -cE '^ +FXA_MAX_ACCOUNTS: "?initial:5"?$')" 1 \
  "fxa-policy gets FXA_MAX_ACCOUNTS"
# not a number: refused before anything is written
rm -f "${SETUP}/.env"
prepare "${WORK}/setup-bad-max.log" fxa_max_accounts=lots
check "$? $(grep -c "max accounts must be a number or unlimited, got 'lots'" "${WORK}/setup-bad-max.log")" "1 1" "prepare_environment.sh refuses max accounts lots"
# the security history on, the destinations of the alerts, written as given, said without their
# token (separated by a space; Slack's https:// URL as pasted, turned into slack://), the nightly
# backups and your own pairing server, both on
notify_answers=(fxa_max_accounts=5 fxa_account_events=yes "admin_notify='ntfy://tk_ffsSECRET@ntfy.example.org/ffs-topic https://hooks.slack.com/services/T0/B0/ffsSECRET2'")
prepare "${WORK}/setup.log" "${notify_answers[@]}" backups=yes pairing=yes
check "$(grep -c '^COMPOSE_PROFILES=admin,backup,pairing$' "${SETUP}/.env") $(grep -c '^FXA_PAIRING_URL=wss://pairing.example.org$' "${SETUP}/.env") $(setup_compose config --services | grep -cxE 'backup|backup-fxa|fxa-pairing')" \
  "1 1 3" "the backups and the pairing server chosen: COMPOSE_PROFILES=admin,backup,pairing, FXA_PAIRING_URL, their services"
# its image follows FXA_IMAGE (no FXA_PAIRING_IMAGE written): <FXA_IMAGE>:fxa-channelserver-latest, as before
check "$(grep -c '^FXA_PAIRING_IMAGE=' "${SETUP}/.env") $(setup_compose config fxa-pairing | sed -n 's/^    image: //p')" \
  "0 $(sed -n 's/^FXA_IMAGE=//p' "${SETUP}/.env"):fxa-channelserver-latest" "the pairing server's image follows FXA_IMAGE"
# proxy/: a server for each of the six hosts and the redirect, the pairing server's a websocket
check "$(grep -cx 'server {' "${SETUP}/proxy/nginx.conf") $(grep -cxE '  server_name pairing\.example\.org;|    proxy_pass http://127\.0\.0\.1:8058;|  ssl_certificate /etc/letsencrypt/live/pairing\.example\.org/fullchain\.pem;|    proxy_set_header Upgrade \$http_upgrade;' "${SETUP}/proxy/nginx.conf") $(grep -cx 'pairing.example.org {' "${SETUP}/proxy/Caddyfile")" \
  "7 4 1" "the pairing server in proxy/ (nginx.conf, Caddyfile)"
# run again on that install, the two questions not answered: what its .env has
prepare "${WORK}/setup-again.log" "${notify_answers[@]}"
check "$? $(grep -c '^COMPOSE_PROFILES=admin,backup,pairing$' "${SETUP}/.env") $(grep -c '^FXA_PAIRING_URL=wss://pairing.example.org$' "${SETUP}/.env")" "0 1 1" \
  "run again: the backups and the pairing server of its .env are the defaults"
check "$(grep -c '^FXA_ACCOUNT_EVENTS=true$' "${SETUP}/.env")" 1 "security history turned on (y)"
check "$(grep -cxF "ADMIN_NOTIFY='ntfy://tk_ffsSECRET@ntfy.example.org/ffs-topic,slack://hooks.slack.com/services/T0/B0/ffsSECRET2'" "${SETUP}/.env") $(grep -c 'tk_ffsSECRET\|ffsSECRET2\|ffs-topic' "${WORK}/setup.log") $(grep -c '^Alerts also to ntfy://ntfy.example.org, slack://hooks.slack.com ' "${WORK}/setup.log")" \
  "1 0 1" "ADMIN_NOTIFY written as pasted, shown as scheme://host only"
check "$(cd "${SETUP}" && env -u ADMIN_NOTIFY docker compose config 2> /dev/null | sed -n '/^  ffs-admin:/,/^  [a-z]/p' | grep -cE 'ADMIN_NOTIFY: "?ntfy://tk_ffsSECRET@ntfy.example.org/ffs-topic,slack://')" 1 \
  "the admin UI gets ADMIN_NOTIFY"
# a user or password with / ? # in it: refused, nothing after the scheme said (the .env
# of the run above kept for the checks below)
cp "${SETUP}/.env" "${WORK}/setup.env"
for notify in 'webhook://bot:ffs1234#abcd@example.com/x' 'webhook://alice:ffss3cr/et@example.com/hook' 'ntfy://user:ffspa?ss@host.example.org/topic'; do
  rm -f "${SETUP}/.env"
  prepare "${WORK}/setup-notify.log" "admin_notify=${notify}"
  check "$? $(grep -c '://…: an @ after the host, percent-encode / ? # in the user or password' "${WORK}/setup-notify.log") $(grep -c 'ffs1234\|ffss3cr\|ffspa\|abcd' "${WORK}/setup-notify.log")" "1 1 0" \
    "prepare_environment.sh refuses ${notify%%:*}:// with an @ after the host, without naming it"
done
cp "${WORK}/setup.env" "${SETUP}/.env"
check "$(cd "${SETUP}" && env -u FXA_ACCOUNT_EVENTS docker compose config 2> /dev/null | sed -n '/^  fxa-auth:/,/^  [a-z]/p' | grep -cE '^ +(ACCOUNT_EVENTS_ENABLED: "?true"?|IP_PROFILING_RECENCY: "?0"?)$') $(cd "${SETUP}" && env -u FXA_ACCOUNT_EVENTS docker compose config 2> /dev/null | sed -n '/^  ffs-admin:/,/^  [a-z]/p' | grep -cE '^ +FXA_ACCOUNT_EVENTS: "?true"?$')" \
  "2 1" "the accounts record the security history, never skip the sign-in code for a known IP address, the admin UI shows it"
check "$(grep -c 'server_name accounts.example.org;' "${SETUP}/proxy/nginx.conf")" 1 "proxy/nginx.conf for the accounts"
check "$(grep -c 'proxy_pass http://127.0.0.1:8091;' "${SETUP}/proxy/nginx.conf") $(grep -c 'reverse_proxy @gate 127.0.0.1:8091' "${SETUP}/proxy/Caddyfile") $(grep -c 'url: "http://127.0.0.1:8091"' "${SETUP}/proxy/traefik.yml")" "1 1 1" \
  "proxy/ sends sign-ups to the gate (nginx, Caddy, Traefik)"
env_value() { grep "^$1=" "${SETUP}/.env" | cut -d= -f2-; }
check "$(env_value ADMIN_FXA_CLIENT_ID | grep -cE '^[0-9a-f]{16}$') [$(env_value ADMIN_FXA_CLIENT_SECRET)]" "1 []" "admin UI OAuth client: an id, public (no secret)"
check "$(env_value ADMIN_ALLOWED_USERS) $(env_value ADMIN_OIDC_REDIRECT_URL) $(env_value ADMIN_OIDC_TRUST_UNVERIFIED_EMAIL)" \
  "admin@example.org https://admin.example.org/auth/callback true" "admin UI signs in with the accounts"
check "$(env_value ADMIN_OIDC_ISSUER) $(env_value ADMIN_OIDC_CLIENT_ID)" "https://accounts.example.org $(env_value ADMIN_FXA_CLIENT_ID)" "admin UI's OpenID Connect provider"
# the ID tokens' iss is the accounts' content URL, which the issuer must be exactly
check "$(env_value ADMIN_OIDC_ISSUER)" "$(env_value FXA_CONTENT_URL)" "admin UI's issuer is the accounts' issuer"
check "$(grep -c 'server_name admin.example.org;' "${SETUP}/proxy/nginx.conf") $(grep -c 'proxy_pass http://127.0.0.1:8090;' "${SETUP}/proxy/nginx.conf")" "1 1" \
  "proxy/nginx.conf for the admin UI host"
# (this shell has the stack's ADMIN_FXA_CLIENT_ID, which compose would prefer)
check "$(cd "${SETUP}" && env -u ADMIN_FXA_CLIENT_ID docker compose config 2> /dev/null | sed -n '/^  fxa-auth:/,/^  [a-z]/p' | grep -cE "^ +SERVICES_WITH_EMAIL_VERIFICATION: .*,$(env_value ADMIN_FXA_CLIENT_ID)$")" 1 \
  "the accounts always ask the sign-in code for the admin UI"
# the same with PostgreSQL, then without the admin UI; compose as configured by .env
# (setup_compose), not by this shell's COMPOSE_PROFILES. prepare_again <Sync database>
# <admin UI: yes or no> [password: the admin UI's password only]
prepare_again() {
  rm -f "${SETUP}/.env"
  prepare "${WORK}/setup-$1-$2.log" "sync_db=$1" "admin=$2" $([ "${3:-}" = password ] && echo admin_signin=password)
}
prepare_again postgres yes
check "$?" 0 "prepare_environment.sh with PostgreSQL and self-hosted accounts"
check "$(grep -cx "COMPOSE_FILE=compose/sync.yml:compose/sync-postgres.yml:compose/fxa.yml:compose/fxa-mysql.yml${PODMAN_FILE}" "${SETUP}/.env")" 1 "PostgreSQL compose files with the accounts"
check "$(setup_compose config --services | grep -cxE 'postgres_db|fxa-auth|fxa-policy|ffs-admin')" 4 "compose stack with PostgreSQL, the accounts and the admin UI"
# the major of postgres:latest now, pinned (a new major cannot open the data)
pg_major=$(docker run --rm --entrypoint postgres postgres:latest --version 2> /dev/null | sed -n 's/^postgres (PostgreSQL) \([0-9]*\)[^0-9].*/\1/p')
check "$(env_value SYNC_POSTGRES_IMAGE) $(setup_compose --profile backup config | awk '/^  [a-z]/ { on = ($1 == "postgres_db:" || $1 == "backup:") } on' | grep -cE "^ +image: postgres:${pg_major}$") $(grep -c "^SYNC_POSTGRES_IMAGE=postgres:${pg_major}: PostgreSQL ${pg_major}, the major of postgres:latest" "${WORK}/setup-postgres-yes.log")" \
  "postgres:${pg_major} 2 1" "PostgreSQL pinned to the major of postgres:latest (${pg_major}), for the database and its backups, and said"
check "$(setup_compose config | sed -n '/^  ffs-admin:/,/^  [a-z]/p' | grep -cE '^ +(TOKENSERVER_DB_TYPE: postgres|FXA_DB_HOST: fxa-db|MAX_USERS: "?initial:2"?)$')" 3 "admin UI for PostgreSQL and the accounts, with SYNC_MAX_USERS"
# Sync on MySQL containers (SYNC_DB=mysql), the same mysql images
prepare_again mysql yes
check "$?" 0 "prepare_environment.sh with MySQL for Sync and self-hosted accounts"
check "$(env_value SYNC_DB) $(env_value SYNC_DB_TLS_VERIFY) $(env_value SYNC_MYSQL_IMAGE) $(grep -cx "COMPOSE_FILE=compose/sync.yml:compose/sync-mysql.yml:compose/fxa.yml:compose/fxa-mysql.yml${PODMAN_FILE}" "${SETUP}/.env")" \
  "mysql false mysql:lts 1" "Sync on MySQL lts in .env, with the accounts"
check "$(setup_compose config | sed -n '/^  tokenserver_db:/,/^  [a-z]/p' | grep -cE '^ +(image: mysql:lts|source: tokenserver-db-mysql|- --disable-log-bin|FFS_MYSQL_IMAGE: mysql:lts)$')" 4 \
  "tokenserver_db on MySQL lts without binary logging, in its own volume, the image chosen"
# an install from before SYNC_MYSQL_IMAGE: run again, or --upgrade, it stays on MySQL 8
sed -i '/^SYNC_MYSQL_IMAGE=/d' "${SETUP}/.env"
prepare "${WORK}/setup-mysql-again.log" sync_db=mysql
check "$? $(env_value SYNC_MYSQL_IMAGE) $(grep -c 'Sync databases of this install stay on MySQL 8' "${WORK}/setup-mysql-again.log")" "0 mysql:8 1" \
  "prepare_environment.sh again on an install with Sync on MySQL 8 keeps it there"
sed -i '/^SYNC_MYSQL_IMAGE=/d' "${SETUP}/.env"
(cd "${SETUP}" && ./prepare_environment.sh --upgrade) > "${WORK}/setup-mysql-upgrade.log" 2>&1
check "$? $(env_value SYNC_MYSQL_IMAGE) $(grep -c 'Sync databases stay on MySQL 8' "${WORK}/setup-mysql-upgrade.log") $(setup_compose --profile backup config | awk '/^  [a-z]/ { on = ($1 == "tokenserver_db:" || $1 == "syncstorage_db:" || $1 == "backup:") } on' | grep -cE '^ +image: mysql:8$')" \
  "0 mysql:8 1 3" "prepare_environment.sh --upgrade pins Sync on MySQL 8 (the databases and the backups)"
# without SYNC_MYSQL_IMAGE the compose default is lts: the containers check the major of their data
sed -i '/^SYNC_MYSQL_IMAGE=/d' "${SETUP}/.env"
check "$(setup_compose config | sed -n '/^  tokenserver_db:/,/^  [a-z]/p' | grep -cE '^ +(image: mysql:lts|FFS_MYSQL_IMAGE: ""|- /ffs-db/keep-major.sh)$')" 3 \
  "without SYNC_MYSQL_IMAGE: mysql:lts, the major of the data checked (db/mysql/keep-major.sh)"
check "$(setup_compose config | sed -n '/^  tokenserver_db_init:/,/^  [a-z]/p' | grep -cE '^ +MARIADB_TLS_VERIFY: "?false"?$')" 1 "init container does not check MySQL's self-signed certificate"
prepare_again mariadb yes password
check "$?" 0 "prepare_environment.sh with the admin UI, no admin emails (password only)"
check "$(grep -cE 'server_name admin\.' "${SETUP}/proxy/nginx.conf")" 0 "no admin UI host in proxy/nginx.conf, password only"
check "[$(env_value ADMIN_FXA_CLIENT_ID)] [$(env_value ADMIN_OIDC_ISSUER)] [$(env_value ADMIN_OIDC_REDIRECT_URL)]" "[] [] []" "no admin UI sign-in with the accounts, password only"
# (without the stack's values of this shell)
setup_config=$(cd "${SETUP}" && env -u COMPOSE_PROFILES -u ADMIN_FXA_CLIENT_ID -u ADMIN_FXA_CLIENT_SECRET -u ADMIN_OIDC_REDIRECT_URL docker compose config 2> /dev/null)
check "$(echo "${setup_config}" | sed -n '/^  ffs-admin:/,/^  [a-z]/p' | grep -cE '^ +ADMIN_OIDC_(ISSUER|CLIENT_ID|NAME): ""$')" 3 "admin UI without OpenID Connect, password only"
check "$(echo "${setup_config}" | sed -n '/^  fxa-auth:/,/^  [a-z]/p' | grep -cE '^ +SERVICES_WITH_EMAIL_VERIFICATION: .*,$')" 1 "no admin UI client for the accounts, password only"
prepare_again mariadb no
check "$?" 0 "prepare_environment.sh with self-hosted accounts, without the admin UI"
check "$(grep -cE 'ADMIN_GATE_EXPORT_PORT|8091' "${SETUP}/proxy/nginx.conf" "${SETUP}/proxy/Caddyfile" "${SETUP}/proxy/traefik.yml" | grep -vc ':0$')" 0 "no sign-up gate in proxy/ without the admin UI"
check "$(grep -cE 'server_name admin\.' "${SETUP}/proxy/nginx.conf") [$(env_value ADMIN_FXA_CLIENT_ID)]" "0 []" "no admin UI sign-in without the admin UI"
check "$(grep -c '^COMPOSE_PROFILES=' "${SETUP}/.env")" 0 "no compose profile without the admin UI"
check "$(grep -c '^SYNC_MAX_USERS=2$' "${SETUP}/.env")" 1 "plain SYNC_MAX_USERS=2 without the admin UI"
check "$(grep -c '^FXA_MAX_ACCOUNTS=unlimited$' "${SETUP}/.env")" 1 "max accounts unlimited by default, plain without the admin UI"
check "$(setup_compose config --services | grep -cxE 'fxa-policy|ffs-admin')" 1 "sign-up policy without the admin UI"
check "$(setup_compose config --services | grep -cx ffs-admin)" 0 "no admin UI service"
# your own servers for Sync (its storage database named sync_storage) and the accounts (on the
# same host, port 3307)
external_answers=(sync_db_own=yes sync_db_host=db.example.org sync_storage_db_name=sync_storage fxa_db_own=yes fxa_db_port=3307)
rm -f "${SETUP}/.env"
prepare "${WORK}/setup-external.log" "${external_answers[@]}"
check "$?" 0 "prepare_environment.sh with your own database servers"
check "$(env_value SYNC_DB_CONTAINERS) $(env_value SYNC_DB_TLS_VERIFY) $(env_value SYNC_TOKENSERVER_DB_HOST):$(env_value SYNC_TOKENSERVER_DB_PORT) $(env_value SYNC_STORAGE_DB_HOST) $(env_value SYNC_STORAGE_DB_NAME)" \
  "0 false db.example.org:3306 db.example.org sync_storage" "Sync on your own server in .env"
check "$(env_value FXA_DB_CONTAINERS) $(env_value FXA_MYSQL_HOST):$(env_value FXA_MYSQL_PORT) $(env_value FXA_MYSQL_USER) $(env_value FXA_MYSQL_POLICY_USER) $(env_value FXA_MYSQL_POLICY_PASSWORD | grep -cE '^[A-Za-z0-9]{32}$')" \
  "0 db.example.org:3307 fxa ffs_policy 1" "the accounts on your own server in .env"
for f in database-setup.sql database-setup-fxa.sql; do
  check "$(stat -c %a "${SETUP}/${f}" 2> /dev/null) $(grep -c '@[A-Z_]*@' "${SETUP}/${f}")" "600 0" "${f}: for this user only, filled in"
done
check "$(grep -c "'tokenserver'@'%' IDENTIFIED BY '$(env_value SYNC_TOKENSERVER_DB_PASSWORD)'" "${SETUP}/database-setup.sql") $(grep -c 'ON `sync\\_storage`.\* TO' "${SETUP}/database-setup.sql")" \
  "2 3" "database-setup.sql with the generated password (created, set again) and the names given"
# the admin UI's own users and database, out of the Sync users' reach (the storage: the names
# given; with the storage on another server, the commented statements for it)
check "$(grep -c "'ffs_admin_\(ui\|sync\)'@'%' IDENTIFIED BY '$(env_value ADMIN_DB_PASSWORD)'" "${SETUP}/database-setup.sql") $(grep -cE "^GRANT (SELECT, INSERT, UPDATE, DELETE, CREATE, ALTER, INDEX, DROP, LOCK TABLES ON \`ffs\\\\_admin\`\.\* TO 'ffs_admin_ui'|SELECT, EXECUTE ON \`tokenserver\`\.\* TO 'ffs_admin_sync'|SELECT, DELETE ON \`sync\\\\_storage\`\.\* TO 'ffs_admin_sync')@'%';$" "${SETUP}/database-setup.sql")" \
  "6 3" "database-setup.sql with the admin UI's users (its database; the Sync data) and its database"
# the accounts' user: the server's default (caching_sha2_password) with mozilla/fxa#21709 in the
# image, else mysql_native_password, and the server it needs said
# (with mozilla/fxa#21709 the two "-- native:" lines stay, as comments: the statements for an
# image without it; without, they replace the statements after them, none left)
if [ -n "${SETUP_MYSQL2}" ]; then fxa_auth="IDENTIFIED BY" fxa_needs="MySQL 8.4 or 9 with" fxa_native=2; else fxa_auth="IDENTIFIED WITH mysql_native_password BY" fxa_needs="MySQL 8.4 started with mysql_native_password=ON" fxa_native=0; fi
check "$(grep -c "'fxa'@'%' ${fxa_auth} '$(env_value FXA_MYSQL_PASSWORD)'" "${SETUP}/database-setup-fxa.sql") $(grep -c "'ffs_policy'@'%' IDENTIFIED BY '$(env_value FXA_MYSQL_POLICY_PASSWORD)'" "${SETUP}/database-setup-fxa.sql") $(grep -c '^-- native:' "${SETUP}/database-setup-fxa.sql") $(grep -c "${fxa_needs}" "${WORK}/setup-external.log")" \
  "2 2 ${fxa_native} 1" "database-setup-fxa.sql with the generated passwords, ${fxa_auth} for the accounts"
check "$(grep -c "'ffs_admin'@'%' IDENTIFIED BY '$(env_value FXA_ADMIN_DB_PASSWORD)'" "${SETUP}/database-setup-fxa.sql") $(grep -c 'CREATE USER ON' "${SETUP}/database-setup-fxa.sql")" \
  "2 0" "database-setup-fxa.sql creates ffs_admin, no CREATE USER for the policy user"
check "$(grep -cE '(mysql|mariadb) -h db.example.org -P 3306 -u root -p < database-setup.sql' "${WORK}/setup-external.log")" 2 "prepare_environment.sh says how to run the SQL (MySQL, MariaDB)"
external_config=$(setup_compose config)
check "$(echo "${external_config}" | grep -cE '^ +replicas: 0$')" 3 "no database containers (replicas: 0)"
check "$(echo "${external_config}" | sed -n '/^  fxa-policy:/,/^  [a-z]/p' | grep -cE '^ +(FXA_DB_HOST: db.example.org|FXA_DB_PORT: "?3307"?|FXA_DB_ROOT_USER: ffs_policy)$')" 3 "sign-up policy installed by ffs_policy on your server"
check "$(echo "${external_config}" | sed -n '/^  fxa-auth:/,/^  [a-z]/p' | grep -cE '^ +(AUTH_|PUSHBOX_)?MYSQL_USERNAME: fxa$')" 3 "the accounts connect as fxa"
check "$(echo "${external_config}" | sed -n '/^  syncstorage:/,/^  [a-z]/p' | grep -cE '^ +SYNC_(SYNCSTORAGE|TOKENSERVER)__DATABASE_URL: mysql://[a-z]+:[A-Za-z0-9]+@db\.example\.org:3306/')" 2 "the Sync server connects to your server"
check "$(env_value FXA_DB) $(grep -cx "COMPOSE_FILE=compose/sync.yml:compose/sync-mariadb.yml:compose/fxa.yml:compose/fxa-mysql.yml${PODMAN_FILE}" "${SETUP}/.env")" "mysql 1" "the accounts on MySQL by default"
# localhost is the container itself: refused
rm -f "${SETUP}/.env"
prepare "${WORK}/setup-localhost.log" "${external_answers[@]}" sync_db_host=localhost
check "$? $(grep -c "would be the container itself" "${WORK}/setup-localhost.log")" "1 1" "prepare_environment.sh refuses localhost as the database host"
# unbracketed in the database URLs: refused
rm -f "${SETUP}/.env"
prepare "${WORK}/setup-ipv6.log" "${external_answers[@]}" sync_db_host=fd00::10
check "$? $(grep -c "no IPv6 address" "${WORK}/setup-ipv6.log")" "1 1" "prepare_environment.sh refuses an IPv6 address as the database host"
# answers that would break the quoting of .env or add lines to it: refused, no .env
# (refused <id> <answer> <message>)
refused() {
  local log="${WORK}/setup-refused-$1.log"
  rm -f "${SETUP}/.env"
  prepare "${log}" "$1=$2"
  check "$? $(grep -c "${3}" "${log}") [$(ls "${SETUP}/.env" 2> /dev/null)]" "1 1 []" "prepare_environment.sh refuses ${2} (${3})"
}
refused smtp_password "\"it's\"" "cannot contain a single quote"
refused fxa_signups "alice@example.org;rm" "not a list of emails and domains"
refused admin_users 'admin@example.org$(id)' "not a list of emails and domains"
refused admin_url "admin.example.org/x" "only https://host or https://host:port, not 'admin.example.org/x'"
refused sync_url "https://sync.example.org/sync" "only https://host or https://host:port"
refused sync_max_users ten "max users must be a number"
refused sync_db sqlite "one of mariadb, mysql, postgres, not 'sqlite'"
# answers about your own server that end up unquoted in database-setup.sql (run as
# root) and in the database URLs: refused, no .env, no SQL
# (refused_external <id> <answer> <message>)
refused_external() {
  local log="${WORK}/setup-refused-external-$1.log"
  rm -f "${SETUP}/.env" "${SETUP}"/database-setup*.sql
  prepare "${log}" "${external_answers[@]}" "$1=$2"
  check "$? $(grep -c "${3}" "${log}") [$(ls "${SETUP}/.env" "${SETUP}"/database-setup*.sql 2> /dev/null)]" "1 1 []" "prepare_environment.sh refuses '${2}' for ${1} (${3})"
}
refused_external sync_tokenserver_db_name "tokenserver;drop" "not a valid database or user name"
refused_external sync_storage_db_user "Sync-User" "not a valid database or user name"
refused_external sync_storage_db_name "tokenserver" "need two databases"
refused_external sync_db_port "33o6" "not a port"
# the admin UI's names (db/db-setup.sh tells its problems apart by them): never Sync's or the accounts'
refused_external sync_tokenserver_db_user "ffs_admin_sync" "admin UI's own users or database"
refused_external sync_tokenserver_db_name "ffs_admin" "admin UI's own users or database"
refused_external fxa_db_user "ffs_admin_ui" "admin UI's own users or database"
refused_external sync_db_host "" "database host is required"
# the accounts on MariaDB
rm -f "${SETUP}/.env"
prepare "${WORK}/setup-external-mariadb.log" "${external_answers[@]}" fxa_db=mariadb
check "$?" 0 "prepare_environment.sh with your own MariaDB server for the accounts"
check "$(grep -c "'fxa'@'%' IDENTIFIED VIA mysql_native_password USING PASSWORD('$(env_value FXA_MYSQL_PASSWORD)')" "${SETUP}/database-setup-fxa.sql") $(grep -c 'mariadb -h db.example.org -P 3307 -u root -p < database-setup-fxa.sql' "${WORK}/setup-external-mariadb.log")" \
  "2 1" "database-setup-fxa.sql for MariaDB"
# the stack applies the SQL itself (docs/databases.md#let-the-stack-apply-them), for Sync (the
# account's name by default, a new password) and for the accounts (a name given)
rm -f "${SETUP}/.env" "${SETUP}"/database-setup*.sql "${SETUP}"/database-bootstrap*.sql
prepare "${WORK}/setup-bootstrap.log" "${external_answers[@]}" sync_db_bootstrap=yes fxa_db_bootstrap=yes fxa_db_bootstrap_user=fxa_boot
check "$?" 0 "prepare_environment.sh with your own servers, the stack applying their SQL"
check "$(env_value SYNC_DB_BOOTSTRAP_USER) $(env_value SYNC_DB_BOOTSTRAP_PASSWORD | grep -cE '^[A-Za-z0-9]{32}$') $(env_value FXA_DB_BOOTSTRAP_USER) $(env_value FXA_DB_BOOTSTRAP_PASSWORD | grep -cE '^[A-Za-z0-9]{32}$')" \
  "ffs_sync_bootstrap 1 fxa_boot 1" "the bootstrap accounts (Sync's of the default name) and their generated passwords in .env"
check "$(stat -c %a "${SETUP}/database-bootstrap.sql") $(grep -c '@[A-Z_]*@' "${SETUP}/database-bootstrap.sql") $(grep -c "^GRANT ALL PRIVILEGES ON \`[a-z\\_]*\`\.\* TO 'ffs_sync_bootstrap'@'%' WITH GRANT OPTION;$" "${SETUP}/database-bootstrap.sql") $(grep -c "IDENTIFIED BY '$(env_value FXA_DB_BOOTSTRAP_PASSWORD)'" "${SETUP}/database-bootstrap-fxa.sql")" \
  "600 0 3 2" "database-bootstrap.sql (the Sync databases of .env) and database-bootstrap-fxa.sql, for this user only"
check "$(grep -c 'mysql -h db.example.org -P 3306 -u root -p < database-bootstrap.sql' "${WORK}/setup-bootstrap.log") $(grep -c 'mysql -h db.example.org -P 3307 -u root -p < database-bootstrap-fxa.sql' "${WORK}/setup-bootstrap.log") $(grep -c 'then the stack applies database-setup' "${WORK}/setup-bootstrap.log")" \
  "1 1 2" "prepare_environment.sh says to create the accounts once, then the stack applies the SQL"
check "$(setup_compose config | sed -n '/^  db-bootstrap:/,/^  [a-z]/p' | grep -cE '^ +SYNC_DB_BOOTSTRAP_USER: ffs_sync_bootstrap$') $(setup_compose config | sed -n '/^  fxa-db-bootstrap:/,/^  [a-z]/p' | grep -cE '^ +FXA_DB_BOOTSTRAP_USER: fxa_boot$')" \
  "1 1" "db-bootstrap and fxa-db-bootstrap get their accounts"
# one bootstrap name for both: on two servers (3306, 3307) two accounts, fine; on one server refused
rm -f "${SETUP}/.env" "${SETUP}"/database-setup*.sql "${SETUP}"/database-bootstrap*.sql
prepare "${WORK}/setup-bootstrap-same-name.log" "${external_answers[@]}" sync_db_bootstrap=yes fxa_db_bootstrap=yes fxa_db_bootstrap_user=ffs_sync_bootstrap
check "$? $(env_value SYNC_DB_BOOTSTRAP_USER) $(env_value FXA_DB_BOOTSTRAP_USER)" "0 ffs_sync_bootstrap ffs_sync_bootstrap" \
  "prepare_environment.sh: the same bootstrap name for Sync and the accounts on two servers"
rm -f "${SETUP}/.env" "${SETUP}"/database-setup*.sql "${SETUP}"/database-bootstrap*.sql
prepare "${WORK}/setup-bootstrap-same-server.log" "${external_answers[@]}" fxa_db_port=3306 sync_db_bootstrap=yes fxa_db_bootstrap=yes fxa_db_bootstrap_user=ffs_sync_bootstrap
check "$? $(grep -c "is Sync's bootstrap account already, on the same server" "${WORK}/setup-bootstrap-same-server.log") [$(ls "${SETUP}/.env" 2> /dev/null)]" "1 1 []" \
  "prepare_environment.sh: the same bootstrap name for Sync and the accounts on one server refused"
rm -f "${SETUP}"/database-bootstrap*.sql
# Sync on your own PostgreSQL server (host, port, database, user), the accounts built in
rm -f "${SETUP}/.env" "${SETUP}"/database-setup*.sql
prepare "${WORK}/setup-external-postgres.log" sync_db=postgres sync_db_own=yes sync_db_host=db.example.org
check "$?" 0 "prepare_environment.sh with your own PostgreSQL server"
check "$(env_value SYNC_DB_CONTAINERS) $(env_value SYNC_POSTGRES_HOST):$(env_value SYNC_POSTGRES_PORT) $(env_value SYNC_POSTGRES_NAME) $(env_value SYNC_POSTGRES_USER) $(env_value FXA_DB_CONTAINERS)" \
  "0 db.example.org:5432 syncserver syncserver 1" "Sync on your own PostgreSQL server in .env"
check "$(stat -c %a "${SETUP}/database-setup.sql" 2> /dev/null) $(grep -c '@[A-Z_]*@' "${SETUP}/database-setup.sql") $(grep -c "ROLE syncserver .*PASSWORD '$(env_value SYNC_POSTGRES_PASSWORD)'" "${SETUP}/database-setup.sql") [$(ls "${SETUP}/database-setup-fxa.sql" 2> /dev/null)]" \
  "600 0 1 []" "database-setup.sql for PostgreSQL with the generated password (set again at every run), none for the built-in accounts"
check "$(grep -c "ROLE ffs_admin_\(ui\|sync\) .*PASSWORD '$(env_value ADMIN_DB_PASSWORD)'" "${SETUP}/database-setup.sql") $(grep -cE "^(SELECT 'CREATE DATABASE ffs_admin OWNER ffs_admin_ui TEMPLATE template0 ALLOW_CONNECTIONS false' WHERE NOT EXISTS |(REVOKE ALL ON DATABASE ffs_admin FROM PUBLIC|ALTER DATABASE ffs_admin ALLOW_CONNECTIONS true|REVOKE CREATE ON SCHEMA public FROM PUBLIC);$)" "${SETUP}/database-setup.sql")" \
  "2 4" "database-setup.sql for PostgreSQL with the admin UI's roles and its own database, from template0 (created when missing)"
check "$(grep -c 'psql -h db.example.org -p 5432 -U postgres -f database-setup.sql' "${WORK}/setup-external-postgres.log")" 1 "prepare_environment.sh says how to run the SQL (PostgreSQL)"
check "$(setup_compose config | sed -n '/^  postgres_db:/,/^  [a-z]/p' | grep -cE '^ +replicas: 0$') $(setup_compose config | sed -n '/^  syncstorage:/,/^  [a-z]/p' | grep -cE '^ +SYNC_(SYNCSTORAGE|TOKENSERVER)__DATABASE_URL: postgres(ql)?://syncserver:[A-Za-z0-9]+@db\.example\.org:5432/syncserver$')" \
  "1 2" "no postgres_db container, the Sync server connects to your server"
rm -f "${SETUP}/.env" "${SETUP}"/database-setup*.sql
prepare "${WORK}/setup-mariadb.log" fxa_db=mariadb
check "$?" 0 "prepare_environment.sh with the accounts on MariaDB"
check "$(env_value FXA_DB) $(grep -cx "COMPOSE_FILE=compose/sync.yml:compose/sync-mariadb.yml:compose/fxa.yml:compose/fxa-mariadb.yml${PODMAN_FILE}" "${SETUP}/.env")" "mariadb 1" "MariaDB for the accounts in .env"
check "$(env_value FXA_MARIADB_IMAGE) $(setup_compose config | sed -n '/^  fxa-db:/,/^  [a-z]/p' | grep -cE '^ +(image: mariadb:lts|source: fxa-db-mariadb|- mariadbd)$')" "mariadb:lts 3" "fxa-db on MariaDB lts for a new install, in its own volume"
check "$(setup_compose --profile backup config | sed -n '/^  backup-fxa:/,/^  [a-z]/p' | grep -cE '^ +image: mariadb:lts$')" 1 "the backups of the accounts with the same MariaDB"
# an install from before FXA_MARIADB_IMAGE (MariaDB 11): the new files alone move it to lts
# (docs/upgrading.md#the-database-majors-of-an-install-from-before says so), run again it is pinned to 11 and stays there
sed -i '/^FXA_MARIADB_IMAGE=/d' "${SETUP}/.env"
check "$(setup_compose --profile backup config | awk '/^  [a-z]/ { on = ($1 == "fxa-db:" || $1 == "backup-fxa:") } on' | grep -cE '^ +image: mariadb:lts$')" 2 "without FXA_MARIADB_IMAGE: fxa-db and its backups on MariaDB lts"
prepare "${WORK}/setup-mariadb-again.log" fxa_db=mariadb
check "$? $(env_value FXA_MARIADB_IMAGE) $(grep -c 'stays on MariaDB 11\.' "${WORK}/setup-mariadb-again.log")" "0 mariadb:11 1" "prepare_environment.sh again on an install on MariaDB 11 keeps it there"
check "$(setup_compose config | sed -n '/^  fxa-db:/,/^  [a-z]/p' | grep -cE '^ +image: mariadb:11$')" 1 "fxa-db on MariaDB 11 after running it again"
prepare "${WORK}/setup-mariadb-again2.log" fxa_db=mariadb
check "$? $(env_value FXA_MARIADB_IMAGE) $(grep -c 'stays on MariaDB 11\.' "${WORK}/setup-mariadb-again2.log")" "0 mariadb:11 0" "and again: FXA_MARIADB_IMAGE kept, nothing to say"
# --upgrade of an install from before
sed -i '/^FXA_MARIADB_IMAGE=/d' "${SETUP}/.env"
(cd "${SETUP}" && ./prepare_environment.sh --upgrade) > "${WORK}/setup-mariadb-upgrade.log" 2>&1
check "$? $(env_value FXA_MARIADB_IMAGE) $(grep -c 'stays on MariaDB 11\.' "${WORK}/setup-mariadb-upgrade.log")" "0 mariadb:11 1" "prepare_environment.sh --upgrade pins MariaDB 11"
# MariaDB lts (12) with Mozilla's images (no mozilla/fxa#21494): a warning; with 11 none
sed -i -e 's|^FXA_IMAGE=.*|FXA_IMAGE=docker.io/mozilla/fxa-mono|' -e 's|^FXA_VERSION=.*|FXA_VERSION=v1.347.3|' "${SETUP}/.env"
(cd "${SETUP}" && ./prepare_environment.sh --upgrade) > "${WORK}/setup-mariadb-mozilla-11.log" 2>&1
check "$? $(grep -c 'mozilla/fxa#21494' "${WORK}/setup-mariadb-mozilla-11.log")" "0 0" "Mozilla's images on MariaDB 11: no warning"
sed -i 's|^FXA_MARIADB_IMAGE=.*|FXA_MARIADB_IMAGE=mariadb:lts|' "${SETUP}/.env"
(cd "${SETUP}" && ./prepare_environment.sh --upgrade) > "${WORK}/setup-mariadb-mozilla-lts.log" 2>&1
check "$? $(grep -c 'WARNING: the accounts on MariaDB lts (FXA_MARIADB_IMAGE=mariadb:lts) need an image with mozilla/fxa#21494' "${WORK}/setup-mariadb-mozilla-lts.log")" "0 1" "Mozilla's images on MariaDB lts: a warning"
# once Mozilla released it (config/fxa/fixed-in, the entry gone from upstream-patches.yml and
# the label): an image of that release or later has it, Mozilla's too; an older one not
# (fixed_in '<pull request> <release>': this checkout's file with that release for it; none: as it is)
fixed_in() {
  if [ -z "${1:-}" ]; then
    cp "${CODE}/config/fxa/fixed-in" "${SETUP}/config/fxa/fixed-in"
  else
    { grep -v "^${1%% *} " "${CODE}/config/fxa/fixed-in"; echo "$1"; } > "${SETUP}/config/fxa/fixed-in"
  fi
}
fixed_in 'mozilla/fxa#21494 v1.347.3'
(cd "${SETUP}" && ./prepare_environment.sh --upgrade) > "${WORK}/setup-mariadb-mozilla-released.log" 2>&1
check "$? $(grep -c 'mozilla/fxa#21494' "${WORK}/setup-mariadb-mozilla-released.log")" "0 0" "released in v1.347.3 (config/fxa/fixed-in): Mozilla's v1.347.3 on MariaDB lts, no warning"
fixed_in 'mozilla/fxa#21494 v1.348.0'
(cd "${SETUP}" && ./prepare_environment.sh --upgrade) > "${WORK}/setup-mariadb-mozilla-later.log" 2>&1
check "$? $(grep -c 'WARNING: the accounts on MariaDB lts (FXA_MARIADB_IMAGE=mariadb:lts) need an image with mozilla/fxa#21494' "${WORK}/setup-mariadb-mozilla-later.log")" "0 1" \
  "released in v1.348.0 (config/fxa/fixed-in): Mozilla's v1.347.3 on MariaDB lts, a warning"
fixed_in
rm -f "${SETUP}/.env" "${SETUP}"/.env.before-upgrade-* "${SETUP}"/.env.before-setup-*
# the accounts on MySQL, an install from before FXA_MYSQL_IMAGE (mysql:8 with mysql_native_password):
# run again, or --upgrade, it stays there, whatever the accounts image
prepare "${WORK}/setup-fxa-mysql.log"
check "$? $(env_value FXA_MYSQL_IMAGE) [$(env_value FXA_MYSQL_ARGS)]" "0 ${SETUP_MYSQL}" "prepare_environment.sh: the accounts on MySQL"
check "$(setup_compose --profile backup config | awk '/^  [a-z]/ { on = ($1 == "fxa-db:" || $1 == "backup-fxa:") } on' | grep -cE "^ +image: ${SETUP_MYSQL_IMAGE}$") $(setup_compose config | sed -n '/^  fxa-db:/,/^  [a-z]/p' | grep -cE "^ +(- --event-scheduler=ON|FFS_MYSQL_IMAGE: ${SETUP_MYSQL_IMAGE}|- /ffs-db/keep-major.sh)$")" \
  "2 3" "fxa-db and its backups on ${SETUP_MYSQL_IMAGE}, the image chosen"
check "$(setup_compose config | sed -n '/^  fxa-db:/,/^  [a-z]/p' | grep -cE '^ +- --(mysql-native-password=ON|authentication-policy=mysql_native_password)$')" "$([ -n "${SETUP_MYSQL2}" ] && echo 0 || echo 2)" \
  "FXA_MYSQL_ARGS: fxa-db's options, $([ -n "${SETUP_MYSQL2}" ] && echo none || echo mysql_native_password)"
sed -i -e '/^FXA_MYSQL_IMAGE=/d' -e '/^FXA_MYSQL_ARGS=/d' "${SETUP}/.env"
prepare "${WORK}/setup-fxa-mysql-again.log"
check "$? $(env_value FXA_MYSQL_IMAGE) [$(env_value FXA_MYSQL_ARGS)] $(grep -c 'of this install stays on MySQL 8 with mysql_native_password' "${WORK}/setup-fxa-mysql-again.log")" "0 mysql:8 [${NATIVE_ARGS}] 1" \
  "prepare_environment.sh again on an install with the accounts on MySQL 8 keeps it there, with mysql_native_password"
check "$(setup_compose config | sed -n '/^  fxa-db:/,/^  [a-z]/p' | grep -cE '^ +(image: mysql:8|- --mysql-native-password=ON|- --authentication-policy=mysql_native_password)$')" 3 "fxa-db on MySQL 8 with mysql_native_password after running it again"
sed -i -e '/^FXA_MYSQL_IMAGE=/d' -e '/^FXA_MYSQL_ARGS=/d' "${SETUP}/.env"
(cd "${SETUP}" && ./prepare_environment.sh --upgrade) > "${WORK}/setup-fxa-mysql-upgrade.log" 2>&1
check "$? $(env_value FXA_MYSQL_IMAGE) [$(env_value FXA_MYSQL_ARGS)] $(grep -c 'stays on MySQL 8 with mysql_native_password' "${WORK}/setup-fxa-mysql-upgrade.log") $(grep -c 'docs/upgrading.md#mysql-8-to-9' "${WORK}/setup-fxa-mysql-upgrade.log")" \
  "0 mysql:8 [${NATIVE_ARGS}] 1 $([ -n "${SETUP_MYSQL2}" ] && echo 2 || echo 1)" "prepare_environment.sh --upgrade pins the accounts on MySQL 8 with mysql_native_password$([ -n "${SETUP_MYSQL2}" ] && echo ", says the image can move to lts")"
check "$(setup_compose config | sed -n '/^  fxa-db:/,/^  [a-z]/p' | grep -cE '^ +(image: mysql:8|- --mysql-native-password=ON|- --authentication-policy=mysql_native_password)$')" 3 "fxa-db on MySQL 8 with mysql_native_password after --upgrade"
# MySQL lts with Mozilla's images (no mozilla/fxa#21709): a warning; the options on lts: another
sed -i -e 's|^FXA_IMAGE=.*|FXA_IMAGE=docker.io/mozilla/fxa-mono|' -e 's|^FXA_VERSION=.*|FXA_VERSION=v1.347.3|' -e 's|^FXA_MYSQL_IMAGE=.*|FXA_MYSQL_IMAGE=mysql:lts|' -e '/^FXA_MYSQL_ARGS=/d' "${SETUP}/.env"
(cd "${SETUP}" && ./prepare_environment.sh --upgrade) > "${WORK}/setup-fxa-mysql-mozilla.log" 2>&1
check "$? $(grep -c 'WARNING: the accounts on MySQL lts (FXA_MYSQL_IMAGE=mysql:lts) need an image' "${WORK}/setup-fxa-mysql-mozilla.log")" "0 1" "Mozilla's images on MySQL lts: a warning"
fixed_in 'mozilla/fxa#21709 v1.347.0'
(cd "${SETUP}" && ./prepare_environment.sh --upgrade) > "${WORK}/setup-fxa-mysql-mozilla-released.log" 2>&1
check "$? $(grep -c 'mozilla/fxa#21709' "${WORK}/setup-fxa-mysql-mozilla-released.log")" "0 0" "released in v1.347.0 (config/fxa/fixed-in): Mozilla's v1.347.3 on MySQL lts, no warning"
fixed_in
# this checkout's config/fxa/fixed-in: mozilla/fxa#21709 in v1.350.0, Mozilla's v1.350.0 on MySQL lts
sed -i 's|^FXA_VERSION=.*|FXA_VERSION=v1.350.0|' "${SETUP}/.env"
(cd "${SETUP}" && ./prepare_environment.sh --upgrade) > "${WORK}/setup-fxa-mysql-mozilla-v1350.log" 2>&1
check "$? $(grep -c 'mozilla/fxa#21709' "${WORK}/setup-fxa-mysql-mozilla-v1350.log")" "0 0" "Mozilla's v1.350.0 on MySQL lts (config/fxa/fixed-in): no warning"
sed -i 's|^FXA_VERSION=.*|FXA_VERSION=v1.347.3|' "${SETUP}/.env"
printf 'FXA_MYSQL_ARGS=%s\n' "${NATIVE_ARGS}" >> "${SETUP}/.env"
(cd "${SETUP}" && ./prepare_environment.sh --upgrade) > "${WORK}/setup-fxa-mysql-lts-args.log" 2>&1
check "$? $(grep -c 'WARNING: FXA_MYSQL_ARGS has --mysql-native-password=ON, which MySQL lts' "${WORK}/setup-fxa-mysql-lts-args.log")" "0 1" "mysql_native_password options on MySQL lts: a warning"
rm -f "${SETUP}/.env" "${SETUP}"/.env.before-upgrade-* "${SETUP}"/.env.before-setup-*
# a new setup over the MySQL volume of an earlier install (its .env gone): kept on 8, native
volume="$(basename "${SETUP}" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9_-')_fxa-db"
docker volume create "${volume}" > /dev/null
prepare "${WORK}/setup-fxa-mysql-volume.log"
check "$? $(env_value FXA_MYSQL_IMAGE) [$(env_value FXA_MYSQL_ARGS)] $(grep -c "found the accounts database$" "${WORK}/setup-fxa-mysql-volume.log") $(grep -c "earlier install (docker volume ${volume})" "${WORK}/setup-fxa-mysql-volume.log")" \
  "0 mysql:8 [${NATIVE_ARGS}] 1 1" "prepare_environment.sh keeps MySQL 8 with mysql_native_password for the volume of an earlier install"
# the same volume already on MySQL 9 (its mysql_upgrade_history): lts, no way back to 8
docker run --rm -v "${volume}:/v" --entrypoint sh mysql:lts -c 'mkdir -p /v/mysql && echo "{\"file_format\":\"1\",\"upgrade_history\":[{\"version\":\"8.4.11\"},{\"version\":\"9.7.2\"}]}" > /v/mysql_upgrade_history'
rm -f "${SETUP}/.env"
prepare "${WORK}/setup-fxa-mysql9-volume.log"
check "$? $(env_value FXA_MYSQL_IMAGE) [$(env_value FXA_MYSQL_ARGS)] $(grep -c "(docker volume ${volume}), on\$" "${WORK}/setup-fxa-mysql9-volume.log") $(grep -c 'MySQL 9 already: it stays on lts' "${WORK}/setup-fxa-mysql9-volume.log")" \
  "0 mysql:lts [] 1 1" "prepare_environment.sh keeps a volume of an earlier install already on MySQL 9 on lts"
# keep-major.sh: that data under mysql:8 without FXA_MYSQL_IMAGE would be a downgrade, under lts
# fine; MariaDB 11 data under mariadb:lts (12) without the setting: refused, and said
docker run --rm -v "${volume}:/var/lib/mysql" -v "${CODE}/db/mysql/keep-major.sh:/k.sh:ro" -e FFS_MYSQL_SETTING=FXA_MYSQL_IMAGE \
  --entrypoint sh mysql:lts /k.sh true > /dev/null 2>&1
check "$?" 0 "keep-major.sh lets MySQL 9 start on MySQL 9 data"
docker volume rm "${volume}" > /dev/null
docker volume create ffs-e2e-keep-major${SLOT_SUFFIX} > /dev/null
docker run --rm -v "ffs-e2e-keep-major${SLOT_SUFFIX}:/v" --entrypoint sh mariadb:lts -c 'mkdir -p /v/mysql && echo 11.8.9-MariaDB > /v/mariadb_upgrade_info'
keep=$(docker run --rm -v "ffs-e2e-keep-major${SLOT_SUFFIX}:/var/lib/mysql" -v "${CODE}/db/mysql/keep-major.sh:/k.sh:ro" -e FFS_MYSQL_SETTING=SYNC_MARIADB_IMAGE \
  --entrypoint sh mariadb:lts /k.sh true 2>&1)
check "$? $(grep -c 'keep-major.sh: this database is MariaDB 11, the image is MariaDB [0-9]* (SYNC_MARIADB_IMAGE is not set' <<< "${keep}") $(grep -c 'SYNC_MARIADB_IMAGE=mariadb:11 in .env' <<< "${keep}")" \
  "1 1 1" "keep-major.sh refuses MariaDB 11 data on mariadb:lts without SYNC_MARIADB_IMAGE, says what to set"
docker run --rm -v "ffs-e2e-keep-major${SLOT_SUFFIX}:/var/lib/mysql" -v "${CODE}/db/mysql/keep-major.sh:/k.sh:ro" -e FFS_MYSQL_IMAGE=mariadb:lts \
  --entrypoint sh mariadb:lts /k.sh true > /dev/null 2>&1
check "$?" 0 "keep-major.sh lets a chosen image (SYNC_MARIADB_IMAGE set) start"
docker volume rm "ffs-e2e-keep-major${SLOT_SUFFIX}" > /dev/null
# PostgreSQL: a new setup over the volume of an earlier install (its .env gone) is pinned to the
# major of its data; db/postgres/keep-major.sh refuses that data on latest without the setting
pg_volume="$(basename "${SETUP}" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9_-')_postgres-db"
docker volume create "${pg_volume}" > /dev/null
docker run --rm -v "${pg_volume}:/v" --entrypoint sh postgres:latest -c 'mkdir -p /v/17/docker && echo 17 > /v/17/docker/PG_VERSION'
rm -f "${SETUP}/.env"
prepare "${WORK}/setup-postgres-volume.log" sync_db=postgres
check "$? $(env_value SYNC_POSTGRES_IMAGE) $(grep -c "found the Sync database of an earlier install (docker volume ${pg_volume})" "${WORK}/setup-postgres-volume.log")" \
  "0 postgres:17 1" "prepare_environment.sh pins PostgreSQL to the major of the volume of an earlier install (17)"
keep=$(docker run --rm -v "${pg_volume}:/var/lib/postgresql" -v "${CODE}/db/postgres/keep-major.sh:/k.sh:ro" \
  --entrypoint sh postgres:latest /k.sh true 2>&1)
check "$? $(grep -c 'keep-major.sh: this database is PostgreSQL 17 (/var/lib/postgresql/17/docker), the image is PostgreSQL' <<< "${keep}") $(grep -c 'Set SYNC_POSTGRES_IMAGE to the major of the data, postgres:17' <<< "${keep}")" \
  "1 1 1" "db/postgres/keep-major.sh refuses PostgreSQL 17 data on latest, says what to set"
docker volume rm "${pg_volume}" > /dev/null
rm -f "${SETUP}/.env"
# a new setup over the MariaDB volume of an earlier install (its .env gone): kept on 11
volume="$(basename "${SETUP}" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9_-')_fxa-db-mariadb"
docker volume create "${volume}" > /dev/null
prepare "${WORK}/setup-mariadb-volume.log" fxa_db=mariadb
check "$? $(env_value FXA_MARIADB_IMAGE) $(grep -c "found the accounts database of an earlier install (docker volume ${volume})" "${WORK}/setup-mariadb-volume.log")" "0 mariadb:11 1" \
  "prepare_environment.sh keeps MariaDB 11 for the volume of an earlier install"
docker volume rm "${volume}" > /dev/null
rm -f "${SETUP}/.env"
prepare "${WORK}/setup-fxa-db-wrong.log" fxa_db=postgres
check "$? $(grep -c "ERROR: one of mysql, mariadb, not 'postgres'" "${WORK}/setup-fxa-db-wrong.log")" "1 1" "prepare_environment.sh refuses another accounts database"
fi

echo "== ${PROJECT}: syncstorage ${REPOSITORY} ${TAG}, mozilla/fxa-mono ${FXA_VERSION}, accounts on ${FXA_DB}, behind ${TEST_PROXY}"
rm -rf "${FFS_PROXY_DIR}"
render_test_proxy
rc=$?
# (what each proxy reads)
case "${TEST_PROXY}" in
  caddy) proxy_files="Caddyfile.bundled Caddyfile.network caddy.d" ;;
  nginx) proxy_files="nginx-network.conf letsencrypt test-ca" ;;
  traefik) proxy_files="traefik-compose.yml traefik-test test-ca" ;;
esac
check "${rc} $(for f in nginx.conf Caddyfile traefik.yml README.md ${proxy_files}; do [ -e "${FFS_PROXY_DIR}/${f}" ] || printf '%s ' "${f}"; done)" "0 " \
  "the configuration of the reverse proxy for this .env, as prepare_environment.sh writes it (${TEST_PROXY})" || exit 1
# (the network of your Traefik, which the public containers join)
[ "${TEST_PROXY}" = traefik ] && { docker network inspect "${TRAEFIK_NETWORK}" > /dev/null 2>&1 || docker network create "${TRAEFIK_NETWORK}" > /dev/null; }
if [ -z "${ADMIN_GIVEN}" ]; then
  # (one build of the tag at a time: the other tests build it too)
  COMPOSE_BAKE=false one_at_a_time admin-build docker compose -p ffs-admin-build -f "${TESTS}/compose/admin-build.yml" build -q || { echo "FAIL: admin UI image built from admin/"; exit 1; }
fi
[ -n "${SKIP_PULL:-}" ] || dc pull -q || exit 1
# left by an earlier run with KEEP=1: a fresh stack, not its volumes or database server
dc down -v --remove-orphans > /dev/null 2>&1
docker rm -f "${EXTDB}" > /dev/null 2>&1
docker network rm "${EXTDB}" > /dev/null 2>&1
if [ "${FFS_ACCESS}" = mtls ]; then
  echo "== client certificates of a test CA (CLIENT_CERT=1): the accounts pages and the admin UI ask for one"
  client_certs || { echo "FAIL: client certificates made"; exit 1; }
fi
if [ "${FXA_DB_CONTAINERS:-1}" = 0 ]; then
  echo "== external database server ${EXTDB} (${EXTDB_IMAGE}) for $([ "${SYNC_DB_CONTAINERS:-1}" = 0 ] && echo "Sync and ")the accounts"
  docker network create "${EXTDB}" > /dev/null
  # as docs/databases.md#server-requirements says: binary logging with the trigger and function of the sign-up policy
  # and of SYNC_MAX_USERS (and mysql_native_password=ON for an image without mozilla/fxa#21709)
  docker run -d --rm --name "${EXTDB}" --network "${EXTDB}" --tmpfs /var/lib/mysql -e MYSQL_ROOT_PASSWORD="${EXTDB_ROOT}" \
    "${EXTDB_IMAGE}" "${EXTDB_ARGS[@]}" > /dev/null
  extdb_admin() { docker exec -i -e MYSQL_PWD="${EXTDB_ROOT}" "${EXTDB}" "${DB_CLIENT}" -uroot -h 127.0.0.1 --protocol=tcp -sN "$@"; }
  for _ in $(seq 1 90); do extdb_admin -e 'SELECT 1' < /dev/null > /dev/null 2>&1 && break; sleep 2; done
  # one user for both: as docs/reference/database-users.md#the-accounts says, without the policy user's own lines
  if [ -z "${FXA_MYSQL_POLICY_USER}" ]; then
    fxa_policy_lines() { grep -v "^[A-Z ]* USER [A-Z ]*'@FXA_POLICY_USER@'" | sed "s|@FXA_POLICY_USER@|@FXA_USER@|g"; }
  else
    fxa_policy_lines() { cat; }
  fi
  # with mysql_native_password: the "-- native:" lines instead of the ones after them, as
  # prepare_environment.sh writes them for an accounts image without mozilla/fxa#21709
  if [ "${EXTDB_ARGS[0]}" = --mysql-native-password=ON ]; then
    fxa_template() { sed -e "/^-- native: /{s/^-- native: //;n;d;}" "$1" | fxa_policy_lines; }
  else
    fxa_template() { fxa_policy_lines < "$1"; }
  fi
  { [ "${SYNC_DB_CONTAINERS:-1}" = 0 ] && sed -e "s|@SYNC_TOKENSERVER_DATABASE@|${SYNC_TOKENSERVER_DB_NAME}|g" -e "s|@SYNC_TOKENSERVER_USER@|${SYNC_TOKENSERVER_DB_USER}|g" \
        -e "s|@SYNC_TOKENSERVER_PASSWORD@|${SYNC_TOKENSERVER_DB_PASSWORD}|g" -e "s|@SYNC_STORAGE_DATABASE@|${SYNC_STORAGE_DB_NAME}|g" \
        -e "s|@SYNC_STORAGE_USER@|${SYNC_STORAGE_DB_USER}|g" -e "s|@SYNC_STORAGE_PASSWORD@|${SYNC_STORAGE_DB_PASSWORD}|g" \
        -e "s|@ADMIN_DATABASE@|${ADMIN_DB_NAME}|g" -e "s|@ADMIN_USER@|${ADMIN_DB_USER}|g" -e "s|@ADMIN_SYNC_USER@|${ADMIN_DB_SYNC_USER}|g" -e "s|@ADMIN_PASSWORD@|${ADMIN_DB_PASSWORD}|g" \
        "${CODE}"/db/mysql/setup/sync/*.sql
    fxa_template <(cat "${CODE}"/db/mysql/setup/fxa-"${FXA_DB}"/*.sql) | sed -e "s|@FXA_USER@|${FXA_MYSQL_USER}|g" -e "s|@FXA_PASSWORD@|${FXA_MYSQL_PASSWORD}|g" \
        -e "s|@FXA_POLICY_USER@|${FXA_MYSQL_POLICY_USER}|g" -e "s|@FXA_POLICY_PASSWORD@|${FXA_MYSQL_POLICY_PASSWORD}|g" \
        -e "s|@FXA_ADMIN_PASSWORD@|${FXA_ADMIN_DB_PASSWORD}|g"; } > "${WORK}/database-setup.sql"
  check "$(grep -c '@[A-Z_]*@' "${WORK}/database-setup.sql")" 0 "external database: SQL templates filled in"
  if [ -n "${DB_BOOTSTRAP:-}" ]; then
    # only the accounts of docs/databases.md#the-bootstrap-account: the stack does the rest (their
    # "-- MySQL: " lines on MySQL)
    mysql_only=$([ "${FXA_DB}" = mysql ] && echo 's/^-- MySQL: //')
    { [ "${SYNC_DB_CONTAINERS:-1}" = 0 ] && sed -e "s|@BOOTSTRAP_USER@|${SYNC_DB_BOOTSTRAP_USER}|g" -e "s|@BOOTSTRAP_PASSWORD@|${SYNC_DB_BOOTSTRAP_PASSWORD}|g" \
          -e "s|@SYNC_TOKENSERVER_DATABASE@|${SYNC_TOKENSERVER_DB_NAME}|g" -e "s|@SYNC_STORAGE_DATABASE@|${SYNC_STORAGE_DB_NAME}|g" \
          -e "s|@ADMIN_DATABASE@|${ADMIN_DB_NAME}|g" -e "${mysql_only}" "${CODE}"/db/mysql/setup/sync-bootstrap/*.sql
      sed -e "s|@BOOTSTRAP_USER@|${FXA_DB_BOOTSTRAP_USER}|g" -e "s|@BOOTSTRAP_PASSWORD@|${FXA_DB_BOOTSTRAP_PASSWORD}|g" -e "${mysql_only}" "${CODE}"/db/mysql/setup/fxa-bootstrap/*.sql; } \
      > "${WORK}/database-bootstrap.sql"
    check "$(grep -c '@[A-Z_]*@' "${WORK}/database-bootstrap.sql")" 0 "the bootstrap accounts' SQL filled in"
    extdb_admin < "${WORK}/database-bootstrap.sql"
    check "$?" 0 "external database server with only the bootstrap accounts of db/mysql/setup/sync-bootstrap and fxa-bootstrap"
  else
    extdb_admin < "${WORK}/database-setup.sql"
    check "$?" 0 "external database server with the users of db/mysql/"
  fi
fi
# admin_overview: the overview of the admin UI on ADMIN_EXPORT_PORT, signed in with the
# password (the Secure cookie, which curl keeps for localhost); empty while it does not answer
admin_port=$(grep '^ADMIN_EXPORT_PORT=' "${ENV_FILE}" | cut -d= -f2 | sed 's/.*://')
admin_jar=${WORK}/admin-cookies
admin_overview() {
  local page
  page=$(curl -s -m 10 -b "${admin_jar}" "http://localhost:${admin_port}/")
  if ! grep -q 'Sign out' <<< "${page}"; then
    curl -s -m 10 -o /dev/null -c "${admin_jar}" --data-urlencode "password=$(grep '^ADMIN_PASSWORD=' "${ENV_FILE}" | cut -d= -f2)" "http://localhost:${admin_port}/login"
    page=$(curl -s -m 10 -b "${admin_jar}" "http://localhost:${admin_port}/")
    grep -q 'Sign out' <<< "${page}" || return 0
  fi
  echo "${page}"
}
dc up -d > "${WORK}/up.log" 2>&1 || { echo "FAIL: compose up"; grep -iE "error|fail" "${WORK}/up.log" | tail -10; }
echo "== waiting for FxA (slow under emulation), the admin UI's overview meanwhile"
# right after docker compose up -d of the whole stack the admin UI starts before the Sync server
# and the accounts: what has not answered yet is "waiting" (compose: it cannot see the
# containers), never "down" (docs/admin/monitoring.md#startup-grace)
start_pending=no start_down="" start_down_rows=""
for _ in $(seq 1 600); do
  [ "$(state fxa-content Health.Status)" = healthy ] && [ "$(state syncstorage Health.Status)" = healthy ] && break
  [ "$(state fxa-migrations ExitCode)" != "" ] && [ "$(state fxa-migrations ExitCode)" != 0 ] && break
  crashing=""
  for s in fxa-auth fxa-content fxa-profile; do [ "$(state "${s}" RestartCount || echo 0)" -ge 3 ] 2> /dev/null && crashing="${s}"; done
  [ -n "${crashing}" ] && { echo "${crashing} keeps restarting"; break; }
  overview=$(admin_overview)
  grep -qE '<span class="pill">(waiting|starting)</span>' <<< "${overview}" && start_pending=yes
  start_down+=$(grep -oE '[A-Z][A-Za-z ]+( \([A-Z_]+\))? is down' <<< "${overview}" | sort -u | paste -sd, -)
  start_down_rows+=$(grep -oE '<tr><td>[^<]+</td><td><span class="disabled">down</span>' <<< "${overview}" | sed 's/<[^>]*>/ /g' | paste -sd, -)
  sleep 2
done
check "$(state fxa-migrations ExitCode)" 0 "FxA database migrations"
check "$(state fxa-auth Health.Status)" healthy "FxA auth server healthy"
check "$(state fxa-content Health.Status)" healthy "FxA content server healthy"
check "$(state syncstorage Health.Status)" healthy "syncstorage healthy"
# (waiting seen or not: the admin UI may answer only once the parts are up, the faster runs)
check "${start_down:-none} ${start_down_rows:-none}" "none none" "while the stack started: no part down on the admin UI's overview (waiting seen: ${start_pending})"
echo "== right after the start: all up within 60 s, nothing of the start alerted (startup grace)"
# the checks that go through the Sync server and the accounts waited for them and run as
# soon as they are up: within 60 s of the stack healthy never "is down" for the public
# checks or the sign-in keys, then the public URLs reachable and the keys answering
startup_down="" startup_up=no signed_in=no
for _ in $(seq 1 30); do
  overview=$(admin_overview)
  if [ -z "${overview}" ]; then
    sleep 2
    continue
  fi
  signed_in=yes
  startup_down+=$(grep -oE '(Public [a-z ]+|Sign-in keys \(FXA_OAUTH_SERVER_URL\)) is down|nobody gets a Sync token' <<< "${overview}" | sort -u | paste -sd, -)
  metrics=$(dc exec -T syncstorage curl -s -H 'Authorization: Bearer ffs-test-metrics-token' http://ffs-admin:8080/metrics)
  if [ "$(grep -cE '^ffs_up\{component="(Public (Sync URL|accounts pages|accounts API|profile server)|Sign-in keys \(FXA_OAUTH_SERVER_URL\))"\} 1$' <<< "${metrics}")" = 5 ]; then
    startup_up=yes
    break
  fi
  sleep 2
done
hooks=$(dc exec -T syncstorage curl -s http://notify-sink:8000/_received)
startup_alerts=$(grep -oE '[A-Z][A-Za-z ]+( \([A-Z_]+\))? is down' <<< "${hooks}" | sort -u | paste -sd, -)
check "${signed_in} ${startup_down:-none} ${startup_up} ${startup_alerts:-none}" "yes none yes none" \
  "within 60 s of the stack healthy: no public check or sign-in keys down on the overview, all up, nothing of the start alerted"
echo "== ${TEST_PROXY}: the Sync server's /__error__ answered 404 by the proxy (docs/reverse-proxy.md#the-error-test-route)"
# from the stack's network, by the public host name (the proxy's alias): the Sync server answers
# /__error__ with 500 itself, so a 404 is the proxy's; its other routes still reach it
through_proxy() { dc exec -T syncstorage curl -sk -o /dev/null -w '%{http_code}' "https://sync.fxa.test$1"; }
check "$(through_proxy /__error__) $(through_proxy /__heartbeat__)" "404 200" \
  "/__error__ through ${TEST_PROXY}: 404, /__heartbeat__ reached"
echo "== FXA_SMTP_REQUIRE_TLS: smtp.requireTLS of the auth server's config file (config/fxa/oauth-clients.js)"
# Mailpit takes a password and offers no STARTTLS: the stack has FXA_SMTP_REQUIRE_TLS=false, so
# no smtp.requireTLS in its config file. Then oauth-clients.js again in fxa-auth, aside: empty
# (a user and password over STARTTLS: on), the auth server's config as it reads it with that
# file, and a nodemailer transport of that config (the senders pass requireTLS and ignoreTLS
# to it) against Mailpit: refused at STARTTLS before AUTH (ETLS); without it Mailpit gets AUTH
smtp_probe='const {config} = require("./config"); const s = config.getProperties().smtp;
require("nodemailer").createTransport({host: s.host, port: s.port, secure: s.secure, requireTLS: s.requireTLS, ignoreTLS: s.ignoreTLS, auth: {user: s.user, pass: s.password}})
  .verify().then(() => console.log("SMTP-PROBE", s.requireTLS === true, "sent"), (e) => console.log("SMTP-PROBE", s.requireTLS === true, e.code));'
smtp_tls() {
  dc exec -T -e FXA_SMTP_REQUIRE_TLS="$1" -e SMTP_INSECURE_AUTH="$2" fxa-auth sh -c \
    'node /fxa-config/oauth-clients.js /tmp/ffs-require-tls.json > /dev/null && CONFIG_FILES=/tmp/ffs-require-tls.json node -e "$0"; rm -f /tmp/ffs-require-tls.json' \
    "${smtp_probe}" 2>&1 | sed -n 's/^SMTP-PROBE //p'
}
check "$(dc exec -T fxa-auth printenv FXA_SMTP_REQUIRE_TLS) $(dc exec -T fxa-auth node -e 'console.log(JSON.stringify(require("/fxa-keys/oauth-clients.json").smtp || null))') $(dc logs fxa-auth 2>&1 | grep -c 'SMTP: STARTTLS required')" \
  "false null 0" "FXA_SMTP_REQUIRE_TLS=false: in fxa-auth's environment, no smtp.requireTLS in its config file"
check "$(smtp_tls '' '')|$(smtp_tls true 1)|$(smtp_tls '' 1)|$(smtp_tls false '')" "true ETLS|true ETLS|false sent|false sent" \
  "smtp.requireTLS: on with a password over STARTTLS (empty) or true, the auth server's config has it and a server without STARTTLS gets no AUTH; off with ADMIN_SMTP_INSECURE_AUTH (SMTP_INSECURE_AUTH) or false"
bad_tls=$(dc exec -T -e FXA_SMTP_REQUIRE_TLS=maybe fxa-auth node /fxa-config/oauth-clients.js /tmp/ffs-require-tls.json 2>&1)
check "$? $(grep -c '^FXA_SMTP_REQUIRE_TLS must be 1, true or yes, 0, false or no, or empty' <<< "${bad_tls}")" "1 1" \
  "FXA_SMTP_REQUIRE_TLS=maybe: fxa-auth's start stops with the values it takes"
echo "== a part that crash-loops: down within a minute, never starting or waiting"
# fxa-profile with an entrypoint that exits at once, restarted by Docker: it answered before,
# so it is down at the next round; then as it was, healthy, up again on the overview
printf 'services:\n  fxa-profile:\n    entrypoint: ["sh", "-c", "echo broken on purpose; exit 3"]\n' > "${WORK}/broken-profile.yml"
dc -f "${WORK}/broken-profile.yml" up -d --no-deps fxa-profile > "${WORK}/broken-profile.log" 2>&1
crash_down=no crash_pending=no
for _ in $(seq 1 30); do
  overview=$(admin_overview)
  grep -qE '<td>Profile server</td><td><span class="pill">(starting|waiting)</span>' <<< "${overview}" && crash_pending=yes
  if grep -q 'Profile server is down' <<< "${overview}"; then
    crash_down=yes
    break
  fi
  sleep 2
done
dc up -d --no-deps fxa-profile > "${WORK}/fixed-profile.log" 2>&1
for _ in $(seq 1 90); do [ "$(state fxa-profile Health.Status)" = healthy ] && break; sleep 2; done
crash_back=no
for _ in $(seq 1 30); do
  overview=$(admin_overview)
  grep -q '<td>Profile server</td><td><span class="ok">up</span>' <<< "${overview}" && { crash_back=yes; break; }
  sleep 2
done
check "${crash_down} ${crash_pending} $(state fxa-profile Health.Status) ${crash_back}" "yes no healthy yes" \
  "fxa-profile crash-looping: Profile server down on the overview within 60 s, never starting or waiting; fixed, healthy and up again"
if [ "${FFS_ACCESS}" = authelia ] && [ "${FAILED}" = 0 ]; then
  echo "== SSO=authelia: the admin UI also signs in with Authelia's header, from Caddy's address"
  set_env ADMIN_AUTH_HEADER Remote-Email
  set_env ADMIN_TRUSTED_PROXIES "$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$(dc ps -q caddy)")/32"
  dc up -d ffs-admin > "${WORK}/admin-header.log" 2>&1
  for _ in $(seq 1 60); do [ "$(state ffs-admin Health.Status)" = healthy ] && break; sleep 1; done
  check "$(state ffs-admin Health.Status) $(state authelia Health.Status)" "healthy healthy" "admin UI with ADMIN_AUTH_HEADER (${ADMIN_TRUSTED_PROXIES}), Authelia"
fi
if [ "${TEST_PROXY}" = traefik ] && [ "${FAILED}" = 0 ]; then
  echo "== TEST_PROXY=traefik: the network of the stack's own, the admin UI's trusted header from Traefik's address only"
  # the admin UI signs in with a header (ADMIN_AUTH_HEADER) from Traefik's own address on that
  # network (ADMIN_TRUSTED_PROXIES, /32, as the setup asks); its route drops the header a client
  # sends (proxy/ written again: the label of that middleware)
  traefik_ip=$(docker inspect -f "{{(index .NetworkSettings.Networks \"${TRAEFIK_NETWORK}\").IPAddress}}" "$(dc ps -q traefik)")
  set_env ADMIN_AUTH_HEADER Remote-Email
  set_env ADMIN_TRUSTED_PROXIES "${traefik_ip}/32"
  render_test_proxy && dc up -d ffs-admin > "${WORK}/admin-traefik.log" 2>&1
  for _ in $(seq 1 60); do [ "$(state ffs-admin Health.Status)" = healthy ] && break; sleep 1; done
  sleep 5
  # where a request with a forged header ends: /login (not signed in), or the page of an admin
  sync_image=${IMAGE_REPOSITORY}:${SYNC_IMAGE}-${SYNC_IMAGE_TAG}
  forged() { docker run --rm --network "$1" -v "${PROJECT}_caddy-ca:/caddy-ca:ro" --entrypoint curl "${sync_image}" -s -L --cacert /caddy-ca/root.crt \
    -o /dev/null -w '%{url_effective}' -H 'Remote-Email: admin@example.com' "$2"; }
  # from Traefik itself, over that network (the admin UI's address there: Traefik is on the
  # stack's network too here): the header counts (what the two below are refused)
  admin_ip=$(docker inspect -f "{{(index .NetworkSettings.Networks \"${TRAEFIK_NETWORK}\").IPAddress}}" "$(dc ps -q ffs-admin)")
  from_traefik=$(docker exec "$(dc ps -q traefik)" wget -q -O - --header 'Remote-Email: admin@example.com' "http://${admin_ip}:8080/" 2> /dev/null | grep -q 'Sign out' && echo 1 || echo 0)
  # a client of Traefik: the header dropped by the route
  via_traefik=$(forged "${PROJECT}_default" https://admin.fxa.test/)
  # another container on the network: not Traefik's address
  on_network=$(forged "${TRAEFIK_NETWORK}" http://ffs-admin:8080/)
  check "${from_traefik} ${via_traefik##*/} ${on_network##*/}" "1 login login" \
    "the trusted header from Traefik's address only (${traefik_ip}/32): a client's dropped by its route, another container's on the network refused"
  # (and the other way back, as the other tests expect it)
  set_env ADMIN_AUTH_HEADER ""
  set_env ADMIN_TRUSTED_PROXIES ""
  render_test_proxy && dc up -d ffs-admin > "${WORK}/admin-traefik-back.log" 2>&1
  for _ in $(seq 1 60); do [ "$(state ffs-admin Health.Status)" = healthy ] && break; sleep 1; done
fi
if [ "${FAILED}" != 0 ]; then
  tail -20 "${WORK}/up.log"
  for s in fxa-migrations fxa-auth fxa-content fxa-profile syncstorage; do echo "---- ${s}"; dc logs --tail 25 "${s}" 2>&1; done
  exit 1
fi
else
  echo "== RERUN against the kept stack ${PROJECT} (${ONLY}) ${PYTEST_ARGS}"
fi

if [ -n "${DEMO:-}" ]; then
  echo "== demo: tests/demo_seed.py fxa, a backup run"
  dc run --rm -T --no-deps --user root \
    -v "${TESTS}:/tests:ro" -v "${PROJECT}_caddy-ca:/caddy-ca:ro" -e REQUESTS_CA_BUNDLE=/caddy-ca/root.crt \
    -e FXA_CONTENT_URL -e FXA_AUTH_URL -e FXA_PROFILE_URL -e SYNC_PUBLIC_URL -e MAILPIT_URL=http://mailpit:8025 \
    -e ADMIN_URL=https://admin.fxa.test -e ADMIN_PASSWORD -e FXA_DIRECT_URL=http://fxa-auth:9000 -e ADMIN_FXA_CLIENT_ID \
    -e PYTHONPATH=/app:/app/tools:/tests -e PYTHONDONTWRITEBYTECODE=1 \
    --entrypoint python3 syncstorage /tests/demo_seed.py fxa < /dev/null
  check "$?" 0 "demo seeded"
  dc exec -T backup-fxa sh /ffs-backup/backup.sh now > "${WORK}/backup.log" 2>&1 &&
    dc exec -T backup sh /ffs-backup/backup.sh now >> "${WORK}/backup.log" 2>&1
  check "$?" 0 "a backup of the accounts and of Sync"
  echo "the admin UI: http://${ADMIN_EXPORT_PORT}, its password ADMIN_PASSWORD in ${KEPT_ENV} (tear down: docker compose -p ${PROJECT} down -v)"
  exit "${FAILED}"
fi

# the clients with the Sync scope as fxa-auth registers them (test_fxa_browser.py signs in with
# them); the content server allows the Sync keys to exactly the first registered redirect URI of
# each (Firefox's WebChannel sign-in sends none) and the pair-auth URN kept from Mozilla's
# default, nothing for other scopes
FXA_SYNC_CLIENTS=$(dc exec -T fxa-auth node -e 'console.log(JSON.stringify(require("/fxa-keys/oauth-clients.json").oauthServer.clients
    .filter((c) => (c.allowedScopes || "").split(" ").includes("https://identity.mozilla.com/apps/oldsync"))
    .flatMap((c) => c.redirectUri.split(",").map((uri) => [c.id, uri]))))' < /dev/null)
export FXA_SYNC_CLIENTS
scoped=$(dc exec -T -e FXA_SYNC_CLIENTS fxa-content node - < "${TESTS}/fxa_scoped_keys.js" 2>&1 | tail -1 || true)
check "${scoped%%:*}" ok "the content server's Sync keys: exactly the clients' first registered redirect URIs and the pair-auth URN (${scoped})"

if runs flow; then
echo "== sign-up, OAuth and sync through self-hosted FxA"
# the tokens the accounts did not sign (test_foreign_tokens_are_refused): the opaque one goes
# to FXA_OAUTH_SERVER_URL's /verify, the stack's fxa-auth, which refuses it (400)
refused_verify() { dc logs --no-log-prefix fxa-auth 2>&1 | grep -c '"event":"route./verify.400'; }
verify_before=$(refused_verify)
# whether the accounts image, pulled by now, keeps an uploaded profile picture (test_uploaded_avatar_stays)
FXA_AVATAR_FIX=$(fxa_avatar_fix "${fxa_tested}") || exit 2
export FXA_AVATAR_FIX
echo "accounts image ${fxa_tested}: FXA_AVATAR_FIX=${FXA_AVATAR_FIX} (tests/fxa_fix.sh)"
dc run --rm -T --no-deps --user root \
  -v "${TESTS}:/tests:ro" -v "${PROJECT}_caddy-ca:/caddy-ca:ro" \
  -e REQUESTS_CA_BUNDLE=/caddy-ca/root.crt \
  -e FXA_CONTENT_URL -e FXA_AUTH_URL -e FXA_PROFILE_URL -e FXA_PAIRING_URL -e SYNC_PUBLIC_URL -e MAILPIT_URL=http://mailpit:8025 \
  -e FXA_AVATAR_FIX -e ADMIN_URL=https://admin.fxa.test -e ADMIN_PASSWORD "${ACCESS_RUN[@]}" \
  -e PYTHONPATH=/app:/app/tools -e PYTHONDONTWRITEBYTECODE=1 \
  --entrypoint /bin/sh syncstorage \
  -c "cd /app && $(pytest_sh "/tests/test_fxa_flow.py ${PYTEST_ARGS}")" < /dev/null
check "$?" 0 "self-hosted FxA flow tests"
check "$(( $(refused_verify) - verify_before ))" 1 "the opaque token of another accounts server refused by the stack's fxa-auth (/v1/verify 400), where the tokenserver asked"
if [ "${FXA_DB_CONTAINERS:-1}" != 0 ]; then
  echo "== the uploaded picture given back, as docs/troubleshooting.md#a-profile-picture-goes-back-to-the-letter-avatar does it"
  # the client as the docs run it, the SQL on stdin
  doc_sql() { dc exec -T fxa-db sh -c 'MYSQL_PWD="${MYSQL_ROOT_PASSWORD:-$MARIADB_ROOT_PASSWORD}" "$(command -v mariadb || command -v mysql)" -uroot -N' 2>&1; }
  repair="${CODE}/db/mysql/repair"
  # avatar_restore <uid> <id> [base]: the docs' step 3, avatar-restore.sh into the client: its
  # whole output, lines joined by ";" (the result, the undo line after a change, a refusal or
  # an SQL error)
  avatar_restore() {
    local out
    out=$({ sh "${repair}/avatar-restore.sh" --uid "$1" --id "$2" --base "${3:-${FXA_PROFILE_URL}}" | doc_sql; } 2>&1)
    printf '%s' "${out//$'\n'/;}"
  }
  # undo_of <put|sel> <id> <id selected before, or none>: the undo line avatar-restore.sql
  # prints for this account (the selection back only while <id> is selected, then the row
  # deleted after a put back, or <id>'s selection after a selection only)
  undo_of() {
    local back=""
    [ -z "$3" ] || back="UPDATE fxa_profile.avatar_selected SET avatarId = UNHEX('$3') WHERE userId = UNHEX('${avatar_uid}') AND avatarId = UNHEX('$2') AND EXISTS (SELECT 1 FROM fxa_profile.avatars WHERE id = UNHEX('$3'));"
    if [ "$1" = put ]; then
      printf '%s' "${back:+${back} }DELETE FROM fxa_profile.avatars WHERE id = UNHEX('$2') AND userId = UNHEX('${avatar_uid}');"
    else
      printf '%s' "${back:+${back} }DELETE FROM fxa_profile.avatar_selected WHERE userId = UNHEX('${avatar_uid}') AND avatarId = UNHEX('$2');"
    fi
  }
  avatar_emails() { { sh "${repair}/avatar-restore.sh" --emails "$@" | doc_sql; } 2>&1 | tr '\t\n' ' ;'; }
  avatar_selected() { echo "SELECT LOWER(HEX(userId)), LOWER(HEX(avatarId)) FROM fxa_profile.avatar_selected ORDER BY 1;" | doc_sql | tr '\t\n' ': '; }
  avatar_owners() { docker run --rm --volumes-from "$(dc ps -q fxa-db):ro" -v "${repair}:/repair:ro" --security-opt label=disable --entrypoint sh mariadb:lts /repair/avatar-owners.sh "$@" 2>&1; }
  # test_uploaded_avatar_stays' upload, the newest file, and its account, the newest ffs-…@example.com
  avatar_id=$(dc exec -T fxa-profile ls -t /fxa/packages/fxa-profile-server/var/public | grep -m1 -E '^[0-9a-f]{32}$')
  avatar_owner=$(echo "SELECT normalizedEmail FROM fxa.accounts WHERE normalizedEmail LIKE 'ffs-%@example.com' ORDER BY createdAt DESC LIMIT 1;" | doc_sql)
  avatar_uid=$(echo "SELECT LOWER(HEX(uid)) FROM fxa.accounts WHERE normalizedEmail = '${avatar_owner}';" | doc_sql)
  owner_email=$(echo "SELECT email FROM fxa.accounts WHERE uid = UNHEX('${avatar_uid}');" | doc_sql)
  url="${FXA_PROFILE_URL}/img/a/${avatar_id}" tail=": now drop the profile cache of that uid"
  check "$(echo "SELECT COUNT(*) FROM fxa_profile.avatars WHERE id = UNHEX('${avatar_id}');" | doc_sql)" "${FXA_AVATAR_FIX}" \
    "the upload ${avatar_id} of ${avatar_owner}: its row $([ "${FXA_AVATAR_FIX}" = 1 ] && echo kept || echo "deleted (upstream's bug)")"
  # step 1
  if [ "${FXA_DB}" = mysql ]; then
    if [ "${FXA_AVATAR_FIX}" = 0 ]; then
      check "$(avatar_owners | grep -c "^${avatar_id} ${avatar_uid}$")" 1 "avatar-owners.sh: MySQL's binary log names the deleted upload's account"
    fi
    # what it says when it can't read the log (another basename: no files)
    check "$(avatar_owners /var/lib/mysql nolog; echo "exit $?")" \
      "avatar-owners: no binary log /var/lib/mysql/nolog.NNNNNN: binary logging is off (FXA_DB=mariadb, or --disable-log-bin), or the logs were purged. Open the files instead.
exit 1" "avatar-owners.sh without binary log files: fails, saying why"
  else
    check "$(avatar_owners > /dev/null; echo "exit $?")" "exit 1" "avatar-owners.sh on MariaDB (no binary log): fails"
  fi
  # step 2: the verified emails of the uids, the account's own and a secondary one made here; an
  # unverified one (anyone can add someone else's) not listed; a uid of no account, nothing
  zeros=$(printf '0%.0s' $(seq 32)) other_uid=$(printf 'cd%.0s' $(seq 16))
  echo "INSERT INTO fxa.emails (normalizedEmail, email, uid, emailCode, isVerified, isPrimary, createdAt) VALUES
    ('other-${avatar_owner}', 'Other-${avatar_owner}', UNHEX('${avatar_uid}'), UNHEX('${zeros}'), 1, 0, 0),
    ('unverified-${avatar_owner}', 'unverified-${avatar_owner}', UNHEX('${avatar_uid}'), UNHEX('${zeros}'), 0, 0, 0);" | doc_sql
  check "$(avatar_emails "${avatar_uid}" "${other_uid}")" "${avatar_uid} ${owner_email} primary;${avatar_uid} Other-${avatar_owner} secondary;" \
    "avatar-restore.sh --emails: a uid's verified emails, primary first; nothing for an unverified one or a uid of no account"
  echo "DELETE FROM fxa.emails WHERE uid = UNHEX('${avatar_uid}') AND normalizedEmail IN ('other-${avatar_owner}', 'unverified-${avatar_owner}');" | doc_sql
  # step 3, what it refuses or changes nothing for: a uid of no account, a short id, another
  # service's URL or one that isn't a URL as @base; a uid, id or base of several lines (grep -x
  # checked each line alone once), and a uid for --emails: refused whole, nothing for the client
  before=$(avatar_selected)
  sql_line=$'\n'"'; SELECT 0x494E4A4543544544 AS injected; -- "
  joined=${sql_line//$'\n'/;}
  check "$(avatar_restore "${zeros%0}1" "${avatar_id}")|$(avatar_restore "${avatar_uid}" 0123)|$(avatar_restore "${avatar_uid}" "${avatar_id}" https://accounts.fxa.test)|$(avatar_restore "${avatar_uid}" "${avatar_id}" httpx://profile.fxa.test)|$(avatar_restore "${avatar_uid}${sql_line}" "${avatar_id}")|$(avatar_restore "${avatar_uid}" "${avatar_id}${sql_line}")|$(avatar_restore "${avatar_uid}" "${avatar_id}" "${FXA_PROFILE_URL}"$'\nx')|$(avatar_emails "${avatar_uid}${sql_line}")|$(avatar_selected)" \
    "nothing changed: no account with that uid|avatar-restore: --id: 32 hex characters, the name of the picture's file, not 0123|nothing changed: no avatar is stored under that @base, set it to FXA_PROFILE_URL|avatar-restore: --base: your FXA_PROFILE_URL, e.g. https://profile.example.com, not httpx://profile.fxa.test|avatar-restore: --uid: 32 hex characters, the account's uid (avatar-owners.sh), not ${avatar_uid}${joined}|avatar-restore: --id: 32 hex characters, the name of the picture's file, not ${avatar_id}${joined}|avatar-restore: --base: your FXA_PROFILE_URL, e.g. https://profile.example.com, not ${FXA_PROFILE_URL};x|avatar-restore: --emails: 32 hex characters, not ${avatar_uid}${joined};|${before}" \
    "the restore: an unknown uid, a short id, another service's URL or a URL that isn't one as @base, a value of several lines: refused or nothing changed, no undo line"
  prev_sel=$(echo "SELECT LOWER(HEX(avatarId)) FROM fxa_profile.avatar_selected WHERE userId = UNHEX('${avatar_uid}');" | doc_sql)
  if [ -n "${prev_sel}" ]; then was="selected before: ${prev_sel}"; else was="none selected before"; fi
  if [ "${FXA_AVATAR_FIX}" = 1 ]; then first="nothing changed: ${url} for uid ${avatar_uid} is already selected"; else first="put back and selected ${url} for uid ${avatar_uid} (${was})${tail};$(undo_of put "${avatar_id}" "${prev_sel}")"; fi
  check "$(avatar_restore "${avatar_uid}" "${avatar_id}")|$(avatar_restore "${avatar_uid^^}" "${avatar_id}" "${FXA_PROFILE_URL^^}/")" \
    "${first}|nothing changed: ${url} for uid ${avatar_uid} is already selected" \
    "the restore by uid $([ "${FXA_AVATAR_FIX}" = 1 ] && echo "finds the upload selected" || echo "puts the upload's row back and selects it, its undo line"); again (uid and @base in capitals, @base with a slash; the URL as stored): nothing more, no undo line"
  after=$(avatar_selected)
  # a wrong id: another account's picture (its row made here, for a uid of no account), and a
  # letter avatar of this account's (made here)
  other_id=$(printf 'ab%.0s' $(seq 16)) mono_id=$(printf 'ce%.0s' $(seq 16)) new_id=$(printf 'ad%.0s' $(seq 16))
  mono_row="INSERT INTO fxa_profile.avatars (id, url, userId, providerId) SELECT UNHEX('${mono_id}'), '${FXA_PROFILE_URL}/v1/avatar/z', UNHEX('${avatar_uid}'), id FROM fxa_profile.avatar_providers WHERE name = 'fxa';"
  echo "INSERT INTO fxa_profile.avatars (id, url, userId, providerId) SELECT UNHEX('${other_id}'), '${FXA_PROFILE_URL}/img/a/${other_id}', UNHEX('${other_uid}'), id FROM fxa_profile.avatar_providers WHERE name = 'fxa'; ${mono_row}" | doc_sql
  check "$(avatar_restore "${avatar_uid}" "${other_id}")|$(avatar_restore "${avatar_uid}" "${mono_id}")|$(avatar_selected)|$(echo "SELECT LOWER(HEX(userId)), url FROM fxa_profile.avatars WHERE id IN (UNHEX('${other_id}'), UNHEX('${mono_id}')) ORDER BY id;" | doc_sql | tr '\t\n' ' ;')" \
    "nothing changed: that id is another account's picture|nothing changed: that id is not an uploaded picture of this account (a letter avatar, or another provider's)|${after}|${other_uid} ${FXA_PROFILE_URL}/img/a/${other_id};${avatar_uid} ${FXA_PROFILE_URL}/v1/avatar/z;" \
    "the restore with another account's picture id, or a letter avatar's of this account, changes nothing: the selection and both rows as they were"
  echo "DELETE FROM fxa_profile.avatars WHERE id IN (UNHEX('${other_id}'), UNHEX('${mono_id}'));" | doc_sql
  # a row kept but not selected (accounts images before v1.344.0): selected; its undo, the
  # selection only (none before), run twice
  echo "DELETE FROM fxa_profile.avatar_selected WHERE userId = UNHEX('${avatar_uid}');" | doc_sql
  out=$(avatar_restore "${avatar_uid}" "${avatar_id}")
  sel_after=$(avatar_selected)
  undo=$(undo_of sel "${avatar_id}" "")
  check "${out}|${sel_after}|$(echo "${undo} ${undo}" | doc_sql 2>&1)$(echo "SELECT COUNT(*) FROM fxa_profile.avatar_selected WHERE userId = UNHEX('${avatar_uid}');" | doc_sql)|$(echo "SELECT COUNT(*) FROM fxa_profile.avatars WHERE id = UNHEX('${avatar_id}');" | doc_sql)" \
    "selected ${url} for uid ${avatar_uid} (none selected before)${tail};${undo}|${after}|0|1" \
    "the restore of a row kept but not selected: selected; its undo (twice): the selection only, the row kept"
  # the cache drop: the account's profiles in Redis (the flow test loaded them) gone, every
  # entry (<uid>, and <uid>:scoped:… of a relier given only some of the profile, if any)
  cached() { dc exec -T fxa-redis redis-cli --scan --pattern "fxa-profile:*profileCache*:${avatar_uid}*" | grep -c .; }
  cached_before=$(cached)
  check "$(dc exec -T fxa-profile node -e "fetch('http://localhost:1111/v1/cache/${avatar_uid}', {method: 'DELETE', headers: {authorization: 'Bearer ' + process.env.AUTH_SECRET_BEARER_TOKEN}}).then(r => console.log(r.status))") $([ "${cached_before}" -gt 0 ] && echo cached) $(cached)" "200 cached 0" \
    "the account's profile cache dropped (200), its profileCache entries in Redis gone"
  # the undo the restore prints after a put back, the account's avatar before a letter avatar
  # (as the bug left it: made here): the row deleted, the letter avatar selected again; run
  # twice, nothing more
  upload_row() { echo "INSERT INTO fxa_profile.avatars (id, url, userId, providerId) SELECT UNHEX('$1'), '${FXA_PROFILE_URL}/img/a/$1', UNHEX('${avatar_uid}'), id FROM fxa_profile.avatar_providers WHERE name = 'fxa';"; }
  select_sql() { echo "INSERT INTO fxa_profile.avatar_selected (userId, avatarId) VALUES (UNHEX('${avatar_uid}'), UNHEX('$1')) ON DUPLICATE KEY UPDATE avatarId = VALUES(avatarId);"; }
  echo "DELETE FROM fxa_profile.avatars WHERE id = UNHEX('${avatar_id}') AND userId = UNHEX('${avatar_uid}'); ${mono_row} $(select_sql "${mono_id}")" | doc_sql
  sel_before=$(avatar_selected)
  undo=$(undo_of put "${avatar_id}" "${mono_id}")
  out=$(avatar_restore "${avatar_uid}" "${avatar_id}")
  check "${out}|$(echo "${undo}" | doc_sql 2>&1)$(avatar_selected)|$(echo "${undo}" | doc_sql 2>&1)$(avatar_selected)|$(echo "SELECT COUNT(*) FROM fxa_profile.avatars WHERE id = UNHEX('${avatar_id}');" | doc_sql)" \
    "put back and selected ${url} for uid ${avatar_uid} (selected before: ${mono_id})${tail};${undo}|${sel_before}|${sel_before}|0" \
    "the undo the restore prints after a put back: the row deleted, the letter avatar selected before selected again; twice: nothing more"
  # re-uploaded after the restore, then the undo: the newer upload stays selected, the row put
  # back deleted. Then the letter avatar's row gone before the undo: no error, the row deleted
  # all the same (its selection with it), none selected
  out=$(avatar_restore "${avatar_uid}" "${avatar_id}")
  echo "$(upload_row "${new_id}") $(select_sql "${new_id}")" | doc_sql
  sel_new=$(avatar_selected)
  got="$(echo "${undo}" | doc_sql 2>&1)$(avatar_selected)|$(echo "SELECT COUNT(*) FROM fxa_profile.avatars WHERE id = UNHEX('${avatar_id}');" | doc_sql)"
  echo "$(select_sql "${mono_id}") DELETE FROM fxa_profile.avatars WHERE id = UNHEX('${new_id}');" | doc_sql
  out2=$(avatar_restore "${avatar_uid}" "${avatar_id}")
  echo "DELETE FROM fxa_profile.avatars WHERE id = UNHEX('${mono_id}');" | doc_sql
  check "${out}|${got}|${out2}|$(echo "${undo}" | doc_sql 2>&1)$(avatar_selected)|$(echo "SELECT COUNT(*) FROM fxa_profile.avatars WHERE id = UNHEX('${avatar_id}');" | doc_sql)" \
    "put back and selected ${url} for uid ${avatar_uid} (selected before: ${mono_id})${tail};${undo}|${sel_new}|0|put back and selected ${url} for uid ${avatar_uid} (selected before: ${mono_id})${tail};${undo}|${sel_before/${avatar_uid}:${mono_id} /}|0" \
    "the undo after a newer upload: the newer upload stays selected, the row put back deleted; with the letter avatar's row gone: no error, the row deleted, none selected"
  # a row kept, selected over the letter avatar, whose row is then gone: the undo unselects the
  # picture (none selected, as after a put back), the row kept; twice, nothing more
  echo "$(upload_row "${avatar_id}") ${mono_row} $(select_sql "${mono_id}")" | doc_sql
  undo=$(undo_of sel "${avatar_id}" "${mono_id}")
  out=$(avatar_restore "${avatar_uid}" "${avatar_id}")
  echo "DELETE FROM fxa_profile.avatars WHERE id = UNHEX('${mono_id}');" | doc_sql
  check "${out}|$(echo "${undo}" | doc_sql 2>&1)$(avatar_selected)|$(echo "${undo}" | doc_sql 2>&1)$(avatar_selected)|$(echo "SELECT COUNT(*) FROM fxa_profile.avatars WHERE id = UNHEX('${avatar_id}');" | doc_sql)" \
    "selected ${url} for uid ${avatar_uid} (selected before: ${mono_id})${tail};${undo}|${sel_before/${avatar_uid}:${mono_id} /}|${sel_before/${avatar_uid}:${mono_id} /}|1" \
    "the undo of a selection only with the letter avatar's row gone: none selected, no error, the row kept; twice: nothing more"
  echo "DELETE FROM fxa_profile.avatars WHERE id = UNHEX('${avatar_id}') AND userId = UNHEX('${avatar_uid}');" | doc_sql
  # fxa_profile's tables converted to a utf8mb4 collation of their own (against the utf8mb3
  # deprecation warnings, or from a dump): on MySQL two utf8mb4 collations (the column's and the
  # server's default, 0900_ai_ci) can't be compared (ERROR 1267), so the restore converts the
  # URLs to utf8mb4 (CONVERT), in its default collation. Then the tables back as they were, each
  # column's type and collation too
  if [ "${FXA_DB}" = mysql ]; then
    conv_tables="'avatar_providers', 'avatars', 'avatar_selected'"
    profile_colls() { echo "SELECT TABLE_NAME, TABLE_COLLATION FROM information_schema.TABLES WHERE TABLE_SCHEMA = 'fxa_profile' AND TABLE_NAME IN (${conv_tables}) ORDER BY 1;" | doc_sql | tr '\t\n' ': '; }
    profile_columns() { echo "SELECT CONCAT(TABLE_NAME, '.', COLUMN_NAME, ' ', COLUMN_TYPE, ' ', IFNULL(COLLATION_NAME, '-')) FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = 'fxa_profile' AND TABLE_NAME IN (${conv_tables}) ORDER BY 1;" | doc_sql | md5sum | cut -c1-32; }
    profile_convert() { while [ "$#" -ge 2 ]; do echo "ALTER TABLE fxa_profile.$1 CONVERT TO CHARACTER SET ${2%%_*} COLLATE $2;"; shift 2; done | doc_sql; }
    colls_before=$(profile_colls)
    columns_before=$(profile_columns)
    profile_convert avatar_providers utf8mb4_unicode_ci avatars utf8mb4_unicode_ci avatar_selected utf8mb4_unicode_ci
    # an avatar stored under @base, as the bug leaves one (with the fix, the cases above may have
    # deleted every row): the account's letter avatar, not selected
    echo "${mono_row}" | doc_sql
    check "$(profile_colls)|$(avatar_restore "${avatar_uid}" "${avatar_id}" "${FXA_PROFILE_URL^^}/")|$(avatar_restore "${avatar_uid}" "${avatar_id}")" \
      "avatar_providers:utf8mb4_unicode_ci avatar_selected:utf8mb4_unicode_ci avatars:utf8mb4_unicode_ci |put back and selected ${url} for uid ${avatar_uid} (none selected before)${tail};$(undo_of put "${avatar_id}" "")|nothing changed: ${url} for uid ${avatar_uid} is already selected" \
      "the restore with fxa_profile's tables in utf8mb4_unicode_ci (MySQL): put back (@base in capitals), then nothing more"
    echo "DELETE FROM fxa_profile.avatars WHERE id IN (UNHEX('${avatar_id}'), UNHEX('${mono_id}')) AND userId = UNHEX('${avatar_uid}');" | doc_sql
    # shellcheck disable=SC2046 # (the table and collation pairs)
    profile_convert $(tr ':' ' ' <<< "${colls_before}")
    check "$(profile_colls) $(profile_columns)" "${colls_before} ${columns_before}" "fxa_profile's tables back in their collations, each column's too (${colls_before% })"
  fi
fi
fi

admin_errors() { dc logs ffs-admin 2>&1 | grep -E '(pruning|metrics|event log|database size|rendering [^:]*): '; }
# after a failed admin UI test: the errors in its log (those of the event log among them), its
# last lines
admin_log() {
  echo "---- ffs-admin: errors in its log"; admin_errors | tail -20
  echo "---- ffs-admin: its last lines"; dc logs --no-log-prefix --tail 40 ffs-admin 2>&1
}
# test_fxa_admin.py, with the arguments of pytest; the admin UI's log when it fails
admin_tests() {
dc run --rm -T --no-deps --user root \
  -v "${TESTS}:/tests:ro" -v "${PROJECT}_caddy-ca:/caddy-ca:ro" \
  -e REQUESTS_CA_BUNDLE=/caddy-ca/root.crt \
  -e FXA_CONTENT_URL -e FXA_AUTH_URL -e FXA_PROFILE_URL -e SYNC_PUBLIC_URL -e MAILPIT_URL=http://mailpit:8025 \
  -e ADMIN_URL=https://admin.fxa.test -e ADMIN_PASSWORD -e FXA_DIRECT_URL=http://fxa-auth:9000 -e ADMIN_FXA_CLIENT_ID \
  -e FXA_DB_SERVER="${FXA_DB_SERVER}" -e FXA_ACCOUNT_EVENTS "${ACCESS_RUN[@]}" -e PYTHONPATH=/app:/app/tools:/tests -e PYTHONDONTWRITEBYTECODE=1 \
  -e FXA_TEST_DB_URL="mysql://${FXA_MYSQL_USER}:${FXA_MYSQL_PASSWORD}@${FXA_MYSQL_HOST}:${FXA_MYSQL_PORT}/fxa" \
  -e ADMIN_DB_URL="mysql://${ADMIN_DB_USER}:${ADMIN_DB_PASSWORD}@${SYNC_TOKENSERVER_DB_HOST}:${SYNC_TOKENSERVER_DB_PORT}/${ADMIN_DB_NAME}" \
  --entrypoint /bin/sh syncstorage \
  -c "cd /app && $(pytest_sh "/tests/test_fxa_admin.py $1")" < /dev/null && return
local rc=$?
admin_log
return "${rc}"
}
if runs admin; then
echo "== sign-up policy, admin UI, rate limits"
admin_tests "${PYTEST_ARGS}"
check "$?" 0 "sign-up policy and admin UI tests"
fi

if [ -z "${RERUN:-}" ]; then
echo "== settings from the admin UI survive a restart, .env changes replace them (SYNC_MAX_USERS: a plain number)"
if [ "${FXA_DB_CONTAINERS:-1}" = 0 ]; then
  fxa_sql() { docker exec -i -e MYSQL_PWD="${EXTDB_ROOT}" "${EXTDB}" "${DB_CLIENT}" -uroot -sN -e "$1" < /dev/null 2> /dev/null; }
  echo "== external database server: nothing more than the documented grants"
  sync_external=$([ "${SYNC_DB_CONTAINERS:-1}" = 0 ] && echo 1 || echo 0)
  check "$(dc ps -a --format '{{.Service}}' | grep -cxE 'syncstorage_db|tokenserver_db') $(dc ps -a --format '{{.Service}}' | grep -cx fxa-db)" \
    "$([ "${sync_external}" = 1 ] && echo 0 || echo 2) 0" "no database container in the project for what is on your server"
  check "$(fxa_sql "SELECT COUNT(*) FROM mysql.user WHERE (Super_priv = 'Y' OR Create_user_priv = 'Y') AND user IN ('fxa', 'ffs_policy', 'ffs_admin', '${SYNC_TOKENSERVER_DB_USER}', '${SYNC_STORAGE_DB_USER}')")" 0 "no SUPER or CREATE USER for the stack's users"
  check "$(fxa_sql "SELECT COUNT(*) FROM information_schema.triggers WHERE trigger_name IN ('BeforeInsertUser', 'ffs_signup_policy')")" $((sync_external + 1)) "sign-up (and SYNC_MAX_USERS) triggers on your server"
  check "$(fxa_sql "SELECT DEFINER FROM information_schema.triggers WHERE trigger_name = 'ffs_signup_policy'")" "${FXA_MYSQL_POLICY_USER:-${FXA_MYSQL_USER}}@%" "sign-up policy installed by ${FXA_MYSQL_POLICY_USER:-${FXA_MYSQL_USER}}"
  # the view runs as the policy user: all 5 databases only with its SELECT on them
  check "$(fxa_sql "SELECT COUNT(*) FROM ffs.database_sizes")" 5 "the admin UI sees the sizes of all the accounts databases"
else
  fxa_sql() { dc exec -T -e MYSQL_PWD="${FXA_MYSQL_PASSWORD}" fxa-db "${DB_CLIENT}" -uroot -sN -e "$1" 2> /dev/null; }
fi
# the setup migrations of the accounts (docs/databases.md#setup-migrations): recorded by
# fxa-policy with fxa-db, by fxa-db-bootstrap with your own server (baseline: the server had
# them all, by hand without the INSERTs of database-setup-fxa.sql), and in the admin UI
fxa_how=$(if [ "${FXA_DB_CONTAINERS:-1}" != 0 ]; then echo containers; elif [ -n "${DB_BOOTSTRAP:-}" ]; then echo bootstrap; else echo baseline; fi)
fxa_expected=$(grep -c "^mysql/setup/fxa-${FXA_DB}/" "${CODE}/db/setup-manifest")
check "$(fxa_sql "SELECT number, how FROM ffs.ffs_setup_migrations WHERE scope = 'fxa' ORDER BY number" | tr '\t' ' ' | paste -sd ',' -)" \
  "$(seq -f "%g ${fxa_how}" 1 "${fxa_expected}" | paste -sd ',' -)" "ffs.ffs_setup_migrations: the accounts' setup migrations recorded (how ${fxa_how})"
for _ in $(seq 1 30); do
  shown=$(dc exec -T syncstorage curl -s -H 'Authorization: Bearer ffs-test-metrics-token' http://ffs-admin:8080/metrics | grep -cxE "ffs_db_setup_(expected_)?version\{scope=\"fxa\"\} ${fxa_expected}|ffs_db_setup_drift\{scope=\"fxa\"\} 0")
  [ "${shown}" = 3 ] && break
  sleep 1
done
check "${shown}" 3 "the admin UI: the accounts' setup version ${fxa_expected}, as this release expects, no drift (ffs_db_setup_*{scope=\"fxa\"})"
if [ "${SYNC_DB_CONTAINERS:-1}" = 0 ]; then
  ts_sql() { docker exec -i -e MYSQL_PWD="${SYNC_TOKENSERVER_DB_PASSWORD}" "${EXTDB}" "${DB_CLIENT}" -u"${SYNC_TOKENSERVER_DB_USER}" "${SYNC_TOKENSERVER_DB_NAME}" -sN -e "$1" < /dev/null 2> /dev/null; }
  admin_sql() { docker exec -i -e MYSQL_PWD="${ADMIN_DB_PASSWORD}" "${EXTDB}" "${DB_CLIENT}" -u"${ADMIN_DB_USER}" "${ADMIN_DB_NAME}" -sN -e "$1" < /dev/null 2> /dev/null; }
else
  ts_sql() { dc exec -T -e MYSQL_PWD="${SYNC_TOKENSERVER_DB_PASSWORD}" tokenserver_db mariadb -u"${SYNC_TOKENSERVER_DB_USER}" "${SYNC_TOKENSERVER_DB_NAME}" -sN -e "$1" 2> /dev/null; }
  # the admin UI's own database (the event log, the backup runs), as its user
  admin_sql() { dc exec -T -e MYSQL_PWD="${ADMIN_DB_PASSWORD}" tokenserver_db mariadb -u"${ADMIN_DB_USER}" "${ADMIN_DB_NAME}" -sN -e "$1" 2> /dev/null; }
fi
if [ "${FXA_DB}" = mysql ]; then
  echo "== the accounts on ${FXA_MYSQL_IMAGE}${FXA_MYSQL_ARGS:+ ${FXA_MYSQL_ARGS}}"
  [[ " ${FXA_MYSQL_ARGS:-} " == *" --mysql-native-password=ON "* ]] && fxa_plugin=mysql_native_password || fxa_plugin=caching_sha2_password
  # the accounts' user as the server makes it (fxa-db), or database-setup-fxa.sql (your own);
  # the admin UI's on caching_sha2_password whatever the server's default (fxa-policy)
  check "$(fxa_sql "SELECT plugin FROM mysql.user WHERE user = '${FXA_MYSQL_USER}' AND host = '%'") $(fxa_sql "SELECT plugin FROM mysql.user WHERE user = 'ffs_admin'")" \
    "${fxa_plugin} caching_sha2_password" "the accounts' user ${FXA_MYSQL_USER} on ${fxa_plugin}, ffs_admin on caching_sha2_password"
  if [ "${FXA_DB_CONTAINERS:-1}" = 1 ]; then
    check "$(docker inspect -f '{{.Config.Image}}' "$(dc ps -a -q fxa-db)") $(fxa_sql "SELECT VERSION()" | grep -cE "^${FXA_DB_SERVER#MySQL }")" "${FXA_MYSQL_IMAGE} 1" \
      "fxa-db runs ${FXA_MYSQL_IMAGE} ($(fxa_sql "SELECT VERSION()"))"
  fi
fi
echo "== the admin UI's user changes the accounts only through the procedures of fxa-policy"
# (the errors too; not the warning of the MariaDB client about MYSQL_PWD)
if [ "${FXA_DB_CONTAINERS:-1}" = 0 ]; then
  as_ffs_admin() { docker exec -i -e MYSQL_PWD="${FXA_ADMIN_DB_PASSWORD}" "${EXTDB}" "${DB_CLIENT}" -uffs_admin -h 127.0.0.1 --protocol=tcp -sN -e "$1" < /dev/null 2>&1 | grep -v '^WARNING: '; }
  # the accounts services' own user, as fxa-auth connects
  as_fxa_auth() { docker exec -i -e MYSQL_PWD="${FXA_MYSQL_PASSWORD}" "${EXTDB}" "${DB_CLIENT}" -u"${FXA_MYSQL_USER}" -h 127.0.0.1 --protocol=tcp -sN -e "$1" < /dev/null 2>&1 | grep -v '^WARNING: '; }
else
  as_ffs_admin() { dc exec -T -e MYSQL_PWD="${FXA_ADMIN_DB_PASSWORD}" fxa-db "${DB_CLIENT}" -uffs_admin -h 127.0.0.1 --protocol=tcp -sN -e "$1" < /dev/null 2>&1 | grep -v '^WARNING: '; }
  as_fxa_auth() { dc exec -T -e MYSQL_PWD="${FXA_MYSQL_PASSWORD}" fxa-db "${DB_CLIENT}" -u"${FXA_MYSQL_USER}" -h 127.0.0.1 --protocol=tcp -sN -e "$1" < /dev/null 2>&1 | grep -v '^WARNING: '; }
fi
check "$(as_ffs_admin 'SELECT COUNT(uid) > 0 FROM fxa.accounts')" 1 "ffs_admin reads the accounts"
check "$(as_ffs_admin 'DELETE FROM fxa.sessionTokens WHERE uid IS NULL' | grep -c 'command denied')" 1 "ffs_admin cannot delete FxA's sessions itself"
check "$(as_ffs_admin 'UPDATE fxa.accounts SET disabledAt = NULL WHERE uid IS NULL' | grep -c 'command denied')" 1 "ffs_admin cannot change fxa.accounts itself"
check "$(as_ffs_admin 'DELETE FROM fxa.unverifiedTokens WHERE uid IS NULL' | grep -c 'command denied')" 1 "ffs_admin cannot confirm a sign-in itself (fxa.unverifiedTokens)"
check "$(as_ffs_admin 'SHOW GRANTS' | grep -cE 'GRANT .*(UPDATE|DELETE|INSERT).* ON `?fxa(_oauth)?`?\.')" 0 "no grant to change FxA's tables for ffs_admin"
check "$(as_ffs_admin 'SELECT COUNT(*) >= 0 FROM ffs.pending_revocations') $(as_ffs_admin "INSERT INTO ffs.pending_revocations (uid, requested_at) VALUES (UNHEX('00'), 0)" | grep -c 'command denied')" "1 1" \
  "ffs_admin reads the queue of the access tokens to revoke (and deletes its rows), adds none"
check "$(as_ffs_admin 'SHOW GRANTS' | grep -cE 'GRANT EXECUTE ON PROCEDURE `?ffs`?\.`?(disable_account|enable_account|sign_out_all|delete_account|delete_unconfirmed|prune|confirm_email|confirm_session)`?')" 8 "ffs_admin runs the procedures to disable, enable, sign out, delete, prune and confirm"
check "$(fxa_sql "SELECT COUNT(*) FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA = 'ffs' AND ROUTINE_NAME IN ('disable_account', 'enable_account', 'sign_out_all', 'remove_totp', 'remove_recovery_key', 'confirm_email', 'confirm_session', 'delete_account', 'delete_unconfirmed', 'prune')")" 10 "fxa-policy installed the account procedures"
# what they run on is Mozilla's: no stand-in refusing (a procedure of FxA missing, or no EXECUTE on fxa.*)
check "$(fxa_sql "SELECT COUNT(*) FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA = 'ffs' AND ROUTINE_DEFINITION LIKE '%missing from the accounts database%'")" 0 "no account procedure replaced by a stand-in"
# the procedures take the database's time, whatever ffs_admin passes: no fresh account
# deleted, no recent security event pruned, with a time far in the future
newest=$(fxa_sql "SELECT HEX(uid) FROM fxa.accounts ORDER BY createdAt DESC LIMIT 1")
check "$(as_ffs_admin "CALL ffs.delete_unconfirmed(UNHEX('${newest}'), 9000000000000000)" | grep -c 'not an account unconfirmed since before the cutoff')" 1 "ffs.delete_unconfirmed refuses an account created today"
recent_events() { fxa_sql "SELECT COUNT(*) FROM fxa.securityEvents WHERE createdAt > UNIX_TIMESTAMP() * 1000 - 43200000"; }
check "$(as_ffs_admin "CALL ffs.confirm_session(UNHEX('${newest}'), UNHEX(SHA2('none', 256)))" | grep -cE 'no such session|the email is not confirmed|two-step authentication is on')" 1 "ffs.confirm_session refuses a session that is not the account's"
events_before=$(recent_events)
as_ffs_admin "CALL ffs.prune(9000000000000000, 9000000000000000)" > /dev/null
check "$(recent_events) $(fxa_sql "SELECT CAST(value AS SIGNED) <= UNIX_TIMESTAMP() * 1000 FROM fxa.dbMetadata WHERE name = 'prune-last-ran'")" "${events_before} 1" "ffs.prune keeps the security events of the last day and records the database's time"
# how accounts sign in, through the views: never the secrets behind them
check "$(as_ffs_admin 'SELECT COUNT(*) > 0 FROM ffs.account_security') $(as_ffs_admin 'SELECT COUNT(*) > 0 FROM ffs.emails')" "1 1" "ffs_admin reads the sign-in security and the emails through the views"
# the security history: through the view, not the table (its JSON can hold a phone number)
if [ "${FXA_ACCOUNT_EVENTS}" = true ]; then
  check "$(as_ffs_admin "SELECT COUNT(*) > 0 FROM ffs.security_events WHERE name = 'account.login' AND ipAddr <> ''")" 1 "ffs_admin reads the security history through the view"
else
  check "$(fxa_sql "SELECT COUNT(*) FROM fxa.securityEvents")" 0 "no security history with FXA_ACCOUNT_EVENTS=false"
fi
check "$(as_ffs_admin 'SELECT additionalInfo FROM fxa.securityEvents LIMIT 1' | grep -c 'command denied')" 1 "ffs_admin cannot read fxa.securityEvents itself"
for secret in 'sharedSecret FROM fxa.totp' 'codeHash FROM fxa.recoveryCodes' 'recoveryData FROM fxa.recoveryKeys' 'phoneNumber FROM fxa.recoveryPhones' 'emailCode FROM fxa.accounts'; do
  check "$(as_ffs_admin "SELECT ${secret} LIMIT 1" | grep -cE 'command denied|denied for column')" 1 "ffs_admin cannot read ${secret}"
done
check "$(as_ffs_admin "SELECT COUNT(*) FROM information_schema.columns WHERE table_schema = 'ffs' AND column_name IN ('sharedSecret', 'codeHash', 'recoveryData', 'phoneNumber', 'emailCode', 'tokenId')")" 0 "no secret column in the views of ffs_admin"
dc run --rm --no-deps fxa-policy > /dev/null 2>&1
check "$?" 0 "sign-up policy restarted"
check "$(fxa_sql "SELECT COUNT(*) FROM ffs.signup_allowlist WHERE entry = 'kept@example.net'")" 1 "allowlist set in the admin UI kept"
dc run --rm --no-deps tokenserver_db_init > /dev/null 2>&1
check "$(ts_sql "SELECT config_value FROM config WHERE config_key = 'max_users'")" 7 "max users set in the admin UI kept (SYNC_MAX_USERS=initial:10)"
set_env FXA_SIGNUP_ALLOWLIST @example.com
dc run --rm --no-deps fxa-policy > /dev/null 2>&1
check "$(fxa_sql "SELECT GROUP_CONCAT(entry) FROM ffs.signup_allowlist")" "@example.com" "allowlist changed in .env applied"
set_env SYNC_MAX_USERS 11
dc run --rm --no-deps tokenserver_db_init > /dev/null 2>&1
check "$(ts_sql "SELECT config_value FROM config WHERE config_key = 'max_users'")" 11 "plain SYNC_MAX_USERS=11 in .env applied over the admin UI"
set_env SYNC_MAX_USERS initial:12
dc run --rm --no-deps tokenserver_db_init > /dev/null 2>&1
check "$(ts_sql "SELECT config_value FROM config WHERE config_key = 'max_users'")" 11 "SYNC_MAX_USERS=initial:12 keeps the value in the database"
# FXA_MAX_ACCOUNTS the same way (not set here: initial:unlimited); test_fxa_admin.py set it to unlimited on the page
fxa_max() { fxa_sql "SELECT value FROM ffs.settings WHERE name = 'max_accounts'"; }
check "$(fxa_max)" unlimited "max accounts set in the admin UI kept (FXA_MAX_ACCOUNTS not set)"
set_env FXA_MAX_ACCOUNTS 500
dc run --rm --no-deps fxa-policy > /dev/null 2>&1
check "$(fxa_max)" 500 "plain FXA_MAX_ACCOUNTS=500 in .env applied over the admin UI"
set_env FXA_MAX_ACCOUNTS initial:9
dc run --rm --no-deps fxa-policy > /dev/null 2>&1
check "$(fxa_max)" 500 "FXA_MAX_ACCOUNTS=initial:9 keeps the value in the database"
set_env FXA_MAX_ACCOUNTS lots
dc run --rm --no-deps fxa-policy > "${WORK}/fxa-policy-bad.log" 2>&1
check "$? $(grep -c 'FXA_MAX_ACCOUNTS="lots" is not valid' "${WORK}/fxa-policy-bad.log")" "1 1" "fxa-policy refuses FXA_MAX_ACCOUNTS=lots, and says why"
check "$(fxa_max)" 500 "max accounts unchanged by a FXA_MAX_ACCOUNTS not valid"
set_env FXA_MAX_ACCOUNTS initial:unlimited
# the allowlist byte for byte after lower-casing, whatever the server's collation: a table of
# before (the server's default, accent- and width-blind) converted by the next fxa-policy, once
allowlist_collation() { fxa_sql "SELECT COLLATION_NAME FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = 'ffs' AND TABLE_NAME = 'signup_allowlist' AND COLUMN_NAME = 'entry'"; }
entries_before=$(fxa_sql "SELECT COUNT(*) FROM ffs.signup_allowlist")
fxa_sql "ALTER TABLE ffs.signup_allowlist MODIFY entry VARCHAR(255) CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci NOT NULL" > /dev/null
check "$(allowlist_collation)" utf8mb4_unicode_ci "ffs.signup_allowlist as an install of before has it"
dc run --rm --no-deps fxa-policy > "${WORK}/fxa-policy-collation.log" 2>&1
check "$? $(allowlist_collation) $(grep -c 'entry converted from utf8mb4_unicode_ci to utf8mb4_bin' "${WORK}/fxa-policy-collation.log") $(fxa_sql "SELECT COUNT(*) FROM ffs.signup_allowlist")" \
  "0 utf8mb4_bin 1 ${entries_before}" "fxa-policy converts ffs.signup_allowlist.entry to utf8mb4_bin, every row kept"
dc run --rm --no-deps fxa-policy > "${WORK}/fxa-policy-collation.log" 2>&1
check "$? $(grep -c 'entry converted' "${WORK}/fxa-policy-collation.log")" "0 0" "and only once"
# no accented or full-width look-alike of an entry; beyond ASCII only an entry that spells it out,
# and a Unicode domain and its xn-- form are two addresses (as the auth server keeps them). In hex:
# whatever the client's character set
u8() { printf '%s' "$1" | od -An -tx1 | tr -d ' \n'; }
u8sql() { echo "CONVERT(UNHEX('$(u8 "$1")') USING utf8mb4)"; }
refusals() { for e in "$@"; do fxa_sql "SELECT COALESCE(ffs.signup_refusal($(u8sql "$e")), 'allowed')"; done | paste -sd' ' -; }
lookalike_entries=("e2e-exact@example.org" "e2e-kim@example.org" "@exämple.net" "@xn--exmple-cua.org")
for e in "${lookalike_entries[@]}"; do fxa_sql "INSERT IGNORE INTO ffs.signup_allowlist (entry) VALUES ($(u8sql "$e"))" > /dev/null; done
check "$(refusals e2e-exact@example.org ' E2E-Exact@Example.ORG' e2e-exact@exámple.org e2e-exact@ｅxample.org e2é-exact@example.org e2e-kim@example.org "$(printf 'e2e-\342\204\252im@example.org')")" \
  "allowed allowed policy policy policy allowed policy" "an exact entry: in capitals allowed, its accented, full-width and Kelvin-sign look-alikes refused"
check "$(refusals someone@example.com someone@exámple.com someone@ｅxample.com jösé@example.com)" "allowed policy policy policy" \
  "a domain entry (@example.com): its look-alikes and an address beyond ASCII before it refused"
check "$(refusals someone@exämple.net someone@EXÄMPLE.NET someone@xn--exmple-cua.net someone@xn--exmple-cua.org someone@exämple.org)" "allowed allowed policy allowed policy" \
  "a Unicode domain entry allows its own addresses only, in Unicode; an xn-- entry its xn-- form only"
for e in "${lookalike_entries[@]}"; do fxa_sql "DELETE FROM ffs.signup_allowlist WHERE entry = $(u8sql "$e")" > /dev/null; done
# the trigger on its own: full refuses an insert that skips the gate and the auth server
fxa_sql "UPDATE ffs.settings SET value = '0' WHERE name = 'max_accounts'" > /dev/null
check "$(fxa_sql "SELECT ffs.signup_refusal('nobody@example.com'), ffs.signup_allowed('nobody@example.com')" | tr '\t' ' ')" "full 0" "max accounts 0: ffs.signup_refusal says full"
fxa_sql "UPDATE ffs.settings SET value = 'unlimited' WHERE name = 'max_accounts'" > /dev/null
check "$(fxa_sql "SELECT COALESCE(ffs.signup_refusal('nobody@example.com'), 'allowed')")" allowed "max accounts unlimited: allowed (@example.com on the list)"
# the link guard (docs/accounts.md#linking-a-login-to-an-existing-account): what fxa-auth's
# createLinkedAccount inserts, as its database user, for any providerId. An account with a
# password refused; one without (as the new-account path creates it, then links it) allowed.
# The account: one with a password, enabled, confirmed, without two-step authentication (added
# below, for allow)
echo "== third-party logins: never linked to an account that has a password (FXA_SSO_LINK_EXISTING)"
link_refused='Third-party sign-in refused: the account has a password (FXA_SSO_LINK_EXISTING=refuse)'
link_uid=$(fxa_sql "SELECT HEX(uid) FROM fxa.accounts a WHERE verifierSetAt > 0 AND disabledAt IS NULL AND emailVerified = 1
  AND NOT EXISTS (SELECT 1 FROM fxa.totp t WHERE t.uid = a.uid) ORDER BY createdAt LIMIT 1")
link_insert() { echo "INSERT INTO fxa.linkedAccounts (uid, id, providerId, authAt, enabled) VALUES (UNHEX('${link_uid}'), 'ffs-e2e-link-$1', $1, 1, 1)"; }
links() { fxa_sql "SELECT COUNT(*) FROM fxa.linkedAccounts WHERE id LIKE 'ffs-e2e-link-%'"; }
account_links() { fxa_sql "SELECT COUNT(*) FROM fxa.linkedAccounts WHERE uid = UNHEX('$1')"; }
# both triggers, as fxa-policy makes them
link_guard() { fxa_sql "SELECT COUNT(*) FROM information_schema.triggers WHERE trigger_schema = 'fxa' AND event_object_table = 'linkedAccounts' AND action_timing = 'BEFORE'
  AND ((trigger_name = 'ffs_link_guard' AND event_manipulation = 'INSERT') OR (trigger_name = 'ffs_link_guard_update' AND event_manipulation = 'UPDATE'))"; }
check "$([ -n "${link_uid}" ] && echo 1) $(link_guard) $(as_ffs_admin 'SELECT ffs.link_guard_triggers()')" "1 2 2" \
  "fxa-policy installed the link guard (FXA_SSO_LINK_EXISTING=refuse in .env), its two triggers, as ffs_admin sees them (ffs.link_guard_triggers())"
# fxa-policy only warns when its function doesn't count both (the accounts start anyway): the
# hard check is here, on MySQL, MariaDB and your own server
policy_log=$(dc logs --no-log-prefix fxa-policy 2>&1)
check "$(grep -q 'a login is never linked to an account that has a password' <<< "${policy_log}" && echo ran) $(grep -c 'WARNING: the link guard' <<< "${policy_log}")" "ran 0" \
  "fxa-policy's own check of the link guard: no warning (ffs.link_guard_triggers() counted both)"
# the bodies compared byte for byte, case included: MariaDB's information_schema compares text
# without case, the same body in capitals must not count as the trigger
check "$(fxa_sql "SELECT COUNT(*), SUM(CAST(TRIM(ACTION_STATEMENT) AS BINARY) = CAST(UPPER(TRIM(ACTION_STATEMENT)) AS BINARY)) FROM information_schema.triggers WHERE trigger_name IN ('ffs_link_guard', 'ffs_link_guard_update')" | tr '\t' ' ')" "2 0" \
  "the comparison of the triggers' bodies is case-sensitive on this server (CAST ... AS BINARY)"
check "$(fxa_sql "SELECT COUNT(DISTINCT DEFINER), MAX(DEFINER) = (SELECT DEFINER FROM information_schema.triggers WHERE trigger_name = 'ffs_signup_policy') FROM information_schema.triggers WHERE trigger_name IN ('ffs_link_guard', 'ffs_link_guard_update')" | tr '\t' ' ')" "1 1" \
  "the link guard installed by the sign-up policy's user (the DEFINER of ffs_signup_policy)"
for provider in 1 2 3; do
  check "$(as_fxa_auth "$(link_insert "${provider}")" | grep -cF "${link_refused}") $(links)" "1 0" \
    "the link of a login (providerId ${provider}) to an account with a password refused, as fxa-auth's user"
done
# the new-account path: the account made without a password (verifierSetAt 0), then linked; rolled back
check "$(as_fxa_auth "START TRANSACTION; UPDATE fxa.accounts SET verifierSetAt = 0 WHERE uid = UNHEX('${link_uid}'); $(link_insert 3); SELECT COUNT(*) FROM fxa.linkedAccounts WHERE id = 'ffs-e2e-link-3'; ROLLBACK") $(links) $(fxa_sql "SELECT verifierSetAt > 0 FROM fxa.accounts WHERE uid = UNHEX('${link_uid}')")" "1 0 1" \
  "an account without a password (a new third-party login's) is linked"

# through the accounts API as Firefox's pages call it (POST /v1/linked_account/login, the code of
# the provider's redirect), Google's and Apple's logins from the test's provider (tests/mock_idp.mjs:
# the code is the id_token's claims), to fxa-auth-sso: the same auth server on the same
# databases, with its local mock IdP support, which is for NODE_ENV=dev only (tests/compose/fxa.yml)
echo "== third-party sign-in through the accounts API (/v1/linked_account/login) and the test's provider (mock-idp, fxa-auth-sso)"
# the OAuth clients and scopes, which an auth server writes at its start from its config
oauth_config() { fxa_sql "SELECT (SELECT GROUP_CONCAT(CONCAT_WS('/', HEX(id), name, HEX(hashedSecret), redirectUri, trusted, canGrant, publicClient, allowedScopes) ORDER BY id) FROM fxa_oauth.clients),
  (SELECT GROUP_CONCAT(CONCAT(scope, '/', hasScopedKeys) ORDER BY scope) FROM fxa_oauth.scopes)"; }
oauth_before=$(oauth_config)
check "$(grep -c 'apps/oldsync/1' <<< "${oauth_before}")" 1 "fxa_oauth's clients and scopes read (the comparison after the dev-mode auth server)"
dc up -d --no-deps --scale mock-idp=1 --scale fxa-auth-sso=1 mock-idp fxa-auth-sso > "${WORK}/fxa-auth-sso.log" 2>&1
for _ in $(seq 1 300); do [ "$(state mock-idp Health.Status) $(state fxa-auth-sso Health.Status)" = "healthy healthy" ] && break; sleep 1; done
check "$(state mock-idp Health.Status) $(state fxa-auth-sso Health.Status)" "healthy healthy" "the test's sign-in provider and the auth server that trusts it run (mock-idp, fxa-auth-sso)"
# sso_login <google|apple> <email> <sub>: "<body> <HTTP status>"
sso_login() {
  local code
  code=$(printf '{"sub":"%s","email":"%s","email_verified":true}' "$3" "$2" | base64 | tr -d '\n=' | tr '+/' '-_')
  dc exec -T syncstorage curl -s -m 30 -w ' %{http_code}' -H 'Content-Type: application/json' \
    -d "{\"provider\":\"$1\",\"code\":\"${code}\"}" http://fxa-auth-sso:9000/v1/linked_account/login < /dev/null
}
errno_of() { grep -o '"errno":[0-9]*' <<< "$1" | cut -d: -f2; }
# the emails Mailpit caught for an address
mails() { dc exec -T syncstorage curl -s -m 10 "http://mailpit:8025/api/v1/search?query=to:$1" < /dev/null | grep -o '"messages_count":[0-9]*' | cut -d: -f2; }
# what the auth server logs of a refusal: the request's summary, 500 and errno 999 (the
# database's message only at its trace level)
refused_logged() { dc logs --no-log-prefix fxa-auth-sso 2>&1 | grep -F 'request.summary' | grep -F '"path":"/v1/linked_account/login"' | grep -cF '"errno":999'; }
link_email=$(fxa_sql "SELECT email FROM fxa.accounts WHERE uid = UNHEX('${link_uid}')")
link_mails=$(mails "${link_email}")
logged_before=$(refused_logged)
for provider in google apple; do
  out=$(sso_login "${provider}" "${link_email}" "ffs-e2e-${provider}-password")
  check "${out##* } $(errno_of "${out}") $(account_links "${link_uid}") $(fxa_sql "SELECT verifierSetAt > 0 FROM fxa.accounts WHERE uid = UNHEX('${link_uid}')")" "500 999 0 1" \
    "a ${provider} login with the email of an account that has a password: refused (500, errno 999), nothing linked, the account as it was"
done
check "$(( $(refused_logged) - logged_before ))" 2 "the auth server's log has both refusals (request.summary: 500, errno 999, /v1/linked_account/login)"
# a new email: the account made without a password, then linked; one the sign-up policy refuses: none
new_email=ffs-e2e-sso-$(date +%s)@example.com
out=$(sso_login google "${new_email}" ffs-e2e-google-new)
new_uid=$(fxa_sql "SELECT HEX(uid) FROM fxa.accounts WHERE normalizedEmail = '${new_email}'")
check "${out##* } $(fxa_sql "SELECT verifierSetAt FROM fxa.accounts WHERE uid = UNHEX('${new_uid}')") $(fxa_sql "SELECT providerId FROM fxa.linkedAccounts WHERE uid = UNHEX('${new_uid}')")" "200 0 1" \
  "a google login with a new email: its account made without a password, then linked"
out=$(sso_login apple ffs-e2e-sso@example.org ffs-e2e-apple-refused)
check "${out##* } $(errno_of "${out}") $(fxa_sql "SELECT COUNT(*) FROM fxa.accounts WHERE normalizedEmail = 'ffs-e2e-sso@example.org'")" "500 999 0" \
  "an apple login with an email the sign-up policy refuses (the trigger on fxa.accounts): 500, errno 999, no account"
# a link moved to the account with a password, as an UPDATE or an upsert (not what FxA does
# today): refused as fxa-auth's user; a change that keeps the account passes
check "$(as_fxa_auth "UPDATE fxa.linkedAccounts SET uid = UNHEX('${link_uid}') WHERE uid = UNHEX('${new_uid}')" | grep -cF "${link_refused}") $(account_links "${new_uid}") $(account_links "${link_uid}")" "1 1 0" \
  "UPDATE of a link onto an account with a password refused, as fxa-auth's user (ffs_link_guard_update)"
check "$(as_fxa_auth "INSERT INTO fxa.linkedAccounts (uid, id, providerId, authAt, enabled) VALUES (UNHEX('${new_uid}'), 'ffs-e2e-google-new', 1, 1, 1) ON DUPLICATE KEY UPDATE uid = UNHEX('${link_uid}')" | grep -cF "${link_refused}") $(account_links "${new_uid}") $(account_links "${link_uid}")" "1 1 0" \
  "INSERT ... ON DUPLICATE KEY UPDATE moving a link onto an account with a password refused"
check "$(as_fxa_auth "UPDATE fxa.linkedAccounts SET authAt = authAt + 1 WHERE uid = UNHEX('${new_uid}'); SELECT ROW_COUNT()")" 1 "an UPDATE of a link that keeps its account passes"
# a link made before the password keeps signing in after it (docs: the query that finds them,
# the DELETE that unlinks)
fxa_sql "UPDATE fxa.accounts SET verifierSetAt = UNIX_TIMESTAMP() * 1000 WHERE uid = UNHEX('${new_uid}')" > /dev/null
out=$(sso_login google "${new_email}" ffs-e2e-google-new)
links_with_password="SELECT HEX(l.uid) AS uid, a.email, l.providerId, l.id AS login, FROM_UNIXTIME(l.authAt / 1000) AS last_used
  FROM fxa.linkedAccounts l JOIN fxa.accounts a ON a.uid = l.uid
  WHERE a.verifierSetAt > 0"
check "${out##* } $(fxa_sql "${links_with_password}" | cut -f1,3 | tr '\t' ' ' | paste -sd, -)" "200 ${new_uid} 1" \
  "a link made before the password still signs in once it is set, the query of the docs lists it (and only it)"
fxa_sql "DELETE FROM fxa.linkedAccounts WHERE uid = UNHEX('${new_uid}') AND providerId = 1;" > /dev/null
out=$(sso_login google "${new_email}" ffs-e2e-google-new)
check "${out##* } $(account_links "${new_uid}")" "500 0" "unlinked as the docs say: the same login refused now"
as_ffs_admin "CALL ffs.disable_account(UNHEX('${new_uid}')); CALL ffs.delete_account(UNHEX('${new_uid}'))" > /dev/null
check "$(fxa_sql "SELECT COUNT(*) FROM fxa.accounts WHERE uid = UNHEX('${new_uid}')")" 0 "the third-party account deleted again"
check "$(mails "${link_email}")" "${link_mails}" "no email to the account with a password for the refused logins"

set_env FXA_SSO_LINK_EXISTING allow
dc run --rm --no-deps fxa-policy > "${WORK}/fxa-policy-link.log" 2>&1
check "$? $(link_guard) $(as_ffs_admin 'SELECT ffs.link_guard_triggers()') $(grep -c 'FXA_SSO_LINK_EXISTING=allow' "${WORK}/fxa-policy-link.log")" "0 0 0 1" "FXA_SSO_LINK_EXISTING=allow: fxa-policy drops the link guard, and warns"
as_fxa_auth "$(link_insert 3)" > /dev/null
check "$(links)" 1 "with allow, a login linked to an account with a password, as before"
fxa_sql "DELETE FROM fxa.linkedAccounts WHERE id LIKE 'ffs-e2e-link-%'" > /dev/null
# through the API, with two-step authentication on the account: linked, the "New account linked"
# email sent, and the session waits for the code (the second step stays)
since=$(fxa_sql "SELECT UNIX_TIMESTAMP() * 1000")
since=${since%.*}
fxa_sql "INSERT INTO fxa.totp (uid, sharedSecret, epoch, createdAt, verified, enabled) VALUES (UNHEX('${link_uid}'), 'ffse2etotpsecret', 0, ${since}, 1, 1)" > /dev/null
out=$(sso_login google "${link_email}" ffs-e2e-google-allow)
for _ in $(seq 1 30); do [ "$(mails "${link_email}")" -gt "${link_mails}" ] && break; sleep 1; done
check "${out##* } $(grep -o '"verificationMethod":"[^"]*"' <<< "${out}") $(account_links "${link_uid}") $(fxa_sql "SELECT COUNT(*) FROM fxa.sessionTokens s JOIN fxa.unverifiedTokens u ON u.tokenId = s.tokenId WHERE s.uid = UNHEX('${link_uid}') AND s.createdAt >= ${since}") $(( $(mails "${link_email}") - link_mails ))" \
  '200 "verificationMethod":"totp-2fa" 1 1 1' "with allow: a login linked to an account with a password and 2-step on, an email sent, the session still waiting for the code"
fxa_sql "DELETE FROM fxa.linkedAccounts WHERE uid = UNHEX('${link_uid}')" > /dev/null
fxa_sql "DELETE FROM fxa.totp WHERE uid = UNHEX('${link_uid}')" > /dev/null
fxa_sql "DELETE FROM fxa.unverifiedTokens WHERE tokenId IN (SELECT tokenId FROM fxa.sessionTokens WHERE uid = UNHEX('${link_uid}') AND createdAt >= ${since})" > /dev/null
fxa_sql "DELETE FROM fxa.sessionTokens WHERE uid = UNHEX('${link_uid}') AND createdAt >= ${since}" > /dev/null
check "$(account_links "${link_uid}") $(fxa_sql "SELECT COUNT(*) FROM fxa.totp WHERE uid = UNHEX('${link_uid}')")" "0 0" "the account as it was before"
# the dev auth server and its provider gone again (0 replicas, as in tests/compose/fxa.yml)
check "$(oauth_config)" "${oauth_before}" "the dev-mode auth server left fxa_oauth's clients and scopes as fxa-auth has them (not those of FxA's config/dev.json)"
dc rm -sf fxa-auth-sso mock-idp > /dev/null 2>&1
set_env FXA_SSO_LINK_EXISTING ""
dc run --rm --no-deps fxa-policy > "${WORK}/fxa-policy-link.log" 2>&1
check "$? $(link_guard) $(grep -c 'FXA_SSO_LINK_EXISTING=refuse' "${WORK}/fxa-policy-link.log")" "0 2 1" "FXA_SSO_LINK_EXISTING empty: refuse, the link guard back"
# from refuse: an invalid value changes nothing (read as allow, it would drop both triggers)
set_env FXA_SSO_LINK_EXISTING sometimes
dc run --rm --no-deps fxa-policy > "${WORK}/fxa-policy-link.log" 2>&1
check "$? $(grep -c 'FXA_SSO_LINK_EXISTING="sometimes" is not valid: refuse' "${WORK}/fxa-policy-link.log") $(link_guard) $(as_ffs_admin 'SELECT ffs.link_guard_triggers()')" "1 1 2 2" \
  "fxa-policy refuses FXA_SSO_LINK_EXISTING=sometimes before any change (the link guard kept), and says why"
set_env FXA_SSO_LINK_EXISTING refuse
# a start with the triggers as they are leaves them alone: no moment without them, and two runs
# at once cannot collide on them (information_schema's CREATED: made again, a newer time)
fxa_triggers() { fxa_sql "SELECT GROUP_CONCAT(CONCAT(TRIGGER_NAME, '@', CREATED) ORDER BY TRIGGER_NAME) FROM information_schema.triggers WHERE trigger_schema = 'fxa' AND trigger_name LIKE 'ffs\_%'"; }
triggers_before=$(fxa_triggers)
sleep 1
dc run --rm --no-deps fxa-policy > "${WORK}/fxa-policy-link.log" 2>&1
check "$? $(fxa_triggers) $(grep -c 'WARNING: the link guard' "${WORK}/fxa-policy-link.log")" "0 ${triggers_before} 0" "fxa-policy again: the sign-up policy's and the link guard's triggers left as they were, not dropped and made again (and no warning)"
# the shared comparison (fxa-policy's and the function's) is byte for byte: the same trigger, by
# the same DEFINER, with its body differing in case only (BEGIN as begin) is not counted, and
# fxa-policy replaces it (MariaDB's information_schema compares text without case)
guard_definer=$(fxa_sql "SELECT DEFINER FROM information_schema.triggers WHERE trigger_schema = 'fxa' AND trigger_name = 'ffs_link_guard_update'")
guard_body=$(fxa_sql "SELECT HEX(ACTION_STATEMENT) FROM information_schema.triggers WHERE trigger_schema = 'fxa' AND trigger_name = 'ffs_link_guard_update'" \
  | python3 -c 'import sys; b = bytes.fromhex(sys.stdin.read().strip()).decode(); print(b.replace("BEGIN", "begin", 1) if b.startswith("BEGIN") else "")')
fxa_sql "DROP TRIGGER fxa.ffs_link_guard_update" > /dev/null
# (the client splits at each ; of the body otherwise: another delimiter, as for any CREATE TRIGGER)
fxa_sql "DELIMITER //
CREATE DEFINER = '${guard_definer%@*}'@'${guard_definer##*@}' TRIGGER fxa.ffs_link_guard_update BEFORE UPDATE ON fxa.linkedAccounts FOR EACH ROW ${guard_body} //" > /dev/null
check "$([ -n "${guard_body}" ] && echo 1) $(link_guard) $(fxa_sql "SELECT DEFINER = '${guard_definer}' AND LEFT(ACTION_STATEMENT, 5) = BINARY 'begin' FROM information_schema.triggers WHERE trigger_schema = 'fxa' AND trigger_name = 'ffs_link_guard_update'") $(as_ffs_admin 'SELECT ffs.link_guard_triggers()')" "1 2 1 1" \
  "the link guard's update trigger made again by its own DEFINER, its body in another case only (begin): ffs.link_guard_triggers() counts only the other one"
dc run --rm --no-deps fxa-policy > "${WORK}/fxa-policy-link.log" 2>&1
check "$? $(as_ffs_admin 'SELECT ffs.link_guard_triggers()') $(fxa_sql "SELECT LEFT(ACTION_STATEMENT, 5) = BINARY 'BEGIN' FROM information_schema.triggers WHERE trigger_schema = 'fxa' AND trigger_name = 'ffs_link_guard_update'") $(grep -c 'WARNING: the link guard' "${WORK}/fxa-policy-link.log")" "0 2 1 0" \
  "fxa-policy again: the trigger differing in case only replaced (not taken as unchanged), no warning"
# what the admin UI reads counts a trigger as fxa-policy makes it: one with that name but another
# body (made here by the database's root, another DEFINER too) is not the link guard, and
# fxa-policy replaces it
fxa_sql "DROP TRIGGER fxa.ffs_link_guard_update" > /dev/null
fxa_sql "CREATE TRIGGER fxa.ffs_link_guard_update BEFORE UPDATE ON fxa.linkedAccounts FOR EACH ROW BEGIN END" > /dev/null
check "$(link_guard) $(as_ffs_admin 'SELECT ffs.link_guard_triggers()')" "2 1" "a link guard trigger changed: ffs.link_guard_triggers() counts only the one as fxa-policy makes it"
dc run --rm --no-deps fxa-policy > "${WORK}/fxa-policy-link.log" 2>&1
check "$? $(as_ffs_admin 'SELECT ffs.link_guard_triggers()') $(fxa_sql "SELECT COUNT(*) FROM information_schema.triggers WHERE trigger_name = 'ffs_link_guard_update' AND action_statement LIKE '%NEW.uid <> OLD.uid%'")" "0 2 1" \
  "fxa-policy again: the changed trigger replaced"
check "$(grep -c 'WARNING: the link guard' "${WORK}/fxa-policy-link.log")" 0 "and its function counts both again (no warning)"
if runs admin; then
  check "$(dc config 2> /dev/null | sed -n '/^  ffs-admin:/,/^  [a-z]/p' | grep -cE '^ +FXA_SSO_LINK_EXISTING: "?refuse"?$')" 1 \
    "the admin UI gets FXA_SSO_LINK_EXISTING, to check the link guard against it"
fi
if [ "${FXA_DB_CONTAINERS:-1}" = 1 ] && runs admin; then
  echo "== access managed elsewhere: ffs_access keeps the sign-up allowlist and disables accounts by email, the admin UI read-only"
  ACCESS_PW="access$(date +%s)"
  set_env FXA_ACCESS_DB_PASSWORD "${ACCESS_PW}"
  set_env ADMIN_ACCESS_EXTERNAL 1
  set_env FXA_SIGNUP_ALLOWLIST ""
  dc run --rm --no-deps fxa-policy > "${WORK}/fxa-policy-access.log" 2>&1
  check "$? $(fxa_sql "SELECT GROUP_CONCAT(entry) FROM ffs.signup_allowlist")" "0 @example.com" "fxa-policy with ADMIN_ACCESS_EXTERNAL: the allowlist's rows left as they are"
  check "$(link_guard) $(as_fxa_auth "$(link_insert 3)" | grep -c 'FXA_SSO_LINK_EXISTING=refuse') $(links)" "2 1 0" "with ADMIN_ACCESS_EXTERNAL the link guard is the same"
  as_ffs_access() { dc exec -T -e MYSQL_PWD="${ACCESS_PW}" fxa-db "${DB_CLIENT}" -uffs_access -h 127.0.0.1 --protocol=tcp -sN -e "$1" < /dev/null 2>&1 | grep -v '^WARNING: '; }
  access_grants() { as_ffs_access 'SHOW GRANTS' | grep -cE 'GRANT (SELECT, INSERT, DELETE ON `?ffs`?\.`?signup_allowlist`?|EXECUTE ON PROCEDURE `?ffs`?\.`?((disable|enable|delete)_account_by_email|disable_accounts_not_allowed)`?) '; }
  check "$(access_grants) $(as_ffs_access 'SHOW GRANTS' | grep -c ' ON ')" "5 6" "ffs_access: the allowlist's rows, the three procedures by email and the sweep, nothing else"
  # the database enforces it too (docs/admin/accounts.md#the-database-enforces-it-too): the admin
  # UI's ffs_admin reads the sign-up policy and its allowlist, and changes neither
  admin_writes() {
    echo "$(as_ffs_admin "INSERT INTO ffs.signup_allowlist (entry) VALUES ('e2e-admin@example.net')" | grep -cE 'denied')" \
      "$(as_ffs_admin "UPDATE ffs.settings SET value = value WHERE name = 'signups'" | grep -cE 'denied')" \
      "$(as_ffs_admin "SELECT COUNT(*) > 0 FROM ffs.settings")"
    fxa_sql "DELETE FROM ffs.signup_allowlist WHERE entry = 'e2e-admin@example.net'" > /dev/null
  }
  check "$(admin_writes) $(grep -c 'ffs_admin: SELECT only on ffs.settings and ffs.signup_allowlist' "${WORK}/fxa-policy-access.log")" "1 1 1 1" \
    "ADMIN_ACCESS_EXTERNAL=1: ffs_admin reads ffs.settings, the database refuses it an INSERT into ffs.signup_allowlist and an UPDATE of ffs.settings"
  dc run --rm --no-deps tokenserver_db_init > /dev/null 2>&1
  check "$? $(ts_sql "SELECT config_value FROM config WHERE config_key = 'allowed_accounts'")" "0 external" "the init container with ADMIN_ACCESS_EXTERNAL=1"
  dc up -d --no-deps ffs-admin > "${WORK}/admin-external.log" 2>&1
  for _ in $(seq 1 60); do [ "$(state ffs-admin Health.Status)" = healthy ] && break; sleep 5; done
  check "$(state ffs-admin Health.Status)" healthy "the admin UI restarted with ADMIN_ACCESS_EXTERNAL=1"
  # room on the Sync server for the account test_fxa_external.py syncs (max users is read-only
  # in the admin UI with the mode), as it was afterwards
  max_users_before=$(ts_sql "SELECT config_value FROM config WHERE config_key = 'max_users'")
  ts_sql "UPDATE config SET config_value = 'unlimited' WHERE config_key = 'max_users'" > /dev/null
  dc run --rm -T --no-deps --user root \
    -v "${TESTS}:/tests:ro" -v "${PROJECT}_caddy-ca:/caddy-ca:ro" \
    -e REQUESTS_CA_BUNDLE=/caddy-ca/root.crt \
    -e FXA_CONTENT_URL -e FXA_AUTH_URL -e FXA_PROFILE_URL -e SYNC_PUBLIC_URL -e MAILPIT_URL=http://mailpit:8025 \
    -e ADMIN_URL=https://admin.fxa.test -e ADMIN_PASSWORD -e FXA_DIRECT_URL=http://fxa-auth:9000 -e ADMIN_FXA_CLIENT_ID \
    "${ACCESS_RUN[@]}" -e PYTHONPATH=/app:/app/tools:/tests -e PYTHONDONTWRITEBYTECODE=1 \
    -e FXA_TEST_DB_URL="mysql://${FXA_MYSQL_USER}:${FXA_MYSQL_PASSWORD}@${FXA_MYSQL_HOST}:${FXA_MYSQL_PORT}/fxa" \
    -e FXA_ACCESS_DB_URL="mysql://ffs_access:${ACCESS_PW}@${FXA_MYSQL_HOST}:${FXA_MYSQL_PORT}/ffs" \
    --entrypoint /bin/sh syncstorage \
    -c "cd /app && $(pytest_sh "/tests/test_fxa_external.py")" < /dev/null
  rc=$?
  ts_sql "UPDATE config SET config_value = '${max_users_before}' WHERE config_key = 'max_users'" > /dev/null
  [ "${rc}" = 0 ] || admin_log
  check "${rc}" 0 "a sign-up refused, allowed once ffs_access adds it; disabled (signed out), enabled and deleted by email; the access tokens of an account disabled by email or by the sweep refused by fxa-auth and the tokenserver within 30 s (the admin UI revokes them in Redis); the sign-ups read-only in the admin UI; its Enable refused off the list, its Delete leaves the list alone; the sweep disables an account whose primary email left the list, its brake refuses (SQLSTATE 45001) and changes nothing"
  # ffs_admin itself, not only through the admin UI (docs/admin/accounts.md#the-database-enforces-it-too):
  # the account test_fxa_external.py left disabled and off the list
  left_uid=$(fxa_sql "SELECT HEX(uid) FROM fxa.accounts WHERE normalizedEmail LIKE 'ffs-external-left-%' AND disabledAt IS NOT NULL ORDER BY createdAt DESC LIMIT 1")
  left_email=$(fxa_sql "SELECT normalizedEmail FROM fxa.accounts WHERE uid = UNHEX('${left_uid}')")
  check "$(as_ffs_admin "CALL ffs.enable_account(UNHEX('${left_uid}'))" | grep -c 'not on the access list managed elsewhere') $(fxa_sql "SELECT disabledAt IS NOT NULL FROM fxa.accounts WHERE uid = UNHEX('${left_uid}')")" "1 1" \
    "ADMIN_ACCESS_EXTERNAL=1: CALL ffs.enable_account as ffs_admin refused for an email off the list, and says why"
  # the procedures made again at every start: their grants given again, the rows kept
  dc run --rm --no-deps fxa-policy > /dev/null 2>&1
  check "$? $(access_grants) $(fxa_sql "SELECT GROUP_CONCAT(entry) FROM ffs.signup_allowlist")" "0 5 @example.com" "fxa-policy again: ffs_access keeps its grants, the rows stay"
  set_env FXA_SIGNUP_ALLOWLIST alice@example.org
  dc run --rm --no-deps fxa-policy > "${WORK}/fxa-policy-access.log" 2>&1
  check "$? $(grep -c 'leave FXA_SIGNUP_ALLOWLIST empty' "${WORK}/fxa-policy-access.log")" "1 1" "fxa-policy refuses a FXA_SIGNUP_ALLOWLIST with ADMIN_ACCESS_EXTERNAL, and says why"
  # the mode off, the password kept: no sweep, ffs_access keeps the allowlist and the procedures by email
  set_env ADMIN_ACCESS_EXTERNAL ""
  set_env FXA_SIGNUP_ALLOWLIST @example.com
  dc run --rm --no-deps fxa-policy > /dev/null 2>&1
  check "$? $(fxa_sql "SELECT COUNT(*) FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA = 'ffs' AND ROUTINE_NAME = 'disable_accounts_not_allowed'") $(access_grants) $(as_ffs_access 'SHOW GRANTS' | grep -c 'disable_accounts_not_allowed') $(as_ffs_access 'CALL ffs.disable_accounts_not_allowed(1000)' | grep -cE '^ERROR (1370|1305) ')" \
    "0 0 4 0 1" "ADMIN_ACCESS_EXTERNAL off, FXA_ACCESS_DB_PASSWORD kept: ffs.disable_accounts_not_allowed dropped, ffs_access has no grant on it, a CALL refused"
  # off again: no password, no ffs_access
  set_env FXA_ACCESS_DB_PASSWORD ""
  set_env ADMIN_ACCESS_EXTERNAL ""
  set_env FXA_SIGNUP_ALLOWLIST @example.com
  dc run --rm --no-deps fxa-policy > /dev/null 2>&1
  check "$? $(fxa_sql "SELECT COUNT(*) FROM mysql.user WHERE user = 'ffs_access'")" "0 0" "FXA_ACCESS_DB_PASSWORD empty again: ffs_access removed"
  check "$(admin_writes)" "0 0 1" "ADMIN_ACCESS_EXTERNAL off again: ffs_admin writes the sign-up policy and its allowlist again"
  # and the procedures of before: Enable without asking the policy, Delete takes the email off the list
  as_ffs_admin "CALL ffs.enable_account(UNHEX('${left_uid}'))" > /dev/null
  check "$(fxa_sql "SELECT disabledAt IS NULL FROM fxa.accounts WHERE uid = UNHEX('${left_uid}')")" 1 "ADMIN_ACCESS_EXTERNAL off again: ffs.enable_account enables an email off the list, as before"
  fxa_sql "INSERT IGNORE INTO ffs.signup_allowlist (entry) VALUES ('${left_email}')" > /dev/null
  as_ffs_admin "CALL ffs.disable_account(UNHEX('${left_uid}'))" > /dev/null
  as_ffs_admin "CALL ffs.delete_account(UNHEX('${left_uid}'))" > /dev/null
  check "$(fxa_sql "SELECT COUNT(*) FROM fxa.accounts WHERE uid = UNHEX('${left_uid}')") $(fxa_sql "SELECT COUNT(*) FROM ffs.signup_allowlist WHERE entry = '${left_email}'")" "0 0" \
    "ADMIN_ACCESS_EXTERNAL off again: ffs.delete_account takes the email off the allowlist, as before"
  dc run --rm --no-deps tokenserver_db_init > /dev/null 2>&1
  check "$? $(ts_sql "SELECT config_value FROM config WHERE config_key = 'allowed_accounts'")" "0 off" "the init container without ADMIN_ACCESS_EXTERNAL"
  dc up -d --no-deps ffs-admin > "${WORK}/admin-external.log" 2>&1
  for _ in $(seq 1 60); do [ "$(state ffs-admin Health.Status)" = healthy ] && break; sleep 5; done
  check "$(state ffs-admin Health.Status)" healthy "the admin UI restarted without ADMIN_ACCESS_EXTERNAL"
fi
if [ "${FXA_ACCOUNT_EVENTS}" = true ]; then
  echo "== the security history turned off again (the default): nothing more recorded"
  set_env FXA_ACCOUNT_EVENTS false
  dc up -d --no-deps fxa-auth ffs-admin > "${WORK}/events-off.log" 2>&1
  for _ in $(seq 1 60); do [ "$(state fxa-auth Health.Status)" = healthy ] && [ "$(state ffs-admin Health.Status)" = healthy ] && break; sleep 5; done
  check "$(state fxa-auth Health.Status) $(state ffs-admin Health.Status)" "healthy healthy" "accounts service and admin UI restarted with FXA_ACCOUNT_EVENTS=false"
  off_since=$(fxa_sql "SELECT UNIX_TIMESTAMP() * 1000")
  # a sign-up and a sign-in, and the account page says how to turn it on
  admin_tests "-k test_security_history_off"
  check "$?" 0 "the account page without the security history"
  check "$(fxa_sql "SELECT COUNT(*) FROM fxa.securityEvents WHERE createdAt >= ${off_since%.*}") $(fxa_sql "SELECT COUNT(*) > 0 FROM fxa.securityEvents")" "0 1" \
    "no security event recorded with FXA_ACCOUNT_EVENTS=false, those of before kept"
fi
fi

if [ -z "${RERUN:-}" ] && [ "${FXA_DB_CONTAINERS:-1}" = 1 ] && [ "${SYNC_DB_CONTAINERS:-1}" = 1 ]; then
  echo "== backups of the accounts and of Sync, the accounts restored into a scratch database"
  dc exec -T backup-fxa sh /ffs-backup/backup.sh now > "${WORK}/backup.log" 2>&1
  check "$?" 0 "a backup of the accounts databases"
  # the sync scope records the accounts' run too (the accounts image has no client for PostgreSQL)
  dc exec -T backup sh /ffs-backup/backup.sh now >> "${WORK}/backup.log" 2>&1
  check "$?" 0 "a backup of the Sync databases"
  [ "${FAILED}" = 0 ] || tail -5 "${WORK}/backup.log"
  check "$(admin_sql "SELECT scope FROM ffs_backups WHERE ok = 1 AND bytes > 0 ORDER BY scope" | sort -u | paste -sd' ')" "accounts sync" "both runs in ffs_backups"
  run_dir=$(dc exec -T backup-fxa sh -c 'ls -1 /backups/accounts | tail -1' | tr -d '\r')
  check "$(dc exec -T backup-fxa sh -c "cd /backups/accounts/${run_dir} && for f in *.sql.gz; do gzip -t \$f && echo \$f; done" | LC_ALL=C sort | paste -sd' ')" \
    "ffs.sql.gz fxa.sql.gz fxa_oauth.sql.gz fxa_profile.sql.gz pushbox.sql.gz" "the five accounts databases, each passing gzip -t"
  # a restore as docs/backups.md#restore says (the same definer user, root here), into a scratch database
  accounts=$(fxa_sql "SELECT COUNT(*) FROM fxa.accounts")
  dc exec -T -e MYSQL_PWD="${FXA_MYSQL_PASSWORD}" backup-fxa sh -c "${DB_CLIENT} -h fxa-db -uroot -e 'CREATE DATABASE ffs_restore_test' &&
    gunzip -c /backups/accounts/${run_dir}/fxa.sql.gz | ${DB_CLIENT} -h fxa-db -uroot ffs_restore_test" > "${WORK}/restore.log" 2>&1
  check "$?" 0 "the dump of fxa restores"
  [ "${FAILED}" = 0 ] || tail -5 "${WORK}/restore.log"
  check "$(fxa_sql "SELECT COUNT(*) FROM ffs_restore_test.accounts")" "${accounts}" "the restored copy has every account (${accounts})"
  routines() { fxa_sql "SELECT COUNT(*) FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA = '$1'"; }
  check "$(routines ffs_restore_test)" "$(routines fxa)" "and its procedures"
  fxa_sql "DROP DATABASE ffs_restore_test" > /dev/null
  check "$(fxa_sql "SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = 'ffs_restore_test'")" 0 "scratch database dropped"
  # a password with the option file's escapes (\\ \n \s \"), on a scratch database and directory
  pw='b\\k\n\s"q\'
  fxa_sql "SET SESSION sql_mode = 'NO_BACKSLASH_ESCAPES'; CREATE DATABASE ffs_pw_test; CREATE TABLE ffs_pw_test.t (i INT);
    CREATE USER 'ffs_pw_test'@'%' IDENTIFIED BY '${pw}'; GRANT ALL ON ffs_pw_test.* TO 'ffs_pw_test'@'%'" > /dev/null
  bk_pw() { dc exec -T -e FXA_DB_USER=ffs_pw_test -e FXA_DB_PASSWORD="$1" -e FXA_DATABASES=ffs_pw_test -e BACKUP_DIR=/tmp/ffs-pw-test \
    backup-fxa sh /ffs-backup/backup.sh now >> "${WORK}/backup.log" 2>&1; }
  bk_pw "${pw}"
  check "$?" 0 "a backup with backslashes in the password"
  bk_pw "${pw}
x"
  check "$?" 1 "a password with a line break refused"
  check "$(grep -c 'ffs_pw_test has a line break' "${WORK}/backup.log")" 1 "with a clear error"
  dc exec -T backup-fxa rm -rf /tmp/ffs-pw-test
  fxa_sql "DROP USER 'ffs_pw_test'@'%'; DROP DATABASE ffs_pw_test" > /dev/null
  # the admin UI sees both, within HEALTH_CHECK_SECONDS (5)
  for _ in $(seq 1 30); do
    shown=$(dc exec -T syncstorage curl -s -H 'Authorization: Bearer ffs-test-metrics-token' http://ffs-admin:8080/metrics | grep -c '^ffs_backup_last_ok{scope="[a-z]*"} 1$')
    [ "${shown}" = 2 ] && break
    sleep 1
  done
  check "${shown}" 2 "the admin UI sees both backups (ffs_backup_last_ok)"
fi

if [ -z "${SKIP_BROWSER:-}" ] && runs browser; then
  echo "== real Firefox: sign-up on one profile, sync to a second one"
  # tagged by its files: built once, the same for runs next to each other
  BROWSER_IMAGE=ffs-fxa-browser:src-$(src_hash "${TESTS}/browser")
  docker image inspect "${BROWSER_IMAGE}" > /dev/null 2>&1 || one_at_a_time browser-build docker build -q -t "${BROWSER_IMAGE}" "${TESTS}/browser" > /dev/null ||
    check build failed "Firefox test image"
  # (Mozilla's latest release, tests/browser/Dockerfile: the first suspect when only these fail)
  echo "Firefox test image ${BROWSER_IMAGE}: $(docker run --rm "${BROWSER_IMAGE}" firefox --version 2> /dev/null)"
  # on a failure, the page source and a screenshot of each Firefox window: written in the
  # container's /tmp, copied out (docker cp: owned by this user) to a new private directory,
  # kept when not empty (CI uploads it: browser-pages-<job> in .github/workflows)
  browser=${PROJECT}-browser
  docker rm -f "${browser}" > /dev/null 2>&1
  # with access control (FFS_ACCESS), its own tests first
  access_tests=""
  [ "${FFS_ACCESS}" = none ] || access_tests=/tests/test_fxa_access.py
  docker run --name "${browser}" --network "${PROJECT}_default" --shm-size 1g \
    -v "${TESTS}:/tests:ro" -v "${PROJECT}_caddy-ca:/caddy-ca:ro" -e BROWSER_ARTIFACTS=/tmp/ffs-browser-artifacts \
    -e FXA_CONTENT_URL -e MAILPIT_URL=http://mailpit:8025 -e PYTHONDONTWRITEBYTECODE=1 \
    -e FXA_PAIRING_URL -e ADMIN_PASSWORD -e ADMIN_URL=https://admin.fxa.test -e ADMIN_FXA_CLIENT_ID \
    -e FXA_AUTH_URL -e FXA_PROFILE_URL -e SYNC_PUBLIC_URL -e FFS_ACCESS -e FXA_SYNC_CLIENTS "${ACCESS_RUN[@]}" \
    "${BROWSER_IMAGE}" sh -c "$(pytest_sh "${access_tests} /tests/test_fxa_browser.py /tests/test_fxa_pairing.py ${PYTEST_ARGS}" "grep -h FirefoxAccounts /tmp/ffs-firefox-*.log | grep -E 'ERROR|WARN' | tail -10")" < /dev/null
  check "$?" 0 "real Firefox sign-up and sync, pairing server"
  pages=$(mktemp -d "${RUNNER_TEMP:-/tmp}/ffs-browser-artifacts.XXXXXX")
  docker cp "${browser}:/tmp/ffs-browser-artifacts/." "${pages}" > /dev/null 2>&1  # (none when it passed)
  docker rm -f "${browser}" > /dev/null 2>&1
  rmdir "${pages}" 2> /dev/null || echo "the failed pages: ${pages} ($(ls "${pages}" | tr '\n' ' '))"
fi
if [ "${FXA_DB_CONTAINERS:-1}" = 0 ] && [ -z "${RERUN:-}" ]; then
  # a release that needs a grant your server lacks (docs/databases.md#when-a-release-needs-new-users-or-grants):
  # one of the sign-up policy's, revoked; fxa-db-bootstrap run again, as at the next start
  grantee=${FXA_MYSQL_POLICY_USER:-${FXA_MYSQL_USER}}
  echo "== a release that needs a grant the server lacks (TRIGGER on fxa for ${grantee}): $([ -n "${DB_BOOTSTRAP:-}" ] && echo "fxa-db-bootstrap gives it back" || echo "fxa-db-bootstrap stops, naming it")"
  extdb_admin -e "REVOKE TRIGGER ON \`fxa\`.* FROM '${grantee}'@'%';" < /dev/null
  trigger_grant() { extdb_admin -e "SELECT COUNT(*) FROM mysql.db WHERE Db = 'fxa' AND User = '${grantee}' AND Trigger_priv = 'Y';" < /dev/null; }
  check "$(trigger_grant)" 0 "TRIGGER on fxa revoked from ${grantee}"
  dc up -d --no-deps --force-recreate fxa-db-bootstrap > /dev/null 2>&1
  bootstrap_rc=$(timeout 600 docker wait "$(dc ps -a -q fxa-db-bootstrap)")
  if [ -n "${DB_BOOTSTRAP:-}" ]; then
    check "${bootstrap_rc} $(trigger_grant) $(dc logs fxa-db-bootstrap 2>&1 | grep -c "drift from the setup migrations, run again as ${FXA_DB_BOOTSTRAP_USER}")" "0 1 1" \
      "fxa-db-bootstrap found the drift and ran the setup migrations again as ${FXA_DB_BOOTSTRAP_USER} (the account of db/mysql/setup/fxa-bootstrap only): the grant back"
  else
    check "${bootstrap_rc} $(dc logs fxa-db-bootstrap 2>&1 | grep -c "'${grantee}' lacks TRIGGER on \`fxa\`: GRANT SELECT, UPDATE, DELETE, TRIGGER, EXECUTE ON \`fxa\`.\* TO '${grantee}'@'%' WITH GRANT OPTION;") $(dc logs fxa-db-bootstrap 2>&1 | grep -c 'Run database-setup-fxa.sql again')" \
      "1 1 1" "fxa-db-bootstrap stops, naming the missing grant and database-setup-fxa.sql to run again"
    extdb_admin < "${WORK}/database-setup.sql" > /dev/null
    dc up -d --no-deps --force-recreate fxa-db-bootstrap > /dev/null 2>&1
    check "$(timeout 600 docker wait "$(dc ps -a -q fxa-db-bootstrap)") $(trigger_grant)" "0 1" "the SQL run again: fxa-db-bootstrap passes"
  fi
fi
echo "== admin UI"
for _ in $(seq 1 60); do [ "$(state ffs-admin Health.Status)" = healthy ] && break; sleep 1; done
check "$(state ffs-admin Health.Status)" healthy "admin UI container healthcheck"
check "$(admin_errors | wc -l)" 0 "no background errors in the admin UI logs"
admin_errors | tail -5
echo "== every container that keeps running healthy, the one-shot ones exited 0"
check "$(compose_healthy 300 dc)" "all healthy" "every long-running container healthy (docker compose ps), the one-shot ones exited 0"
[ "${FAILED}" = 0 ] || for s in fxa-auth syncstorage; do echo "---- ${s}"; dc logs --tail 30 "${s}" 2>&1; done

[ ${FAILED} = 0 ] && echo "RESULT fxa: all checks passed" || echo "RESULT fxa: some checks FAILED"
exit ${FAILED}

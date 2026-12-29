# Changelog

What changed for those who run firefox-sync. A release gets the entries of Unreleased: see [Releasing](docs/development/releasing.md#releases).

## Unreleased

### Breaking

### Added

### Changed

### Fixed

### Security

## v2026.12.29 — 2026-12-29

### Added

- Self-hosted accounts: sign-in with your own OpenID Connect provider (Keycloak, Authentik and the like), a "Continue with" button with its name on the accounts pages. Off by default: turn it on with `FXA_SSO_OIDC_ENABLED=true` and the provider's `FXA_SSO_OIDC_*` settings (Helm: `fxa.sso.oidc`), and register `<FXA_CONTENT_URL>/post_verify/third_party_auth/callback?provider=oidc` at the provider. Accounts are linked by the email the provider says is verified, so read the warning first: the provider must mark an email verified only when the user owns it. Our accounts images carry the upstream patch [mozilla/fxa#22141](https://github.com/mozilla/fxa/pull/22141); Mozilla's own images don't have it. See [Your own OpenID Connect provider](docs/accounts.md#your-own-openid-connect-provider).

### Fixed

- Self-hosted accounts: the "Continue with Google" and "Continue with Apple" buttons, which can't work self-hosted, are gone from the accounts pages. Our accounts images now carry the upstream fix [mozilla/fxa#22130](https://github.com/mozilla/fxa/pull/22130), so the pages follow the `GOOGLE_AUTH_ENABLED=false` and `APPLE_AUTH_ENABLED=false` the stack sets since v2026.12.21; nothing to change in `.env`. Mozilla's own images still show them. See [The buttons](docs/accounts.md#the-buttons).
- Self-hosted accounts: a profile picture uploaded on the account settings page no longer goes back to the letter avatar a few seconds later (#31). Upstream's profile server took every avatar whose address starts with `FXA_PROFILE_URL` for a letter avatar, and the stack serves the uploaded pictures from `FXA_PROFILE_URL/img/`: the next profile load selected a letter avatar instead and deleted the picture's row from the database, in every release before this one, with Mozilla's accounts images too, in compose, the Quadlets and the chart. Our accounts images now carry the upstream fix, [mozilla/fxa#22129](https://github.com/mozilla/fxa/pull/22129); nothing to change in `.env`. Mozilla's own images get it from the release that `config/fxa/fixed-in` names. The pictures' files were kept in the `fxa-profile-images` volume: upload a picture again, or give an account back the one it had. On MySQL, the database's binary log names the account of each deleted picture for 30 days: [db/mysql/repair/avatar-owners.sh](db/mysql/repair/avatar-owners.sh) lists them as uids, and fails, saying why, when it can't use the log. [db/mysql/repair/avatar-restore.sh](db/mysql/repair/avatar-restore.sh) `--emails` shows the verified emails of those uids, and `--uid --id --base` puts a picture back; it takes only uids and ids of 32 hex characters, and changes nothing for an unknown account, a wrong `FXA_PROFILE_URL`, a letter avatar or a picture another account has. See [Troubleshooting](docs/troubleshooting.md#a-profile-picture-goes-back-to-the-letter-avatar) and [Profile pictures](docs/accounts.md#profile-pictures).

## v2026.12.28 — 2026-12-28

### Fixed

- Self-hosted accounts: Firefox for Android (and forks with its client id) and Firefox for iOS could not sign in. Right after the email the accounts pages said `Something went wrong. Error details: Invalid redirect parameter`. Firefox for Android and iOS sign in over the WebChannel without a redirect URI, so the pages check the first one their client is registered with, your server's `/oauth/success/<client>`, and hand the Sync keys only to the redirect URIs of `scopedKeys.validation`. Mozilla's default lists `https://accounts.firefox.com/oauth/success/<client>`, never your server's. Desktop, registered first with the WebChannel URN that the default lists, was not affected. The content server now gets that list from `FXA_CONTENT_URL`, the same with compose, the Quadlets and the Helm chart: for Sync, your `/oauth/success/<client>` of Firefox for Android, iOS and the Reference Browser and the WebChannel URNs, and no keys for the content server's other scopes (Lockbox, Notes, Send...), whose clients are not here. Firefox for iOS should work the same way, but nobody has tried it on a device yet. A `SCOPED_KEYS_VALIDATION` that is set but empty or not a JSON object now stops `fxa-content` with a message that says so, instead of the content server's own JSON error. If you set `SCOPED_KEYS_VALIDATION` by hand, remove it after the upgrade: it replaces the whole list. Releases up to v2026.12.21. See [Phones](docs/accounts.md#phones) and [Invalid redirect parameter](docs/troubleshooting.md#invalid-redirect-parameter).
- MariaDB and MySQL, your own server or database with a collation of its own: with `SYNC_ALLOWED_ACCOUNTS` on, every sign-up failed, listed accounts too, and so did the admin UI's Approve, Allow a uid, Remove and Reject, with `ERROR 1267 (HY000) ... Illegal mix of collations` in the Sync server's log. That is a server whose `collation-server` is set (`utf8mb4_general_ci` or `utf8mb4_unicode_ci`, as distribution and MySQL 5.7-era configurations often have it), a database created with `COLLATE`, or one created in `utf8mb4` before the server's upgrade to MariaDB 11.2 or MySQL 8. The init container passed, so it showed only at the first sign-up. The allowlist's routines compared its tables, made in the server's default collation for `utf8mb4`, with values in the database's. They now name the collation of each comparison, and new installs create the allowlist's tables in `utf8mb4_bin`. Existing tables keep theirs: nothing to change in the database. The allowlist's uids now match exactly: rows another system writes into `sync_allowed_accounts` (`ADMIN_ACCESS_EXTERNAL`) must be lowercase hex, as [documented](docs/admin/accounts.md#access-managed-elsewhere). Releases v2026.11.08 to v2026.12.21; the stack's own database containers were not affected. See [Server requirements](docs/databases.md#server-requirements).
- MariaDB and MySQL, a `users` table converted on the server it came from to a `utf8mb4` collation other than the database's default here (for example `ALTER TABLE users CONVERT TO CHARACTER SET utf8mb4`, against the utf8mb3 deprecation warnings) and moved here as [Migrating](docs/migrating.md#moving-the-database) says: no new account could sign up, a keys change (a password reset) failed so that account stopped syncing, and with `SYNC_ALLOWED_ACCOUNTS` the admin UI's allowlist failed to load, all with `ERROR 1267`. The max users check, the allowlist's check and the admin UI's list now compare the email in a collation they name. Releases up to v2026.12.21. Upstream's own `users` table (utf8mb3) was not affected, nor one converted to the database's own collation.
- Correction to the v2026.12.21 entry of the node load recount, no change in this release: the moved `nodes` tables come in `utf8mb4_0900_ai_ci` from MySQL 8, Mozilla's compose files among them, and in `utf8mb4_general_ci` from MariaDB before 11.2, dan-r's and jeena's images. A MariaDB before 11 dump loaded into firefox-sync on MySQL (`SYNC_DB=mysql`) hit the same `ERROR 1267` on v2026.11.08 to v2026.12.15, and v2026.12.21 fixed it too. See [Migrating](docs/migrating.md#moving-the-database).

## v2026.12.21 — 2026-12-21

### Added

- Admin UI: Prometheus `ffs_sync_tokens_refused_total`, the token requests the Sync server refused, as the Activity page counts them. It replaces subtracting `syncstorage_token_creation` from `syncstorage_token_verification` in `ffs_statsd_total`, which missed the requests without a token. See [Prometheus](docs/admin/monitoring.md#prometheus).

### Changed

- The reverse proxy's files of `proxy/` (nginx, Caddy, the bundled Caddy, Traefik's file provider and labels) answer the Sync server's `/__error__` with 404. That route is upstream's test of its error reporting: open to anyone, each request writes an error to the Sync server's log. Traefik's Sync router gets an explicit priority, the length of its old rule, so it ranks against your other routers as before. Run `./prepare_environment.sh --render-proxy` and reload your proxy to get it. With your own proxy or an Ingress controller, block it the same way: see [The error test route](docs/reverse-proxy.md#the-error-test-route).
- Admin UI: the Activity page's "tokens refused" row shows the statuses the Sync server answered them with (401, 500, 503...), from the timers of the token requests (syncstorage-rs 0.24 and later). It said 401, 500.
- Dashboards and alerts: if you graph or alert on `ffs_sync_errors_total{service="Tokenserver"}` (the tokenserver's own counts of syncstorage-rs 0.26, such as `kind="tokenserver.request.error.oauth"`) or on `kind=~"jwt.error.*"`, switch to `ffs_statsd_total{name="syncstorage_tokenserver_request_error_oauth"}` (or `syncstorage_jwt_error_decoding_error`...): `ffs_sync_errors_total` no longer has them.
- syncstorage-rs 0.26.0: the Sync server images no longer carry an upstream patch, [mozilla-services/syncstorage-rs#2811](https://github.com/mozilla-services/syncstorage-rs/pull/2811) is in the release. With 0.26.0 `/__heartbeat__` also checks the tokenserver's database (503 when it cannot reach it), and the data deletion endpoint, still off here, takes only FxA's account ids of 32 hex characters. See [Upstream patches](docs/reference/images.md#upstream-patches).
- Self-hosted accounts: the accounts pages get `GOOGLE_AUTH_ENABLED=false` and `APPLE_AUTH_ENABLED=false`. Once our accounts images carry the upstream fix that makes the pages follow them, the "Continue with Google" and "Continue with Apple" buttons, which can't work self-hosted, are gone. See [Third-party sign-in](docs/accounts.md#the-buttons).
- Smaller images, by @ajctrl: the accounts image is about 460 MB to download instead of 935 MB (2 GB unpacked instead of 3.8 GB), the Sync server images about 135 MB instead of 215-225 MB (400-450 MB unpacked instead of 710-770 MB). The accounts image no longer ships what the stack does not run: the payments builds, the development and staging builds of the settings pages and their duplicate copy, Next.js's native compiler, and build caches. The Sync server images strip the server's debug information and no longer keep the Python wheel files in a layer. To debug a crash, every release also has debug images of the Sync server with its full debug information and `RUST_BACKTRACE=1`, under their own tags: `SYNC_IMAGE_TAG=<release>-debug` or `debug-latest`. See [Images](docs/reference/images.md#sync-server) and [Troubleshooting](docs/troubleshooting.md#sync-server).

### Fixed

- MariaDB and MySQL, a database moved from another Sync server as [Migrating](docs/migrating.md#moving-the-database) says: the init container stopped at every start, so the Sync server did not start, since v2026.11.08. The moved `nodes` table keeps the collation of the old server (`utf8mb4_0900_ai_ci` from MySQL 8, `utf8mb4_general_ci` from MariaDB before 11.2: Mozilla's compose files, dan-r's and jeena's images), and the recount of the nodes' load compared its node URLs with a value in the collation of firefox-sync's database (`utf8mb4_uca1400_ai_ci` on `mariadb:lts`), which MariaDB and MySQL refuse: `ERROR 1267 (HY000) ... Illegal mix of collations ... for operation '='` in `docker compose logs tokenserver_db_init`. The comparison now names its collation. Installs that started fresh on firefox-sync, and PostgreSQL, were not affected.
- Admin UI: the last minute of counts was lost on every stop: the process exited before the recorder's last write of its metrics. It now waits for it, within the 10 seconds it takes to stop.
- Admin UI, with syncstorage-rs 0.26: a token the Sync server refused counted as two errors and two requests. 0.26 counts the tokenserver's errors itself (`syncstorage.tokenserver.request.error.oauth` and others), and the admin UI added them to the tokens refused it already counts. The tokens refused now count from the timer of each token request (syncstorage-rs 0.24 and later), so every refused request is counted once, a request without any token too, which was not counted before. Only Firefox's `GET`s count, not probes of the token URL (404, 405). A token request whose verification and timer came in different minutes counts as one request, not two. The minute you upgrade, the token requests the old admin UI wrote in that minute drop out of the Activity page's requests, once. The metrics are written by transactions, kept for the next minute when the database fails, and on a second failure written one by one within 30 seconds, dropping only a row the database refuses as data (a value out of range) so that it cannot hold the others; on any other error the rest is kept. Values that are not numbers (NaN, Inf) or over 10^9 in a line are ignored. The Activity page shows the tokenserver's own counts as an overlapping count by kind, and leaves them out of the errors, the Errors chart, the error-rate alert and `ffs_sync_errors_total`. Their counts stay in `ffs_statsd_total`. So does `jwt.error.*`, the tokenserver's own check of a token, which was counted as an error even when your accounts server then accepted the token: it shows as a verification attempt, counted nowhere. See [Errors and growth](docs/admin/monitoring.md#errors-and-growth).

### Security

- Self-hosted accounts, hardening: a third-party login is no longer linked to an existing account that has a password. The accounts service links one by its email alone, without asking for the password (an account with two-step authentication still asks for the code). No install could be reached this way: the only providers are Google and Apple, which can't work self-hosted. This is for when a provider of your own can be added. The accounts database now refuses such a link, new or moved from another account (`FXA_SSO_LINK_EXISTING=refuse`, the default; Helm `fxa.sso.linkExisting`). A first sign-in with a provider still creates its account. A link made before the account had a password keeps working: the docs have the query that finds them. `allow` restores the old behaviour. The admin UI gets the setting too and says in Needs attention when it is `allow`, or when it is `refuse` but the guard is missing (after a restore without `fxa-policy` run again, for example). See [Linking a login to an existing account](docs/accounts.md#linking-a-login-to-an-existing-account).

## v2026.12.15 — 2026-12-15

Upstream only: syncstorage-rs 0.25.2, accounts v1.350.0.

## v2026.11.30 — 2026-11-30

### Breaking

- Self-hosted accounts with an SMTP user and password on port 587: they now need the server to offer STARTTLS, see Security below. A relay without TLS gets no email until you set `ADMIN_SMTP_INSECURE_AUTH=1` or `FXA_SMTP_REQUIRE_TLS=false`.

### Added

- Access managed elsewhere, for integrators: with `ADMIN_ACCESS_EXTERNAL=1` (Helm: `admin.accessExternal`) another system decides who may use the server. The admin UI shows the limits, the allowlists and the sign-ups read-only, refuses every change of them, and asks nobody to approve an account or raise a limit. The init container and `fxa-policy` leave the rows of the allowlists to that system and refuse a `SYNC_ALLOWED_ACCOUNTS` or `FXA_SIGNUP_ALLOWLIST`. Reset and deletion of Sync data stay. With self-hosted accounts, `FXA_ACCESS_DB_PASSWORD` (Helm: `fxa.accessDbPassword`) gives that system a database user, `ffs_access`, for the sign-up allowlist and to disable, enable or delete accounts by email. With the mode on, `ffs_access` can also call `ffs.disable_accounts_not_allowed(p_max)` at every reconcile: it disables, and signs out, every enabled account whose current primary email the sign-up policy refuses, such as one whose owner changed it after signing up. It counts first, and with more than `p_max` to disable it changes nothing and fails with SQLSTATE `45001`, so a list emptied by mistake cannot disable everyone. See [The sweep](docs/admin/accounts.md#the-sweep). The access tokens of an account disabled by email or by the sweep, which fxa-auth keeps in Redis where the database cannot reach them, are revoked by the admin UI within about 5 seconds: the procedures queue the account in `ffs.pending_revocations`, which `ffs_access` cannot read. Without the admin UI running they stay valid until they expire (`FXA_ACCESS_TOKEN_LIFETIME`), and in every case a Sync token already handed out works for up to an hour: see [What is revoked when](docs/admin/accounts.md#what-is-revoked-when). The database enforces the mode too: at every start the init container and `fxa-policy` take back the admin UI's database grants on max users, the allowlists and the sign-up policy, and give them again once it is off, and a setup check compares the grants with the mode. With self-hosted accounts the admin UI's Enable then refuses an account whose current primary email the sign-up policy refuses ("not on the access list managed elsewhere"), the same rule as the sweep, and its Delete leaves the sign-up allowlist to that system; Disable stays. On MariaDB and MySQL the admin UI's reader now gets `EXECUTE` per procedure instead of on the whole tokenserver database, in both modes. On your own MariaDB or MySQL server that takes `GRANT OPTION` for the tokenserver's user, once: without it the init container keeps the database-wide grant, and with `ADMIN_ACCESS_EXTERNAL` on it does not start, see [The database enforces it too](docs/admin/accounts.md#the-database-enforces-it-too). See [Access managed elsewhere](docs/admin/accounts.md#access-managed-elsewhere).
- Helm: `admin.passwordSignIn: false` turns the admin UI's password sign-in off, with single sign-on or a trusted header: no `ADMIN_PASSWORD` is generated or passed, one already in the Secret is not used. See [Ways to sign in](docs/admin/signing-in.md#ways-to-sign-in).

### Changed

- Self-hosted accounts: when Redis does not answer, the admin UI's Disable, Sign out everywhere and Delete no longer leave the account's access tokens valid until they expire. The account stays queued in `ffs.pending_revocations`, and the admin UI revokes its access tokens once Redis answers, trying every 5 seconds. See [What is revoked when](docs/admin/accounts.md#what-is-revoked-when).

### Fixed

- Admin UI, PostgreSQL: the Event log setup check no longer warns when the Sync tables belong to a superuser that only runs the migrations: it checks the role the Sync server connects as. See [Setup checks](docs/admin/monitoring.md).

### Security

- Self-hosted accounts with `FXA_SIGNUPS=allowlist`: the sign-up allowlist no longer lets in look-alikes of its entries. It was compared in the database server's default collation, which on MySQL (`utf8mb4_0900_ai_ci`) and recent MariaDB (`utf8mb4_uca1400_ai_ci`) ignores accents and character widths, and on older MariaDB (`latin1_swedish_ci`) most accents, so with `alice@example.org` or `@example.org` listed, `alice@exämple.org` or one with a full-width `ｅ` could create an account, on a domain anyone can register. Now an email matches byte for byte after lower-casing, and one beyond ASCII only an entry that spells it out; one whose lower-casing changes a character's size (the Kelvin sign) is refused. The procedures by email and the deletion's removal of the allowlist row compare byte for byte too. Every install with the sign-up allowlist since v2026.11.08 is affected. The fix applies at the next start of `fxa-policy`, which converts the column of `ffs.signup_allowlist` once. Accounts created before stay: look for emails beyond ASCII in the admin UI. See [Sign-ups](docs/admin/accounts.md#sign-ups).
- Self-hosted accounts: the SMTP password and the emails go over STARTTLS only. Until now the accounts used STARTTLS only when the server offered it, so anyone between them and the SMTP server could remove it and read `FXA_SMTP_PASS` and the sign-in codes. `FXA_SMTP_REQUIRE_TLS` (Helm: `smtp.requireTLS`) decides. Empty, the default: required with `FXA_SMTP_USER` and `FXA_SMTP_PASS` over STARTTLS, unless `ADMIN_SMTP_INSECURE_AUTH`, as the admin UI already does. `true` requires it also without a password. It works with every accounts image, through the auth server's config file. See [Email](docs/accounts.md#email).

## v2026.11.23 — 2026-11-23

### Changed

- PostgreSQL 19: a new install on the stack's PostgreSQL container is pinned to 19, the major of `postgres:latest` now. An install on 18 stays on 18. Moving it to 19 takes a backup, the new major and a restore, tested from 18 to 19: see [PostgreSQL](docs/upgrading.md#postgresql).
- The accounts on MySQL 9 (`mysql:lts`) now work with Mozilla's own images too, from v1.350.0 on: Mozilla released the driver change our images carried. `prepare_environment.sh` writes `FXA_MYSQL_IMAGE=mysql:lts` for any accounts image of v1.350.0 or later, and `mysql:8` with `FXA_MYSQL_ARGS` only for older ones. See [MySQL 9](docs/accounts.md#mysql-9).

### Fixed

- With your own PostgreSQL server, the setup and `--upgrade` no longer pin `SYNC_POSTGRES_IMAGE`. There it is only the client of `db-bootstrap` and the backups, and pinned to 18 its `pg_dump` refused a server on 19. A pin already in `.env` stays, with a note: remove the line to follow `postgres:latest`. See [PostgreSQL](docs/databases.md#postgresql).

## v2026.11.16 — 2026-11-16

Upstream only: syncstorage-rs 0.25.0, accounts v1.349.0.

## v2026.11.08 — 2026-11-08

### Breaking

- The first release since commit ca9101d (October 2026), the layout this repository had until now. How to upgrade from it: [The earlier firefox-sync release](docs/upgrading.md#the-earlier-firefox-sync-release).
- The compose files moved to `compose/`. With `COMPOSE_FILE=docker-compose.postgres.yml` compose stops until you run `./prepare_environment.sh --upgrade`, which writes the new names and `COMPOSE_PROJECT_NAME`. Without `COMPOSE_FILE`, `docker-compose.yml` still works and finds the same containers. See [Files that moved](docs/upgrading.md#files-that-moved).
- To upgrade with docker compose: `git pull`, `./prepare_environment.sh --upgrade`, then `docker compose pull && docker compose up -d`. See [With docker compose](docs/upgrading.md#with-docker-compose).
- To upgrade with the Quadlets: stop the units, `git pull`, `./prepare_environment.sh --upgrade` (it renders the units again from your `.env`, every password kept), pull the images, start them. See [With Quadlets](docs/upgrading.md#with-quadlets). The new units mount files of the checkout: keep it where it is.
- With Watchtower, a `docker compose pull` on a timer or `podman auto-update` on the `-latest` tags, the new images run with your files and `.env` of before: that works and changes nothing you set. The new features need the upgrade above. See [Watchtower and podman auto-update](docs/upgrading.md#watchtower-and-podman-auto-update).
- The Sync settings have the `SYNC_` prefix (`MAX_USERS` is `SYNC_MAX_USERS`, `SYNCSTORAGE_DOMAIN` is `SYNC_PUBLIC_URL`...). The old names still work for now; `--upgrade` renames them. See [Renamed settings](docs/upgrading.md#renamed-settings).
- The MariaDB containers no longer upgrade their data when `mariadb:lts` moves to a new major: `--upgrade` pins the major the data has, and the containers refuse data of another major. PostgreSQL stays on 18. See [Database majors](docs/upgrading.md#database-majors).
- `config/nginx/syncstorage-rs-example.conf` is gone: the setup and `--upgrade` write the reverse proxy's configuration into `proxy/` and move your `config/nginx/syncstorage-rs.conf` into `proxy/old/`. The Sync host needs `client_max_body_size 10m;`. See [Reverse proxy](docs/reverse-proxy.md).
- The init container stops, and the Sync server with it, on a `SYNC_MAX_USERS` it cannot read (empty or not a number), on a placeholder of `.env-example`, and on a setting given under both its old and new name. Before, a broken limit let nobody new in. See [SYNC_MAX_USERS](docs/limits.md#sync_max_users).
- Installs older than ca9101d are not covered by `--upgrade`: move their databases as in [Moving the database](docs/migrating.md#moving-the-database).

### Added

- An optional admin UI: accounts, storage, health, setup checks, an event log, Prometheus metrics, and a page to connect Firefox (a `user.js` download, QR codes). See [Admin UI](docs/admin/README.md).
- Alerts by email, or to Slack, Discord, Teams, ntfy, Gotify, Telegram, Matrix or a webhook. See [Alerts](docs/admin/alerts.md).
- Invite-only Sync (`SYNC_ALLOWED_ACCOUNTS`), off unless you set it. `SYNC_MAX_USERS` also takes `unlimited` and `initial:N` (managed in the admin UI). See [Limits](docs/limits.md).
- Optional nightly backups of every database, and restores. See [Backups](docs/backups.md).
- Experimental self-hosted Mozilla accounts, with every telemetry path off. See [Self-hosted accounts](docs/accounts.md).
- A Helm chart for Kubernetes. See [Helm](docs/install/helm.md).
- MySQL for the Sync databases (`SYNC_DB=mysql`), and the Quadlets on PostgreSQL. See [Databases](docs/databases.md).
- Your own database server, its SQL as numbered setup migrations applied or checked at every start. See [Your own server](docs/databases.md#your-own-server).
- The reverse proxy's configuration for nginx, Caddy and Traefik in `proxy/`, or a bundled Caddy. See [Reverse proxy](docs/reverse-proxy.md).
- A setup asked one component at a time, with a review before it writes anything; `--upgrade` and `--render-units` for an install that runs. See [Docker compose](docs/install/compose.md).
- Healthchecks for every long-running container.
- This changelog, and the docs as a website.

### Changed

- Releases are now `vYYYY.MM.DD`, cut after the weekly builds only when this changelog or an upstream version (syncstorage-rs, the accounts, the pairing server, the upstream patches) changed; their notes list both. The image tags stay as they were (`syncstorage-rs-mysql-latest`, `-<release>`, `-<release>-<build date>`...). See [Releasing](docs/development/releasing.md#releases).
- syncstorage-rs 0.24.1, with the [upstream patches](docs/reference/images.md#upstream-patches) these images carry.
- A new install publishes the Sync server on `127.0.0.1` only. An install from before keeps its `CONTAINER_EXPORT_PORT`. With no port set at all it is `127.0.0.1:5000`, before a random port on every interface.
- `PODMAN.md` is now [Podman](docs/install/podman.md); `syncstorage-rs-init/` and `syncstorage-rs-init-postgres/` are now `db/mysql/init/` and `db/postgres/init/`.
- The admin UI, when you turn it on, compares the running versions with the newest releases on GitHub (`ADMIN_UPDATE_CHECK`) and checks your public URLs every hour (`ADMIN_PUBLIC_CHECK`). Set them to `false` to stop that. See [Settings](docs/reference/settings.md).
- The accounts images carry Mozilla's switch to the mysql2 driver, [mozilla/fxa#21709](https://github.com/mozilla/fxa/pull/21709) (merged, not in a release yet), instead of our mozilla/fxa#21554, plus [mozilla/fxa#21731](https://github.com/mozilla/fxa/pull/21731): with mysql2, a wrong `FXA_MYSQL_PASSWORD` made `fxa-migrations` exit without an error instead of stopping at once with `Access denied`. Images with either pull request in their label work on MySQL 9. See [Upstream patches](docs/reference/images.md#upstream-patches).

### Fixed

- nginx refused Sync requests over 1 MB (large batches): the configuration it gets now accepts 10 MB.
- The migrations step no longer hangs when syncstorage-rs does not stop: it is killed 30 s after SIGTERM.
- The init containers' wait for the database says why it waits.

### Security

- On PostgreSQL the Sync server connects as a role of its own that is no superuser (`SYNC_POSTGRES_APP_USER`, set by `--upgrade`).
- The admin UI has database users and a database of its own, out of the Sync server's reach (`ADMIN_DB_PASSWORD`, set by `--upgrade`).
- The Sync server and its migrations run without raw sockets (`cap_drop: NET_RAW`).
- No passwords on command lines or in healthchecks; the Quadlets keep their secrets in environment files readable by you only, not in the units.

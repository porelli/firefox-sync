# Self-hosted Mozilla accounts

By default Firefox signs in with Mozilla accounts (`accounts.firefox.com`), and only the Sync data is on your server. This page adds the accounts service too, so that signing in, the account keys and the Sync data all stay on your server. Set up the Sync server first, with your install page from [the documentation](README.md).

Mozilla does not support self-hosting its accounts service, and changes it every couple of weeks. A new release is published here only after the tests passed with it. Pin `FXA_VERSION` to choose when you take one, see [Upgrading](upgrading.md#self-hosted-accounts).

## Requirements

- The accounts image, about 460 MB to download and 2 GB unpacked. By default it is this project's build of Mozilla's newest tested release, for amd64 and arm64. Which images you can use: [Images](reference/images.md#accounts).
- 3-4 GB of RAM for the whole stack.
- An SMTP server. New accounts and new sign-ins are confirmed with a code sent by email, so without it nobody can sign up. The admin UI can send its alerts through the same server, see [Alerts](admin/alerts.md).
- A database: the stack's `fxa-db` container, or your own server. See [MySQL or MariaDB](#mysql-or-mariadb).
- Four host names behind your reverse proxy, with HTTPS: `accounts.`, `api.`, `profile.` and `sync.`. What each one proxies to: [Host names and ports](reverse-proxy.md#host-names-and-ports).

## Set up

`prepare_environment.sh` does the whole setup, for docker compose and for Quadlets.

1. Run it, and choose `self-hosted` for "Which accounts people sign in with" (`accounts=self-hosted` by [name](install/compose.md#answers-by-name)):

   ```bash
   ./prepare_environment.sh
   ```

   Its part about the accounts asks for their three public URLs (by default `accounts.`, `api.` and `profile.` under your domain, see [The public addresses](install/compose.md#the-public-addresses)), the [database](#mysql-or-mariadb) of the accounts, your SMTP server, [who can sign up](#who-can-sign-up), the most accounts, the [security history](#security-history) and, with docker compose, your own [pairing server](reverse-proxy.md#pairing). It generates the secrets and points the Sync server to your accounts. With docker compose, it sets `COMPOSE_FILE` so that `docker compose up -d` starts everything. The configuration of the reverse proxy, in `proxy/`, gets their hosts too ([Reverse proxy](reverse-proxy.md#host-names-and-ports)).
1. With the admin UI, choose `accounts` for how admins sign in, then give the admins' emails (only those get in, not every account) and the public URL of the admin UI. See [Signing in](admin/signing-in.md#self-hosted-accounts).
1. Start everything. With docker compose:

   ```bash
   docker compose up -d
   ```

   With Quadlets, start the accounts' units as in [Podman](install/podman.md#self-hosted-accounts).

   The first start takes a few minutes: the databases are created, then the keys are generated.
1. [Set up Firefox](firefox.md#self-hosted-accounts).

The keys are kept in the `fxa-keys` volume. Don't lose it: without it every session becomes invalid. Back it up with the databases, see [Backups](backups.md#what-to-keep).

With the Helm chart there is no `prepare_environment.sh`: the values do it, see [Self-hosted accounts](install/helm.md#self-hosted-accounts). The keys are on a PVC there: see [The signing keys](install/helm.md#the-signing-keys).

### Set up by hand

1. Fill in the `SELF-HOSTED MOZILLA ACCOUNTS` section of `.env`:
    - the three URLs: `FXA_CONTENT_URL`, `FXA_AUTH_URL` and `FXA_PROFILE_URL`;
    - a different random value for each `FXA_*_SECRET`, `FXA_FLOW_ID_KEY`, `FXA_SESSION_TOKEN_HANDLE_KEY`, `FXA_CONTENT_SESSION_SECRET`, `FXA_MYSQL_PASSWORD` and `FXA_ADMIN_DB_PASSWORD`;
    - who can sign up: `FXA_SIGNUPS` and `FXA_SIGNUP_ALLOWLIST`, see [Who can sign up](#who-can-sign-up);
    - your SMTP server.
1. Point the Sync server to your accounts service instead of Mozilla's:

   ```ini
   FXA_OAUTH_SERVER_URL=http://fxa-auth:9000/v1
   FXA_EMAIL_DOMAIN=api.example.com
   ```

   `FXA_EMAIL_DOMAIN` must be the host name of `FXA_AUTH_URL`.
1. Add `compose/fxa.yml` and `compose/fxa-mysql.yml` (or [fxa-mariadb.yml](#mysql-or-mariadb)) to `COMPOSE_FILE`, see [The compose files](install/compose.md#the-compose-files).
1. Start everything:

   ```bash
   docker compose up -d
   ```

Every setting: [Settings](reference/settings.md#accounts).

## Email

The accounts send their codes, password resets and notices through the SMTP server of `FXA_SMTP_*` (with Helm, `smtp.*`). The admin UI uses the same server for its alerts and invitations, see [Alerts](admin/alerts.md#by-email).

- **Port 465**: `FXA_SMTP_SECURE=true`, TLS from the start. Nothing else to set.
- **Port 587**: `FXA_SMTP_SECURE=false`, and the connection turns to TLS with STARTTLS. By itself STARTTLS is optional: anyone on the way to the server can remove it from the server's answer, and then get `FXA_SMTP_PASS` and the emails in clear. `FXA_SMTP_REQUIRE_TLS` decides:

| `FXA_SMTP_REQUIRE_TLS` (Helm `smtp.requireTLS`) | The accounts |
|---|---|
| empty (the default) | require STARTTLS when they send a password: `FXA_SMTP_USER` and `FXA_SMTP_PASS` set, `FXA_SMTP_SECURE=false`, `ADMIN_SMTP_INSECURE_AUTH` not on. Otherwise as `false` |
| `1`, `true` or `yes` | always STARTTLS before the password and the email. A server that offers no STARTTLS, or one that fails it, gets nothing: the email is not sent |
| `0`, `false` or `no` | STARTTLS only when the server offers it, else the password and the email in clear |

The empty default is the admin UI's rule: it sends the password over TLS only, unless `ADMIN_SMTP_INSECURE_AUTH` is on. With a relay that has no TLS and no password (on the host, on port 25, no `FXA_SMTP_USER`) nothing changes. A relay that takes a password and has no TLS: set `ADMIN_SMTP_INSECURE_AUTH=1` (both send it in clear then) or `FXA_SMTP_REQUIRE_TLS=false` (the accounts only), a relay you trust only.

When it is on, the start of `fxa-auth` logs `SMTP: STARTTLS required`, and its log has `Warning: configuration param 'smtp.requireTLS' not declared in the schema`. That is expected: Mozilla's auth server uses the setting, but does not list it yet. The stack writes it into the auth server's config file (`config/fxa/oauth-clients.js`), so it works with every accounts image, Mozilla's too. A wrong value stops `fxa-auth` at its start with the values it takes.

If the emails stop after you turn it on, the server does not offer STARTTLS: the auth server's log has `Error upgrading connection with STARTTLS`, and the admin UI's Email (SMTP) row is down too ([Alerts](admin/alerts.md#by-email)).

## MySQL or MariaDB

Mozilla runs and supports its accounts on MySQL only, so `fxa-db` is MySQL by default. The stack can run the accounts on MariaDB instead, if you would rather run only MariaDB. Every release is tested here on both, with the same tests: sign-up, Sync, the sign-up policy, the admin UI and a real Firefox. Which versions: [Supported versions](databases.md#supported-versions).

To choose MariaDB:

- With `prepare_environment.sh`: choose `mariadb` for the engine of the accounts' database (`fxa_db=mariadb`). The default is `mysql`, whatever you chose for Sync: following Sync's default (MariaDB) would move most new installs off what Mozilla supports.
- By hand: `FXA_DB=mariadb` in `.env`. With docker compose, `compose/fxa-mariadb.yml` in place of `compose/fxa-mysql.yml` in `COMPOSE_FILE` ([The compose files](install/compose.md#the-compose-files)):

  ```ini
  COMPOSE_FILE=compose/sync.yml:compose/sync-mariadb.yml:compose/fxa.yml:compose/fxa-mariadb.yml
  ```

  With Quadlets, `prepare_environment.sh` installs `config/quadlet/fxa/mariadb/` in place of the MySQL unit.
- With the Helm chart: `fxa.database.backend: mariadb`, see [MySQL or MariaDB](install/helm.md#mysql-or-mariadb).

Choose before the first start. MariaDB gets its own volume, `fxa-db-mariadb` (Quadlets: `firefox-sync-fxa-db-mariadb`), because it cannot open MySQL's data files. Switching an existing install leaves the MySQL data in `fxa-db` and starts with no accounts. Moving the data takes a dump and a reload, which is not tested here.

Mozilla could release a migration that works on MySQL only. A release is published here once it passes on MySQL: a failure on MariaDB does not hold it back. With MariaDB, pin `FXA_VERSION`, and upgrade once a release passed the `test-mariadb` jobs of [fxa.yml](/.github/workflows/fxa.yml).

The image of `fxa-db` is `FXA_MYSQL_IMAGE` or `FXA_MARIADB_IMAGE`. Their defaults, the pins for installs from before, and moving to a newer major: [Database majors](upgrading.md#database-majors).

### MySQL 9

Mozilla's accounts used a MySQL driver that speaks `mysql_native_password` only. MySQL 8.4 has that method off by default, and MySQL 9 removed it. [mozilla/fxa#21709](https://github.com/mozilla/fxa/pull/21709), released in v1.350.0, replaces the driver with `mysql2`, which also speaks MySQL's default, `caching_sha2_password`. Every accounts image of v1.350.0 and later has it, Mozilla's too. Our images of earlier releases built since the patch have it too (in their label, [Upstream patches](reference/images.md#upstream-patches); those from before Mozilla merged it list our own pull request for the same change, mozilla/fxa#21554, and `prepare_environment.sh` counts it).

Mozilla's images before v1.350.0, and ours built before the patch, don't. With them, `fxa-db` runs `mysql:8` with `FXA_MYSQL_ARGS`, and your own server must be MySQL 8.4 with `mysql_native_password=ON`.

`prepare_environment.sh` reads the image's labels (its patches, its release, else its tag) and writes the right settings. It warns, with `--upgrade` too, when `FXA_MYSQL_IMAGE` and the image don't match. A mismatch shows as `ER_NOT_SUPPORTED_AUTH_MODE` in `fxa-migrations` and `fxa-auth`, see [Troubleshooting](troubleshooting.md#databases).

### MariaDB 12

MariaDB 12 names unnamed foreign keys `1`, `2`, and so on, where MySQL and MariaDB 11 name them `<table>_ibfk_N`. Mozilla's migrations drop foreign keys by those names, so on a new database on MariaDB 12 they stop at the first one:

```text
ER_CANT_DROP_FIELD_OR_KEY: Can't DROP FOREIGN KEY deviceCommands_ibfk_1
```

No server setting changes that. [mozilla/fxa#21494](https://github.com/mozilla/fxa/pull/21494) fixes it, and the accounts images built here have it until a release includes it ([Upstream patches](reference/images.md#upstream-patches)). With Mozilla's own images, or ours built before it, use `FXA_MARIADB_IMAGE=mariadb:11`.

`prepare_environment.sh` warns, with `--upgrade` too, when the accounts would run on MariaDB 12 or later, or on your own MariaDB server, with an image that does not have it. The admin UI does not check it: it cannot inspect images.

## Who can sign up

Anybody who can reach your accounts pages can create an account, and with it use your Sync server. `FXA_SIGNUPS` in `.env`, or the admin UI's sign-ups page, says who can:

| `FXA_SIGNUPS` | Who can create an account |
|---|---|
| `open` (default) | anybody who can reach your accounts pages |
| `allowlist` | only the emails (`alice@example.com`) and domains (`@example.com`) of `FXA_SIGNUP_ALLOWLIST`, comma-separated |
| `closed` | nobody |

An email matches an entry byte for byte after lower-casing, never an accented or full-width look-alike of it, and one beyond ASCII only an entry that spells it out: see [Sign-ups](admin/accounts.md#sign-ups).

`prepare_environment.sh` asks for the allowlist (empty: `open`). Existing accounts are never affected: disable them in the admin UI instead, see [Sign out and disable](admin/accounts.md#sign-out-and-disable).

How many accounts can be created at all, whoever signs up, is `FXA_MAX_ACCOUNTS`, see [Limits](limits.md#fxa_max_accounts).

How the policy is enforced:

- The accounts database refuses the account itself. `fxa-policy` runs before the accounts service at every start, and installs a trigger on the accounts table and the `ffs` database it reads the policy from (the trigger is left as it is when it hasn't changed, else dropped and made again: see the [link guard's](#linking-a-login-to-an-existing-account) triggers, the same). So nothing that reaches the accounts service, by any path, can create an account the policy does not allow.
- So that people see why, the admin UI also answers sign-up requests itself. Your reverse proxy sends `POST /v1/account/create` of the accounts API host name to `ADMIN_GATE_EXPORT_PORT` (`127.0.0.1:8091`), see [Host names and ports](reverse-proxy.md#host-names-and-ports). Refused sign-ups then show "The request was blocked for security reasons" instead of "Unexpected error".
- The policy itself lives in the accounts database (`ffs.settings` and `ffs.signup_allowlist`), not in `.env`. Both `.env` and the admin UI's page write it there.

`.env` and the page share the policy like this:

1. At every start, `fxa-policy` compares `FXA_SIGNUPS` and `FXA_SIGNUP_ALLOWLIST` with the values it read from `.env` at the start before. It keeps those in `ffs.settings`.
1. On the first start, or when you changed either of them in `.env`, the values of `.env` replace the policy, including what was set on the page.
1. Otherwise the policy stays as it is in the database. What you set on the page survives restarts and upgrades.

So to take the policy back from the page, change `.env` and run `docker compose up -d`. With Quadlets, change `.env`, render the units again ([Change a setting](install/podman.md#change-a-setting)) and restart `firefox-sync-fxa-policy.service`. `FXA_SIGNUPS=allowlist` with an empty `FXA_SIGNUP_ALLOWLIST` lets nobody sign up, and `fxa-policy` logs a warning. `FXA_MAX_ACCOUNTS` follows its own rules, see [Limits](limits.md#fxa_max_accounts).

The page itself (the allowlist, removing entries): [Sign-ups](admin/accounts.md#sign-ups).

## Third-party sign-in

Mozilla's accounts let people sign in with another provider: "Continue with Google" and "Continue with Apple". Self-hosted, those two can't work: the stack has no settings for a Google or Apple client of your own, and the accounts pages send people to Mozilla's, which don't accept a self-hosted server. What you can add is [your own OpenID Connect provider](#your-own-openid-connect-provider) (Keycloak, Authentik and the like), off by default.

### The buttons

The stack sets `GOOGLE_AUTH_ENABLED=false` and `APPLE_AUTH_ENABLED=false` for the accounts pages (compose, the Quadlets and the chart), with no setting to change them: with nothing to make them work, there is nothing to turn on. Our accounts images carry the upstream fix that makes the pages follow them, [mozilla/fxa#22130](https://github.com/mozilla/fxa/pull/22130) (see [Upstream patches](reference/images.md#upstream-patches)), so the buttons are gone, with the "or" above them. Mozilla's own images up to v1.350.0 at least show both buttons whatever the settings (the pages read both as text, so `false` counts as on), and they can't work.

### Your own OpenID Connect provider

With it on, the accounts pages show a "Continue with" button with your provider's name, under the email form. People sign in at your provider, and the accounts service signs them in to the Mozilla account with the same email, or creates it. Our accounts images carry this as an upstream patch, [mozilla/fxa#22141](https://github.com/mozilla/fxa/pull/22141) (see [Upstream patches](reference/images.md#upstream-patches)). Mozilla's own images up to v1.350.0 at least don't have it and ignore these settings.

!!! warning "Accounts are linked by the email your provider says is verified"
    A sign-in with the provider goes to the Mozilla account with the same email, as long as the provider says that email is verified. The accounts service doesn't ask for the account's password. So anyone who can get an address marked verified at your provider, without owning it, can sign in to the Mozilla account with that address: its settings, its devices and the sites that sign in with it. Whoever manages users at your provider can always do that: turn this on only if you trust them that far.

    Before you turn it on, make sure the provider marks an email verified only when the user really owns it:

    - Users can't set or change their email without proving they own it. In Keycloak: turn on Verify email (Realm settings > Login), and don't let users edit their email unverified: untick User under "Who can edit" of the `email` attribute (Realm settings > User profile), or, where users register themselves, use the Update email required action, which changes the address only once the new one is verified.
    - No other source has its emails taken as verified. In Keycloak: leave Trust Email off on identity providers you don't control (with sync mode `force` it applies at every login) and on LDAP or Active Directory user federation, add no mapper (on a federation, an identity provider or the accounts' client) that sets the email as verified, and don't use "Automatically set existing user" in the first broker login flow.
    - The provider's subject (`sub`) of a user never changes and is never given to someone else: don't configure one made from the email or the user name. A login is linked to its `sub`, which keeps signing in to that account.

    `FXA_SSO_LINK_EXISTING=refuse`, the default, limits the damage: a login is never linked to an account that has a password, see [Linking a login to an existing account](#linking-a-login-to-an-existing-account). The owner gets a "New account linked" email for every new link (if the accounts' email works). To undo one, unlink it in the account settings (Linked Accounts, Unlink) or delete its row as [Links to an account with a password](#links-to-an-account-with-a-password) shows, then sign out the sessions it made (Connected services in the account settings, or a password change): unlinking doesn't end them.

To turn it on:

1. At your provider, make a client for the accounts (in Keycloak, an OpenID Connect client with Client authentication on and the Standard flow), with the redirect URI `<FXA_CONTENT_URL>/post_verify/third_party_auth/callback?provider=oidc`, for example `https://accounts.example.com/post_verify/third_party_auth/callback?provider=oidc`, the query included. Make it require PKCE with S256 (in Keycloak, the client's Advanced tab, "Proof Key for Code Exchange Code Challenge Method": S256): the sign-in sends one, and only a provider that checks it binds the code to the browser that asked for it. Its id_tokens need the `email` and `email_verified` claims; the scopes asked for are `openid email`. A `name` claim, if there is one, becomes the account's display name.
2. Set, in `.env` (Helm: under `fxa.sso.oidc`):

    | `.env` | Helm | What |
    |---|---|---|
    | `FXA_SSO_OIDC_ENABLED=true` | `enabled: true` | on |
    | `FXA_SSO_OIDC_NAME` | `name` | the provider's name, for example `Example SSO`: on the button, in the linked accounts settings, in the "New account linked" email and on the "Create password to sync" page (empty: "single sign-on", and "OpenID Connect" in the email) |
    | `FXA_SSO_OIDC_ISSUER` | `issuer` | the issuer, exactly as in its id_tokens, for example `https://sso.example.com/realms/example` |
    | `FXA_SSO_OIDC_AUTHORIZATION_ENDPOINT` | `authorizationEndpoint` | the `authorization_endpoint` of `<issuer>/.well-known/openid-configuration`, for example `https://sso.example.com/realms/example/protocol/openid-connect/auth` |
    | `FXA_SSO_OIDC_CLIENT_ID` | `clientId` | the client's id |
    | `FXA_SSO_OIDC_CLIENT_SECRET` | `clientSecret` (into the Secret) | its secret; empty for a public client |

3. Apply it: `docker compose up -d`. With Quadlets, render the units again ([Change a setting](install/podman.md#change-a-setting)) and restart `firefox-sync-fxa-auth.service` and `firefox-sync-fxa-content.service`. With Helm, `helm upgrade`.

What it needs:

- The issuer and the authorization endpoint on HTTPS. `fxa-auth` fetches the issuer's discovery document, then its token endpoint and keys, so it must reach them, with a certificate it trusts (Helm: your own CA with `fxa.extraCaCerts`). The browser goes to the authorization endpoint. Plain HTTP works only on a loopback address.
- The same email at the provider as the account's, for people who already have an account. With `FXA_SSO_LINK_EXISTING=refuse`, an account that has a password can't be linked: its owner keeps signing in with the password, see [Linking a login to an existing account](#linking-a-login-to-an-existing-account).
- [Who can sign up](#who-can-sign-up) applies: a first sign-in with the provider creates an account only if the sign-up policy lets that email in.

`fxa-auth` logs `linked_account.oidc_links_by_email` at every start while the provider is on, as a reminder of the warning above. It refuses to start without an issuer or a client id, and it and `fxa-content` refuse a URL that isn't HTTPS. A failed sign-in goes back to "Enter your email"; `fxa-auth`'s log says why, under `linked_account.code_exchange_error`. If no button shows, check the client id and the authorization endpoint: the pages need both.

### Linking a login to an existing account

When someone signs in with a provider and their email already has an account, the accounts service links that login to the account by the email alone. It doesn't ask for the account's password, and sends a "New account linked" email afterwards. From then on that login signs in to the account. With two-step authentication on, the session still asks for the code before it can be used. Without it, the session can use the account's settings, its devices and the sites that sign in with it (the admin UI too, if that email is an admin), but not its Sync data, which is encrypted with a key that comes from the password.

This is how a sign-in with [your own OpenID Connect provider](#your-own-openid-connect-provider) reaches an existing account (Google and Apple can't work self-hosted). So by default the accounts database refuses that link, whichever provider it comes from:

| `FXA_SSO_LINK_EXISTING` | Helm | A login linked to an account that has a password |
|---|---|---|
| `refuse` (default, empty too) | `fxa.sso.linkExisting: refuse` | refused |
| `allow` | `fxa.sso.linkExisting: allow` | linked by the email alone, as Mozilla's accounts do |

- What is refused: a new link to an account whose password is set. A first sign-in with a provider still works: the accounts service creates the account without a password, then links it.
- An account made with a password whose email was never confirmed counts as one with a password: the first sign-in with a provider for that email is refused, so the login isn't linked to an account someone else may have made. If that account isn't theirs, delete it (in the admin UI, the accounts marked `unconfirmed`, then [Delete an account](admin/accounts.md#delete-an-account)), and their next sign-in with the provider makes a new account.
- What isn't refused: an account that has no password yet, made by an earlier sign-in with a provider, can still be linked to another login with the same email, and whoever does so can set its password. Only trust a provider whose users can't choose or change their email.
- A link made while the account had no password keeps working after a password is set: the accounts service finds that login's own link and adds none. The same goes for links made with `allow`, or before this release. [Links to an account with a password](#links-to-an-account-with-a-password) says how to find and remove them.
- How: `fxa-policy` installs two triggers on the accounts' linked-accounts table at every start: `fxa.ffs_link_guard` for a new link, and `fxa.ffs_link_guard_update` for a link moved to another account (should a later release of the accounts service re-link with an update). With `allow` it drops them. Any other value stops `fxa-policy` with an error that names the setting. It works the same with [ADMIN_ACCESS_EXTERNAL](admin/accounts.md#access-managed-elsewhere).
- When the triggers are already as this release makes them, `fxa-policy` leaves them alone (the table's name compared without case, as a server with `lower_case_table_names=1` lists it). When they change (a release with a new definition, another policy user, `allow` back to `refuse`), it drops and makes them again, as it does the [sign-up policy's](#who-can-sign-up) trigger: if `fxa-auth` takes a third-party sign-in in those few milliseconds, its link isn't checked. Two `fxa-policy` runs at that moment can make one stop with "Trigger already exists": run it again.
- What the person sees: the accounts service answers "Unexpected error" (500, errno 999). Nothing is changed and no email is sent. Its log has only the request's summary (`request.summary`, status 500, errno 999, path `/v1/linked_account/login`): the database's error, which names the setting (`Third-party sign-in refused: the account has a password (FXA_SSO_LINK_EXISTING=refuse)`), is logged at its trace level only. The accounts pages of release v1.350.0 then go back to "Enter your email" without a message (their third-party callback page does so for any error), as for a sign-up the [policy](#who-can-sign-up) refuses through a provider. A better message would need a change to the accounts pages.
- The accounts settings have no way to connect a provider to an account, only to unlink one. To let someone who already has a password sign in with a provider, set `allow` for the time it takes. With `allow`, every account is only as safe as the provider's emails.
- The admin UI gets `FXA_SSO_LINK_EXISTING` too and checks it against the accounts database: the Configuration page's Third-party sign-in row (`refuse`, `allow`, "link guard missing" when the setting is `refuse` but a trigger is gone or changed, "allow, not applied yet"), and a line in [Needs attention](admin/monitoring.md#needs-attention) when it isn't `refuse` with both triggers. A trigger counts only with the body (byte for byte) and definer `fxa-policy` gives it, the same comparison `fxa-policy` makes to leave an unchanged trigger alone. With `refuse`, `fxa-policy` checks that it counts both right after it installed them; if not, it logs a warning (`WARNING: the link guard: its triggers are installed, but ...`) and goes on: the triggers are there and refuse, only the admin UI's count of them is off, and it then shows "link guard missing". Run `fxa-policy` again; if the warning stays, report it. Until an `fxa-policy` of this release has run (the new admin UI up first in an upgrade, or an older `ffs` restored), or for the moment a run makes the check again, the admin UI can't run the check: the row then says so, as link guard missing, not as an error. A missing guard comes back with `fxa-policy` run again (`docker compose run --rm fxa-policy`, `systemctl --user restart firefox-sync-fxa-policy.service`, or a restart of the auth pod on Kubernetes).

#### Links to an account with a password

These sign in without the password (with two-step authentication on, they still ask for the code). The admin UI doesn't list linked logins. To find them, as the database's administrator:

```sql
SELECT HEX(l.uid) AS uid, a.email, l.providerId, l.id AS login, FROM_UNIXTIME(l.authAt / 1000) AS last_used
  FROM fxa.linkedAccounts l JOIN fxa.accounts a ON a.uid = l.uid
  WHERE a.verifierSetAt > 0;
```

`providerId` is the provider: 1 Google, 2 Apple, 3 your OpenID Connect provider. The owner can remove one in the account settings (Linked Accounts, Unlink). Or delete the row, with the uid and the provider of the query:

```sql
DELETE FROM fxa.linkedAccounts WHERE uid = UNHEX('<uid>') AND providerId = <providerId>;
```

The owner then signs in with their password. A new sign-in with that provider is refused, while `FXA_SSO_LINK_EXISTING` is `refuse`.

## Security history

The security history is off by default. With it on, the accounts service records every sign-in with the IP address it came from.

To turn it on, set this in `.env` (`prepare_environment.sh` asks, default no), then `docker compose up -d`:

```ini
FXA_ACCOUNT_EVENTS=true
```

The accounts service then keeps a history of every account in `fxa.securityEvents`. It records each sign-in and wrong password, password change and reset, two-step authentication turned on or off, recovery key created or removed, backup codes, secondary emails, passkeys and sign-outs. Each entry has its time, **the IP address it came from** and the browser's user agent.

The owner sees it in Recent activity of the account settings. The admin UI shows it on the account page, and alerts when a password, the primary email or a way to sign in or recover changes: see [Security history](admin/accounts.md#security-history).

With the history on, Mozilla would let later sign-ins from the same IP address skip the code sent by email for 7 days. The stack turns that off (`IP_PROFILING_RECENCY=0`): the sign-in code is asked exactly as with the history off.

<details><summary>Why: what the setting changes in Mozilla's code</summary>

Read in fxa-mono v1.347.x. The setting is `ACCOUNT_EVENTS_ENABLED` of the auth server, on in Mozilla's defaults.

- Off, the auth server replaces its `AccountEventsManager` with one that does nothing (`bin/key_server.js`). No security event is written, and Recent activity stays empty.
- On, every event is written to the accounts database. The other part of it, email events in Google's Firestore, stays off with `FIRESTORE_ENABLED=false`.
- The auth server also reads the history at sign-in. After a confirmed sign-in from an IP address, later sign-ins from it skip the email code for `IP_PROFILING_RECENCY` (7 days), the sign-ins of Firefox for Sync too. From a shared network a password alone would then be enough. The stack sets it to 0, in `compose/fxa.yml` and the Quadlets.
- The other skips don't depend on the setting. The one for a known browser (`SIGNIN_CONFIRMATION_DEVICE_FINGERPRINTING_ENABLED`) is off in Mozilla's defaults. The one for accounts created less than 48 hours ago applies either way.

</details>

Privacy, plainly:

- The IP address is stored as it is, next to a keyed hash of it (`IP_HMAC_KEY`), which therefore hides nothing. IP addresses are personal data in many countries: tell the people who use your server.
- Mozilla never prunes the history: its procedures delete it only with the account. The admin UI's daily pruning removes events older than `ADMIN_RETENTION_DAYS` (30), see [Maintenance and retention](admin/storage.md#maintenance-and-retention). Without the admin UI nothing does: run this yourself, regularly:

  ```sql
  DELETE FROM fxa.securityEvents WHERE createdAt < (UNIX_TIMESTAMP() - 30 * 86400) * 1000;
  ```

- Turning it off again stops new entries. Those already recorded stay until they are pruned or the account is deleted.
- The IP addresses are in other places too. Deleting rows of `fxa.securityEvents` leaves them there:
    - the events of kind `security` in the admin UI's event log, in its own database (see [Event log](admin/monitoring.md#event-log) to delete them);
    - the admin UI's alert emails, in the admins' mailboxes;
    - the accounts' backups: `fxa.securityEvents` is in every dump, for the newest `BACKUP_KEEP` runs.
- The admin UI reads the name, time, IP address and whether the sign-in was confirmed, not the rest. The full entry can hold the recovery phone's number.

## Telemetry

Nothing leaves the stack. The accounts services send no telemetry, metrics or error reports to Mozilla or anybody else. Mozilla's defaults already send little from a self-hosted install. The stack also turns every one of these paths off by name, so that a default that changes in a new release cannot turn one on.

The settings are in one file, [config/fxa/no-telemetry.env](/config/fxa/no-telemetry.env). Every accounts service reads it: compose (`env_file` in `compose/fxa.yml`), the Quadlets (`EnvironmentFile=`) and the Helm chart (its copy, `files/fxa/no-telemetry.env`, as the first env entries of every accounts container). Each service reads its own settings and ignores the rest. It is not a setting of `.env`: edit the file only to turn something on knowingly.

The one exception is `GLEAN_SERVER_ENDPOINT`, set in the content server's environment because it is your `FXA_CONTENT_URL`. The accounts pages run Glean whatever `GLEAN_ENABLED` and `GLEAN_UPLOAD_ENABLED` say: while nobody is signed in always, for a signed-in account when its data collection switch (below) is on. They send their pings to `GLEAN_SERVER_ENDPOINT`, and to Mozilla's `incoming.telemetry.mozilla.org` when it is empty. Here they go to the accounts pages themselves, which answer 404 and keep nothing: the content server logs the request's path, not what it carried.

| What | Where it would go | Mozilla's default | Here |
| --- | --- | --- | --- |
| Glean in the accounts pages: usage pings from the browser | `incoming.telemetry.mozilla.org` (`GLEAN_SERVER_ENDPOINT`) | on in the pages (see below), Mozilla's endpoint | `GLEAN_ENABLED=false`, `GLEAN_UPLOAD_ENABLED=false`, and `GLEAN_SERVER_ENDPOINT` the accounts pages themselves (`FXA_CONTENT_URL`) |
| Glean events of the content and auth servers | their logs, which Mozilla's own deployment ships to its telemetry | on | `CONTENT_SERVER_GLEAN_ENABLED=false`, `AUTH_GLEAN_ENABLED=false` |
| Amplitude events | the logs, which Mozilla ships to Amplitude | on | `AMPLITUDE_ENABLED=false` (auth), `AMPLITUDE_DISABLED=true` (content) |
| The pages' flow events | the content server's log | on | `FLOW_METRICS_DISABLED=true` |
| Sentry error reports, of the servers and of the pages | the Sentry project of `SENTRY_DSN` | none (empty) | `SENTRY_DSN` empty |
| StatsD metrics | `DD_AGENT_HOST` (auth), `METRIC_HOST` (content), `PAIR_STATSD_HOST` (pairing server) | off, off, `localhost:8125` | `STATSD_ENABLE=false`, `METRIC_ENABLED=false`, `PAIR_STATSD_HOST` empty |
| OpenTelemetry traces | Google Cloud Trace or an OTLP collector | off | `TRACING_GCP_EXPORTER_ENABLED=false`, `TRACING_OTEL_EXPORTER_ENABLED=false`, `TRACING_SAMPLE_RATE=0` |
| Nimbus experiments | Mozilla's Cirrus service (`NIMBUS_CIRRUS_HOST`) | off | `NIMBUS_ENABLED=false` |
| The pairing server's IP reputation | an IP reputation service | none (empty) | `PAIR_IP_REPUTATION_SERVER` empty |

The other Mozilla and Google services the accounts service knows (Firestore, SNS, the customs server, Twilio, the GeoIP lookup) are off too, in the environment of each service: see [What works](#what-works).

Two things still reach Mozilla, by design and only when someone uses them: pairing a phone with a QR code goes through Mozilla's channel server unless you [run your own](reverse-proxy.md#pairing), and Firefox's send tab uses Mozilla's push service. Firefox itself has its own telemetry, its own setting in Firefox.

**The switch in the account settings.** The account settings show "Allow Mozilla accounts to send technical and interaction data to Mozilla" under Data collection and use. It is part of Mozilla's pages, kept as it is. It stores a preference for that account (`metricsOptOutAt` in the accounts database) and tells the Firefox signed in to it. Off, the pages run no Glean while that account is signed in; on, they send their pings to themselves, as above. Nothing reaches Mozilla either way.

To be sure it stays so:

- The admin UI's setup check **Telemetry of the accounts pages** reads the settings the accounts pages run with, every hour, and warns when Glean, Sentry or Nimbus is on, or the Glean endpoint is not the accounts pages themselves (empty is Mozilla's), naming where the data would go ([Setup checks](admin/monitoring.md#setup-checks)).
- The real-Firefox tests ([Testing](development/testing.md)) record every request the accounts pages and the admin UI make, and fail on any to a host outside the stack.

## Profile pictures

A picture uploaded on the account settings page is saved in the `fxa-profile-images` volume (the Helm chart: the `<release>-firefox-sync-fxa-profile-images` PVC) and served from `FXA_PROFILE_URL/img/a/<id>`. The files are named by a random id, not by the account. An account without a picture gets a letter avatar, the first letter of its display name or email, from `FXA_PROFILE_URL/v1/avatar/<letter>`.

Upstream's profile server, in Mozilla's releases up to v1.350.0 at least, takes any avatar whose address starts with its public address, `FXA_PROFILE_URL`, for a letter avatar. Self-hosted, the uploaded pictures are served from that host too. So the next time the profile loads, a few seconds after the upload, the picture goes back to the letter avatar and the profile server deletes the picture's row from the database. The file stays in the volume. Every release of firefox-sync before the fix had it, with Mozilla's accounts images as well as ours, and compose, the Quadlets and the chart alike. Mozilla's own servers serve the pictures from another host, so they don't hit it. With accounts images before v1.344.0 the row was kept, only no longer selected.

Our accounts images carry the fix, [mozilla/fxa#22129](https://github.com/mozilla/fxa/pull/22129), applied by `upstream-patches.yml` ([Upstream patches](reference/images.md#upstream-patches)); their label `org.firefox-sync.upstream-patches` lists it. Mozilla's own images have it from the release that [config/fxa/fixed-in](/config/fxa/fixed-in) names for it, once Mozilla has released it. Nothing changes in `.env`. With an image without the fix, an upload is lost again the same way. Once your image has the fix, upload the picture again.

To give an account back the picture it had: on MySQL (`FXA_DB=mysql`, the default), the database's binary log keeps the deleted rows for 30 days, the account of each picture included, and [db/mysql/repair/avatar-owners.sh](/db/mysql/repair/avatar-owners.sh) lists them. On MariaDB, or after 30 days, you tell whose a picture is by opening it. [db/mysql/repair/avatar-restore.sh](/db/mysql/repair/avatar-restore.sh) lists the verified emails of those uids, so you can tell which is the user who asked, and then puts the row back for a uid and an id. It takes only uids and ids of 32 hex characters, and changes nothing for an unknown account, a wrong `FXA_PROFILE_URL`, a letter avatar or a picture another account has. For a deleted picture it trusts the uid and id you give it: take them from the binary log. The steps, for compose, the Quadlets and the chart: [Troubleshooting](troubleshooting.md#a-profile-picture-goes-back-to-the-letter-avatar).

## What works

- Tested on every release: sign-up, email confirmation, sign-in, OAuth for Sync, syncing, and a second device. A real Firefox signs up on one profile through the accounts pages, and a second profile signs in and receives its bookmark.
- Firefox for Android signs in with these accounts (a user confirmed it with the same list set by hand, with IronFox). Firefox for iOS goes the same way, but nobody has tried it on a device yet: see [Phones](#phones).
- Send tab to device uses Mozilla's public push service, as Firefox does with Mozilla accounts.
- Pairing a phone with a QR code ([Pair a phone](firefox.md#pair-a-phone)) uses Mozilla's channel server, unless you run your own: see [Pairing](reverse-proxy.md#pairing). Its image follows `FXA_IMAGE`; with Mozilla's accounts image, set `FXA_PAIRING_IMAGE` too.
- The accounts service rate-limits sign-in attempts itself, in Redis, with upstream's `rate-limit-rules.txt`. For example: 5 failed sign-ins per IP address and email in 15 minutes. It reads the client's address from `X-Forwarded-For`, see [Client IP address](reverse-proxy.md#client-ip-address).
- Not available: payments and subscriptions, the recovery phone (SMS), sign-in with Google or Apple ([Third-party sign-in](#third-party-sign-in)), and the deferred clean-up tasks and event notifications to other services. They need Google Cloud. The [security history](#security-history) does not.

### Phones

Firefox for Android (and forks with its client id, such as IronFox) and Firefox for iOS sign in over the WebChannel, like desktop: they open the accounts pages with `context=oauth_webchannel_v1` and send no redirect URI. The pages then hand the Sync keys only if the first redirect URI the client is registered with is in the content server's `scopedKeys.validation`. For the phones that is your `FXA_CONTENT_URL`'s `/oauth/success/<client>`; for desktop, the WebChannel URN. Mozilla's default lists Mozilla's own `https://accounts.firefox.com/oauth/success/<client>`, never your server's, and the WebChannel URNs, so with it the phones stopped at `Invalid redirect parameter` while desktop worked.

[config/fxa/content-server.js](/config/fxa/content-server.js) sets the list for your deployment, the same with compose, the Quadlets and the Helm chart:

- for the Sync scope: `FXA_CONTENT_URL/oauth/success/<client>` of Firefox for Android, iOS and the Reference Browser, and the WebChannel URNs `urn:ietf:wg:oauth:2.0:oob:oauth-redirect-webchannel` (desktop) and `urn:ietf:wg:oauth:2.0:oob:pair-auth-webchannel` (kept from Mozilla's default; v1.350.0's pages do not check it). Nothing else: no Mozilla host, no other client (Firefox for Fire TV is not registered here), not even desktop's own `/oauth/success/<client>`, which it is registered with but never uses;
- for every other scope of the content server's default (Lockbox, Notes, Send, 123done, Thunderbird's Sync...), nothing: their clients and keys are not on this server. The scopes are read from the content server itself; if it cannot be read, those named in its configuration.js and v1.350.0's; any other scope keeps upstream's default, and the log says so.

What is verified: the tests check that the content server allows exactly these redirect URIs, and open a Sync sign-in with keys in a real Firefox with each phone's client id ([Testing](development/testing.md#accounts)). A user signed in and synced with Firefox for Android (IronFox) with the same list set by hand. Nobody has tried Firefox for iOS on a device yet, and the tests run no phone.

`SCOPED_KEYS_VALIDATION` in `fxa-content`'s environment still wins, and replaces the whole list (every scope): the content server's log says so at start. It must be a JSON object: set but empty or not a JSON object, `fxa-content` stops at once and says so. Remove it once you run a release with this list: see [Invalid redirect parameter](troubleshooting.md#invalid-redirect-parameter).

### Only your own accounts

A Sync server with self-hosted accounts syncs only the accounts of that accounts service. Mozilla's accounts don't work there, and an account of another self-hosted server doesn't either. The reason is the token check. Firefox sends the Sync server an OAuth access token, and the Sync server checks it with `FXA_OAUTH_SERVER_URL`, your accounts service. A JWT has to be signed by one of its keys (`/jwks`). Any other token is sent to its `/verify`, and Firefox's tokens from these accounts are of that kind. A token signed by Mozilla's accounts, or by any other key, is refused with 401 `invalid-credentials`, and the tokenserver records nothing for it. The tests check this on every release ([Testing](development/testing.md)). The admin UI's setup check **Sign-in keys** says so too. To sync a Mozilla account, use a Sync server set up with Mozilla's accounts, the default.

Upgrades: [Upgrading](upgrading.md#self-hosted-accounts). The tests: [Testing](development/testing.md).

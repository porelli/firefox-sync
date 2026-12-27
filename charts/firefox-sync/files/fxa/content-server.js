// Prepares the content server, run from its directory before it starts:
// - writes the settings that can only come from a config file (the session
//   cookie secret) to the file named by $1
// - and there scopedKeys.validation, the redirect URIs the accounts pages may hand the Sync
//   keys to. Firefox for Android, iOS and desktop all sign in over the WebChannel
//   (context=oauth_webchannel_v1, no redirect_uri), so the pages check the first redirect URI
//   their client is registered with (config/fxa/oauth-clients.js): this deployment's
//   ($PUBLIC_URL) /oauth/success/<client> for the phones, the WebChannel URN for desktop.
//   Mozilla's default lists Mozilla's own accounts.firefox.com/oauth/success/<client>, never
//   this deployment's, and the WebChannel URNs: the phones stopped at "Invalid redirect
//   parameter" while desktop worked. Here exactly: those phones' /oauth/success/<client> and
//   the two WebChannel URNs (desktop's; pair-auth's, kept from Mozilla's default, which
//   v1.350.0's pages do not check). Nothing for desktop's own /oauth/success/<id>, registered
//   but never used by Firefox. Every other scope
//   of upstream's default (Lockbox, Notes, Send, 123done, Thunderbird...: their clients and keys
//   are not on this server) gets no redirect URI. The config file replaces the default scope by
//   scope; SCOPED_KEYS_VALIDATION, when set, replaces all of it (it must then be JSON).
// - the accounts web pages are built with Mozilla's CDN in every asset URL
//   (https://cdn.accounts.firefox.com/settings/prod/...): point them to this
//   deployment ($PUBLIC_URL), which serves the same files, otherwise the pages
//   stay blank (the CDN only has Mozilla's current build) or load from Mozilla
const fs = require('fs');
const path = require('path');

const publicUrl = process.env.PUBLIC_URL.replace(/\/$/, '');

const OLDSYNC = 'https://identity.mozilla.com/apps/oldsync';
// the clients of oauth-clients.js with the Sync scope whose first registered redirect URI is
// /oauth/success/<id> (tests/e2e-fxa.sh, helm-fxa.sh and podman.sh compare this list with
// fxa-auth's registrations: a new client fails there until it is here)
const PHONES = [
  'a2270f727f45f648', // Fenix (Android, and forks with its client id)
  '1b1a3e44c54fbb58', // Firefox for iOS
  '3c49430b43dfba77', // Android Components Reference Browser
];
const WEBCHANNEL = [
  'urn:ietf:wg:oauth:2.0:oob:oauth-redirect-webchannel', // desktop's first registered one
  // kept from Mozilla's default (v1.350.0's pages do not check it)
  'urn:ietf:wg:oauth:2.0:oob:pair-auth-webchannel',
];
// the scopes of upstream's default, from the content server's own schema; if it cannot be
// read (another layout of the image), those named in its configuration.js and v1.350.0's
// (any other scope keeps upstream's default, and the log says so)
const UPSTREAM_SCOPES = [
  'https://identity.mozilla.com/apps/lockbox',
  'https://identity.mozilla.com/apps/notes',
  OLDSYNC,
  'https://identity.mozilla.com/apps/send',
  'https://identity.mozilla.com/apps/123done',
  'https://identity.thunderbird.net/apps/sync',
];

// a SCOPED_KEYS_VALIDATION of yours replaces the whole list: the content server parses it as
// JSON and does not start when it is not (an empty one included)
const own = process.env.SCOPED_KEYS_VALIDATION;
if (own !== undefined) {
  let parsed;
  try {
    parsed = JSON.parse(own);
  } catch (e) {
    parsed = undefined;
  }
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
    const why = !own.trim() ? 'empty' : parsed === undefined ? 'invalid JSON' : `JSON but not an object: ${own.trim().slice(0, 40)}`;
    console.error(`SCOPED_KEYS_VALIDATION is set but is not a JSON object (${why}): the content server cannot start with it. Remove the variable to use this deployment's list (docs/troubleshooting.md#invalid-redirect-parameter)`);
    process.exit(1);
  }
}

let scopes;
try {
  // (configuration.js names the process after process.argv[1], this script)
  scopes = Object.keys(require(path.resolve('server/lib/configuration')).default('scopedKeys.validation'));
} catch (e) {
  // then the scope names of configuration.js's text, its scopedKeys block, and v1.350.0's
  let text = '';
  try {
    text = fs.readFileSync('server/lib/configuration.js', 'utf-8');
  } catch (e2) {
    text = '';
  }
  const block = (text.match(/scopedKeys\s*:\s*\{[\s\S]*?env:\s*'SCOPED_KEYS_VALIDATION'/) || [''])[0];
  const found = [...block.matchAll(/'([a-z]+:\/\/[^']+)'\s*:\s*\{\s*redirectUris/g)].map((m) => m[1]);
  scopes = [...new Set([...UPSTREAM_SCOPES, ...found])];
  console.log(`The content server's default scopes not readable (${String(e.message).split('\n')[0]}): only these get no keys, ${found.length ? `from configuration.js's text and v1.350.0's` : "v1.350.0's"} (${scopes.filter((s) => s !== OLDSYNC).join(', ')}); any other scope of a newer release keeps upstream's default redirect URIs`);
}
const validation = Object.fromEntries(
  [...new Set([OLDSYNC, ...scopes])].map((scope) => [scope, { redirectUris: [] }])
);
validation[OLDSYNC].redirectUris = [...PHONES.map((id) => `${publicUrl}/oauth/success/${id}`), ...WEBCHANNEL];

fs.writeFileSync(
  process.argv[2],
  JSON.stringify(
    {
      client_sessions: { secret: process.env.CONTENT_SESSION_SECRET },
      scopedKeys: { validation },
    },
    null,
    2
  )
);
if (own !== undefined) {
  console.log(`SCOPED_KEYS_VALIDATION is set: it replaces this deployment's list, the Sync keys go to ${JSON.stringify((own && JSON.parse(own)[OLDSYNC] || {}).redirectUris || [])} (docs/troubleshooting.md#invalid-redirect-parameter)`);
} else {
  console.log(`Sync keys only to ${validation[OLDSYNC].redirectUris.join(', ')}; no keys for ${Object.keys(validation).filter((s) => s !== OLDSYNC).join(', ')}`);
}

const CDN = 'https://cdn.accounts.firefox.com';
let rewritten = 0;
(function walk(dir) {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const file = path.join(dir, entry.name);
    if (entry.isDirectory()) {
      walk(file);
    } else if (/\.(html|js|css|json|map)$/.test(entry.name)) {
      const content = fs.readFileSync(file, 'utf-8');
      if (content.includes(CDN)) {
        fs.writeFileSync(file, content.split(CDN).join(publicUrl));
        rewritten++;
      }
    }
  }
})('dist/settings/prod');
console.log(`Pointed ${rewritten} settings files from ${CDN} to ${publicUrl}`);

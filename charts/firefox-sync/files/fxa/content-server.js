// Prepares the content server, run from its directory before it starts:
// - writes the settings that can only come from a config file (the session
//   cookie secret) to the file named by $1
// - and there scopedKeys.validation, where the accounts pages may hand out the Sync keys:
//   Mozilla's default allows them only to accounts.firefox.com's /oauth/success/<client>,
//   which no phone asks of a server of its own: Firefox for Android (and the Reference
//   Browser) sends this deployment's /oauth/success/<client>, Firefox for iOS no redirect URI
//   (its WebChannel sign-in), so the pages take its first registered one, the same. Their
//   sign-in stopped with "Invalid redirect parameter". Here exactly the redirect URIs
//   config/fxa/oauth-clients.js registers for the Firefox clients with the Sync scope: this
//   deployment's ($PUBLIC_URL) /oauth/success/<client>, and the WebChannel URNs (desktop,
//   pairing). Mozilla's other scopes with keys (Lockbox, Notes, Send, 123done,
//   Thunderbird) get none: their clients and keys are not on this server. The config file
//   replaces the default scope by scope; SCOPED_KEYS_VALIDATION, when set, replaces all of it.
// - the accounts web pages are built with Mozilla's CDN in every asset URL
//   (https://cdn.accounts.firefox.com/settings/prod/...): point them to this
//   deployment ($PUBLIC_URL), which serves the same files, otherwise the pages
//   stay blank (the CDN only has Mozilla's current build) or load from Mozilla
const fs = require('fs');
const path = require('path');

const publicUrl = process.env.PUBLIC_URL.replace(/\/$/, '');

const OLDSYNC = 'https://identity.mozilla.com/apps/oldsync';
// the clients of oauth-clients.js with the Sync scope (tests/test_fxa_browser.py signs in with
// each redirect URI they are registered with: a new one fails there until it is listed here)
const SYNC_CLIENTS = [
  '5882386c6d801776', // Firefox (desktop): its WebChannel sign-in, the URN it is registered with first
  'a2270f727f45f648', // Fenix (Android)
  '1b1a3e44c54fbb58', // Firefox for iOS: its WebChannel sign-in, the /oauth/success/<id> it is registered with
  '3c49430b43dfba77', // Android Components Reference Browser
];
const WEBCHANNEL = [
  'urn:ietf:wg:oauth:2.0:oob:oauth-redirect-webchannel',
  'urn:ietf:wg:oauth:2.0:oob:pair-auth-webchannel',
];
const NO_KEYS_HERE = [
  'https://identity.mozilla.com/apps/lockbox',
  'https://identity.mozilla.com/apps/notes',
  'https://identity.mozilla.com/apps/send',
  'https://identity.mozilla.com/apps/123done',
  'https://identity.thunderbird.net/apps/sync',
];
const validation = {
  [OLDSYNC]: { redirectUris: [...SYNC_CLIENTS.map((id) => `${publicUrl}/oauth/success/${id}`), ...WEBCHANNEL] },
  ...Object.fromEntries(NO_KEYS_HERE.map((scope) => [scope, { redirectUris: [] }])),
};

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
if ((process.env.SCOPED_KEYS_VALIDATION || '').trim()) {
  console.log('SCOPED_KEYS_VALIDATION is set: it replaces the Sync keys\' redirect URIs of this deployment (docs/troubleshooting.md#invalid-redirect-parameter)');
} else {
  console.log(`Sync keys only to ${validation[OLDSYNC].redirectUris.join(', ')}`);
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

// The Sync keys' redirect URIs of the running content server, against fxa-auth's registrations.
// Run in the content server's container, from its directory, the script on stdin:
//   <exec> -i -e FXA_SYNC_CLIENTS=... <content> node - < tests/fxa_scoped_keys.js
// FXA_SYNC_CLIENTS: [[client id, redirect URI], ...], the clients fxa-auth registers with the Sync
// scope, each registered redirect URI in its order (fxa-auth's /fxa-keys/oauth-clients.json).
// Firefox signs in over the WebChannel without a redirect_uri, so the accounts pages check the
// first one of each client: the effective scopedKeys.validation (config/fxa/content-server.js,
// as the content server loads it) must allow exactly those and the pair-auth URN kept from
// Mozilla's default for the Sync scope, and nothing for every other scope. Prints "ok: ..." or
// "FAIL: ..." (what differs, or the error: a config that cannot be loaded, a bad
// FXA_SYNC_CLIENTS), on one line.
const path = require('path');

const OLDSYNC = 'https://identity.mozilla.com/apps/oldsync';
const PAIRING = 'urn:ietf:wg:oauth:2.0:oob:pair-auth-webchannel';

function check() {
  // (configuration.js names the process after process.argv[1])
  process.argv[1] = process.argv[1] && process.argv[1] !== '-' ? process.argv[1] : 'ffs-check';
  const validation = require(path.resolve('server/lib/configuration')).get('scopedKeys.validation');
  const pairs = JSON.parse(process.env.FXA_SYNC_CLIENTS || '[]');
  const first = new Map();
  for (const [id, uri] of pairs) {
    if (!first.has(id)) first.set(id, uri);
  }
  const expected = [...new Set([...first.values(), PAIRING])].sort();
  const allowed = ((validation[OLDSYNC] || {}).redirectUris || []).slice().sort();
  const problems = [];
  if (!first.size) problems.push('no client with the Sync scope in FXA_SYNC_CLIENTS');
  const missing = expected.filter((uri) => !allowed.includes(uri));
  const extra = allowed.filter((uri) => !expected.includes(uri));
  if (missing.length) problems.push(`not allowed: ${missing.join(', ')}`);
  if (extra.length) problems.push(`allowed but not a client's first registered one: ${extra.join(', ')}`);
  if (new Set(allowed).size !== allowed.length) problems.push('duplicates in the Sync scope\'s list');
  const others = Object.entries(validation).filter(([scope, v]) => scope !== OLDSYNC && ((v || {}).redirectUris || []).length);
  if (others.length) problems.push(`other scopes with redirect URIs: ${others.map(([scope, v]) => `${scope} ${JSON.stringify(v.redirectUris)}`).join('; ')}`);
  return problems.length
    ? `FAIL: ${problems.join(' | ')}`
    : `ok: the Sync keys to ${allowed.join(', ')}; ${Object.keys(validation).length - 1} other scopes without`;
}

try {
  console.log(check());
} catch (e) {
  // (one line, whatever was thrown: the callers read only the last line)
  let why;
  try {
    why = String((e && e.message) || e);
  } catch {
    why = Object.prototype.toString.call(e);
  }
  why = why.split('\n').map((l) => l.trim()).filter(Boolean)[0] || 'an empty error';
  console.log(`FAIL: ${why}`);
}

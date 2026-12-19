// A third-party sign-in provider for tests/e2e-fxa.sh (service mock-idp of tests/compose/fxa.yml):
// what the accounts service's local mock IdP support (v1.350.0: GOOGLE_AUTH_JWKS_URI,
// APPLE_AUTH_JWKS_URI, their ISSUER and TOKEN_ENDPOINT) talks to, in Node alone (the accounts
// image's), with no browser and no login page.
//
// POST /token: the authorization code exchange of both providers (Google's JSON body, Apple's
// form). The code is the claims of the id_token to sign, base64url-encoded JSON (sub, email,
// email_verified, ...); iss is this server, aud the client_id of the request. Answers
// {"id_token": "<RS256 JWT>"}; a code that is not such JSON: 400.
// GET /jwks: the public key. GET /__heartbeat__: 200.
import { createServer } from 'node:http';
import { generateKeyPairSync, sign } from 'node:crypto';

const PORT = Number(process.env.PORT || 8000);
const ISSUER = process.env.MOCK_IDP_ISSUER || `http://mock-idp:${PORT}`;
const KID = 'ffs-e2e';
const { publicKey, privateKey } = generateKeyPairSync('rsa', { modulusLength: 3072 });
const JWKS = JSON.stringify({ keys: [{ ...publicKey.export({ format: 'jwk' }), kid: KID, alg: 'RS256', use: 'sig' }] });

const b64url = (data) => Buffer.from(data).toString('base64url');

function idToken(claims, audience) {
  const now = Math.floor(Date.now() / 1000);
  const header = b64url(JSON.stringify({ alg: 'RS256', typ: 'JWT', kid: KID }));
  const payload = b64url(JSON.stringify({ iss: ISSUER, aud: audience, iat: now, exp: now + 300, ...claims }));
  const signature = sign('sha256', Buffer.from(`${header}.${payload}`), privateKey).toString('base64url');
  return `${header}.${payload}.${signature}`;
}

function answer(res, status, body) {
  res.writeHead(status, { 'Content-Type': 'application/json' });
  res.end(typeof body === 'string' ? body : JSON.stringify(body));
}

createServer((req, res) => {
  const path = new URL(req.url, ISSUER).pathname;
  if (req.method === 'GET' && path === '/jwks') return answer(res, 200, JWKS);
  if (req.method === 'GET' && path === '/__heartbeat__') return answer(res, 200, {});
  if (req.method !== 'POST' || path !== '/token') return answer(res, 404, { error: 'not_found' });
  let raw = '';
  req.on('data', (chunk) => (raw += chunk));
  req.on('end', () => {
    let params;
    try {
      params = (req.headers['content-type'] || '').startsWith('application/json')
        ? JSON.parse(raw)
        : Object.fromEntries(new URLSearchParams(raw));
      const claims = JSON.parse(Buffer.from(String(params.code), 'base64url').toString('utf8'));
      if (typeof claims !== 'object' || claims === null) throw new Error('claims');
      console.log(`token for ${params.client_id}: ${JSON.stringify(claims)}`);
      answer(res, 200, { id_token: idToken(claims, params.client_id), token_type: 'Bearer' });
    } catch (err) {
      answer(res, 400, { error: 'invalid_grant' });
    }
  });
}).listen(PORT, () => console.log(`mock IdP on ${PORT}, issuer ${ISSUER}`));

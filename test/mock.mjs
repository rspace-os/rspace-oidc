import { createServer } from 'node:http';
import { createSign, generateKeyPairSync, randomUUID } from 'node:crypto';

const issuer = process.env.ISSUER;
const clientId = process.env.CLIENT_ID;
const clientSecret = process.env.CLIENT_SECRET;
const { publicKey, privateKey } = generateKeyPairSync('rsa', { modulusLength: 2048 });
const jwk = { ...publicKey.export({ format: 'jwk' }), kid: 'test', use: 'sig', alg: 'RS256' };
const codes = new Map();
let claims = {};

const encode = (value) => Buffer.from(JSON.stringify(value)).toString('base64url');

const sign = (payload) => {
  const input = `${encode({ alg: 'RS256', typ: 'JWT', kid: 'test' })}.${encode(payload)}`;
  return `${input}.${createSign('RSA-SHA256').update(input).sign(privateKey, 'base64url')}`;
};

const body = async (req) => {
  const chunks = [];
  for await (const chunk of req) chunks.push(chunk);
  return Buffer.concat(chunks).toString();
};

const json = (res, value, status = 200) => {
  res.writeHead(status, { 'content-type': 'application/json' });
  res.end(JSON.stringify(value));
};

const redirect = (res, location) => {
  res.writeHead(302, { location });
  res.end();
};

const decode = (value) => decodeURIComponent(value.replaceAll('+', ' '));

createServer(async (req, res) => {
  const url = new URL(req.url, issuer);
  switch (url.pathname) {
    case '/.well-known/openid-configuration':
      return json(res, {
        issuer,
        authorization_endpoint: `${issuer}/authorize`,
        token_endpoint: `${issuer}/token`,
        userinfo_endpoint: `${issuer}/userinfo`,
        jwks_uri: `${issuer}/jwks`,
        end_session_endpoint: `${issuer}/end-session`,
        response_types_supported: ['code'],
        subject_types_supported: ['public'],
        id_token_signing_alg_values_supported: ['RS256'],
        token_endpoint_auth_methods_supported: ['client_secret_basic'],
      });
    case '/jwks':
      return json(res, { keys: [jwk] });
    case '/claims':
      claims = JSON.parse(await body(req));
      return json(res, claims);
    case '/authorize': {
      const code = randomUUID();
      codes.set(code, url.searchParams.get('nonce'));
      const target = new URL(url.searchParams.get('redirect_uri'));
      target.searchParams.set('code', code);
      target.searchParams.set('state', url.searchParams.get('state'));
      return redirect(res, target.href);
    }
    case '/token': {
      const [id, secret] = Buffer.from((req.headers.authorization ?? '').slice(6), 'base64')
        .toString()
        .split(':')
        .map(decode);
      if (id !== clientId || secret !== clientSecret) return json(res, { error: 'invalid_client' }, 401);
      const code = new URLSearchParams(await body(req)).get('code');
      const now = Math.floor(Date.now() / 1000);
      return json(res, {
        access_token: randomUUID(),
        token_type: 'Bearer',
        expires_in: 300,
        id_token: sign({
          iss: issuer,
          sub: 'subject-1',
          aud: clientId,
          iat: now,
          exp: now + 300,
          nonce: codes.get(code),
        }),
      });
    }
    case '/userinfo':
      return json(res, { sub: 'subject-1', ...claims });
    default:
      return json(res, { path: url.pathname }, 404);
  }
}).listen(Number(new URL(issuer).port));

createServer((req, res) => {
  if (req.url === '/public/redirect') return redirect(res, `http://${req.headers.host}/workspace`);
  res.writeHead(200, {
    'content-type': 'application/json',
    'x-content-type-options': 'nosniff',
    'referrer-policy': 'unsafe-url',
    'set-cookie': 'JSESSIONID=abc; Path=/; HttpOnly; SameSite=Lax',
  });
  return res.end(JSON.stringify({ url: req.url, headers: req.headers }));
}).listen(Number(process.env.BACKEND_PORT));

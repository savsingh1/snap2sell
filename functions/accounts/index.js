'use strict';

/**
 * Snap2Sell accounts — Cloud Function (gen2), Node 20.
 *
 * Username/password accounts for the Snap2Sell app: register, login,
 * session check ("me"), and account deletion. This is the ONLY
 * Snap2Sell backend that stores anything per user, and what it stores
 * is deliberately minimal: a salted password hash and an optional
 * email. Listings stay on the user's device — this service never sees
 * them.
 *
 *   POST /  { "action": "register", "username": "...",
 *             "password": "...", "email": "..." (optional) }
 *        -> 200 { "ok": true, "token": "<session token>" }
 *        -> 200 { "ok": false, "error": "username_taken" |
 *                                        "invalid_username" |
 *                                        "weak_password" }
 *   POST /  { "action": "login", "username": "...", "password": "..." }
 *        -> 200 { "ok": true, "token": "<session token>" }
 *        -> 200 { "ok": false, "error": "invalid_credentials" }
 *           (identical for an unknown username and a wrong password)
 *   POST /  { "action": "me", "token": "..." }
 *        -> 200 { "ok": true, "username": "<display username>" }
 *        -> 200 { "ok": false }
 *   POST /  { "action": "delete", "token": "...", "password": "..." }
 *        -> 200 { "ok": true }
 *        -> 200 { "ok": false, "error": "invalid_credentials" }
 *   Header on every request: x-app-secret: <APP_API_SECRET>
 *
 * Passwords are hashed with scrypt (node:crypto) and a per-user random
 * salt; plaintext passwords are never stored or logged. Session tokens
 * are stateless HMAC-SHA256-signed payloads ({ u, exp }, 30 days) —
 * there is no session table. Deleting the user document is therefore
 * what revokes a token: `me` re-checks that the document still exists.
 *
 * Env vars (set at deploy time):
 *   APP_API_SECRET       shared secret the app must send as
 *                        x-app-secret, mounted from Secret Manager
 *                        (same secret as analyzeProduct /
 *                        verifyPurchase). REQUIRED — this endpoint
 *                        fails closed when it is unset.
 *   ACCOUNTS_TOKEN_SECRET  HMAC key for session tokens, mounted from
 *                        the Secret Manager secret
 *                        `snap2sell-accounts-secret` (the pattern the
 *                        other functions use for their secrets). When
 *                        the env mount is absent, the secret is read
 *                        from Secret Manager directly under that name.
 *                        REQUIRED either way — token signing fails
 *                        closed when no key can be loaded.
 *   GOOGLE_CLOUD_PROJECT / GCLOUD_PROJECT  project id, used only for
 *                        the direct Secret Manager lookup fallback.
 *
 * Data: Firestore collection `snap2sell_users`, one document per user,
 * document id = the lowercase username (which is what makes username
 * uniqueness case-insensitive). Fields: username (as registered),
 * salt, passHash, email (string or null), createdAt (ISO string).
 */

const crypto = require('node:crypto');

const USERS_COLLECTION = 'snap2sell_users';
const TOKEN_SECRET_NAME = 'snap2sell-accounts-secret';
const TOKEN_TTL_MS = 30 * 24 * 60 * 60 * 1000; // 30 days
const MAX_BODY_BYTES = 16 * 1024;
const USERNAME_RE = /^[A-Za-z0-9_]{3,20}$/;
const MIN_PASSWORD_LENGTH = 8;
const MAX_PASSWORD_LENGTH = 256;
const MAX_EMAIL_LENGTH = 254;

// Fixed material for the unknown-user login path: the same scrypt work
// runs whether or not the account exists, so response timing does not
// reveal which usernames are registered.
const DUMMY_SALT = '0'.repeat(32);
const DUMMY_HASH = Buffer.alloc(64);

// ---------------------------------------------------------------------------
// Passwords and tokens (pure — unit-tested below via the handler).
// ---------------------------------------------------------------------------

function hashPassword(password, saltHex) {
  return crypto.scryptSync(password, Buffer.from(saltHex, 'hex'), 64);
}

function newPasswordRecord(password) {
  const salt = crypto.randomBytes(16).toString('hex');
  return { salt, passHash: hashPassword(password, salt).toString('hex') };
}

function passwordMatches(password, saltHex, passHashHex) {
  const computed = hashPassword(password, saltHex);
  const stored = Buffer.from(passHashHex || '', 'hex');
  return (
    stored.length === computed.length &&
    crypto.timingSafeEqual(stored, computed)
  );
}

function signToken(usernameLower, tokenSecret, nowMs) {
  const payload = {
    u: usernameLower,
    exp: Math.floor((nowMs + TOKEN_TTL_MS) / 1000),
  };
  const payloadB64 = Buffer.from(JSON.stringify(payload), 'utf8').toString(
    'base64url',
  );
  const sig = crypto
    .createHmac('sha256', tokenSecret)
    .update(payloadB64)
    .digest('base64url');
  return `${payloadB64}.${sig}`;
}

/**
 * Returns the lowercase username a token was issued to, or null when
 * the token is malformed, mis-signed, or expired.
 */
function verifyToken(token, tokenSecret, nowMs) {
  if (typeof token !== 'string' || !token) return null;
  const dot = token.indexOf('.');
  if (dot <= 0 || dot === token.length - 1) return null;
  const payloadB64 = token.slice(0, dot);
  const sig = token.slice(dot + 1);
  const expected = crypto
    .createHmac('sha256', tokenSecret)
    .update(payloadB64)
    .digest('base64url');
  const sigBuf = Buffer.from(sig, 'utf8');
  const expBuf = Buffer.from(expected, 'utf8');
  if (
    sigBuf.length !== expBuf.length ||
    !crypto.timingSafeEqual(sigBuf, expBuf)
  ) {
    return null;
  }
  let payload;
  try {
    payload = JSON.parse(Buffer.from(payloadB64, 'base64url').toString('utf8'));
  } catch {
    return null;
  }
  if (
    !payload ||
    typeof payload.u !== 'string' ||
    typeof payload.exp !== 'number' ||
    payload.exp * 1000 <= nowMs
  ) {
    return null;
  }
  return payload.u;
}

// ---------------------------------------------------------------------------
// Store layer. The handler depends only on this shape; production wires
// Firestore (below), tests wire an in-memory map.
//   getUser(usernameLower)          -> record | null
//   createUser(usernameLower, data) -> true, or false when the id exists
//   deleteUser(usernameLower)       -> void
// ---------------------------------------------------------------------------

function firestoreStore() {
  // Lazy require: importing this module (unit tests) must not need the
  // Firestore package or any Google credentials.
  const { Firestore } = require('@google-cloud/firestore');
  const db = new Firestore();
  const col = db.collection(USERS_COLLECTION);
  return {
    async getUser(usernameLower) {
      const snap = await col.doc(usernameLower).get();
      return snap.exists ? snap.data() : null;
    },
    async createUser(usernameLower, data) {
      try {
        // create() (not set()) fails with ALREADY_EXISTS when the doc
        // is taken — that is the uniqueness guarantee, race-free.
        await col.doc(usernameLower).create(data);
        return true;
      } catch (e) {
        if (e && e.code === 6) return false; // ALREADY_EXISTS
        throw e;
      }
    },
    async deleteUser(usernameLower) {
      await col.doc(usernameLower).delete();
    },
  };
}

/**
 * Resolves the HMAC token key. Env mount first (the deploy pattern the
 * other functions use: the Secret Manager secret
 * `snap2sell-accounts-secret` mounted as ACCOUNTS_TOKEN_SECRET), then a
 * direct Secret Manager read of that same named secret. Returns '' when
 * neither is available — callers fail closed on ''.
 */
async function loadTokenSecret() {
  const fromEnv = process.env.ACCOUNTS_TOKEN_SECRET || '';
  if (fromEnv) return fromEnv;
  const project =
    process.env.GOOGLE_CLOUD_PROJECT || process.env.GCLOUD_PROJECT || '';
  if (!project) return '';
  try {
    const { SecretManagerServiceClient } =
      require('@google-cloud/secret-manager');
    const client = new SecretManagerServiceClient();
    const [version] = await client.accessSecretVersion({
      name: `projects/${project}/secrets/${TOKEN_SECRET_NAME}/versions/latest`,
    });
    return version.payload.data.toString('utf8').trim();
  } catch (e) {
    console.log(
      JSON.stringify({
        evt: 'accounts_secret_error',
        detail: String((e && e.message) || e),
      }),
    );
    return '';
  }
}

// ---------------------------------------------------------------------------
// Handler factory. Dependencies are injected so the whole surface is
// unit-testable without Firestore, Secret Manager, or the framework:
//   store        the store layer above
//   appSecret    expected x-app-secret value ('' = misconfigured)
//   getTokenSecret  async () -> HMAC key ('' = unavailable)
//   now          () -> epoch ms (injectable for expiry tests)
// ---------------------------------------------------------------------------
function createAccountsHandler({ store, appSecret, getTokenSecret, now }) {
  const nowFn = typeof now === 'function' ? now : () => Date.now();

  // Per-IP rate limiting (instance-local; same pattern as
  // verifyPurchase — abuse friction on top of the shared secret).
  const hits = new Map(); // ip -> array of epoch ms
  function rateLimited(ip) {
    const t = nowFn();
    const windowStart = t - 60_000;
    const arr = (hits.get(ip) || []).filter((x) => x > windowStart);
    arr.push(t);
    hits.set(ip, arr);
    if (hits.size > 5000) hits.clear();
    return arr.length > 60;
  }

  function fail(res, status, category, message) {
    return res.status(status).json({ error: { category, message } });
  }

  return async function accountsHandler(req, res) {
    res.set('Access-Control-Allow-Origin', '*');
    res.set('Access-Control-Allow-Headers', 'Content-Type, x-app-secret');
    if (req.method === 'OPTIONS') return res.status(204).send('');

    try {
      if (req.method !== 'POST') {
        return fail(res, 405, 'BAD_REQUEST', 'Use POST.');
      }
      // Fail closed: no shared secret configured means this endpoint
      // was deployed wrong — refuse rather than run unauthenticated.
      if (!appSecret) {
        console.log(
          JSON.stringify({
            evt: 'misconfigured',
            reason: 'APP_API_SECRET missing',
          }),
        );
        return fail(
          res,
          500,
          'AUTH_ERROR',
          'Service is not configured. Try again later.',
        );
      }
      const got = req.get('x-app-secret') || '';
      // Constant-time-ish compare (same pattern as verifyPurchase).
      const secretOk =
        got.length === appSecret.length &&
        [...got].every((c, i) => c === appSecret[i]);
      if (!secretOk) {
        return fail(res, 401, 'AUTH_ERROR', 'Unauthorized.');
      }
      const ip = (req.get('x-forwarded-for') || req.ip || 'unknown')
        .split(',')[0]
        .trim();
      if (rateLimited(ip)) {
        return fail(
          res,
          429,
          'RATE_LIMIT',
          'Too many attempts — wait a minute and try again.',
        );
      }
      const rawLen = Number(req.get('content-length') || 0);
      if (rawLen > MAX_BODY_BYTES) {
        return fail(res, 413, 'BAD_REQUEST', 'Request is too large.');
      }

      const body = req.body || {};
      const action = body.action;
      if (
        action !== 'register' &&
        action !== 'login' &&
        action !== 'me' &&
        action !== 'delete'
      ) {
        return fail(res, 400, 'BAD_REQUEST', 'Unknown action.');
      }

      // Every action needs the token-signing key (register/login issue
      // tokens; me/delete verify them). Unavailable = fail closed.
      const tokenSecret = await getTokenSecret();
      if (!tokenSecret) {
        console.log(
          JSON.stringify({
            evt: 'misconfigured',
            reason: 'accounts token secret unavailable',
          }),
        );
        return fail(
          res,
          500,
          'AUTH_ERROR',
          'Service is not configured. Try again later.',
        );
      }

      if (action === 'register') {
        const { username, password, email } = body;
        if (typeof username !== 'string' || !USERNAME_RE.test(username)) {
          return res.status(200).json({ ok: false, error: 'invalid_username' });
        }
        if (
          typeof password !== 'string' ||
          password.length < MIN_PASSWORD_LENGTH ||
          password.length > MAX_PASSWORD_LENGTH
        ) {
          return res.status(200).json({ ok: false, error: 'weak_password' });
        }
        let emailValue = null;
        if (email !== undefined && email !== null && email !== '') {
          if (typeof email !== 'string' || email.length > MAX_EMAIL_LENGTH) {
            return fail(res, 400, 'BAD_REQUEST', 'Invalid email.');
          }
          emailValue = email.trim() || null;
        }
        const usernameLower = username.toLowerCase();
        const record = {
          username,
          ...newPasswordRecord(password),
          email: emailValue,
          createdAt: new Date(nowFn()).toISOString(),
        };
        const created = await store.createUser(usernameLower, record);
        if (!created) {
          return res.status(200).json({ ok: false, error: 'username_taken' });
        }
        // Metadata only — never the password, hash, or token.
        console.log(JSON.stringify({ evt: 'accounts_register' }));
        return res.status(200).json({
          ok: true,
          token: signToken(usernameLower, tokenSecret, nowFn()),
        });
      }

      if (action === 'login') {
        const { username, password } = body;
        if (
          typeof username !== 'string' ||
          typeof password !== 'string' ||
          password.length > MAX_PASSWORD_LENGTH
        ) {
          return res
            .status(200)
            .json({ ok: false, error: 'invalid_credentials' });
        }
        const usernameLower = username.toLowerCase();
        const user = await store.getUser(usernameLower);
        if (!user) {
          // Same work, same answer as a wrong password.
          const computed = hashPassword(password, DUMMY_SALT);
          crypto.timingSafeEqual(computed, DUMMY_HASH);
          return res
            .status(200)
            .json({ ok: false, error: 'invalid_credentials' });
        }
        if (!passwordMatches(password, user.salt, user.passHash)) {
          return res
            .status(200)
            .json({ ok: false, error: 'invalid_credentials' });
        }
        console.log(JSON.stringify({ evt: 'accounts_login' }));
        return res.status(200).json({
          ok: true,
          token: signToken(usernameLower, tokenSecret, nowFn()),
        });
      }

      if (action === 'me') {
        const usernameLower = verifyToken(body.token, tokenSecret, nowFn());
        if (!usernameLower) return res.status(200).json({ ok: false });
        const user = await store.getUser(usernameLower);
        if (!user) return res.status(200).json({ ok: false });
        return res
          .status(200)
          .json({ ok: true, username: user.username || usernameLower });
      }

      // action === 'delete'
      const usernameLower = verifyToken(body.token, tokenSecret, nowFn());
      if (!usernameLower) return res.status(200).json({ ok: false });
      const user = await store.getUser(usernameLower);
      if (!user) return res.status(200).json({ ok: false });
      const { password } = body;
      if (
        typeof password !== 'string' ||
        password.length > MAX_PASSWORD_LENGTH ||
        !passwordMatches(password, user.salt, user.passHash)
      ) {
        return res
          .status(200)
          .json({ ok: false, error: 'invalid_credentials' });
      }
      await store.deleteUser(usernameLower);
      console.log(JSON.stringify({ evt: 'accounts_delete' }));
      return res.status(200).json({ ok: true });
    } catch (e) {
      console.log(
        JSON.stringify({
          evt: 'accounts_unhandled',
          detail: String((e && e.message) || e),
        }),
      );
      return res.status(500).json({
        ok: false,
        error: {
          category: 'ACCOUNTS_ERROR',
          message: 'Account service failed. Try again later.',
        },
      });
    }
  };
}

// ---------------------------------------------------------------------------
// Production wiring. The token secret is resolved once per instance and
// cached; a failed load is NOT cached, so a transient Secret Manager
// error does not wedge the instance (it fails closed per request until
// a load succeeds).
// ---------------------------------------------------------------------------
let _liveHandler = null;
function liveHandler() {
  if (_liveHandler) return _liveHandler;
  let cachedSecret = null;
  const getTokenSecret = async () => {
    if (cachedSecret) return cachedSecret;
    cachedSecret = await loadTokenSecret();
    return cachedSecret;
  };
  _liveHandler = createAccountsHandler({
    store: firestoreStore(),
    appSecret: process.env.APP_API_SECRET || '',
    getTokenSecret,
  });
  return _liveHandler;
}

try {
  const functions = require('@google-cloud/functions-framework');
  functions.http('accounts', (req, res) => liveHandler()(req, res));
} catch {
  // The framework is absent under unit tests; registration is skipped
  // and the handler factory below is exercised directly.
}

module.exports = {
  createAccountsHandler,
  signToken,
  verifyToken,
  hashPassword,
  passwordMatches,
  USERNAME_RE,
};

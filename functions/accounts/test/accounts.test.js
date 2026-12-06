'use strict';

// Unit tests for the Snap2Sell accounts function. Run with:
//   npm test        (node --test, from functions/accounts/)
// The store layer is an in-memory map and the token secret is fixed,
// so no Firestore, Secret Manager, or network is involved. The
// contract under test:
//  (1) register validates username/password and enforces
//      case-insensitive username uniqueness;
//  (2) login answers the identical invalid_credentials error for an
//      unknown username and a wrong password;
//  (3) tokens are HMAC-signed and expire; tampering fails;
//  (4) deleting the account revokes its token (me checks the doc);
//  (5) a missing app secret or token secret fails closed.

const test = require('node:test');
const assert = require('node:assert/strict');

const { createAccountsHandler, signToken } = require('../index.js');

const APP_SECRET = 'test-app-secret';
const TOKEN_SECRET = 'test-token-secret';

function memoryStore() {
  const docs = new Map();
  return {
    docs,
    async getUser(id) {
      return docs.has(id) ? docs.get(id) : null;
    },
    async createUser(id, data) {
      if (docs.has(id)) return false;
      docs.set(id, data);
      return true;
    },
    async deleteUser(id) {
      docs.delete(id);
    },
  };
}

function makeHandler(overrides = {}) {
  const store = overrides.store || memoryStore();
  const handler = createAccountsHandler({
    store,
    appSecret: 'appSecret' in overrides ? overrides.appSecret : APP_SECRET,
    getTokenSecret:
      overrides.getTokenSecret || (async () => TOKEN_SECRET),
    now: overrides.now,
  });
  return { handler, store };
}

function fakeReq(body, { secret = APP_SECRET, ip = '203.0.113.7' } = {}) {
  return {
    method: 'POST',
    body,
    ip,
    get(name) {
      if (name === 'x-app-secret') return secret;
      if (name === 'x-forwarded-for') return ip;
      return undefined;
    },
  };
}

function fakeRes() {
  return {
    statusCode: null,
    payload: null,
    set() {
      return this;
    },
    status(code) {
      this.statusCode = code;
      return this;
    },
    json(obj) {
      this.payload = obj;
      return this;
    },
    send(body) {
      this.payload = body;
      return this;
    },
  };
}

async function call(handler, body, opts) {
  const res = fakeRes();
  await handler(fakeReq(body, opts), res);
  return res;
}

async function registerOk(handler, username = 'Alice', password = 'hunter2pass') {
  const res = await call(handler, { action: 'register', username, password });
  assert.equal(res.statusCode, 200);
  assert.equal(res.payload.ok, true);
  assert.equal(typeof res.payload.token, 'string');
  return res.payload.token;
}

test('register succeeds and returns a working session token', async () => {
  const { handler, store } = makeHandler();
  const token = await registerOk(handler, 'Alice', 'hunter2pass');

  const doc = store.docs.get('alice');
  assert.ok(doc, 'user doc stored under the lowercase username');
  assert.equal(doc.username, 'Alice');
  assert.equal(doc.email, null);
  assert.ok(doc.salt && doc.passHash, 'salt and hash stored');
  assert.ok(!JSON.stringify(doc).includes('hunter2pass'), 'no plaintext');

  const me = await call(handler, { action: 'me', token });
  assert.deepEqual(me.payload, { ok: true, username: 'Alice' });
});

test('register stores an optional email when one is given', async () => {
  const { handler, store } = makeHandler();
  const res = await call(handler, {
    action: 'register',
    username: 'bob_9',
    password: 'hunter2pass',
    email: 'bob@example.com',
  });
  assert.equal(res.payload.ok, true);
  assert.equal(store.docs.get('bob_9').email, 'bob@example.com');
});

test('duplicate username is rejected, case-insensitively', async () => {
  const { handler } = makeHandler();
  await registerOk(handler, 'Alice');
  const res = await call(handler, {
    action: 'register',
    username: 'ALICE',
    password: 'anotherpass1',
  });
  assert.equal(res.statusCode, 200);
  assert.deepEqual(res.payload, { ok: false, error: 'username_taken' });
});

test('bad usernames are rejected', async () => {
  const { handler } = makeHandler();
  for (const username of ['ab', 'a'.repeat(21), 'bad name', 'bad-name', 'üser', 42, null]) {
    const res = await call(handler, {
      action: 'register',
      username,
      password: 'hunter2pass',
    });
    assert.deepEqual(
      res.payload,
      { ok: false, error: 'invalid_username' },
      `username ${JSON.stringify(username)}`,
    );
  }
});

test('short passwords are rejected', async () => {
  const { handler } = makeHandler();
  const res = await call(handler, {
    action: 'register',
    username: 'carol',
    password: 'short',
  });
  assert.deepEqual(res.payload, { ok: false, error: 'weak_password' });
});

test('login succeeds with the right password, any username case', async () => {
  const { handler } = makeHandler();
  await registerOk(handler, 'Alice', 'hunter2pass');
  const res = await call(handler, {
    action: 'login',
    username: 'alice',
    password: 'hunter2pass',
  });
  assert.equal(res.payload.ok, true);
  const me = await call(handler, { action: 'me', token: res.payload.token });
  assert.deepEqual(me.payload, { ok: true, username: 'Alice' });
});

test('login with a wrong password fails as invalid_credentials', async () => {
  const { handler } = makeHandler();
  await registerOk(handler, 'Alice', 'hunter2pass');
  const res = await call(handler, {
    action: 'login',
    username: 'Alice',
    password: 'wrongpass1',
  });
  assert.deepEqual(res.payload, { ok: false, error: 'invalid_credentials' });
});

test('login with an unknown user fails with the SAME error', async () => {
  const { handler } = makeHandler();
  const res = await call(handler, {
    action: 'login',
    username: 'nobody',
    password: 'hunter2pass',
  });
  assert.deepEqual(res.payload, { ok: false, error: 'invalid_credentials' });
});

test('me rejects garbage and tampered tokens', async () => {
  const { handler } = makeHandler();
  const token = await registerOk(handler);

  for (const bad of ['', 'garbage', 'a.b.c', token + 'x', null, undefined]) {
    const res = await call(handler, { action: 'me', token: bad });
    assert.deepEqual(res.payload, { ok: false }, `token ${JSON.stringify(bad)}`);
  }

  // Flip a character in the payload half: signature no longer matches.
  const [payload, sig] = token.split('.');
  const flipped = (payload[0] === 'A' ? 'B' : 'A') + payload.slice(1);
  const res = await call(handler, { action: 'me', token: `${flipped}.${sig}` });
  assert.deepEqual(res.payload, { ok: false });

  // A token signed with a different key is not ours.
  const foreign = signToken('alice', 'some-other-secret', Date.now());
  const res2 = await call(handler, { action: 'me', token: foreign });
  assert.deepEqual(res2.payload, { ok: false });
});

test('me rejects an expired token', async () => {
  const t0 = Date.parse('2026-12-06T00:00:00Z');
  const issuer = makeHandler({ now: () => t0 });
  const token = await registerOk(issuer.handler);

  const later = makeHandler({
    store: issuer.store,
    now: () => t0 + 31 * 24 * 60 * 60 * 1000,
  });
  const res = await call(later.handler, { action: 'me', token });
  assert.deepEqual(res.payload, { ok: false });
});

test('delete removes the account and revokes the token', async () => {
  const { handler, store } = makeHandler();
  const token = await registerOk(handler, 'Alice', 'hunter2pass');

  const wrong = await call(handler, {
    action: 'delete',
    token,
    password: 'wrongpass1',
  });
  assert.deepEqual(wrong.payload, { ok: false, error: 'invalid_credentials' });
  assert.ok(store.docs.has('alice'), 'account survives a wrong password');

  const res = await call(handler, {
    action: 'delete',
    token,
    password: 'hunter2pass',
  });
  assert.deepEqual(res.payload, { ok: true });
  assert.ok(!store.docs.has('alice'));

  const me = await call(handler, { action: 'me', token });
  assert.deepEqual(me.payload, { ok: false }, 'token dies with the doc');

  const login = await call(handler, {
    action: 'login',
    username: 'Alice',
    password: 'hunter2pass',
  });
  assert.deepEqual(login.payload, { ok: false, error: 'invalid_credentials' });
});

test('a missing app-secret header is refused', async () => {
  const { handler } = makeHandler();
  const res = await call(
    handler,
    { action: 'login', username: 'Alice', password: 'hunter2pass' },
    { secret: '' },
  );
  assert.equal(res.statusCode, 401);
});

test('an unconfigured app secret fails closed', async () => {
  const { handler } = makeHandler({ appSecret: '' });
  const res = await call(handler, {
    action: 'register',
    username: 'Alice',
    password: 'hunter2pass',
  });
  assert.equal(res.statusCode, 500);
  assert.equal(res.payload.error.category, 'AUTH_ERROR');
});

test('an unavailable token secret fails closed', async () => {
  const { handler } = makeHandler({ getTokenSecret: async () => '' });
  const res = await call(handler, {
    action: 'register',
    username: 'Alice',
    password: 'hunter2pass',
  });
  assert.equal(res.statusCode, 500);
  assert.equal(res.payload.error.category, 'AUTH_ERROR');
});

test('an unknown action is a 400', async () => {
  const { handler } = makeHandler();
  const res = await call(handler, { action: 'teleport' });
  assert.equal(res.statusCode, 400);
});

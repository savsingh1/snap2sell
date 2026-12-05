'use strict';

/**
 * Snap2Sell purchase verification — Cloud Function (gen2), Node 20.
 *
 * The mobile app POSTs a Google Play purchase token here after a
 * purchase or a restore; this function asks Google — server to server,
 * via the Play Developer API (Android Publisher API,
 * purchases.subscriptionsv2.get) — whether that token is a real,
 * currently entitled subscription for THIS app, and answers verified
 * or unverified. The app treats an entitlement as proven only on a
 * verified answer (BillingService.hasVerifiedEntitlement).
 *
 *   POST /  { "productId": "premium_monthly",
 *             "purchaseToken": "<Play purchase token>" }
 *   Header: x-app-secret: <APP_API_SECRET>
 *   -> 200  { "verified": true }
 *   -> 200  { "verified": false, "state": "<subscription state>" }
 *   -> 4xx/5xx { "error": { "category": "...", "message": "..." } }
 *
 * Stateless by design: the token is used for the one API call and
 * never stored, logged, or persisted anywhere. Logs carry metadata
 * only (product id, mapped state, verdict) — never the token.
 *
 * Env vars (set at deploy time):
 *   APP_API_SECRET          shared secret the app must send as
 *                           x-app-secret, mounted from Secret Manager
 *                           (same secret as analyzeProduct). REQUIRED:
 *                           unlike the analysis function, this endpoint
 *                           fails closed when it is unset — a money
 *                           check must never run unauthenticated.
 *   PLAY_SERVICE_ACCOUNT_KEY  OPTIONAL JSON key for the Play service
 *                           account, mounted from Secret Manager. When
 *                           unset, Application Default Credentials are
 *                           used (the function's own runtime service
 *                           account — the recommended setup: grant THAT
 *                           account access in Play Console and no key
 *                           file exists at all).
 *
 * Prerequisite (Play Console): the service account used here must be
 * granted access to the Snap2Sell app in Play Console (Users and
 * permissions) with at least "View financial data, orders, and
 * cancellation survey responses" — without that grant Google answers
 * 403 and every verification returns a 500 here.
 */

const functions = require('@google-cloud/functions-framework');
const { GoogleAuth } = require('google-auth-library');

const PACKAGE_NAME = 'ca.zoomindustries.snap2sell';
const APP_SECRET = process.env.APP_API_SECRET || '';
const MAX_BODY_BYTES = 16 * 1024; // tokens are small; cap abuse early
const GOOGLE_TIMEOUT_MS = 15_000;
const ANDROID_PUBLISHER_SCOPE =
  'https://www.googleapis.com/auth/androidpublisher';

// ---- per-IP rate limiting (instance-local; same pattern as
// analyzeProduct — good enough as abuse friction on top of the secret)
const _hits = new Map(); // ip -> array of epoch ms
function rateLimited(ip) {
  const now = Date.now();
  const windowStart = now - 60_000;
  const arr = (_hits.get(ip) || []).filter((t) => t > windowStart);
  arr.push(now);
  _hits.set(ip, arr);
  if (_hits.size > 5000) _hits.clear();
  return arr.length > 60; // 60 verifications / minute / IP
}

// Lazily built auth client: building it at module load would also be
// fine, but lazy keeps cold-start import cheap and lets the ADC lookup
// happen on first real use.
let _auth = null;
function authClient() {
  if (_auth) return _auth;
  const keyJson = process.env.PLAY_SERVICE_ACCOUNT_KEY || '';
  if (keyJson) {
    let credentials;
    try {
      credentials = JSON.parse(keyJson);
    } catch {
      throw new Error('PLAY_SERVICE_ACCOUNT_KEY is not valid JSON.');
    }
    _auth = new GoogleAuth({
      credentials,
      scopes: [ANDROID_PUBLISHER_SCOPE],
    });
  } else {
    _auth = new GoogleAuth({ scopes: [ANDROID_PUBLISHER_SCOPE] });
  }
  return _auth;
}

/**
 * Maps a subscriptionsv2 resource to an entitlement verdict.
 *
 * Verified only while the subscription actually entitles the user:
 *  - ACTIVE: entitled.
 *  - IN_GRACE_PERIOD: payment is being retried but Google keeps the
 *    entitlement during the paid grace period — entitled.
 *  - CANCELED: auto-renew is off, but the user keeps what they paid
 *    for until the line item's expiryTime — entitled only while that
 *    time is still in the future ("cancelled-and-expired" is NOT
 *    verified, per the verification plan).
 * Everything else (ON_HOLD, EXPIRED, PAUSED, PENDING_PURCHASE,
 * PENDING_PURCHASE_CANCELED, unknown states) is not verified.
 * The product id must match too: a token for a different product in
 * the same app must never verify this one.
 */
function mapSubscription(resource, productId) {
  const state =
    typeof resource?.subscriptionState === 'string'
      ? resource.subscriptionState
      : '';
  const lineItems = Array.isArray(resource?.lineItems)
    ? resource.lineItems
    : [];
  const item = lineItems.find((li) => li && li.productId === productId);
  if (!item) {
    return { verified: false, state: state || 'no_matching_product' };
  }
  if (
    state === 'SUBSCRIPTION_STATE_ACTIVE' ||
    state === 'SUBSCRIPTION_STATE_IN_GRACE_PERIOD'
  ) {
    return { verified: true, state };
  }
  if (state === 'SUBSCRIPTION_STATE_CANCELED') {
    const expiryMs = Date.parse(item.expiryTime || '');
    if (Number.isFinite(expiryMs) && expiryMs > Date.now()) {
      return { verified: true, state };
    }
    return { verified: false, state };
  }
  return { verified: false, state: state || 'unknown_state' };
}

async function fetchSubscription(purchaseToken) {
  const auth = authClient();
  const token = await auth.getAccessToken();
  if (!token) {
    throw new Error('Could not obtain a Google access token.');
  }
  const url =
    `https://androidpublisher.googleapis.com/androidpublisher/v3/` +
    `applications/${PACKAGE_NAME}/purchases/subscriptionsv2/tokens/` +
    `${encodeURIComponent(purchaseToken)}`;
  return fetch(url, {
    method: 'GET',
    headers: { Authorization: `Bearer ${token}` },
    signal: AbortSignal.timeout(GOOGLE_TIMEOUT_MS),
  });
}

// ---------------------------------------------------------------------------
// HTTP entry point.
// ---------------------------------------------------------------------------
functions.http('verifyPurchase', async (req, res) => {
  res.set('Access-Control-Allow-Origin', '*');
  res.set('Access-Control-Allow-Headers', 'Content-Type, x-app-secret');
  if (req.method === 'OPTIONS') return res.status(204).send('');

  try {
    if (req.method !== 'POST') {
      return res
        .status(405)
        .json({ error: { category: 'BAD_REQUEST', message: 'Use POST.' } });
    }
    // Fail closed: no shared secret configured means this endpoint was
    // deployed wrong — refuse rather than verify unauthenticated.
    if (!APP_SECRET) {
      console.log(
        JSON.stringify({ evt: 'misconfigured', reason: 'APP_API_SECRET missing' }),
      );
      return res.status(500).json({
        error: {
          category: 'AUTH_ERROR',
          message: 'Service is not configured. Try again later.',
        },
      });
    }
    const got = req.get('x-app-secret') || '';
    // Constant-time-ish compare to avoid trivial timing leaks (same
    // pattern as analyzeProduct).
    const ok =
      got.length === APP_SECRET.length &&
      [...got].every((c, i) => c === APP_SECRET[i]);
    if (!ok) {
      return res
        .status(401)
        .json({ error: { category: 'AUTH_ERROR', message: 'Unauthorized.' } });
    }
    const ip = (req.get('x-forwarded-for') || req.ip || 'unknown')
      .split(',')[0]
      .trim();
    if (rateLimited(ip)) {
      return res.status(429).json({
        error: {
          category: 'RATE_LIMIT',
          message: 'Too many verification attempts — wait a minute and try again.',
        },
      });
    }
    const rawLen = Number(req.get('content-length') || 0);
    if (rawLen > MAX_BODY_BYTES) {
      return res.status(413).json({
        error: { category: 'BAD_REQUEST', message: 'Request is too large.' },
      });
    }

    const { productId, purchaseToken } = req.body || {};
    if (
      typeof productId !== 'string' ||
      !productId ||
      productId.length > 128 ||
      typeof purchaseToken !== 'string' ||
      !purchaseToken ||
      purchaseToken.length > 4096
    ) {
      return res.status(400).json({
        error: {
          category: 'BAD_REQUEST',
          message: 'A productId and purchaseToken are required.',
        },
      });
    }

    let googleRes;
    try {
      googleRes = await fetchSubscription(purchaseToken);
    } catch (e) {
      // Transport failure or no credentials available (e.g. ADC not
      // set up): an upstream problem, NOT a verdict on the purchase.
      console.log(
        JSON.stringify({ evt: 'verify_upstream_error', detail: String(e && e.message || e) }),
      );
      return res.status(502).json({
        error: {
          category: 'VERIFY_ERROR',
          message: 'Verification service is unavailable. Try again later.',
        },
      });
    }

    if (googleRes.status === 404) {
      // Google has never seen this token: a definitive "not a real
      // purchase for this app" — a verdict, not an error.
      console.log(
        JSON.stringify({ evt: 'verify', productId, state: 'not_found', verified: false }),
      );
      return res.status(200).json({ verified: false, state: 'not_found' });
    }
    if (googleRes.status === 401 || googleRes.status === 403) {
      // The service account lacks the Play Console grant (or the key
      // is wrong). That is OUR misconfiguration — surface it as a 500
      // so it gets fixed, and log it loudly. The app treats any
      // non-verified answer as unverified, so the gate stays down.
      console.log(
        JSON.stringify({
          evt: 'verify_auth_error',
          status: googleRes.status,
          hint: 'Grant the service account access to this app in Play Console (Users and permissions).',
        }),
      );
      return res.status(500).json({
        error: {
          category: 'AUTH_ERROR',
          message: 'Verification is not configured. Try again later.',
        },
      });
    }
    if (!googleRes.ok) {
      console.log(
        JSON.stringify({ evt: 'verify_upstream_error', status: googleRes.status }),
      );
      return res.status(502).json({
        error: {
          category: 'VERIFY_ERROR',
          message: 'Verification service is unavailable. Try again later.',
        },
      });
    }

    let resource;
    try {
      resource = await googleRes.json();
    } catch {
      return res.status(502).json({
        error: {
          category: 'VERIFY_ERROR',
          message: 'Verification service returned an unreadable response.',
        },
      });
    }

    const verdict = mapSubscription(resource, productId);
    // Metadata only — the token is never logged.
    console.log(
      JSON.stringify({
        evt: 'verify',
        productId,
        state: verdict.state,
        verified: verdict.verified,
      }),
    );
    return res
      .status(200)
      .json({ verified: verdict.verified, state: verdict.state });
  } catch (e) {
    console.log(JSON.stringify({ evt: 'verify_unhandled', detail: String(e && e.message || e) }));
    return res.status(500).json({
      error: {
        category: 'VERIFY_ERROR',
        message: 'Verification failed. Try again later.',
      },
    });
  }
});

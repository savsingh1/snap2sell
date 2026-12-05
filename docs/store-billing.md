# Store Billing (Google Play now, Apple later)

Snap2Sell's paid tier is **decided** (Sav, Dec 3, 2026 — see the
freemium spec, snap2sell-freemium-spec-2026-12-03.md):

- **Free:** 2 finalized listings per calendar month.
- **Premium:** $4.99 CAD/month subscription, product id
  `premium_monthly`, unlimited listings (plus pricing features,
  cross-posting, and later auto-relisting as they are built).
- **Receipt verification:** built. The verifyPurchase Cloud Function
  (`functions/verify-purchase/`) checks purchase tokens with the
  Google Play Developer API, and the app's `BackendPurchaseVerifier`
  lifts the premium gate only on the server's verified answer.
- **Still not live:** the subscription product has not been created
  in Play Console yet, the verification function has not been
  deployed yet, and no configured build has been shipped. Until all
  three happen, the default build remains exactly the free app and
  nothing sells. The ordered go-live checklist lives in the paid
  upgrade package (paid-upgrade-package/README.md in the business
  documents).

## How it works today

- Code: `lib/services/billing_config.dart` (config parsing),
  `lib/services/billing_service.dart` (the billing layer + seams),
  `lib/services/backend_purchase_verifier.dart` (server verification
  client), `lib/services/in_app_purchase_gateway.dart` (the only file
  that talks to the `in_app_purchase` plugin),
  `lib/screens/premium_screen.dart` (the paywall surface), wired into
  `AppState` (`lib/providers/app_state.dart`).
- With no build-time configuration (the default), billing is fully
  inert:
  - `BillingService.initialise()` settles into a `notConfigured` state
    **without touching the store** — no store queries, and the real
    store gateway is never even constructed (it sits behind
    `LazyBillingGateway`, because the plugin starts a store connection
    when its instance is created).
  - No purchase UI exists anywhere: the Profile screen's **Premium**
    tile renders only when billing is configured.
  - The app behaves exactly as the free app.
- When configured, the premium screen lists the products **the store
  returns** for the configured ids — titles, descriptions, and prices
  all come from the store listing, never from the app. Purchases,
  pending states, errors, cancellation, and restore are handled by
  `BillingService`; the entitlement state lives on `AppState`
  (`billingConfigured`, `hasPremiumEntitlement`, `billing`).

## Configuring product ids

Product ids are injected at build time — they are never hardcoded:

```sh
flutter build appbundle \
  --dart-define=SNAP2SELL_PRODUCT_IDS=premium_monthly:subscription \
  --dart-define=PURCHASE_VERIFY_URL=https://... (the deployed
      verifyPurchase function URL) \
  --dart-define=AI_BACKEND_URL=... (etc.)
```

Format: comma-separated entries, each `productId` or `productId:kind`,
where `kind` is one of:

| Kind            | Meaning                                             |
| --------------- | --------------------------------------------------- |
| `subscription`  | Recurring subscription; owned while active.         |
| `nonConsumable` | One-time purchase; owned forever. (Default if the kind is omitted.) |
| `consumable`    | Bought, consumed, buyable again.                    |

Parsing rules (see `parseBillingProductIds` in
`lib/services/billing_config.dart`): whitespace is ignored, empty
entries are skipped, duplicate ids keep the first occurrence, and an
unrecognised kind falls back to `nonConsumable`.

The ids in the dart-define must match the ids created in the store
console **exactly**. Ids the store does not know are reported on the
premium screen as products that could not be loaded — they are never
silently treated as purchasable.

**A configured build must also carry `PURCHASE_VERIFY_URL`.** With
product ids set but no verify URL, `BillingService.fromAppConfig`
falls back to the placeholder verifier: purchases record as owned on
the device, but `hasVerifiedEntitlement` stays false and the premium
gate never lifts. That state is honest but not sellable — do not ship
it to production.

## What must be created in Play Console first

Before a configured build can sell anything, in the Google Play
Console for Snap2Sell:

1. **The subscription** (Monetize → Products → Subscriptions): create
   `premium_monthly`, add the base plan `monthly` at $4.99 CAD/month,
   and activate both. (Play-default grace period 3 days and account
   hold 30 days, per the paid upgrade package.)
2. **A payments profile** for the developer account, if none exists
   (business banking and tax details — an owner step).
3. **A build uploaded** to at least an internal testing track — store
   products only resolve for builds from Play tracks, not sideloaded
   APKs.
4. **License testers** (Settings → License testing): add the Google
   accounts that will test purchases so test buys are free and
   refundable during development.
5. **Service-account access for verification:** grant the verify
   function's service account access to the Snap2Sell app (Users and
   permissions) with at least "View financial data, orders, and
   cancellation survey responses" — without it the Play Developer API
   answers 403 and no purchase can verify (see "Receipt verification"
   below).

The same product id must later be mirrored in App Store Connect
(auto-renewable subscription) before an iOS build is configured with
it; the app-side code is shared, only the console setup is per-store.

## Owner decisions

Decided (Sav, Dec 3, 2026):

1. **Price.** Premium is $4.99 CAD/month. The price lives in Play
   Console, not the app; the app displays whatever the store returns.
2. **Product shape.** One subscription, `premium_monthly`. No
   one-time products, no consumables.
3. **What the paid tier unlocks.** Unlimited listings (the freemium
   quota gate below), plus pricing features, cross-posting, and later
   auto-relisting. Every gate uses
   `BillingService.hasVerifiedEntitlement`, never the client-side
   ownership record.
4. **Verification backend.** Built (Option A of the receipt
   verification plan: Play Developer API inside our own Cloud
   Function). See "Receipt verification" below.

Still open (Sav's call):

5. **Free trial.** Whether `premium_monthly` launches with a free
   trial (the package recommendation is no trial at launch).
6. **Apple timing.** When to mirror the product in App Store Connect
   and build the App Store Server API mirror of the verifier.

## Freemium quota

Per the freemium spec (snap2sell-freemium-spec-2026-12-03.md), a free
user may finalize **2 listings per calendar month**; premium is
unlimited. The implementation (`lib/services/freemium_quota.dart`,
wired into `AppState`) follows these rules exactly:

- **Config-gated like billing.** The quota is enforced only when
  product ids are configured (the same condition that makes the
  Profile Premium tile appear). In the default build nothing is
  counted, nothing is gated, and no quota UI renders.
- **Counting event.** A listing counts at finalization — the first
  save that lands the draft on the dashboard
  (`AppState.saveCurrentItem`). Analyses and later edits never count;
  deleting a draft does not refund the allowance.
- **Persistence.** The count is stored on device with its year-month
  (SharedPreferences); a stored count from an earlier month reads as
  zero, so the allowance resets on the first of the month. The record
  is per install — a reinstall resets it (accepted limitation, no
  account system yet).
- **The gate.** At the cap, starting a new listing routes to the
  premium screen instead of the capture flow. Existing drafts stay
  fully viewable, editable, and deletable; no other feature is gated.
  The gate lifts only on `hasVerifiedEntitlement` — which, since the
  verification backend was built, means only on the verifyPurchase
  function's verified answer. A configured build without a deployed
  verification backend (or without `PURCHASE_VERIFY_URL`) must not be
  treated as a live paid tier.
- **The number.** The allowance lives in one constant,
  `FreemiumQuota.freeListingsPerMonth`. No price, product id, or tier
  name is hardcoded anywhere in the gate logic; the premium screen's
  prices still come from the store.

## Receipt verification — how it works now

Client-side purchase records are **not proof of payment** (stores can
be spoofed on rooted/jailbroken devices). The billing layer therefore
separates *owning* from *verified*:

- `PurchaseVerifier` (`lib/services/billing_service.dart`) is the
  interface: it receives the purchase plus its store verification
  token (`StorePurchase.verificationData` — on Android, the Play
  purchase token) and answers verified / unverified.
- The production implementation, `BackendPurchaseVerifier`
  (`lib/services/backend_purchase_verifier.dart`), POSTs
  `{ productId, purchaseToken }` with the `x-app-secret` header to the
  verifyPurchase Cloud Function and maps the reply. It fails closed:
  network errors, timeouts, non-200 replies, and malformed bodies all
  answer unverified; it never throws and never verifies on its own
  say-so.
- The fallback, `UnverifiedPurchaseVerifier`, **verifies nothing**. It
  is used only when `PURCHASE_VERIFY_URL` is not configured.
  Purchases are recorded as owned on the device
  (`AppState.hasPremiumEntitlement`), the premium screen says plainly
  that the purchase "is not treated as confirmed", and
  `BillingService.hasVerifiedEntitlement` stays `false`.
- `completePurchase` (Play acknowledgement) still runs for delivered
  purchases so the store stops re-delivering them and does not
  auto-refund for non-acknowledgement. Acknowledgement is store
  bookkeeping — it is **not** verification, and the code says so at
  the call site.

The server side (`functions/verify-purchase/`):

- Authenticates the app with the same `x-app-secret` /
  `APP_API_SECRET` pattern as the analysis backend (the secret is
  mounted from Secret Manager; the endpoint fails closed when it is
  unset).
- Calls the Play Developer API
  (`purchases.subscriptionsv2.get` for package
  `ca.zoomindustries.snap2sell`) using a service account granted
  access to the app in Play Console. Recommended setup: run the
  function AS that service account (Application Default Credentials,
  no key file). A key JSON can instead be mounted from Secret Manager
  as `PLAY_SERVICE_ACCOUNT_KEY`.
- Answers verified only while the subscription entitles the user:
  state ACTIVE or IN_GRACE_PERIOD, or CANCELED with paid time still
  remaining. ON_HOLD, EXPIRED, PAUSED, pending, unknown states, a
  token Google has never seen, and a token for a different product
  all answer unverified.
- Stateless: the token is used for the one API call and never stored
  or logged. Logs carry metadata only (product id, state, verdict).

## Testing the plumbing

- Unit tests run entirely against fakes: `test/billing_service_test.dart`
  (config parsing, the gateway-never-touched not-configured state,
  the purchase lifecycle, the verifier seam) and
  `test/purchase_verifier_test.dart` (the backend verifier's request
  shape and fail-closed mapping, plus BillingService gate behaviour
  on verified / unverified / server-error answers). No real store or
  network calls in tests, ever.
- The premium screen has a golden (`test/goldens/premium.png`) rendered
  against a fake store gateway.
- End-to-end store testing requires the Play Console steps above plus
  a license-tester account and a build that carries the real
  `SNAP2SELL_PRODUCT_IDS` and `PURCHASE_VERIFY_URL` dart-defines:
  buy, verify, gate lifts; cancel, let it expire, gate closes;
  restore, gate lifts again. All three states must pass on the
  internal track before the configured build is promoted.

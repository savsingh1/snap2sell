/// App configuration. Secrets are NEVER hardcoded and the Gemini API key
/// NEVER ships in this app — photo analysis goes through the Snap2Sell
/// backend (Cloud Function), which holds the key in Secret Manager.
///
/// Build/run time injection:
///   flutter run --dart-define=AI_BACKEND_URL=https://... \
///               --dart-define=APP_API_SECRET=...
///
/// Without AI_BACKEND_URL the app uses the built-in mock AI (zero cost,
/// works offline — good for demos and screenshots).
class AppConfig {
  AppConfig._();

  /// Base URL of the Snap2Sell analysis backend, e.g.
  /// https://analyzeproduct-xyz-uc.a.run.app (no trailing slash).
  /// Empty means "use the built-in mock AI".
  static const String aiBackendUrl = String.fromEnvironment(
    'AI_BACKEND_URL',
    defaultValue: '',
  );

  /// Shared secret sent as the x-app-secret header so the backend can tell
  /// our app apart from random internet traffic. This is abuse friction,
  /// not the Gemini key — the Gemini key never leaves the server.
  static const String appApiSecret = String.fromEnvironment(
    'APP_API_SECRET',
    defaultValue: '',
  );

  static bool get hasAiBackend => aiBackendUrl.isNotEmpty;

  /// Meta (Facebook) app id for Facebook Login, injected at build time:
  ///   flutter run --dart-define=FACEBOOK_APP_ID=... \
  ///               --dart-define=AI_BACKEND_URL=... (etc.)
  ///
  /// The owner registered Snap2Sell as a Meta app (steps in
  /// docs/facebook-app-setup.md), so the registered app id is the
  /// built-in default and builds work with or without the dart-define;
  /// an explicit define still wins when CI passes one. The app id is
  /// public config — it ships inside every app binary — not a secret.
  /// An explicitly empty define (--dart-define=FACEBOOK_APP_ID=) puts
  /// every Facebook connection feature back into the honest
  /// "not configured" state; the app never pretends a Facebook account
  /// is connected.
  static const String facebookAppId = String.fromEnvironment(
    'FACEBOOK_APP_ID',
    defaultValue: '1138937485670119',
  );

  static bool get hasFacebookAppId => facebookAppId.isNotEmpty;

  /// Store product ids for the optional paid tier, injected at build time:
  ///   flutter run --dart-define=SNAP2SELL_PRODUCT_IDS=... \
  ///               --dart-define=AI_BACKEND_URL=... (etc.)
  ///
  /// Format: comma-separated entries, each `productId` or
  /// `productId:kind`, where kind is one of `consumable`,
  /// `nonConsumable`, `subscription` (default `nonConsumable`).
  /// Parsing lives in billing_config.dart; the billing layer itself is
  /// in billing_service.dart.
  ///
  /// The paid-tier shape is DECIDED (Dec 3, 2026 — see
  /// docs/store-billing.md): product `premium_monthly`, a $4.99/month
  /// subscription for unlimited listings, configured as
  /// `--dart-define=SNAP2SELL_PRODUCT_IDS=premium_monthly:subscription`.
  /// The price itself lives in Play Console, never in the app. While
  /// this is empty (the default build), billing is fully inert: no
  /// store queries, no purchase UI anywhere, and the app behaves
  /// exactly as the free app.
  static const String billingProductIds = String.fromEnvironment(
    'SNAP2SELL_PRODUCT_IDS',
    defaultValue: '',
  );

  static bool get hasBillingProducts => billingProductIds.trim().isNotEmpty;

  /// URL of the purchase-verification endpoint (the verifyPurchase
  /// Cloud Function in functions/verify-purchase/), injected at build
  /// time:
  ///   flutter run --dart-define=PURCHASE_VERIFY_URL=https://... \
  ///               --dart-define=SNAP2SELL_PRODUCT_IDS=... (etc.)
  ///
  /// The endpoint checks a Play purchase token with Google server to
  /// server and answers verified / unverified; only a verified answer
  /// lifts the premium gate (BillingService.hasVerifiedEntitlement).
  /// Empty (the default) means no verification backend is configured:
  /// the app falls back to the placeholder verifier, purchases are
  /// recorded on-device only, and the gate stays down — a build must
  /// never ship to real users in that state with product ids set.
  static const String purchaseVerifyUrl = String.fromEnvironment(
    'PURCHASE_VERIFY_URL',
    defaultValue: '',
  );

  static bool get hasPurchaseVerifyUrl => purchaseVerifyUrl.trim().isNotEmpty;

  /// URL of the accounts endpoint (the accounts Cloud Function in
  /// functions/accounts/), injected at build time:
  ///   flutter run --dart-define=ACCOUNTS_URL=https://... \
  ///               --dart-define=AI_BACKEND_URL=... (etc.)
  ///
  /// Accounts are OPTIONAL and additive: the app is fully usable
  /// signed out, listings stay on the device either way, and an
  /// account only gives the user a username identity (and, later, a
  /// way to carry premium across devices). Empty (the default) means
  /// accounts are not configured in this build: no account UI exists
  /// anywhere, no account network calls are made, and the app behaves
  /// exactly as the account-less app — see
  /// services/account_service.dart.
  static const String accountsUrl = String.fromEnvironment(
    'ACCOUNTS_URL',
    defaultValue: '',
  );

  static bool get hasAccountsUrl => accountsUrl.trim().isNotEmpty;
}

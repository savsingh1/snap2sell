import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_facebook_auth/flutter_facebook_auth.dart';

import 'config.dart';

/// Connection state of the seller's Facebook account.
///
/// There is deliberately NO state that claims a connection exists without
/// the official Facebook Login SDK having completed a real login. Meta
/// offers no Marketplace posting permission through Facebook Login — the
/// connection is used for identity and for the business (Page/Shop +
/// Catalog) route, never for automated personal Marketplace posting.
enum FacebookConnectionState {
  /// No Meta app id configured (FACEBOOK_APP_ID dart-define is empty).
  /// Facebook features are unavailable until the owner registers a Meta
  /// app — see docs/facebook-app-setup.md.
  notConfigured,

  /// A Meta app id is configured but no user is logged in.
  disconnected,

  /// Facebook Login completed and a token is held by the SDK layer.
  connected,
}

/// Outcome of a connect attempt. Failures always carry an honest,
/// user-readable reason — never a fake success.
class FacebookAuthResult {
  const FacebookAuthResult._(this.ok, this.message);

  factory FacebookAuthResult.success(String message) =>
      FacebookAuthResult._(true, message);

  factory FacebookAuthResult.failure(String message) =>
      FacebookAuthResult._(false, message);

  final bool ok;
  final String message;
}

/// Facebook Login integration layer.
///
/// The production implementation is [SdkFacebookAuthService], which
/// wraps the official Facebook Login SDK for Flutter
/// (flutter_facebook_auth) and only ever reports a connected state when
/// the SDK actually holds a session for the user.
abstract interface class FacebookAuthService {
  /// True when a Meta app id is present in the build config.
  bool get isConfigured;

  FacebookConnectionState get state;

  /// Display name of the connected Facebook user, when connected.
  String? get connectedUserName;

  Future<FacebookAuthResult> connect();

  Future<void> disconnect();
}

/// Production [FacebookAuthService] backed by the official Facebook
/// Login SDK (flutter_facebook_auth).
///
/// Behaviour is driven by [AppConfig.facebookAppId]:
/// - No app id (an explicitly empty FACEBOOK_APP_ID define) →
///   [FacebookConnectionState.notConfigured]; connect() fails with the
///   setup explanation and the SDK is never touched.
/// - App id present → the SDK session is restored asynchronously at
///   construction (await [sessionReady] to observe the settled state);
///   the state is [FacebookConnectionState.connected] only when the SDK
///   holds an access token, otherwise
///   [FacebookConnectionState.disconnected].
/// - connect() runs the real SDK login flow. A cancelled or failed
///   login returns an honest failure and never flips the state to
///   connected.
class SdkFacebookAuthService implements FacebookAuthService {
  SdkFacebookAuthService({String? appId, FacebookAuth? sdk})
      : _appId = appId ?? AppConfig.facebookAppId,
        _sdk = sdk ?? FacebookAuth.instance {
    _state = isConfigured
        ? FacebookConnectionState.disconnected
        : FacebookConnectionState.notConfigured;
    _sessionReady = _restoreSession();
  }

  final String _appId;
  final FacebookAuth _sdk;

  late FacebookConnectionState _state;
  String? _connectedUserName;
  late final Future<void> _sessionReady;

  /// Message shown when no Meta app id is configured.
  static const notConfiguredMessage =
      'Facebook connection needs a Meta app setup first. The app owner '
      'has to register Snap2Sell with Meta (a one-time setup) before '
      'anyone can connect a Facebook account here.';

  /// Message shown when the user backs out of the Facebook login flow.
  static const loginCancelledMessage =
      'Facebook sign-in was cancelled. Nothing has been connected.';

  /// Message shown when a login flow is already running.
  static const loginInProgressMessage =
      'A Facebook sign-in is already in progress.';

  /// Message shown when the SDK reports a login failure with no detail.
  static const loginFailedMessage =
      'Facebook sign-in failed. Nothing has been connected.';

  /// Permissions requested at login: public_profile only. The email
  /// scope is deliberately NOT requested: for apps on Meta's current
  /// Facebook Login setup it is rejected with "Invalid Scopes: email"
  /// until Advanced Access is granted, and the connection only needs
  /// the display name, which public_profile provides. The catalog
  /// route's permissions (catalog_management, business_management)
  /// additionally need Meta App Review and are requested separately
  /// when that route is set up — see docs/facebook-catalog-sync.md.
  static const loginPermissions = ['public_profile'];

  /// Completes when the initial SDK session check has settled. [state]
  /// and [connectedUserName] are final for the pre-login session once
  /// this completes.
  Future<void> get sessionReady => _sessionReady;

  @override
  bool get isConfigured => _appId.isNotEmpty;

  @override
  FacebookConnectionState get state => _state;

  @override
  String? get connectedUserName => _connectedUserName;

  Future<void> _restoreSession() async {
    if (!isConfigured) return;
    try {
      final token = await _sdk.accessToken;
      if (token != null) {
        _connectedUserName = await _fetchUserName(token);
        _state = FacebookConnectionState.connected;
      }
    } catch (_) {
      // The SDK could not be reached (for example a build whose native
      // Facebook configuration is incomplete). Stay disconnected —
      // never claim a connection that could not be verified.
    }
  }

  /// Best-effort display name for a held token. A limited-login token
  /// carries the name itself; a classic token goes through the Graph
  /// API. Any failure leaves the name unknown rather than inventing one.
  Future<String?> _fetchUserName(AccessToken token) async {
    if (token is LimitedToken) {
      return token.userName.isNotEmpty ? token.userName : null;
    }
    try {
      final data = await _sdk.getUserData(fields: 'name');
      final name = data['name'];
      return name is String && name.isNotEmpty ? name : null;
    } catch (_) {
      return null;
    }
  }

  String _connectedMessage() => _connectedUserName == null
      ? 'Connected to Facebook.'
      : 'Connected to Facebook as $_connectedUserName.';

  @override
  Future<FacebookAuthResult> connect() async {
    if (!isConfigured) {
      return FacebookAuthResult.failure(notConfiguredMessage);
    }
    await _sessionReady;
    if (_state == FacebookConnectionState.connected) {
      return FacebookAuthResult.success(_connectedMessage());
    }

    final LoginResult result;
    try {
      result = await _sdk.login(
        permissions: loginPermissions,
        // Classic login: the connection is used for identity and the
        // Graph-backed catalog route, which a limited-login token
        // cannot serve.
        loginTracking: LoginTracking.enabled,
      );
    } on PlatformException catch (e) {
      final detail = e.message ?? e.code;
      return FacebookAuthResult.failure(
        'Facebook sign-in could not be started ($detail). '
        'Nothing has been connected.',
      );
    } catch (_) {
      return FacebookAuthResult.failure(
        'Facebook sign-in could not be started. '
        'Nothing has been connected.',
      );
    }

    switch (result.status) {
      case LoginStatus.success:
        final token = result.accessToken;
        if (token == null) {
          return FacebookAuthResult.failure(
            'Facebook sign-in finished without a session. '
            'Nothing has been connected.',
          );
        }
        _connectedUserName = await _fetchUserName(token);
        _state = FacebookConnectionState.connected;
        return FacebookAuthResult.success(_connectedMessage());
      case LoginStatus.cancelled:
        return FacebookAuthResult.failure(loginCancelledMessage);
      case LoginStatus.operationInProgress:
        return FacebookAuthResult.failure(loginInProgressMessage);
      case LoginStatus.failed:
        final detail = result.message;
        return FacebookAuthResult.failure(
          detail == null || detail.isEmpty
              ? loginFailedMessage
              : 'Facebook sign-in failed: $detail. '
                  'Nothing has been connected.',
        );
    }
  }

  @override
  Future<void> disconnect() async {
    if (!isConfigured) return;
    await _sessionReady;
    try {
      await _sdk.logOut();
    } catch (_) {
      // Even if the SDK call fails, drop the local session view: the
      // user asked to disconnect, so the state must not claim otherwise.
    }
    _connectedUserName = null;
    _state = FacebookConnectionState.disconnected;
  }
}

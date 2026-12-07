import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;

import 'config.dart';

/// Where the accounts session token lives between launches.
///
/// The production implementation is [SecureTokenStore]
/// (flutter_secure_storage — Keychain on iOS, Keystore on Android);
/// tests inject an in-memory store so no platform channel is touched.
abstract class TokenStore {
  Future<String?> read();
  Future<void> write(String token);
  Future<void> clear();
}

/// [TokenStore] backed by the platform keychain/keystore.
class SecureTokenStore implements TokenStore {
  const SecureTokenStore([FlutterSecureStorage? storage])
      : _storage = storage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _storage;

  static const String _key = 'snap2sell_account_token';

  @override
  Future<String?> read() => _storage.read(key: _key);

  @override
  Future<void> write(String token) => _storage.write(key: _key, value: token);

  @override
  Future<void> clear() => _storage.delete(key: _key);
}

/// Outcome of an account operation (register / login / delete).
///
/// Mirrors the purchase verifier's posture: the service NEVER throws.
/// Every failure — server refusal, network error, timeout, malformed
/// reply, unconfigured build — comes back as [AccountResult.failure]
/// with a plain, user-safe message.
class AccountResult {
  const AccountResult._({required this.ok, this.username, this.message});

  const AccountResult.success(String username)
      : this._(ok: true, username: username);

  /// Success with no username to report (account deletion).
  const AccountResult.done() : this._(ok: true);

  const AccountResult.failure(String message)
      : this._(ok: false, message: message);

  final bool ok;

  /// The signed-in username (display case) when [ok].
  final String? username;

  /// A user-safe explanation when not [ok].
  final String? message;
}

/// Client for the Snap2Sell accounts backend (the accounts Cloud
/// Function, functions/accounts/): username/password register, login,
/// session validation, and account deletion.
///
/// The feature is config-gated exactly like store billing: with no
/// ACCOUNTS_URL dart-define, [isConfigured] is false, no account UI
/// exists, and every method fails closed without any network call.
///
/// Signing in is OPTIONAL. Nothing in the app requires an account —
/// listings stay on the device, the analysis flow never consults this
/// service, and the freemium quota is untouched by it. The session
/// token is stored only in the platform secure storage, never in
/// shared preferences, and is never logged.
class AccountService {
  AccountService({
    required this.accountsUrl,
    required this.appSecret,
    http.Client? client,
    TokenStore? tokenStore,
  })  : _client = client ?? http.Client(),
        _tokenStore = tokenStore ?? const SecureTokenStore();

  factory AccountService.fromAppConfig() => AccountService(
        accountsUrl: AppConfig.accountsUrl,
        appSecret: AppConfig.appApiSecret,
      );

  /// Base URL of the accounts function (no trailing slash), from the
  /// ACCOUNTS_URL dart-define — see AppConfig.
  final String accountsUrl;

  /// Shared secret sent as the x-app-secret header, the same one the
  /// other backends use (AppConfig.appApiSecret).
  final String appSecret;

  final http.Client _client;
  final TokenStore _tokenStore;

  static const Duration _timeout = Duration(seconds: 20);

  /// Hard deadline for the whole launch-time session restore. Secure
  /// storage and the network are both outside our control at launch:
  /// a hung Keychain read or a dead network must resolve to "signed
  /// out for this launch", never to a stuck or crashed startup.
  static const Duration _restoreDeadline = Duration(seconds: 5);

  /// True when this build was given an accounts endpoint. The account
  /// UI exists only then.
  bool get isConfigured => accountsUrl.trim().isNotEmpty;

  /// Creates an account and signs in with it (the server returns a
  /// session token on register). On success the token is stored and
  /// the result carries the username as registered.
  Future<AccountResult> register({
    required String username,
    required String password,
    String? email,
  }) async {
    final reply = await _post({
      'action': 'register',
      'username': username.trim(),
      'password': password,
      if (email != null && email.trim().isNotEmpty) 'email': email.trim(),
    });
    if (reply == null) return const AccountResult.failure(_unreachable);
    if (reply['ok'] == true && reply['token'] is String) {
      await _storeToken(reply['token'] as String);
      return AccountResult.success(username.trim());
    }
    return AccountResult.failure(_messageFor(reply['error']));
  }

  /// Signs in with an existing account. On success the session token
  /// is stored and the canonical username is confirmed with the server
  /// (the login reply carries only the token), so the UI shows the
  /// username exactly as registered.
  Future<AccountResult> login({
    required String username,
    required String password,
  }) async {
    final reply = await _post({
      'action': 'login',
      'username': username.trim(),
      'password': password,
    });
    if (reply == null) return const AccountResult.failure(_unreachable);
    if (reply['ok'] == true && reply['token'] is String) {
      final token = reply['token'] as String;
      await _storeToken(token);
      final me = await _me(token);
      if (me != null) return AccountResult.success(me);
      // The server issued the token but will not confirm it: treat the
      // sign-in as failed rather than show a phantom session.
      await _clearToken();
      return const AccountResult.failure(_unreachable);
    }
    return AccountResult.failure(_messageFor(reply['error']));
  }

  /// Restores the signed-in session at launch: reads the stored token
  /// and asks the server who it belongs to. Returns the username, or
  /// null when there is no token, the token is no longer valid (an
  /// invalid token is cleared silently), or the service cannot be
  /// reached (the token is KEPT then — a flaky connection must not
  /// sign the user out).
  ///
  /// This NEVER throws and NEVER hangs: the restore runs under
  /// [_restoreDeadline], and any failure at all — the storage plugin
  /// throwing, a malformed stored value, a transport error — resolves
  /// to null (signed out). Launch depends on that guarantee.
  Future<String?> restoreSession() async {
    try {
      return await _restoreSession().timeout(_restoreDeadline);
    } catch (_) {
      return null;
    }
  }

  Future<String?> _restoreSession() async {
    if (!isConfigured) return null;
    String? token;
    try {
      token = await _tokenStore.read();
    } catch (_) {
      return null;
    }
    if (token == null || token.isEmpty) return null;
    final reply = await _post({'action': 'me', 'token': token});
    if (reply == null) return null; // unreachable: keep token, stay out
    if (reply['ok'] == true && reply['username'] is String) {
      return reply['username'] as String;
    }
    await _clearToken(); // definitive refusal: token is dead
    return null;
  }

  /// Deletes the account on the server (password re-verified there)
  /// and clears the local token. Deletion is permanent; listings on
  /// this device are NOT touched — they were never the server's.
  Future<AccountResult> deleteAccount({required String password}) async {
    String? token;
    try {
      token = await _tokenStore.read();
    } catch (_) {
      token = null;
    }
    if (token == null || token.isEmpty) {
      return const AccountResult.failure(
        'You are not signed in on this device.',
      );
    }
    final reply = await _post({
      'action': 'delete',
      'token': token,
      'password': password,
    });
    if (reply == null) return const AccountResult.failure(_unreachable);
    if (reply['ok'] == true) {
      await _clearToken();
      return const AccountResult.done();
    }
    return AccountResult.failure(_messageFor(reply['error']));
  }

  /// Signs out on this device only: the token is discarded. The
  /// account itself continues to exist on the server.
  Future<void> signOut() => _clearToken();

  // ----- plumbing ------------------------------------------------------

  static const String _unreachable =
      'Could not reach the account server. Check your connection and '
      'try again.';

  static String _messageFor(Object? error) {
    switch (error) {
      case 'username_taken':
        return 'That username is already taken. Try another.';
      case 'invalid_username':
        return 'Usernames use 3 to 20 letters, numbers, or underscores.';
      case 'weak_password':
        return 'Use a password of at least 8 characters.';
      case 'invalid_credentials':
        return 'Username or password is incorrect.';
      default:
        return 'Something went wrong with the account server. '
            'Try again later.';
    }
  }

  Future<String?> _me(String token) async {
    final reply = await _post({'action': 'me', 'token': token});
    if (reply != null && reply['ok'] == true && reply['username'] is String) {
      return reply['username'] as String;
    }
    return null;
  }

  /// One POST to the accounts endpoint. Returns the decoded JSON body,
  /// or null for any transport/HTTP/shape failure — callers map null
  /// to "unreachable", never to a verdict about the account.
  Future<Map<String, dynamic>?> _post(Map<String, dynamic> body) async {
    if (!isConfigured) return null;
    http.Response response;
    try {
      response = await _client
          .post(
            Uri.parse('$accountsUrl/'),
            headers: {
              'Content-Type': 'application/json',
              if (appSecret.isNotEmpty) 'x-app-secret': appSecret,
            },
            body: jsonEncode(body),
          )
          .timeout(_timeout);
    } catch (_) {
      return null;
    }
    if (response.statusCode != 200) return null;
    try {
      final decoded = jsonDecode(response.body);
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> _storeToken(String token) async {
    try {
      await _tokenStore.write(token);
    } catch (_) {
      // A storage failure must not fail the sign-in itself; the
      // session simply will not survive a relaunch.
    }
  }

  Future<void> _clearToken() async {
    try {
      await _tokenStore.clear();
    } catch (_) {
      // Nothing else to do — sign-out is best-effort locally.
    }
  }
}

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:snap2sell/services/facebook_auth_service.dart';

/// Tests for [SdkFacebookAuthService] with the flutter_facebook_auth
/// method channel mocked, so the real plugin Dart layer runs against a
/// scripted "native side".
///
/// Channel protocol (flutter_facebook_auth_platform_interface 6.x):
/// - `getAccessToken` → null, or a classic-token map (see
///   [_classicTokenJson]).
/// - `login` → a token map on success; throws a [PlatformException]
///   with code CANCELLED / OPERATION_IN_PROGRESS / other on failure.
/// - `getUserData` → on Android (the platform these tests pin) the
///   native side answers with a JSON string, which the plugin decodes.
/// - `logOut` → null.
const _channel = MethodChannel('app.meedu/flutter_facebook_auth');

const _appId = '1138937485670119';

Map<String, dynamic> _classicTokenJson() => {
      'token': 'fake-access-token',
      'userId': '102030405',
      'expires': 4102444800000, // 2100-01-01, ms since epoch.
      'applicationId': _appId,
      'grantedPermissions': ['public_profile', 'email'],
      'declinedPermissions': <String>[],
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  /// Script for the fake native side; replaced per test.
  Future<Object?> Function(MethodCall call)? handler;
  var channelCalls = <String>[];

  setUp(() {
    handler = null;
    channelCalls = <String>[];
    // Pin Android: it is the primary platform, and the plugin's
    // getUserData parsing branch depends on the target platform.
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    messenger.setMockMethodCallHandler(_channel, (call) async {
      channelCalls.add(call.method);
      final h = handler;
      if (h == null) return null;
      return h(call);
    });
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(_channel, null);
  });

  group('SdkFacebookAuthService — not configured', () {
    test('no app id → notConfigured, connect fails with the setup '
        'message, SDK never touched', () async {
      handler = (call) async => null;
      final auth = SdkFacebookAuthService(appId: '');
      expect(auth.isConfigured, isFalse);
      expect(auth.state, FacebookConnectionState.notConfigured);
      expect(auth.connectedUserName, isNull);

      await auth.sessionReady;
      final result = await auth.connect();
      expect(result.ok, isFalse);
      expect(result.message, SdkFacebookAuthService.notConfiguredMessage);
      // A failed connect must never flip state to connected.
      expect(auth.state, FacebookConnectionState.notConfigured);

      await auth.disconnect();
      expect(auth.state, FacebookConnectionState.notConfigured);
      expect(channelCalls, isEmpty);
    });
  });

  group('SdkFacebookAuthService — configured', () {
    test('no stored SDK session → disconnected after restore', () async {
      handler = (call) async => null; // getAccessToken → null.
      final auth = SdkFacebookAuthService(appId: _appId);
      expect(auth.isConfigured, isTrue);

      await auth.sessionReady;
      expect(auth.state, FacebookConnectionState.disconnected);
      expect(auth.connectedUserName, isNull);
      expect(channelCalls, ['getAccessToken']);
    });

    test('SDK unreachable during restore → stays disconnected, never '
        'claims a connection', () async {
      handler = (call) async =>
          throw PlatformException(code: 'ERROR', message: 'sdk exploded');
      final auth = SdkFacebookAuthService(appId: _appId);

      await auth.sessionReady;
      expect(auth.state, FacebookConnectionState.disconnected);
      expect(auth.connectedUserName, isNull);
    });

    test('stored SDK session → connected with the user name, and '
        'connect() succeeds without a second login', () async {
      handler = (call) async {
        switch (call.method) {
          case 'getAccessToken':
            return _classicTokenJson();
          case 'getUserData':
            return jsonEncode({'name': 'Jamie Seller'});
        }
        return null;
      };
      final auth = SdkFacebookAuthService(appId: _appId);

      await auth.sessionReady;
      expect(auth.state, FacebookConnectionState.connected);
      expect(auth.connectedUserName, 'Jamie Seller');

      final result = await auth.connect();
      expect(result.ok, isTrue);
      expect(result.message, contains('Jamie Seller'));
      expect(channelCalls, isNot(contains('login')));
    });

    test('connect runs the SDK login and connects on success', () async {
      List<dynamic>? requestedPermissions;
      handler = (call) async {
        switch (call.method) {
          case 'getAccessToken':
            return null;
          case 'login':
            requestedPermissions =
                (call.arguments as Map)['permissions'] as List<dynamic>;
            return _classicTokenJson();
          case 'getUserData':
            return jsonEncode({'name': 'Jamie Seller'});
        }
        return null;
      };
      final auth = SdkFacebookAuthService(appId: _appId);
      await auth.sessionReady;
      expect(auth.state, FacebookConnectionState.disconnected);

      final result = await auth.connect();
      expect(result.ok, isTrue);
      expect(result.message, contains('Jamie Seller'));
      expect(auth.state, FacebookConnectionState.connected);
      expect(auth.connectedUserName, 'Jamie Seller');
      expect(requestedPermissions, contains('public_profile'));
      // The email scope is deliberately NOT requested: Meta rejects it
      // with "Invalid Scopes: email" for this app until Advanced Access
      // is granted, and the connection only needs the display name.
      expect(requestedPermissions, isNot(contains('email')));
      // Identity only: catalog permissions need App Review and must
      // not be requested here.
      expect(requestedPermissions, isNot(contains('catalog_management')));
      expect(requestedPermissions, isNot(contains('business_management')));
    });

    test('cancelled login → honest failure, still disconnected', () async {
      handler = (call) async {
        if (call.method == 'login') {
          throw PlatformException(
              code: 'CANCELLED', message: 'User cancelled log in');
        }
        return null;
      };
      final auth = SdkFacebookAuthService(appId: _appId);
      await auth.sessionReady;

      final result = await auth.connect();
      expect(result.ok, isFalse);
      expect(result.message, SdkFacebookAuthService.loginCancelledMessage);
      expect(auth.state, FacebookConnectionState.disconnected);
      expect(auth.connectedUserName, isNull);
    });

    test('failed login → honest failure carrying the SDK detail, still '
        'disconnected', () async {
      handler = (call) async {
        if (call.method == 'login') {
          throw PlatformException(
              code: 'FAILED', message: 'network unreachable');
        }
        return null;
      };
      final auth = SdkFacebookAuthService(appId: _appId);
      await auth.sessionReady;

      final result = await auth.connect();
      expect(result.ok, isFalse);
      expect(result.message, contains('network unreachable'));
      expect(result.message, contains('Nothing has been connected'));
      expect(auth.state, FacebookConnectionState.disconnected);
    });

    test('disconnect logs out through the SDK and clears the session',
        () async {
      handler = (call) async {
        switch (call.method) {
          case 'getAccessToken':
            return _classicTokenJson();
          case 'getUserData':
            return jsonEncode({'name': 'Jamie Seller'});
        }
        return null;
      };
      final auth = SdkFacebookAuthService(appId: _appId);
      await auth.sessionReady;
      expect(auth.state, FacebookConnectionState.connected);

      await auth.disconnect();
      expect(channelCalls, contains('logOut'));
      expect(auth.state, FacebookConnectionState.disconnected);
      expect(auth.connectedUserName, isNull);
    });
  });
}

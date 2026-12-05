import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'billing_service.dart';

/// Real [PurchaseVerifier]: asks the Snap2Sell verification backend
/// (the verifyPurchase Cloud Function, functions/verify-purchase/)
/// whether a store purchase token is genuine.
///
/// The backend checks the token with Google server to server (Play
/// Developer API, purchases.subscriptionsv2.get) and answers
/// `{ "verified": true|false }`. Only a verified answer from the
/// server promotes an owned purchase to
/// [BillingService.hasVerifiedEntitlement] — the client never treats
/// its own purchase record as proof.
///
/// Failure posture: fail closed, never throw. A network error, a
/// timeout, a non-200 reply, or a malformed body all map to
/// unverified with a plain reason, so a flaky connection can cost a
/// paying user a retry but can never hand out a free entitlement.
class BackendPurchaseVerifier implements PurchaseVerifier {
  BackendPurchaseVerifier({
    required this.verifyUrl,
    required this.appSecret,
    http.Client? client,
  }) : _client = client ?? http.Client();

  /// Base URL of the verifyPurchase function (no trailing slash), from
  /// the PURCHASE_VERIFY_URL dart-define — see AppConfig.
  final String verifyUrl;

  /// Shared secret sent as the x-app-secret header, the same one the
  /// analysis backend uses (AppConfig.appApiSecret).
  final String appSecret;

  final http.Client _client;

  static const Duration _timeout = Duration(seconds: 20);

  @override
  Future<PurchaseVerification> verify(StorePurchase purchase) async {
    final token = purchase.verificationData.trim();
    if (token.isEmpty) {
      return const PurchaseVerification.unverified(
        'The store did not provide a purchase token to verify.',
      );
    }
    if (verifyUrl.trim().isEmpty) {
      return const PurchaseVerification.unverified(
        'Purchase verification is not configured in this build.',
      );
    }

    http.Response response;
    try {
      response = await _client
          .post(
            Uri.parse('$verifyUrl/'),
            headers: {
              'Content-Type': 'application/json',
              if (appSecret.isNotEmpty) 'x-app-secret': appSecret,
            },
            body: jsonEncode({
              'productId': purchase.productId,
              'purchaseToken': token,
            }),
          )
          .timeout(_timeout);
    } catch (_) {
      // Transport failure (offline, timeout, DNS): not a verdict.
      return const PurchaseVerification.unverified(
        'Could not reach the verification server. Check your '
        'connection and try Restore Purchases.',
      );
    }

    if (response.statusCode != 200) {
      return PurchaseVerification.unverified(
        'The verification server could not confirm this purchase '
        '(HTTP ${response.statusCode}). Try Restore Purchases later.',
      );
    }

    Object? decoded;
    try {
      decoded = jsonDecode(response.body);
    } catch (_) {
      return const PurchaseVerification.unverified(
        'The verification server returned an unreadable response.',
      );
    }
    if (decoded is Map<String, dynamic> && decoded['verified'] == true) {
      return const PurchaseVerification.verified();
    }
    return const PurchaseVerification.unverified(
      'The verification server reports this subscription is not '
      'currently active.',
    );
  }
}

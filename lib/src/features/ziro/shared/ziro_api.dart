/// Zend core's Ziro routes (contracts.md §5), under `/api/zend/v2/ziro`.
library;

import '../../../models/api_exceptions.dart';
import '../../../services/api_client.dart';
import 'ziro_copy.dart';
import 'ziro_models.dart';

/// Whether [e] is a request that never got an answer (no signal, too slow), as opposed to the
/// server answering "no". Only these are worth asking again.
bool ziroNoAnswer(Object e) => e is RequestTimeoutException || e is NetworkException;

/// Runs [run], and once more after [wait] when it got no answer. The calls this is used for only
/// read, so asking twice is harmless.
Future<T> ziroRetriedOnce<T>(Future<T> Function() run, {Duration wait = const Duration(seconds: 1)}) async {
  try {
    return await run();
  } catch (e) {
    if (!ziroNoAnswer(e)) rethrow;
    await Future<void>.delayed(wait);
    return run();
  }
}

/// A transaction that was sent but hasn't finished, after [ZiroApi.submitTx] waited as long as it
/// should. Nothing is lost: [retry] sends the same signed transaction again and carries on where
/// it stopped. Starting the set-up over instead could open a second account.
class ZiroPendingSubmit extends ZiroException {
  ZiroPendingSubmit(this.retry) : super(ZiroCopy.stillFinishing, code: 'PENDING');
  final Future<(String, ZiroCustomerStatus?)> Function() retry;
}

class ZiroApi {
  /// [submitWaits] is how long to wait before each new try of a transaction that hasn't finished
  /// (see [submitTx]); its length is the number of retries.
  ZiroApi(
    this._api, {
    this.submitWaits = const [
      Duration(seconds: 2),
      Duration(seconds: 3),
      Duration(seconds: 4),
      Duration(seconds: 6),
      Duration(seconds: 8),
    ],
  });
  final ApiClient _api;
  final List<Duration> submitWaits;

  ApiClient get client => _api;

  Future<Map<String, dynamic>> _call(
    String method,
    String path, [
    Map<String, dynamic>? body,
  ]) => _api.appkit(method, '/ziro$path', body);

  String _before(String path, String? before) => before == null
      ? path
      : '$path?before=${Uri.encodeQueryComponent(before)}';

  // ── Shared ────────────────────────────────────────────────────────────────

  Future<ZiroConfig> config() async => ZiroConfig(await _call('GET', '/config'));

  // ── Palm study ────────────────────────────────────────────────────────────

  Future<Map<String, dynamic>> studyStatus() => _call('GET', '/study');

  Future<Map<String, dynamic>> studyJoin({
    required String consentVersion,
    required bool adult,
    required bool face,
    required bool flash,
  }) => _call('POST', '/study/join', {
    'consent_version': consentVersion,
    'adult': adult,
    'face': face,
    'flash': flash,
  });

  /// `{session_id, session_no, participant_id, upload_url, aad, info}`.
  Future<Map<String, dynamic>> studyStartSession({
    required String platform,
    required String deviceModel,
    required String lighting,
    required int sizeBytes,
  }) => _call('POST', '/study/sessions', {
    'platform': platform,
    'device_model': deviceModel,
    'lighting': lighting,
    'size_bytes': sizeBytes,
  });

  Future<void> studyFinishSession(String sessionId) async {
    await _call('POST', '/study/sessions/${Uri.encodeComponent(sessionId)}/done');
  }

  /// `{ok, still_deleting}`.
  Future<Map<String, dynamic>> studyLeave() => _call('POST', '/study/leave');

  Future<List<ZiroCampus>> campuses() async {
    final r = await _call('GET', '/campuses');
    return (r['campuses'] as List? ?? [])
        .cast<Map>()
        .map((c) => ZiroCampus('${c['id']}', '${c['name']}'))
        .toList();
  }

  // ── Merchant ──────────────────────────────────────────────────────────────

  Future<ZiroMerchant> registerMerchant({
    required String businessName,
    required String category,
    required String campusId,
  }) async => ZiroMerchant(
    await _call('POST', '/merchants', {
      'business_name': businessName,
      'category': category,
      'campus_id': campusId,
    }),
  );

  Future<ZiroMerchant?> myMerchant() async {
    final m = (await _call('GET', '/merchants/me'))['merchant'];
    return m is Map ? ZiroMerchant(Map<String, dynamic>.from(m)) : null;
  }

  Future<ZiroMerchant> updateMerchantSettings({bool? sound, bool? haptics}) async =>
      ZiroMerchant(
        await _call('PATCH', '/merchants/me/settings', {
          'sound': ?sound,
          'haptics': ?haptics,
        }),
      );

  /// Today's 32-byte registration challenge (base64) for a new device key.
  Future<String> deviceChallenge() async =>
      (await _call('GET', '/devices/challenge'))['challenge'] as String;

  /// [registration] is `{device_pk, platform, challenge, android?, ios?}`.
  /// Returns `{device_id, device_credential, expires_ms}`.
  Future<Map<String, dynamic>> registerDevice(Map<String, dynamic> registration) =>
      _call('POST', '/devices', registration);

  Future<List<ZiroDevice>> devices() async =>
      ((await _call('GET', '/devices'))['devices'] as List? ?? [])
          .map((d) => ZiroDevice(Map<String, dynamic>.from(d as Map)))
          .toList();

  Future<void> removeDevice(String id) async {
    await _call('DELETE', '/devices/${Uri.encodeComponent(id)}');
  }

  Future<ZiroCharge> createCharge({
    required String deviceId,
    required String currency,
    required String value,
    String? note,
  }) async => ZiroCharge(
    await _call('POST', '/charges', {
      'device_id': deviceId,
      'amount': {'currency': currency, 'value': value},
      if (note != null && note.trim().isNotEmpty) 'note': note.trim(),
    }),
  );

  /// A sealed upload slot for a paid charge's palm images (study participants who share them).
  Future<Map<String, dynamic>> contributeStart(String chargeId, {required String platform, required String deviceModel, required int sizeBytes}) =>
      _call('POST', '/charges/${Uri.encodeComponent(chargeId)}/contribute', {
        'platform': platform,
        'device_model': deviceModel,
        'size_bytes': sizeBytes,
      });

  Future<void> contributeDone(String chargeId) async {
    await _call('POST', '/charges/${Uri.encodeComponent(chargeId)}/contribute/done');
  }

  Future<Map<String, dynamic>> studySetPaymentScans(bool on) => _call('POST', '/study/payment-scans', {'on': on});

  Future<void> cancelCharge(String chargeId) async {
    await _call('POST', '/charges/${Uri.encodeComponent(chargeId)}/cancel');
  }

  Future<ZiroSettled> settle(String chargeId, ZiroApproval approval) async =>
      ZiroSettled(
        await _call('POST', '/charges/${Uri.encodeComponent(chargeId)}/settle', {
          'approval': approval.raw,
        }),
      );

  Future<ZiroMerchantPayments> merchantPayments({String? before}) async =>
      ZiroMerchantPayments(
        await _call('GET', _before('/merchant/payments', before)),
      );

  /// A gasless send back to the customer: `{transaction_data_bcs, summary}`.
  Future<Map<String, dynamic>> refundPrepare(String paymentId, {BigInt? amountBase}) =>
      _call(
        'POST',
        '/merchant/payments/${Uri.encodeComponent(paymentId)}/refund/prepare',
        {if (amountBase != null) 'amount_base': '$amountBase'},
      );

  Future<Map<String, dynamic>> refundSubmit(
    String paymentId, {
    required String transactionDataBcs,
    required String userSignature,
  }) => _call(
    'POST',
    '/merchant/payments/${Uri.encodeComponent(paymentId)}/refund/submit',
    {'transaction_data_bcs': transactionDataBcs, 'user_signature': userSignature},
  );

  // ── Paying from your own phone (ZendID own-phone check) ───────────────────

  /// Today's registration challenge (base64) for this person's own phone.
  Future<String> selfDeviceChallenge() async =>
      (await _call('GET', '/me/devices/challenge'))['challenge'] as String;

  /// `{device_id, self_credential, expires_ms, attested}`.
  Future<Map<String, dynamic>> registerSelfDevice(Map<String, dynamic> registration) =>
      _call('POST', '/me/devices', registration);

  /// The charge as the customer sees it: `{charge_id, status, business_name, amount_label, ...}`.
  Future<Map<String, dynamic>> chargeView(String chargeId) =>
      _call('GET', '/charges/${Uri.encodeComponent(chargeId)}/view');

  /// `{ticket, nonce, enclave, charge_id, merchant_address, business_name, amount_base, amount_label}`.
  Future<Map<String, dynamic>> selfStart(String chargeId, String deviceId) =>
      _call('POST', '/charges/${Uri.encodeComponent(chargeId)}/self/start', {'device_id': deviceId});

  Future<ZiroSettled> selfPay(String chargeId, ZiroApproval approval) async => ZiroSettled(
        await _call('POST', '/charges/${Uri.encodeComponent(chargeId)}/self/pay', {'approval': approval.raw}),
      );

  /// The till's view while a customer pays from their phone: `{status, customer_paying}`, or
  /// the paid payment.
  Future<Map<String, dynamic>> chargeStatus(String chargeId) =>
      _call('GET', '/charges/${Uri.encodeComponent(chargeId)}');

  // ── Customer ──────────────────────────────────────────────────────────────

  Future<ZiroCustomerStatus> me() async =>
      ZiroCustomerStatus(await _call('GET', '/me'));

  Future<ZiroEnrollStart> enrollStart({
    required String consentVersion,
    required bool faceOptIn,
  }) async => ZiroEnrollStart(
    await _call('POST', '/enroll/start', {
      'consent_version': consentVersion,
      'face_opt_in': faceOptIn,
    }),
  );

  Future<ZiroSponsoredTx> enrollPrepare({
    required ZiroReceipt receipt,
    required ZiroLimits limits,
  }) async => ZiroSponsoredTx(
    await _call('POST', '/enroll/prepare', {
      'record_id': receipt.recordId,
      'commitment_hex': receipt.commitmentHex,
      'receipt_sig': receipt.receiptSig,
      'enclave_pk': receipt.enclavePk,
      ...limits.toJson(),
    }),
  );

  Future<ZiroSponsoredTx> limitsPrepare(ZiroLimits limits) async =>
      ZiroSponsoredTx(await _call('POST', '/me/limits/prepare', limits.toJson()));

  Future<ZiroEnrollStart> pinStart() async =>
      ZiroEnrollStart(await _call('POST', '/me/pin/start'));

  Future<ZiroSponsoredTx> commitmentPrepare(ZiroReceipt receipt) async =>
      ZiroSponsoredTx(
        await _call('POST', '/me/commitment/prepare', {
          'record_id': receipt.recordId,
          'commitment_hex': receipt.commitmentHex,
          'receipt_sig': receipt.receiptSig,
          'enclave_pk': receipt.enclavePk,
        }),
      );

  /// `{status, tx}`; `tx` is null when nothing needs signing.
  Future<(String, ZiroSponsoredTx?)> setPaused(bool paused) async {
    final r = await _call('POST', '/me/pause', {'paused': paused});
    return ('${r['status']}', ZiroSponsoredTx.maybe(r['tx']));
  }

  Future<ZiroSponsoredTx> deletePrepare() async =>
      ZiroSponsoredTx(await _call('POST', '/me/delete/prepare'));

  /// Core's own trouble (it or the enclave couldn't finish a step, which it remembers) is worth
  /// another try; so is `EXPIRED` once a first try is out, which is that try still running.
  bool _worthAskingAgain(Object e, int attempt) {
    if (e is! ApiException) return false;
    if (e.errorCode == 'EXPIRED') return attempt > 0;
    return e.statusCode >= 500 || const {'TRY_AGAIN', 'NOT_BOUND', 'ENCLAVE_UNAVAILABLE'}.contains(e.errorCode);
  }

  /// Sends the signed transaction and returns its digest and the customer's new status.
  ///
  /// Core finishes in steps (the chain runs it, then ZendID is switched on), and on a weak
  /// connection or a slow chain a step can lag or the answer can be lost. Core remembers a
  /// transaction it has run, so asking again with the same bytes carries on where it stopped
  /// instead of failing. This asks again, with growing gaps, when
  ///  - core answers `PENDING` (HTTP 202, which is *not* an error to the HTTP client: it used to
  ///    be taken for success, and the app said "ZendID is on" while it wasn't),
  ///  - there was no answer at all, or
  ///  - core says `EXPIRED` after a first try, which is that first try still running.
  /// After the last gap it stops with [ZiroCopy.stillFinishing].
  Future<(String, ZiroCustomerStatus?)> submitTx({
    required ZiroSponsoredTx tx,
    required String purpose,
    required String userSignature,
    String? ref,
  }) async {
    final body = {
      'purpose': purpose,
      'ref': ?ref,
      'transaction_data_bcs': tx.transactionDataBcs,
      'sponsor_signature': tx.sponsorSignature,
      'user_signature': userSignature,
    };
    for (var attempt = 0;; attempt++) {
      Map<String, dynamic>? r;
      try {
        r = await _call('POST', '/tx/submit', body);
        if (r['error'] == 'PENDING') r = null;
      } catch (e) {
        if (!ziroNoAnswer(e) && !_worthAskingAgain(e, attempt)) rethrow;
      }
      if (r != null) {
        final s = r['status'];
        return (
          '${r['digest'] ?? ''}',
          s is Map ? ZiroCustomerStatus(Map<String, dynamic>.from(s)) : null,
        );
      }
      if (attempt >= submitWaits.length) {
        // Out of patience, not out of options: the same signed transaction can be sent again,
        // so hand the caller that, rather than a reason to start over.
        throw ZiroPendingSubmit(() => submitTx(tx: tx, purpose: purpose, userSignature: userSignature, ref: ref));
      }
      await Future<void>.delayed(submitWaits[attempt]);
    }
  }

  Future<List<ZiroCustomerPayment>> myPayments({String? before}) async =>
      ((await _call('GET', _before('/me/payments', before)))['payments']
                  as List? ??
              [])
          .map((p) => ZiroCustomerPayment(Map<String, dynamic>.from(p as Map)))
          .toList();

  /// `{paused: true, tx}`: palm pay is paused off-chain at once; [tx] makes
  /// it a hard stop once signed.
  Future<ZiroSponsoredTx?> dispute(String paymentId) async {
    final r = await _call(
      'POST',
      '/payments/${Uri.encodeComponent(paymentId)}/dispute',
    );
    return ZiroSponsoredTx.maybe(r['tx']);
  }
}

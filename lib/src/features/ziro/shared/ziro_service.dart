/// Ziro's app-side flows: the merchant device, the till's talk with the enclave,
/// and the customer's own transactions. Screens call this; it calls core, the
/// enclave and the native plugin. Nothing here keeps a template or a PIN.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform, kIsWeb, TargetPlatform;
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:ziro_vision/ziro_vision.dart';

import '../../../services/api_client.dart';
import '../../../services/sui_transaction_verifier.dart';
import '../../../services/sui_zklogin_service.dart';
import 'ziro_api.dart';
import 'ziro_bytes.dart';
import 'ziro_chain.dart';
import 'ziro_copy.dart';
import 'ziro_hpke.dart';
import 'ziro_messages.dart';
import 'ziro_models.dart';

/// A browser till (app.usezend.app or ziro.usezend.app). It can't prove its camera is genuine the
/// way the phone app can (Play Integrity, App Attest, hardware key), so the
/// enclave asks for the customer's Ziro PIN on every payment it takes.
const bool kZiroWebTill = kIsWeb;

/// Set-up and rescan in a browser send only the palm crops to the enclave, and skip the phone's
/// own palm model: a 29 MB download (18 MB model + 11 MB runtime) that the shop check never uses,
/// since the enclave reads the crops with its own model. Needs an enclave that accepts a set-up
/// without the phone's palm numbers (ziro/enclave `template_parts`), so it is off until
/// that enclave is live: set the GitHub repo variable `ZIRO_CROPS_ONLY` to `true` and deploy the
/// web app again. Phones keep the model in the app, so they are not affected.
const bool kZiroEnrolCropsOnly = bool.fromEnvironment('ZIRO_CROPS_ONLY');

/// Whether set-up and rescan read the palm on this device with the phone model too.
bool get ziroEnrolEmbedsOnPhone => !(kIsWeb && kZiroEnrolCropsOnly);

/// The `palms` part of a set-up or rescan payload: the phone's palm numbers, or nothing when
/// they weren't made (browser, [kZiroEnrolCropsOnly]) and the enclave reads the crops instead.
List<Map<String, Object?>>? ziroPalmsPayload(CapturedEvent cap) =>
    cap.palms.isEmpty || cap.palms.any((p) => p.embedding.isEmpty) ? null : [for (final p in cap.palms) p.toJson()];

const _kAlias = 'ziro_device';
const _kDeviceId = 'ziro.device_id';
const _kCredential = 'ziro.device_credential';
const _kCredentialExpiry = 'ziro.device_credential_expires';
const _kRecord = 'ziro.device';
// The customer's own phone (paying from it): its own key, separate from a till's.
const _kSelfAlias = 'ziro_self';
const _kSelfRecord = 'ziro.self_device';

/// The enclave's own palm model. It reads the crops sent with every palm check: at a till and
/// on the customer's own phone.
const kZiroOwnModel = 'palm-v3l-1';

/// Timings for the enclave's scan log (only numbers: what loading, waiting and capture took, in
/// ms). Nothing about the person.
Map<String, Object> ziroScanDiag({PrepareResult? prep, int? waitMs, int? captureMs, PalmTemplate? palm, bool? torch}) => {
      'wait_ms': ?waitMs,
      if (torch != null) 'torch': torch ? 1 : 0,
      'capture_ms': ?captureMs,
      if (prep != null && prep.timingsMs.isNotEmpty) 'prepare': prep.timingsMs,
      if (palm != null && palm.quality.isNotEmpty) 'palm': ziroPalmQuality(palm),
    };

/// A palm's capture numbers for the logs: sharpness, light, size, and MediaPipe's left/right
/// guess as a number (1 left, 2 right, 0 unknown; the log takes numbers only).
Map<String, int> ziroPalmQuality(PalmTemplate p) => {
      for (final e in p.quality.entries)
        if (e.value is num) e.key: (e.value as num).toInt(),
      'hand': switch (p.quality['hand']) { 'left' => 1, 'right' => 2, _ => 0 },
    };

/// Set-up and rescan: each hand's capture numbers (`left`/`right`), for the enclave's log.
Map<String, Object> ziroEnrolDiag(CapturedEvent cap, {bool? torch}) => {
      if (torch != null) 'torch': torch ? 1 : 0,
      for (final p in cap.palms)
        if (p.quality.isNotEmpty) p.hand.name: ziroPalmQuality(p)..remove('hand'),
    };

/// Crops of the one palm shown, per check (the enclave's `check_crops`; its shop calibration
/// and the own-phone bar were both measured with this many).
const kZiroCheckCrops = 2;

/// Crops of each hand at set-up and rescan (the enclave's `enrol_crops_per_hand`).
const kZiroEnrolCrops = 6;

/// A merchant phone's registration. Phones: secure storage. Web: IndexedDB next to the
/// browser's device key (the web's secure storage is wiped when the tab closes).
class ZiroDeviceRecord {
  const ZiroDeviceRecord(this.deviceId, this.credential, this.expiresMs, {this.merchantId});
  final String deviceId;
  final String credential;
  final int expiresMs;

  /// Which business this till belongs to (null for records saved before it was kept).
  final String? merchantId;
  bool get fresh => DateTime.now().millisecondsSinceEpoch < expiresMs - 86400000;

  String toJson() => jsonEncode({'device_id': deviceId, 'credential': credential, 'expires_ms': expiresMs, 'merchant_id': merchantId});

  static ZiroDeviceRecord? fromJson(String? s) {
    if (s == null || s.isEmpty) return null;
    try {
      final m = jsonDecode(s) as Map<String, dynamic>;
      final id = m['device_id'] as String?, cred = m['credential'] as String?;
      final exp = (m['expires_ms'] as num?)?.toInt();
      if (id == null || cred == null || exp == null) return null;
      return ZiroDeviceRecord(id, cred, exp, merchantId: m['merchant_id'] as String?);
    } catch (_) {
      return null;
    }
  }
}

class ZiroService {
  /// Built from what it uses, not from the whole Zend app, so the Ziro merchant app
  /// (`main_ziro.dart`) can run it without the Zend app's state. The Zend app builds one with
  /// `ziroServiceFor(model)` (`ziro_service_for_model.dart`).
  ZiroService({required ApiClient apiClient, required SuiZkLoginService zkLogin})
    : _apiClient = apiClient,
      _zkLogin = zkLogin,
      api = ZiroApi(apiClient),
      vision = ZiroVision();

  final ApiClient _apiClient;
  final SuiZkLoginService _zkLogin;
  final ZiroApi api;
  final ZiroVision vision;
  final _storage = const FlutterSecureStorage();
  final _http = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 8),
      // A scan with its flash clip is about 1.5 MB. Without a send timeout a stalled upload
      // never fails (receiveTimeout only starts once the body is sent) and the till spins.
      sendTimeout: const Duration(seconds: 30),
      receiveTimeout: const Duration(seconds: 15),
      contentType: 'application/json',
      validateStatus: (_) => true,
    ),
  );
  ZiroConfig? _config;
  ZiroTrust? _trust;

  Future<ZiroConfig> config({bool refresh = false}) async {
    if (_config != null && !refresh) return _config!;
    final c = await api.config();
    _config = c;
    _trust = c.enabled ? ZiroTrust.from(c) : null;
    return c;
  }

  ZiroConfig? get cachedConfig => _config;

  Future<ZiroTrust> trust() async {
    await config();
    final t = _trust;
    if (t == null) throw const ZiroException("ZendID isn't available right now");
    return t;
  }

  ZiroChainReader _reader(ZiroTrust t) => ZiroChainReader(t);

  // ===================== merchant device =====================

  Future<ZiroDeviceRecord?> savedDevice() async {
    final saved = kIsWeb ? await vision.webDeviceRecordRead(_kAlias) : await _storage.read(key: _kRecord);
    final rec = ZiroDeviceRecord.fromJson(saved);
    if (rec != null || kIsWeb) return rec;
    // Phones set up before the single record: the three separate keys.
    final id = await _storage.read(key: _kDeviceId);
    final cred = await _storage.read(key: _kCredential);
    final exp = int.tryParse(await _storage.read(key: _kCredentialExpiry) ?? '');
    if (id == null || cred == null || exp == null) return null;
    return ZiroDeviceRecord(id, cred, exp);
  }

  /// Makes the hardware key, has the enclave check it, and stores the credential.
  /// [replaces]: this device's previous registration (expired, or from before a reset); core
  /// removes it so setting up again doesn't use up another slot.
  Future<ZiroDeviceRecord> registerThisPhone({required String merchantId, String? replaces}) async {
    final challenge = zB64(await api.deviceChallenge());
    final key = await vision.deviceKeyCreate(alias: _kAlias, challenge: challenge);
    final reg = {
      ...key.toRegisterJson(),
      'challenge': zToB64(challenge),
      'replaces_device_id': ?replaces,
    };
    final r = await api.registerDevice(reg);
    final rec = ZiroDeviceRecord(
      r['device_id'] as String,
      r['device_credential'] as String,
      int.tryParse('${r['expires_ms']}') ?? 0,
      merchantId: merchantId,
    );
    if (kIsWeb) {
      await vision.webDeviceRecordWrite(_kAlias, rec.toJson());
    } else {
      await _storage.write(key: _kRecord, value: rec.toJson());
      await _storage.delete(key: _kDeviceId);
      await _storage.delete(key: _kCredential);
      await _storage.delete(key: _kCredentialExpiry);
    }
    return rec;
  }

  Future<void> forgetThisPhone() async {
    await vision.webDeviceRecordDelete(_kAlias);
    await _storage.delete(key: _kRecord);
    await _storage.delete(key: _kDeviceId);
    await _storage.delete(key: _kCredential);
    await _storage.delete(key: _kCredentialExpiry);
  }

  // ===================== enclave =====================

  /// The enclave must be the one the on-chain Registry lists, read directly
  /// from the chain (not through core).
  Future<void> verifyEnclave(ZiroEnclaveRef e) async => _reader(await trust()).verifyEnclave(e);

  Future<Map<String, dynamic>> _post(String url, Map<String, dynamic> body) async {
    final Response<dynamic> r;
    try {
      r = await _http.post<dynamic>(url, data: jsonEncode(body));
    } on DioException {
      throw const ZiroException(ZiroCopy.failed);
    }
    final data = r.data is Map ? Map<String, dynamic>.from(r.data as Map) : <String, dynamic>{};
    final status = r.statusCode ?? 0;
    if (status >= 200 && status < 300) return data;
    final msg = data['message'] as String?;
    final code = data['error'] as String?;
    // The app's words win for these: the enclave's copy only changes with a new image.
    final own = switch (code) {
      'PAUSED' => ZiroCopy.paused,
      'NOT_READY' => ZiroCopy.notReady,
      'SCAN_UNCLEAR' => ZiroCopy.scanUnclear,
      _ => null,
    };
    throw ZiroException(
      own ?? (status < 500 && msg != null && msg.isNotEmpty ? msg : ZiroCopy.failed),
      code: code,
    );
  }

  /// HPKE-seals [payload] to the enclave and signs the envelope with the device key.
  Future<Map<String, dynamic>> _envelope(
    ZiroEnclaveRef e,
    ZiroDeviceRecord device,
    String op,
    String? challengeId,
    Map<String, dynamic> payload,
  ) async {
    final pt = zUtf8(jsonEncode(payload));
    final sealed = await Hpke().seal(
      recipientPublicKey: zB64(e.x25519Pk),
      info: zUtf8(kZiroHpkeInfo),
      aad: ziroAad(op, challengeId),
      plaintext: pt,
    );
    zWipe(pt);
    final digest = await ziroDeviceDigest(op, challengeId, sealed.enc, sealed.ciphertext);
    final sig = await vision.deviceKeySign(alias: _kAlias, data: digest);
    return _post('${e.url}/v1/$op', {
      'device_id': device.deviceId,
      'device_credential': device.credential,
      'challenge_id': challengeId,
      'enc': zToB64(sealed.enc),
      'ciphertext': zToB64(sealed.ciphertext),
      'device_sig': zToB64(sig),
    });
  }

  /// Asks the charge's enclave for the colour challenge and checks its signature.
  Future<ZiroChallenge> challenge(ZiroCharge charge, ZiroDeviceRecord device, String merchantAddress) async {
    final e = charge.enclave;
    await verifyEnclave(e);
    final payload = {
      'charge_id': charge.chargeId,
      'merchant_address': merchantAddress,
      'amount_base': '${charge.amountBase}',
      'claimed_user_id': ?charge.claimedUserId,
    };
    final r = ZiroChallenge(await _envelope(e, device, 'challenge', null, payload));
    final msg = await ziroChallengeMessage(r.challengeId, zB64(r.nonceB64), zUtf8(jsonEncode(payload)));
    final ok = await ziroEd25519Verify(publicKey: zB64(e.ed25519Pk), message: msg, signature: zB64(r.enclaveSig));
    if (!ok) throw const ZiroSafetyStop('challenge signature');
    return r;
  }

  /// The till's proof that the phone and app are genuine, for one scan. An Android till only has
  /// one to give once the enclave has the Play keys; before that every scan asks for the PIN
  /// anyway, and asking Play without them failed the scan (no cloud project in the app). When core
  /// doesn't say (an older core), it tries Play and goes without if that can't be had.
  Future<IntegrityResult> _tillIntegrity(Uint8List hash) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return vision.integrityToken(requestHash: hash);
    final wanted = _config?.raw['android_play_integrity'];
    if (wanted == false) return const IntegrityResult();
    if (wanted == true) return vision.integrityToken(requestHash: hash);
    try {
      return await vision.integrityToken(requestHash: hash);
    } on PlatformException {
      return const IntegrityResult();
    }
  }

  /// Sends the capture for matching. Integrity is over sha256(challenge_id || nonce).
  /// The palm's crops go, sealed, to the enclave, whose own model reads them and searches
  /// everyone enrolled; the phone's own palm details aren't sent.
  Future<ZiroScanResult> scan(ZiroCharge charge, ZiroDeviceRecord device, ZiroChallenge ch, CapturedEvent cap, {Map<String, Object>? diag}) async {
    final crops = [for (final p in cap.palms) ...p.crops].take(kZiroCheckCrops).toList();
    if (crops.isEmpty) throw const ZiroException(ZiroCopy.failed);
    final hash = await ziroRequestHash(ch.challengeId, zB64(ch.nonceB64));
    final integrity = await _tillIntegrity(hash);
    final payload = {
      'model_version': kZiroOwnModel,
      'crops': crops,
      'integrity': integrity.toScanJson(),
      'diag': ?diag,
    };
    final r = await _envelope(charge.enclave, device, 'scan', ch.challengeId, payload);
    return _checked(ZiroScanResult.fromJson(r), charge);
  }

  Future<ZiroScanResult> pin(ZiroCharge charge, ZiroDeviceRecord device, ZiroChallenge ch, String scanId, String pin) async {
    final r = await _envelope(charge.enclave, device, 'pin', ch.challengeId, {'scan_id': scanId, 'pin': pin});
    return _checked(ZiroScanResult.fromJson(r), charge);
  }

  /// An approval must be signed by the charge's enclave over exactly this charge's amount.
  Future<ZiroScanResult> _checked(ZiroScanResult r, ZiroCharge charge) async {
    if (r is! ZiroApproved) return r;
    final a = r.approval;
    if (a.chargeId != charge.chargeId || a.amountBase != charge.amountBase || a.enclavePk != charge.enclave.ed25519Pk) {
      throw const ZiroSafetyStop('approval does not match the charge');
    }
    final msg = ziroPayMessage(
      allowanceId: a.allowanceId,
      accountId: a.accountId,
      merchant: a.merchantAddress,
      amount: a.amountBase,
      fee: a.feeBase,
      seq: a.seq,
      expiresMs: a.expiresMs,
      pinUsed: a.pinUsed,
    );
    final ok = await ziroEd25519Verify(publicKey: zB64(a.enclavePk), message: msg, signature: zB64(a.signature));
    if (!ok) throw const ZiroSafetyStop('approval signature');
    return r;
  }

  // ===================== own phone =====================

  Future<ZiroDeviceRecord?> savedSelfDevice() async {
    final saved = kIsWeb ? await vision.webDeviceRecordRead(_kSelfAlias) : await _storage.read(key: _kSelfRecord);
    return ZiroDeviceRecord.fromJson(saved);
  }

  /// Makes this phone's own hardware key and registers it to the signed-in person.
  Future<ZiroDeviceRecord> registerSelfPhone({String? replaces}) async {
    final challenge = zB64(await api.selfDeviceChallenge());
    final key = await vision.deviceKeyCreate(alias: _kSelfAlias, challenge: challenge);
    final reg = {...key.toRegisterJson(), 'challenge': zToB64(challenge), 'replaces_device_id': ?replaces};
    final r = await api.registerSelfDevice(reg);
    final rec = ZiroDeviceRecord(r['device_id'] as String, r['self_credential'] as String, int.tryParse('${r['expires_ms']}') ?? 0);
    if (kIsWeb) {
      await vision.webDeviceRecordWrite(_kSelfAlias, rec.toJson());
    } else {
      await _storage.write(key: _kSelfRecord, value: rec.toJson());
    }
    return rec;
  }

  /// A registered phone that's still good, setting one up (or again) when needed.
  Future<ZiroDeviceRecord> selfPhone() async {
    final saved = await savedSelfDevice();
    if (saved != null && saved.fresh) return saved;
    return registerSelfPhone(replaces: saved?.deviceId);
  }

  Future<void> forgetSelfPhone() async {
    await vision.webDeviceRecordDelete(_kSelfAlias);
    await _storage.delete(key: _kSelfRecord);
  }

  /// `sha256("zend-ziro-self-v1" || op || 0x00 || nonce)`: what an own-phone request is tied to.
  static Future<Uint8List> selfRequestHash(String op, String nonce) =>
      zSha256(zCat([zUtf8('zend-ziro-self-v1'), zUtf8(op), [0], zUtf8(nonce)]));

  Future<Map<String, dynamic>> _selfEnvelope(
    ZiroSelfStart start,
    ZiroDeviceRecord device,
    String op,
    String bind,
    Map<String, dynamic> payload, {
    String? scanId,
  }) async {
    final e = start.enclave;
    final pt = zUtf8(jsonEncode(payload));
    final sealed = await Hpke().seal(
      recipientPublicKey: zB64(e.x25519Pk),
      info: zUtf8(kZiroHpkeInfo),
      aad: ziroAad(op, bind),
      plaintext: pt,
    );
    zWipe(pt);
    final digest = await ziroDeviceDigest(op, bind, sealed.enc, sealed.ciphertext);
    final sig = await vision.deviceKeySign(alias: _kSelfAlias, data: digest);
    return _post('${e.url}/v1/$op', {
      'ticket': start.ticket,
      'device_id': device.deviceId,
      'self_credential': device.credential,
      'scan_id': ?scanId,
      'enc': zToB64(sealed.enc),
      'ciphertext': zToB64(sealed.ciphertext),
      'device_sig': zToB64(sig),
    });
  }

  /// One palm, checked 1:1 against the signed-in person by the enclave's own model.
  Future<ZiroScanResult> selfCheck(ZiroSelfStart start, ZiroDeviceRecord device, CapturedEvent cap, {Map<String, Object>? diag}) async {
    await verifyEnclave(start.enclave);
    final crops = [for (final p in cap.palms) ...p.crops];
    if (crops.isEmpty) throw const ZiroException(ZiroCopy.failed);
    Map<String, Object?>? integrity;
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS) {
      final hash = await selfRequestHash('self/check', start.nonce);
      final i = await vision.integrityToken(requestHash: hash, alias: _kSelfAlias);
      integrity = {'assertion': i.assertion, 'client_data_hash': i.clientDataHash};
    }
    final r = await _selfEnvelope(start, device, 'self/check', start.nonce, {
      'model_version': kZiroOwnModel,
      'crops': crops,
      'integrity': integrity,
      'diag': ?diag,
    });
    return _checkedSelf(ZiroScanResult.fromJson(r), start);
  }

  Future<ZiroScanResult> selfPin(ZiroSelfStart start, ZiroDeviceRecord device, String scanId, String pin) async {
    final r = await _selfEnvelope(start, device, 'self/pin', scanId, {'pin': pin}, scanId: scanId);
    return _checkedSelf(ZiroScanResult.fromJson(r), start);
  }

  /// The approval must be from this charge's enclave, for exactly this charge and amount.
  Future<ZiroScanResult> _checkedSelf(ZiroScanResult r, ZiroSelfStart start) async {
    if (r is! ZiroApproved) return r;
    final a = r.approval;
    if (a.chargeId != start.chargeId || a.amountBase != start.amountBase || a.enclavePk != start.enclave.ed25519Pk) {
      throw const ZiroSafetyStop('approval does not match the charge');
    }
    final msg = ziroPayMessage(
      allowanceId: a.allowanceId,
      accountId: a.accountId,
      merchant: a.merchantAddress,
      amount: a.amountBase,
      fee: a.feeBase,
      seq: a.seq,
      expiresMs: a.expiresMs,
      pinUsed: a.pinUsed,
    );
    final ok = await ziroEd25519Verify(publicKey: zB64(a.enclavePk), message: msg, signature: zB64(a.signature));
    if (!ok) throw const ZiroSafetyStop('approval signature');
    return r;
  }

  // ===================== customer =====================

  Future<String> myAddress() async =>
      normaliseSuiAddress((await _apiClient.zlinkGet('/me'))['address'] as String);

  Future<ZiroTxExpectation> expectation() async {
    final t = await trust();
    return ZiroTxExpectation(
      sender: await myAddress(),
      packageId: t.packageId,
      registryId: t.registryId,
      relayer: t.relayer,
      coinType: t.coinType,
    );
  }

  /// Seals an enrollment (or record update) to the enclave and checks its receipt.
  Future<ZiroReceipt> sendRecord(ZiroEnrollStart start, Map<String, dynamic> record, {bool update = false}) async {
    final e = start.enclave;
    await verifyEnclave(e);
    final op = update ? 'records/update' : 'enroll';
    final pt = zUtf8(jsonEncode(record));
    final sealed = await Hpke().seal(
      recipientPublicKey: zB64(e.x25519Pk),
      info: zUtf8(kZiroHpkeInfo),
      aad: ziroAad(op, null),
      plaintext: pt,
    );
    zWipe(pt);
    final Map<String, dynamic> r;
    try {
      r = await _post('${e.url}/v1/$op', {
        'ticket': start.ticket,
        'enc': zToB64(sealed.enc),
        'ciphertext': zToB64(sealed.ciphertext),
      });
    } on ZiroException catch (x) {
      if (x.code == 'DUPLICATE_PALM') throw ZiroException(ZiroCopy.duplicatePalm, code: x.code);
      rethrow;
    }
    final receipt = ZiroReceipt(r);
    // The commitment the chain will hold is the hash of exactly what we sent.
    final commitment = await zSha256(sealed.ciphertext);
    if (receipt.commitmentHex != zHex(commitment) || receipt.enclavePk != e.ed25519Pk) {
      throw const ZiroSafetyStop('receipt commitment');
    }
    final ok = await ziroEd25519Verify(
      publicKey: zB64(receipt.enclavePk),
      message: ziroReceiptMessage(zUuidBytes(receipt.recordId), commitment),
      signature: zB64(receipt.receiptSig),
    );
    if (!ok) throw const ZiroSafetyStop('receipt signature');
    return receipt;
  }

  /// Checks [tx] with [verify] (throws on anything unexpected), signs with
  /// zkLogin and submits it.
  Future<ZiroCustomerStatus?> signAndSubmit(
    ZiroSponsoredTx tx,
    String purpose,
    void Function(String txB64) verify,
  ) async {
    try {
      verify(tx.transactionDataBcs);
    } on SuiTransactionVerificationException {
      throw const ZiroSafetyStop('transaction shape');
    } on Exception {
      throw const ZiroSafetyStop('transaction decode');
    }
    final sig = await _zkLogin.signPreparedTransaction(transactionDataBcsBase64: tx.transactionDataBcs);
    final (_, status) = await api.submitTx(tx: tx, purpose: purpose, userSignature: sig);
    return status;
  }

  /// Refund from the merchant's own balance: a plain gasless send to the customer.
  Future<void> refund(String paymentId, {BigInt? amountBase}) async {
    final p = await api.refundPrepare(paymentId, amountBase: amountBase);
    final tx = p['transaction_data_bcs'] as String;
    final summary = Map<String, dynamic>.from(p['summary'] as Map);
    try {
      verifyGaslessUsdcTransfer(
        transactionDataBcsBase64: tx,
        expectation: SuiTransferExpectation(
          amountBaseUnits: BigInt.parse('${summary['amount_base']}'),
          senderAddress: await myAddress(),
          expectedRecipient: summary['to'] as String,
        ),
      );
    } on Exception {
      throw const ZiroSafetyStop('refund shape');
    }
    final sig = await _zkLogin.signPreparedTransaction(transactionDataBcsBase64: tx);
    await api.refundSubmit(paymentId, transactionDataBcs: tx, userSignature: sig);
  }
}

/// Bytes for a record field the enclave expects as base64.
String ziroB64(Uint8List b) => base64.encode(b);

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';

import 'api_client.dart';
import 'payment_rail_models.dart' show PaymentNetwork, PaymentRail;
import 'sui_oauth_provider.dart' show SuiOAuthException, SuiOAuthPrompt;
import 'sui_salt_custody_service.dart';
import 'sui_salt_shares.dart';
import 'sui_signing_service.dart';
import 'unlock_service.dart' show UnlockService;
import 'oauth_redirect_store.dart';
import 'sui_zklogin_models.dart';

/// Obtains a nonce-bearing OpenID Connect ID token.
///
/// zkLogin requires the `nonce` to be embedded in the ID token, which rules out
/// the default `google_sign_in` flow: that plugin does not let callers set a
/// nonce. An implementation must run an OpenID Connect flow with
/// `response_type=id_token`, `scope=openid`, and the supplied nonce.
abstract interface class SuiOAuthProvider {
  /// Returns a raw ID token whose `nonce` claim equals [nonce].
  ///
  /// Requests identity scopes only. Drive access is obtained separately by
  /// [authorizeDriveAppdata], so that a Drive-side misconfiguration degrades
  /// wallet recovery rather than blocking all authentication. `accessToken` on the
  /// result is therefore normally null on this path.
  ///
  /// [prompt] controls how much user interaction is requested; see
  /// `SuiOAuthPrompt`. Implementations that cannot vary it may ignore it.
  Future<SuiOAuthTokens> signInForIdToken({
    required String nonce,
    SuiOAuthPrompt prompt,
  });

  /// Requests `drive.appdata` for the account identified by [currentIdToken].
  ///
  /// Called at the moment Drive is actually needed — provisioning or recovering
  /// salt shares — so the consent prompt carries obvious context.
  ///
  /// Returns null when the user declines, which is a normal outcome that callers
  /// must handle by falling back to non-Drive custody. Implementations must
  /// guarantee the grant belongs to the same Google account as [currentIdToken]:
  /// share B written into the wrong person's Drive fails silently now and
  /// unrecoverably later.
  Future<SuiOAuthTokens?> authorizeDriveAppdata({
    required String currentIdToken,
  });
}

/// A provider that can also run sign-in as a full-page redirect.
///
/// Used by the installed web app, where a popup cannot hand the token back
/// (see `oauth_redirect_store.dart`). The page unloads between the two calls,
/// so the caller keeps `state` and the nonce and passes them back.
abstract interface class SuiOAuthRedirectProvider {
  /// The Google URL to send the window to, and the CSRF state it carries.
  ({String url, String state}) redirectSignInRequest({required String nonce});

  /// Checks [callback] against [state] and [nonce] and returns its tokens.
  SuiOAuthTokens tokensFromRedirect({
    required String callback,
    required String state,
    required String nonce,
  });
}

/// Credentials from one OAuth grant.
class SuiOAuthTokens {
  const SuiOAuthTokens({required this.idToken, this.accessToken});

  /// Nonce-bound OpenID Connect ID token. Proves identity to the backend.
  final String idToken;

  /// Google API access token, present only when the flow requested a scope that
  /// needs one. Short-lived and never refreshed: it is used immediately for Drive
  /// during sign-in, provisioning, or recovery, then dropped.
  final String? accessToken;

  /// Never log this: both fields are live credentials.
  @override
  String toString() => 'SuiOAuthTokens(<redacted>)';
}

/// In-memory session state. Deliberately not persisted: the ephemeral private
/// key and proof together authorize transactions, so they live only for the
/// lifetime of the process.
class _ActiveSession {
  _ActiveSession({
    required this.sessionId,
    required this.keyPair,
    required this.jwtRandomness,
    required this.idToken,
    required this.maxEpoch,
    required this.expiresAt,
    required this.saltSharesProvisioned,
    this.accessToken,
  });

  final String sessionId;
  final SuiEphemeralKeyPair keyPair;
  final String jwtRandomness;
  final String idToken;

  /// Whether this account's salt has actually been split into shares, as reported
  /// by the backend when the session was established.
  ///
  /// Required rather than defaulted so every construction site has to state it.
  /// The alternative — inferring "sharded" from the fact that a custody service is
  /// configured — is what caused every transfer to call salt share release against
  /// accounts whose salt was never split, and fail.
  ///
  /// Mutable because `provisionSaltShares()` flips custody mid-session: leaving it
  /// stale would skip the reconstruction that has just become mandatory.
  bool saltSharesProvisioned;

  /// Google API access token used to reach the Drive `appdata` folder holding
  /// share B.
  ///
  /// Normally null immediately after sign-in, because sign-in requests identity
  /// scopes only. Populated by `ensureDriveAccess()` when a Drive-backed operation
  /// actually needs it, then cached here so one provisioning or recovery sequence
  /// prompts at most once.
  ///
  /// Short-lived and never refreshed, so it is only good for the window after the
  /// grant. Verified to belong to the same Google account as [idToken] before being
  /// set — see `SuiOAuthProvider.authorizeDriveAppdata`.
  String? accessToken;
  final int maxEpoch;
  final DateTime expiresAt;

  /// Cached proof, fetched lazily and reused for every transfer in the session.
  Map<String, dynamic>? proof;

  /// Offline payments (R21.0): everything in this session's zkLogin signature
  /// before the per-transaction part. A zkLogin signature is
  /// `prefix || 0x00-flagged ed25519 sig (64) || public key (32)`, and the
  /// prefix (proof, address seed, max epoch) is the same for every signature
  /// in the session. Not secret: it's in every signature on the network.
  Uint8List? offlinePrefix;

  bool get isExpired => DateTime.now().isAfter(expiresAt);

  void dispose() {
    keyPair.zeroize();
    proof = null;
    offlinePrefix = null;
  }
}

/// A zkLogin session minted before the user taps "Continue with Google".
///
/// Holds live ephemeral key material, so it must be either passed to
/// [SuiZkLoginService.completePublicSignIn] — which takes ownership — or
/// disposed. Dropping it on the floor leaks a private key into memory for the
/// lifetime of the isolate.
class PreparedZkLoginSignIn {
  PreparedZkLoginSignIn._({
    required this.keyPair,
    required this.randomness,
    required this.init,
  });

  final SuiEphemeralKeyPair keyPair;
  final String randomness;
  final SuiZkLoginSessionInit init;

  /// Margin against the session expiring part-way through the OAuth round-trip.
  /// A user can sit on the sign-in screen for a while, and a nonce that lapses
  /// between the tap and the callback fails at the very end of the flow, which
  /// is the most confusing place for it to happen.
  static const _expiryMargin = Duration(minutes: 2);

  /// False once the session is too close to expiry to be worth starting with.
  /// Callers should re-prepare rather than proceed.
  bool get isUsable => DateTime.now().toUtc().isBefore(
    init.expiresAt.toUtc().subtract(_expiryMargin),
  );

  /// Zeroizes the key material. Safe to call more than once.
  void dispose() => keyPair.zeroize();
}

/// Orchestrates the Sui zkLogin session lifecycle.
///
/// Ordering is dictated by the protocol: the session (and therefore the nonce)
/// must exist before the OAuth redirect, because the nonce is what binds the
/// resulting ID token to this specific ephemeral key and epoch window.
class SuiZkLoginService {
  SuiZkLoginService({
    required ApiClient apiClient,
    required SuiOAuthProvider oauthProvider,
    SuiSigningService signingService = const SuiSigningService(),
    SuiSaltCustodyService? saltCustody,
  }) : _api = apiClient,
       _oauth = oauthProvider,
       _signing = signingService,
       _custody = saltCustody;

  final ApiClient _api;
  final SuiOAuthProvider _oauth;
  final SuiSigningService _signing;

  /// Sharded salt custody. Optional so this service still works on the
  /// whole-salt strategies, where the backend supplies the salt itself.
  final SuiSaltCustodyService? _custody;

  _ActiveSession? _session;

  /// In-flight proof request, shared so a send and a [warmProof] cannot both ask
  /// the prover at once. Shinami caps proofs at two per address per minute, so a
  /// duplicate request is not merely wasteful — it can be rejected.
  Future<Map<String, dynamic>>? _proofRequest;

  /// True when a usable session is held, so the UI can skip re-authentication.
  bool get hasActiveSession => _session != null && !_session!.isExpired;

  /// Establishes a Sui identity and an active signing session.
  ///
  /// Steps, in the only order the protocol permits:
  ///   1. generate an ephemeral key pair and randomness locally
  ///   2. register the session so the backend derives nonce and maxEpoch
  ///   3. complete OAuth with that nonce
  ///   4. redeem the ID token for the linked Sui address
  Future<SuiZkLoginIdentity> signIn() async {
    final keyPair = await _signing.generateEphemeralKeyPair();
    final randomness = _generateRandomness();

    try {
      final init = await _api.createSuiZkLoginSession(
        extendedEphemeralPublicKey: keyPair.extendedPublicKeyBase64,
        jwtRandomness: randomness,
      );

      final tokens = await _oauth.signInForIdToken(nonce: init.nonce);

      final identity = await _api.redeemSuiZkLoginSession(
        sessionId: init.sessionId,
        idToken: tokens.idToken,
      );

      _replaceSession(
        _ActiveSession(
          sessionId: init.sessionId,
          keyPair: keyPair,
          jwtRandomness: randomness,
          idToken: tokens.idToken,
          accessToken: tokens.accessToken,
          maxEpoch: init.maxEpoch,
          expiresAt: init.expiresAt,
          saltSharesProvisioned: identity.saltSharesProvisioned,
        ),
      );
      return identity;
    } catch (error) {
      // Never leave a live ephemeral key behind on a failed sign-in.
      keyPair.zeroize();
      rethrow;
    }
  }

  /// Signs in with Google, creating the Zend account if it does not exist.
  ///
  /// This is the replacement for the OTP flow, not an addition to it: it needs no
  /// existing Zend session and returns one. The ordering is the same as [signIn]
  /// and is forced by the protocol — the nonce must exist before the OAuth
  /// redirect, because it is what binds the ID token to this ephemeral key.
  ///
  /// The caller is responsible for persisting
  /// [SuiZkLoginPublicSignIn.sessionToken]; this service deliberately holds no
  /// storage handle, so it cannot leave a credential behind on disk.
  Future<SuiZkLoginPublicSignIn> signInPublic() async {
    final prepared = await preparePublicSignIn();
    return completePublicSignIn(prepared);
  }

  /// Mints the session and nonce, stopping short of the OAuth round-trip.
  ///
  /// Split out for a browser constraint rather than a protocol one, and the two
  /// requirements are in direct conflict on web:
  ///
  ///   * The protocol needs the nonce to exist *before* the OAuth request,
  ///     because it binds the ID token to this ephemeral key and epoch window.
  ///   * Browsers only permit `window.open` while the user gesture that
  ///     triggered it is still active, and `flutter_web_auth_2` opens a popup
  ///     on web.
  ///
  /// Minting the nonce is a network round-trip, and transient activation does
  /// not survive one. Doing both inside the tap handler therefore means the
  /// popup opens with no activation left, which browsers treat very differently:
  /// Chrome on Android opens a tab and allows it, Chrome on desktop blocks it,
  /// and Safari blocks it without settling the future at all — which is why
  /// sign-in appeared to work on exactly one platform and hang on Safari.
  ///
  /// Calling this ahead of the tap leaves the handler with nothing to await
  /// before opening the window.
  ///
  /// The caller owns the result and must pass it to [completePublicSignIn] or
  /// call [PreparedZkLoginSignIn.dispose] on it; it holds live key material.
  Future<PreparedZkLoginSignIn> preparePublicSignIn() async {
    final keyPair = await _signing.generateEphemeralKeyPair();
    final randomness = _generateRandomness();
    try {
      final init = await _api.createPublicSuiZkLoginSession(
        extendedEphemeralPublicKey: keyPair.extendedPublicKeyBase64,
        jwtRandomness: randomness,
      );
      return PreparedZkLoginSignIn._(
        keyPair: keyPair,
        randomness: randomness,
        init: init,
      );
    } catch (_) {
      keyPair.zeroize();
      rethrow;
    }
  }

  /// Runs the OAuth round-trip against an already-minted session.
  ///
  /// Must be reached from a tap handler without an intervening `await`, or the
  /// popup loses its user activation — see [preparePublicSignIn].
  Future<SuiZkLoginPublicSignIn> completePublicSignIn(
    PreparedZkLoginSignIn prepared,
  ) async {
    try {
      final tokens = await _oauth.signInForIdToken(nonce: prepared.init.nonce);
      return await _finishPublicSignIn(prepared, tokens);
    } catch (error) {
      prepared.dispose();
      rethrow;
    }
  }

  // ── Full-page redirect (installed web app) ───────────────────────────────

  /// The provider's redirect half. Only the Google provider has one.
  SuiOAuthRedirectProvider get _redirectOAuth {
    final oauth = _oauth;
    if (oauth is SuiOAuthRedirectProvider) {
      return oauth as SuiOAuthRedirectProvider;
    }
    throw StateError('This sign-in provider cannot redirect');
  }

  /// Parks [prepared] and sends the window to Google. Web, installed app only.
  ///
  /// Takes ownership of [prepared]: its in-memory key is zeroed here, and the
  /// parked copy is what [resumeRedirectedPublicSignIn] reads back. The page
  /// starts unloading when this returns, so callers should show progress and
  /// do nothing else.
  Future<void> redirectPublicSignIn(PreparedZkLoginSignIn prepared) async {
    try {
      final oauth = _redirectOAuth;
      final init = prepared.init;
      final request = oauth.redirectSignInRequest(nonce: init.nonce);
      OAuthRedirectStore.park(
        jsonEncode({
          'v': 1,
          'seed': base64.encode(prepared.keyPair.seed),
          'public_key': base64.encode(prepared.keyPair.publicKey),
          'randomness': prepared.randomness,
          'state': request.state,
          'session_id': init.sessionId,
          'network': init.network,
          'nonce': init.nonce,
          'max_epoch': init.maxEpoch,
          'expires_at': init.expiresAt.toUtc().toIso8601String(),
        }),
      );
      OAuthRedirectStore.navigate(request.url);
    } finally {
      // base64.encode copied the seed, so the live bytes can go now.
      prepared.dispose();
    }
  }

  /// Finishes a sign-in that went to Google by full-page redirect.
  ///
  /// [returned] comes from `OAuthRedirectStore.take`, which has already
  /// deleted it from storage. Runs the same checks as the popup path: state,
  /// nonce, and the session's expiry.
  Future<SuiZkLoginPublicSignIn> resumeRedirectedPublicSignIn(
    OAuthRedirectReturn returned,
  ) async {
    final oauth = _redirectOAuth;
    final Map<String, dynamic> parked;
    try {
      parked = jsonDecode(returned.pending) as Map<String, dynamic>;
      if (parked['v'] != 1) throw const FormatException('version');
    } on Object {
      throw const SuiOAuthException('Sign-in could not be resumed. Try again.');
    }
    final prepared = PreparedZkLoginSignIn._(
      keyPair: SuiEphemeralKeyPair(
        seed: base64.decode(parked['seed'] as String),
        publicKey: base64.decode(parked['public_key'] as String),
      ),
      randomness: parked['randomness'] as String,
      init: SuiZkLoginSessionInit(
        sessionId: parked['session_id'] as String,
        network: parked['network'] as String,
        nonce: parked['nonce'] as String,
        maxEpoch: (parked['max_epoch'] as num).toInt(),
        expiresAt: DateTime.parse(parked['expires_at'] as String),
      ),
    );
    try {
      if (!DateTime.now().toUtc().isBefore(prepared.init.expiresAt.toUtc())) {
        throw const SuiOAuthException('Sign-in took too long. Try again.');
      }
      final tokens = oauth.tokensFromRedirect(
        callback: returned.callback,
        state: parked['state'] as String,
        nonce: prepared.init.nonce,
      );
      return await _finishPublicSignIn(prepared, tokens);
    } catch (error) {
      prepared.dispose();
      rethrow;
    }
  }

  /// Redeems [tokens] for a Zend session and keeps [prepared] as the signing
  /// session. Ownership of the key pair transfers on success.
  Future<SuiZkLoginPublicSignIn> _finishPublicSignIn(
    PreparedZkLoginSignIn prepared,
    SuiOAuthTokens tokens,
  ) async {
    final init = prepared.init;
    final result = await _api.publicSuiZkLoginSignIn(
      sessionId: init.sessionId,
      idToken: tokens.idToken,
    );

    // Retain the signing session so the first transfer after sign-in does not
    // need another OAuth round-trip. Ownership of the key pair transfers here,
    // which is why it is not zeroized on the success path.
    _replaceSession(
      _ActiveSession(
        sessionId: init.sessionId,
        keyPair: prepared.keyPair,
        jwtRandomness: prepared.randomness,
        idToken: tokens.idToken,
        accessToken: tokens.accessToken,
        maxEpoch: init.maxEpoch,
        expiresAt: init.expiresAt,
        saltSharesProvisioned: result.identity.saltSharesProvisioned,
      ),
    );
    return result;
  }

  /// The session's zero-knowledge proof, fetched once and reused.
  ///
  /// Proof generation is the single most expensive step in a Sui send — measured at
  /// roughly six seconds against Shinami's prover — and it dominated the end-to-end
  /// time of the first transfer in a session while contributing nothing to the
  /// remainder. It depends only on the session (ephemeral key, epoch window, salt),
  /// never on the transaction, so it can be fetched at any point after sign-in.
  ///
  /// Concurrent callers share one in-flight request via [_proofRequest]. Without
  /// that, a send racing the [warmProof] pre-fetch would issue a second proof
  /// request and hit Shinami's limit of two proofs per address per minute.
  Future<Map<String, dynamic>> _proofFor(_ActiveSession session) {
    final cached = session.proof;
    if (cached != null) return Future.value(cached);

    return _proofRequest ??= () async {
      try {
        // Under sharded custody the backend cannot rebuild the salt, so it is
        // reconstructed here and supplied with the proof request. Only needed when a
        // proof is actually being fetched, so at most once per sign-in.
        final fetched = (await _api.requestSuiZkLoginProof(
          sessionId: session.sessionId,
          idToken: session.idToken,
          extendedEphemeralPublicKey: session.keyPair.extendedPublicKeyBase64,
          jwtRandomness: session.jwtRandomness,
          salt: await _reconstructSaltIfSharded(session),
        )).payload;
        session.proof = fetched;
        return fetched;
      } finally {
        // Cleared on failure too, so a transient prover error does not poison every
        // later send with the same rejected future.
        _proofRequest = null;
      }
    }();
  }

  /// Fetches the session proof ahead of the first transfer.
  ///
  /// Call after sign-in. This moves roughly six seconds of prover time off the send
  /// path, so the user waits for it while reading the home screen instead of after
  /// tapping send.
  ///
  /// Deliberately swallows errors: a failed pre-warm must never block sign-in or
  /// surface an error for something the user did not ask for. The send path fetches
  /// the proof itself if this did not succeed, so the only cost of failure is the
  /// latency we were trying to avoid.
  Future<void> warmProof() async {
    if (!hasActiveSession) return;
    try {
      await _proofFor(_requireSession());
    } catch (error) {
      debugPrint(
        '[SuiZkLogin] proof pre-warm failed, will fetch on send: $error',
      );
    }
  }

  /// Signs prepared Sui transaction bytes and returns a submittable zkLogin
  /// signature.
  ///
  /// The proof is fetched once per session and reused, which is why capacity is
  /// measured in active sessions rather than transactions.
  Future<String> signPreparedTransaction({
    required String transactionDataBcsBase64,
  }) async {
    // A zkLogin signing session is short-lived by design — that TTL is the only
    // bound on how long a stolen ephemeral key stays useful. Rather than surface
    // that to the user as a re-login roughly once a day, renew it silently first.
    // Google answers `prompt=none` without any UI while its own session is alive.
    if (!hasActiveSession) {
      await renewSessionSilently();
    }

    final session = _requireSession();
    final proof = await _proofFor(session);

    final signature = await _signing.signPreparedTransfer(
      transactionDataBcsBase64: transactionDataBcsBase64,
      keyPair: session.keyPair,
    );

    return _api.assembleSuiZkLoginSignature(
      sessionId: session.sessionId,
      idToken: session.idToken,
      proof: proof,
      ephemeralSignature: signature.signatureBase64,
      extendedEphemeralPublicKey: session.keyPair.extendedPublicKeyBase64,
    );
  }

  /// Pay-to-read (D11): the person's zkLogin signature over a personal message,
  /// base64. Only Zend's decryption bundle asks for this, to certify a
  /// 30-minute session key for reading what they bought; it can't move money.
  Future<String> signPersonalMessage(Uint8List message) async {
    if (!hasActiveSession) await renewSessionSilently();
    final session = _requireSession();
    final proof = await _proofFor(session);
    final sig = await _signing.signPersonalMessage(
      message: message,
      keyPair: session.keyPair,
    );
    return _api.assembleSuiZkLoginSignature(
      sessionId: session.sessionId,
      idToken: session.idToken,
      proof: proof,
      ephemeralSignature: sig.signatureBase64,
      extendedEphemeralPublicKey: session.keyPair.extendedPublicKeyBase64,
    );
  }

  /// Offline payments (R21.0): while online, captures this session's
  /// signature prefix so [signOffline] can sign with no network. Returns when
  /// the session (and so offline signing) ends.
  Future<DateTime> prepareOfflineSigning() async {
    if (!hasActiveSession) await renewSessionSilently();
    final session = _requireSession();
    final proof = await _proofFor(session);
    // Assembly doesn't check what was signed, so any bytes give the prefix.
    final probe = Uint8List.fromList(List<int>.filled(32, 7));
    final sig = await _signing.signTransactionData(
      transactionDataBcs: probe,
      keyPair: session.keyPair,
    );
    final assembled = base64.decode(
      await _api.assembleSuiZkLoginSignature(
        sessionId: session.sessionId,
        idToken: session.idToken,
        proof: proof,
        ephemeralSignature: sig.signatureBase64,
        extendedEphemeralPublicKey: session.keyPair.extendedPublicKeyBase64,
      ),
    );
    final tail = [
      ...base64.decode(sig.signatureBase64),
      ...session.keyPair.publicKey,
    ];
    final n = assembled.length;
    final ok =
        n > 98 &&
        assembled[0] == 0x05 &&
        assembled[n - 97] == 0x00 &&
        assembled[n - 98] == 97 &&
        _sameBytes(assembled.sublist(n - 96), tail);
    if (!ok) {
      throw const SuiZkLoginSessionExpired(
        "This phone can't get ready to pay without signal",
      );
    }
    session.offlinePrefix = Uint8List.fromList(assembled.sublist(0, n - 96));
    return session.expiresAt;
  }

  /// When offline signing is ready, until when; null when it isn't.
  DateTime? get offlineReadyUntil {
    final s = _session;
    if (s == null || s.isExpired || s.offlinePrefix == null) return null;
    return s.expiresAt;
  }

  /// Signs [transactionDataBcsBase64] with no network, using the prefix from
  /// [prepareOfflineSigning]. Never renews the session: offline it can't.
  Future<String> signOffline(String transactionDataBcsBase64) async {
    final s = _session;
    if (s == null || s.isExpired) {
      throw const SuiZkLoginSessionExpired(
        'Paying without signal needs Zend to have stayed open since you were '
        'last online. Get online and try again.',
      );
    }
    final prefix = s.offlinePrefix;
    if (prefix == null) {
      throw const SuiZkLoginSessionExpired(
        'Get ready to pay without signal first, while you have signal.',
      );
    }
    final sig = await _signing.signPreparedTransfer(
      transactionDataBcsBase64: transactionDataBcsBase64,
      keyPair: s.keyPair,
    );
    return base64.encode([
      ...prefix,
      ...base64.decode(sig.signatureBase64),
      ...s.keyPair.publicKey,
    ]);
  }

  static bool _sameBytes(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// Reconstructs the salt for a proof request, or null when custody is not
  /// sharded.
  ///
  /// Failures are surfaced rather than swallowed: a proof built without the right
  /// salt would commit to an address the user does not control, so failing the
  /// transfer is strictly better than producing one.
  Future<String?> _reconstructSaltIfSharded(_ActiveSession session) async {
    final custody = _custody;
    if (custody == null) return null;

    // Having a custody service configured says nothing about whether *this*
    // account's salt was ever split. Only the backend knows, and until it says so
    // the salt is whole and server-side, so there is nothing to reconstruct and
    // the proof needs no client-supplied salt.
    //
    // Without this check the method contradicted its own name: it attempted
    // reconstruction for every account, which meant calling salt share release
    // against identities that hold no share, and failing the transfer with a 400.
    if (!session.saltSharesProvisioned) return null;

    // Reconstruction needs any two of three shares. The device share is present on
    // a device that has provisioned before, so the common case needs no Drive and
    // therefore no consent prompt mid-transfer. Only when the device share is
    // missing — a reinstall, or a new device — is Drive the second share, and only
    // then is it worth interrupting the user.
    //
    // Deliberately best-effort: if the prompt is declined, fall through and let
    // reconstruction fail on its own terms with a message about shares rather than
    // about Google.
    // On web `keepsDeviceShare` is false, so this always takes the Drive branch —
    // which is correct, since the web client deliberately holds no share.
    var accessToken = session.accessToken;
    if (accessToken == null || accessToken.isEmpty) {
      final deviceShare = await custody.readDeviceShare();
      if (deviceShare == null || deviceShare.isEmpty) {
        accessToken = await ensureDriveAccess();
      }
    }

    final salt = await custody.reconstructSalt(
      sessionId: session.sessionId,
      idToken: session.idToken,
      accessToken: accessToken,
      freshAuth: _freshReauthGrant,
    );
    try {
      return saltToDecimalString(salt);
    } finally {
      for (var i = 0; i < salt.length; i++) {
        salt[i] = 0;
      }
    }
  }

  /// Moves this account onto 2-of-3 sharded salt custody.
  ///
  /// Reads the whole salt once, splits it, and distributes the shares. Splitting
  /// the *existing* salt rather than generating a new one is what preserves the
  /// user's address — the address derives from the salt, so a fresh one would
  /// strand any funds already held.
  ///
  /// Acquires Drive access for the current session if it does not already have it.
  ///
  /// Sign-in deliberately does not request Drive, so this is where the second,
  /// in-context consent happens. Caches the token on the session so a single
  /// provisioning or recovery sequence prompts at most once.
  ///
  /// Returns null when the user declines.
  Future<String?> ensureDriveAccess() async {
    final session = _requireSession();
    final existing = session.accessToken;
    if (existing != null && existing.isNotEmpty) return existing;

    final granted = await _oauth.authorizeDriveAppdata(
      currentIdToken: session.idToken,
    );
    final token = granted?.accessToken;
    if (token == null || token.isEmpty) return null;

    session.accessToken = token;
    return token;
  }

  /// Prompts for Drive access if the session does not already hold it.
  Future<void> provisionSaltShares() async {
    final custody = _custody;
    if (custody == null) {
      throw StateError('Salt custody is not configured');
    }
    final session = _requireSession();
    final accessToken = await ensureDriveAccess();
    if (accessToken == null || accessToken.isEmpty) {
      throw const SuiSaltRecoveryException(
        'Google Drive access is required to set up wallet recovery',
      );
    }

    final decimal = await _api.exportSuiZkLoginSalt(
      sessionId: session.sessionId,
      idToken: session.idToken,
    );
    final salt = _saltFromDecimalString(decimal);
    try {
      await custody.provisionShares(
        salt: salt,
        sessionId: session.sessionId,
        idToken: session.idToken,
        accessToken: accessToken,
      );
      // Custody has just changed under this live session. From here the backend
      // holds only share C, so proofs require a reconstructed salt.
      session.saltSharesProvisioned = true;
    } finally {
      for (var i = 0; i < salt.length; i++) {
        salt[i] = 0;
      }
    }
  }

  /// Parses the decimal salt the backend exports into its 16 big-endian bytes.
  Uint8List _saltFromDecimalString(String decimal) {
    final value = BigInt.parse(decimal.trim());
    if (value.isNegative || value.bitLength > kSaltBytes * 8) {
      throw const SuiSaltRecoveryException('Exported salt is out of range');
    }
    final bytes = Uint8List(kSaltBytes);
    var remaining = value;
    for (var i = kSaltBytes - 1; i >= 0; i--) {
      bytes[i] = (remaining & BigInt.from(0xff)).toInt();
      remaining = remaining >> 8;
    }
    return bytes;
  }

  /// Mints a pending session plus an ID token minted *just now* by Google.
  ///
  /// Used for releasing salt share C, which the backend guards with
  /// `issued_within`: the token's `iat` must be recent and it must carry the
  /// single-use nonce from [init]. Those two together are what prove the token was
  /// minted for this one request, so no special OAuth parameter is needed — see
  /// `SuiOAuthPrompt.stepUp` for why the old `prompt=login`/`max_age=0` pairing
  /// could never work.
  ///
  /// The session is deliberately left **pending**: the release endpoint calls
  /// `claim_pending_session`, so redeeming it here would consume the very thing
  /// the release needs. This mints an authentication grant, not a signing session,
  /// and never touches the active one.
  Future<({String sessionId, String idToken})> _freshReauthGrant() async {
    final keyPair = await _signing.generateEphemeralKeyPair();
    try {
      final init = await _api.createSuiZkLoginSession(
        extendedEphemeralPublicKey: keyPair.extendedPublicKeyBase64,
        jwtRandomness: _generateRandomness(),
      );
      final tokens = await _oauth.signInForIdToken(
        nonce: init.nonce,
        prompt: SuiOAuthPrompt.stepUp,
      );
      return (sessionId: init.sessionId, idToken: tokens.idToken);
    } finally {
      // This key pair only ever bound a nonce; nothing signs with it.
      keyPair.zeroize();
    }
  }

  /// Re-establishes a signing session without involving the user.
  ///
  /// Uses the authenticated session/redeem pair rather than the public sign-in
  /// route: the account already exists and the caller already holds a Zend
  /// session, so this only needs a fresh ephemeral key and proof — it must not
  /// mint a second Zend session or risk resolving a different account.
  ///
  /// Throws [SuiZkLoginSessionExpired] if Google declines to answer silently,
  /// which is the signal for the caller to fall back to an interactive sign-in.
  Future<void> renewSessionSilently() async {
    final keyPair = await _signing.generateEphemeralKeyPair();
    final randomness = _generateRandomness();

    try {
      final init = await _api.createSuiZkLoginSession(
        extendedEphemeralPublicKey: keyPair.extendedPublicKeyBase64,
        jwtRandomness: randomness,
      );

      final tokens = await _oauth.signInForIdToken(
        nonce: init.nonce,
        prompt: SuiOAuthPrompt.none,
      );

      // The identity is re-read rather than discarded: custody can have changed
      // since the last session (recovery setup provisions shares), and a stale
      // flag here would either skip a required reconstruction or attempt an
      // impossible one.
      final identity = await _api.redeemSuiZkLoginSession(
        sessionId: init.sessionId,
        idToken: tokens.idToken,
      );

      _replaceSession(
        _ActiveSession(
          sessionId: init.sessionId,
          keyPair: keyPair,
          jwtRandomness: randomness,
          idToken: tokens.idToken,
          accessToken: tokens.accessToken,
          maxEpoch: init.maxEpoch,
          expiresAt: init.expiresAt,
          saltSharesProvisioned: identity.saltSharesProvisioned,
        ),
      );
    } catch (error) {
      keyPair.zeroize();
      debugPrint('[SuiZkLogin] silent renewal failed: $error');
      throw const SuiZkLoginSessionExpired(
        'Your Sui session expired and could not be renewed silently. '
        'Please sign in again.',
      );
    }
  }

  /// Makes coin-object funds spendable by depositing them into this wallet's own
  /// address balance.
  ///
  /// Returns the transaction digest.
  ///
  /// Throws when there is nothing to deposit (`SUI_NO_COIN_OBJECTS`), which is the
  /// normal state for a wallet funded entirely through Zend. That is acceptable for a
  /// user-initiated action, where the caller can say so plainly. Anything calling
  /// this automatically should check the coin-object balance first rather than
  /// treating an exception as control flow.
  ///
  /// Deliberately not modelled as a transfer, and not gated on a step-up. A step-up
  /// protects sending value to someone else; here sender and recipient are the same
  /// address, there is no amount to choose, and the worst outcome of an unwanted call
  /// is that the user's own funds become spendable.
  ///
  /// The transaction is fee-paying rather than gasless, because consuming coin
  /// objects writes to them. Gas currently comes from the user's own SUI; sponsoring
  /// it is the production answer and changes only who supplies the gas object.
  Future<String> depositCoinObjectsToAddressBalance({
    required PaymentRail rail,
    required PaymentNetwork network,
  }) async {
    final prepared = await _api.prepareSuiAddressBalanceDeposit(
      rail: rail,
      network: network,
    );

    final signature = await signPreparedTransaction(
      transactionDataBcsBase64: prepared.transactionDataBcs,
    );
    return _api.submitSuiAddressBalanceDeposit(
      rail: rail,
      network: network,
      transactionDataBcs: prepared.transactionDataBcs,
      signature: signature,
    );
  }

  /// Satisfies the backend's step-up requirement for a high-value transfer.
  ///
  /// The token must be freshly minted and must carry the single-use nonce this
  /// call just obtained, so a remote attacker holding only a stolen Zend session
  /// cannot satisfy it. It does not force Google to re-verify the person, and so
  /// does not defend against someone holding the unlocked device — Google does not
  /// support reauth requests, see `SuiOAuthPrompt.stepUp`.
  ///
  /// Deliberately does not replace the active signing session. A step-up proves
  /// who is present; it is not a new signing grant, and conflating the two would
  /// silently extend the ephemeral key's lifetime.
  ///
  /// On web, pass [prepared] from [prepareStepUp] when this runs from a tap. Minting the
  /// session is a network round trip, and a browser only opens Google's window while the tap is
  /// still fresh, so doing both inside the tap gets the window blocked (and on Safari it never
  /// answers). See [preparePublicSignIn], which has the same constraint. It is used up here
  /// whether or not this succeeds; a retry needs a new one.
  Future<void> satisfyStepUp({PreparedZkLoginSignIn? prepared}) async {
    final usable = prepared != null && prepared.isUsable;
    if (prepared != null && !usable) prepared.dispose();
    final keyPair = usable
        ? prepared.keyPair
        : await _signing.generateEphemeralKeyPair();
    try {
      final init = usable
          ? prepared.init
          : await _api.createSuiZkLoginSession(
              extendedEphemeralPublicKey: keyPair.extendedPublicKeyBase64,
              jwtRandomness: _generateRandomness(),
            );
      final tokens = await _oauth.signInForIdToken(
        nonce: init.nonce,
        prompt: SuiOAuthPrompt.stepUp,
      );
      await _api.suiZkLoginStepUp(
        sessionId: init.sessionId,
        idToken: tokens.idToken,
      );
    } finally {
      // This key never signs anything, so it is discarded immediately.
      keyPair.zeroize();
    }
  }

  /// Mints the session a step-up will use, ahead of the tap that starts it. Pass the result to
  /// [satisfyStepUp], or call [PreparedZkLoginSignIn.dispose] on it: it holds a live key.
  ///
  /// Unlike [preparePublicSignIn] this goes through the signed-in route, so the pending session
  /// belongs to the person and the server accepts it for a step-up.
  Future<PreparedZkLoginSignIn> prepareStepUp() async {
    final keyPair = await _signing.generateEphemeralKeyPair();
    final randomness = _generateRandomness();
    try {
      final init = await _api.createSuiZkLoginSession(
        extendedEphemeralPublicKey: keyPair.extendedPublicKeyBase64,
        jwtRandomness: randomness,
      );
      return PreparedZkLoginSignIn._(
        keyPair: keyPair,
        randomness: randomness,
        init: init,
      );
    } catch (_) {
      keyPair.zeroize();
      rethrow;
    }
  }

  /// Clears local session state and revokes server-side sessions.
  Future<void> signOut() async {
    _replaceSession(null);
    // The pay-to-read session was certified by this account.
    await UnlockService.forgetShared();
    try {
      await _api.revokeAllSuiZkLoginSessions();
    } catch (error) {
      // Local state is already gone; a failed revoke must not block logout.
      debugPrint('[SuiZkLogin] revoke-all failed (non-fatal): $error');
    }
  }

  _ActiveSession _requireSession() {
    final session = _session;
    if (session == null) {
      throw const SuiZkLoginSessionExpired('No active zkLogin session');
    }
    if (session.isExpired) {
      _replaceSession(null);
      throw const SuiZkLoginSessionExpired(
        'Your Sui session expired. Please sign in again.',
      );
    }
    return session;
  }

  void _replaceSession(_ActiveSession? next) {
    _session?.dispose();
    _session = next;

    // A proof is bound to the session's ephemeral key and epoch window, so one
    // in flight for the previous session is worthless — and worse, would be handed
    // to the next caller as if it were valid.
    _proofRequest = null;

    // Start the proof now rather than on the first send. Deliberately not awaited:
    // this is the whole point of pre-warming, and every sign-in path funnels through
    // here, so it cannot be forgotten at a call site. `_proofFor` shares the
    // in-flight request, so a send arriving mid-warm joins it instead of asking the
    // prover twice.
    if (next != null) {
      unawaited(warmProof());
    }
  }

  /// Generates `jwtRandomness` as a decimal string below 2^128, which is the
  /// form the nonce derivation and prover both expect.
  String _generateRandomness() {
    final random = Random.secure();
    final bytes = Uint8List.fromList(
      List<int>.generate(16, (_) => random.nextInt(256)),
    );
    var value = BigInt.zero;
    for (final byte in bytes) {
      value = (value << 8) | BigInt.from(byte);
    }
    return value.toString();
  }
}

/// Debug-only OAuth provider for driving the flow with a token obtained out of
/// band (for example from a browser sign-in during staging validation).
///
/// Refuses to run in release builds so it cannot become a production path.
class ManualIdTokenOAuthProvider implements SuiOAuthProvider {
  ManualIdTokenOAuthProvider(this._idToken) {
    if (kReleaseMode) {
      throw StateError(
        'Manual ID token provider is not usable in release mode',
      );
    }
  }

  final String _idToken;

  @override
  Future<SuiOAuthTokens> signInForIdToken({
    required String nonce,
    SuiOAuthPrompt prompt = SuiOAuthPrompt.selectAccount,
  }) async {
    // The backend rejects a mismatched nonce, so a stale pasted token fails
    // loudly rather than producing an unusable session.
    final payload = _decodeClaims(_idToken);
    final tokenNonce = payload['nonce'];
    if (tokenNonce != nonce) {
      throw StateError(
        'Pasted ID token nonce does not match this session. '
        'Re-run the OAuth flow with nonce=$nonce',
      );
    }
    // No access token: a pasted ID token carries no Drive grant, so share B is
    // unreachable on this path. Acceptable, since this provider is debug-only.
    return SuiOAuthTokens(idToken: _idToken);
  }

  @override
  Future<SuiOAuthTokens?> authorizeDriveAppdata({
    required String currentIdToken,
  }) async {
    // No browser round trip is possible here, so Drive-backed custody is simply
    // unavailable when driving the flow with a pasted token. Null is the
    // "declined" signal, which callers already handle by falling back.
    return null;
  }

  Map<String, dynamic> _decodeClaims(String jwt) {
    final parts = jwt.split('.');
    if (parts.length != 3) {
      throw const FormatException('Not a JWT');
    }
    var payload = parts[1].replaceAll('-', '+').replaceAll('_', '/');
    payload = payload.padRight((payload.length + 3) ~/ 4 * 4, '=');
    return jsonDecode(utf8.decode(base64.decode(payload)))
        as Map<String, dynamic>;
  }
}

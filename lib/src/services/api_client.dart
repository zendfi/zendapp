import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../features/pools/pool.dart';
import '../models/activity_edge.dart';
import '../models/account_deletion_models.dart';
import '../models/add_cash_models.dart';
import '../models/api_models.dart';
import '../models/api_exceptions.dart';
import '../models/crypto_send_models.dart';
import '../models/drop_models.dart';
import '../models/email_intent.dart';
import '../models/pocket_models.dart';
import '../models/savings_models.dart';
import 'payment_rail_models.dart';
import 'sui_zklogin_models.dart';

class ApiClient {
  final Dio _dio;
  final FlutterSecureStorage _secureStorage;

  static const _tokenKey = 'zend_session_token';

  /// Fired exactly once per confirmed 401 (the token has already been
  /// deleted by the time this fires). Wired by `main.dart` to
  /// `ZendAppModel.handleUnauthorized()` so a session invalidated mid-use
  /// deterministically signs the user out — regardless of which screen or
  /// request triggered it. See zendapp-hardening spec Req 1.4.
  ///
  /// This is a single global callback (not per-request) because a 401 means
  /// the whole session is dead, not just one call — every in-flight request
  /// on an already-dead session will independently hit this same path, and
  /// the callback's own idempotency (via `ZendAppModel.isAuthenticated`)
  /// keeps that safe.
  VoidCallback? onUnauthorized;

  /// 401 answers that are about one action, not about the session. The person is still signed in:
  /// they only need to "confirm it's you" (or try that again). Signing them out here sent them
  /// back to the welcome screen in the middle of setting up ZendID.
  static const _actionLevel401Codes = {'STEP_UP_REQUIRED', 'INVALID_ID_TOKEN'};

  /// Whether a 401 means the Zend session itself is gone. Anything not recognised as an
  /// action-level answer counts as session death, as before.
  static bool _meansSessionIsDead(Response<dynamic> response) {
    final body = response.data;
    final code = body is Map<String, dynamic> ? body['error'] : null;
    return !(code is String && _actionLevel401Codes.contains(code));
  }

  /// Exposes the underlying Dio instance for services that need direct access.
  Dio get dio => _dio;

  /// Returns the current session token, or null if not authenticated.
  Future<String?> getToken() => _secureStorage.read(key: _tokenKey);

  ApiClient({
    required String baseUrl,
    required FlutterSecureStorage secureStorage,
    Dio? dio,
  }) : _secureStorage = secureStorage,
       _dio = dio ?? Dio() {
    _dio.options
      ..baseUrl = baseUrl
      ..connectTimeout = const Duration(seconds: 15)
      ..receiveTimeout = const Duration(seconds: 15)
      ..headers['Content-Type'] = 'application/json';

    _dio.interceptors.add(_buildInterceptor());
  }

  /// The base URL of this client — used by MissionRoom to derive the WebSocket URL.
  String get baseUrl => _dio.options.baseUrl;

  QueuedInterceptorsWrapper _buildInterceptor() {
    return QueuedInterceptorsWrapper(
      onRequest: (options, handler) async {
        final token = await _secureStorage.read(key: _tokenKey);
        if (token?.isNotEmpty ?? false) {
          options.headers['Authorization'] = 'Bearer $token';
        }
        handler.next(options);
      },
      onError: (error, handler) async {
        if (error.type == DioExceptionType.connectionError) {
          // Log the real underlying error for debugging — connectionError wraps
          // SocketException, HandshakeException, and other OS-level errors.
          final inner = error.error;
          debugPrint(
            'ApiClient connectionError — inner: ${inner.runtimeType}: $inner',
          );
          debugPrint('ApiClient connectionError — message: ${error.message}');

          // Distinguish TLS/SSL failures (wrong cert, hostname mismatch) from
          // genuine "no network" errors so we show a useful message.
          String userMessage;
          if (inner.toString().contains('HandshakeException') ||
              inner.toString().contains('CERTIFICATE') ||
              inner.toString().contains('certificate') ||
              inner.toString().contains('ssl') ||
              inner.toString().contains('SSL') ||
              inner.toString().contains('tls') ||
              inner.toString().contains('TLS')) {
            userMessage = 'Couldn’t connect securely. Update the app.';
          } else if (inner.toString().contains('Connection refused') ||
              inner.toString().contains('Connection timed out') ||
              error.message?.contains('Connection refused') == true) {
            userMessage = 'We can’t reach Zend. Try again in a moment.';
          } else {
            userMessage =
                'No internet connection. Check your network and try again.';
          }

          handler.reject(
            DioException(
              requestOptions: error.requestOptions,
              error: _DetailedNetworkException(userMessage, inner),
              type: error.type,
            ),
          );
          return;
        }

        if (error.type == DioExceptionType.connectionTimeout ||
            error.type == DioExceptionType.receiveTimeout ||
            error.type == DioExceptionType.sendTimeout) {
          handler.reject(
            DioException(
              requestOptions: error.requestOptions,
              error: RequestTimeoutException(),
              type: error.type,
            ),
          );
          return;
        }

        final response = error.response;

        if (response?.statusCode == 401 && _meansSessionIsDead(response!)) {
          _secureStorage.delete(key: _tokenKey);
          onUnauthorized?.call();
        }

        if (response?.data is Map<String, dynamic>) {
          final body = response!.data as Map<String, dynamic>;
          if (body.containsKey('error') && body.containsKey('message')) {
            handler.reject(
              DioException(
                requestOptions: error.requestOptions,
                response: response,
                error: ApiException(
                  statusCode: response.statusCode ?? 500,
                  errorCode: body['error'] as String,
                  rawMessage: body['message'] as String,
                  retryable: body['retryable'] as bool?,
                ),
                type: error.type,
              ),
            );
            return;
          }
        }

        // No response at all. This used to fall through to
        // `ApiException(response?.statusCode ?? 500, 'UNKNOWN_ERROR')`, which
        // invented a 500 the server never sent — and that cost real debugging
        // time: `ApiException(500, UNKNOWN_ERROR)` in a console sends you
        // hunting for a server fault that does not exist, while the backend
        // logs are silent because no request ever arrived.
        //
        // The common cause on web is the request being aborted rather than
        // failing. Opening the OAuth popup moves focus, Chrome throttles the
        // backgrounded opener, and an in-flight XHR is cancelled — which is
        // why this reproduced on desktop (popup) and never on mobile Chrome
        // (new tab, page stays live).
        //
        // Reporting the Dio type is what makes the distinction visible.
        if (response == null) {
          final detail =
              'Request did not complete (${error.type.name})'
              '${error.message == null ? '' : ': ${error.message}'}';
          debugPrint('ApiClient: $detail');
          handler.reject(
            DioException(
              requestOptions: error.requestOptions,
              error: _DetailedNetworkException(
                'The connection dropped. Try again.',
                detail,
              ),
              type: error.type,
            ),
          );
          return;
        }

        // A real response, but not in our error envelope — a proxy or load
        // balancer page rather than the API. The status is the server's own,
        // never a fabricated one.
        handler.reject(
          DioException(
            requestOptions: error.requestOptions,
            response: response,
            error: ApiException(
              statusCode: response.statusCode ?? 502,
              errorCode: 'UNEXPECTED_RESPONSE',
              rawMessage:
                  error.message ??
                  'Server returned ${response.statusCode} without an error body',
            ),
            type: error.type,
          ),
        );
      },
    );
  }

  Future<OtpResponse> requestOtp(String phoneNumber) async {
    try {
      final response = await _dio.post(
        '/api/zend/auth/otp/request',
        data: {'phone_number': phoneNumber},
      );
      return OtpResponse.fromJson(response.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<OtpResponse> requestOtpByEmail(String email) async {
    try {
      final response = await _dio.post(
        '/api/zend/auth/otp/request',
        data: {'email': email},
      );
      return OtpResponse.fromJson(response.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<PrepareTransferResponse> prepareTransfer({
    required String recipientZendtag,
    required double amountUsdc,
  }) async {
    try {
      final response = await _dio.post(
        '/api/zend/transfer/prepare',
        data: {
          'recipient_zendtag': recipientZendtag,
          'amount_usdc': amountUsdc,
        },
        options: Options(
          // ATA creation for first-time recipients can take 15-30s
          receiveTimeout: const Duration(seconds: 60),
          sendTimeout: const Duration(seconds: 30),
        ),
      );
      return PrepareTransferResponse.fromJson(
        response.data as Map<String, dynamic>,
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<OtpVerifyResponse> verifyOtp(String sessionId, String code) async {
    try {
      final response = await _dio.post(
        '/api/zend/auth/otp/verify',
        data: {'session_id': sessionId, 'code': code},
      );
      return OtpVerifyResponse.fromJson(response.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<RegisterResponse> register(
    String verificationToken,
    String displayName,
    String zendtag,
  ) async {
    try {
      final response = await _dio.post(
        '/api/zend/auth/register',
        data: {
          'verification_token': verificationToken,
          'display_name': displayName,
          'zendtag': zendtag,
        },
      );
      return RegisterResponse.fromJson(response.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<AuthResponse> signIn(String verificationToken) async {
    try {
      final response = await _dio.post(
        '/api/zend/auth/signin',
        data: {'verification_token': verificationToken},
      );
      return AuthResponse.fromJson(response.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<ZendtagCheckResponse> checkZendtag(String tag) async {
    try {
      final response = await _dio.get(
        '/api/zend/zendtag/check',
        queryParameters: {'tag': tag},
      );
      return ZendtagCheckResponse.fromJson(
        response.data as Map<String, dynamic>,
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<ZendtagResolveResponse> resolveZendtag(String tag) async {
    try {
      final response = await _dio.get('/api/zend/zendtag/resolve/$tag');
      return ZendtagResolveResponse.fromJson(
        response.data as Map<String, dynamic>,
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Looks up a Zend! user by their registered email address.
  /// Returns the same shape as [resolveZendtag] so the caller can treat it
  /// identically. Throws [ApiException] with code EMAIL_NOT_FOUND if no
  /// account is registered for that address.
  Future<ZendtagResolveResponse> resolveByEmail(String email) async {
    try {
      final response = await _dio.get(
        '/api/zend/zendtag/resolve-by-email',
        queryParameters: {'email': email.toLowerCase().trim()},
      );
      return ZendtagResolveResponse.fromJson(
        response.data as Map<String, dynamic>,
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Resolves a batch of emails/phone numbers against Zend accounts.
  /// Returns only those that matched.
  Future<List<Map<String, dynamic>>> batchResolveContacts(
    List<String> queries,
  ) async {
    if (queries.isEmpty) return [];
    try {
      final response = await _dio.post(
        '/api/zend/zendtag/batch-resolve',
        data: {'contacts': queries},
      );
      final resolved = (response.data['resolved'] as List<dynamic>? ?? []);
      return resolved.cast<Map<String, dynamic>>();
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Searches for users by zendtag or display name prefix.
  Future<List<Map<String, dynamic>>> searchUsers(
    String query, {
    int limit = 20,
  }) async {
    if (query.trim().isEmpty) return [];
    try {
      final response = await _dio.get(
        '/api/zend/users/search',
        queryParameters: {'q': query.trim(), 'limit': limit},
      );
      final users = (response.data['users'] as List<dynamic>? ?? []);
      return users.cast<Map<String, dynamic>>();
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<BackupResponse> storeBackup(
    String encryptedKeypairB64,
    String nonceB64,
    String publicKey,
  ) async {
    try {
      final response = await _dio.post(
        '/api/zend/wallet/backup',
        data: {
          'encrypted_keypair': encryptedKeypairB64,
          'nonce': nonceB64,
          'public_key': publicKey,
        },
      );
      return BackupResponse.fromJson(response.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<RetrieveBackupResponse> retrieveBackup() async {
    try {
      final response = await _dio.get('/api/zend/wallet/backup');
      return RetrieveBackupResponse.fromJson(
        response.data as Map<String, dynamic>,
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<BalanceResponse> getBalance() async {
    try {
      final response = await _dio.get('/api/zend/wallet/balance');
      return BalanceResponse.fromJson(response.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<TransferResponse> submitTransfer(
    String recipientZendtag,
    double amountUsdc,
    String partiallySignedTxB64,
    String? note,
  ) async {
    try {
      final response = await _dio.post(
        '/api/zend/transfer',
        data: {
          'recipient_zendtag': recipientZendtag,
          'amount_usdc': amountUsdc,
          'partially_signed_tx': partiallySignedTxB64,
          'note': note,
        }..removeWhere((_, v) => v == null),
        options: Options(
          receiveTimeout: const Duration(seconds: 90),
          sendTimeout: const Duration(seconds: 30),
        ),
      );
      return TransferResponse.fromJson(response.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<TransferHistoryResponse> getTransferHistory({
    String? cursor,
    int? limit,
  }) async {
    try {
      final response = await _dio.get(
        '/api/zend/transfer/history',
        queryParameters: <String, dynamic>{'cursor': cursor, 'limit': limit}
          ..removeWhere((_, v) => v == null),
      );
      return TransferHistoryResponse.fromJson(
        response.data as Map<String, dynamic>,
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  // ── Sui zkLogin public sign-in (unauthenticated) ──────────────────────────

  /// Registers a pending session *before* any account exists.
  ///
  /// Unauthenticated by necessity: this is the first call of the login itself, so
  /// requiring a session would be circular. The nonce it returns commits only to
  /// the supplied ephemeral key and the epoch window the backend chose.
  Future<SuiZkLoginSessionInit> createPublicSuiZkLoginSession({
    required String extendedEphemeralPublicKey,
    required String jwtRandomness,
  }) async {
    try {
      final response = await _dio.post(
        '/api/zend/v1/sui/zklogin/public/sessions',
        data: {
          'ephemeral_public_key': extendedEphemeralPublicKey,
          'jwt_randomness': jwtRandomness,
        },
        // No Authorization header: a stale token from a previous account must not
        // influence which account this sign-in resolves to.
        options: Options(headers: {'Authorization': null}),
      );
      return SuiZkLoginSessionInit.fromJson(
        response.data as Map<String, dynamic>,
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Exchanges a nonce-bearing Google ID token for a Zend session.
  ///
  /// Creates the account if this Google identity is new. The timeout is generous
  /// because this call also provisions the salt and derives the zkLogin address
  /// through the proving provider.
  Future<SuiZkLoginPublicSignIn> publicSuiZkLoginSignIn({
    required String sessionId,
    required String idToken,
  }) async {
    try {
      final response = await _dio.post(
        '/api/zend/v1/sui/zklogin/public/signin',
        data: {'session_id': sessionId, 'id_token': idToken},
        options: Options(
          receiveTimeout: const Duration(seconds: 60),
          headers: {'Authorization': null},
        ),
      );
      return SuiZkLoginPublicSignIn.fromJson(
        response.data as Map<String, dynamic>,
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Converts a placeholder handle (the user's email) into a chosen zendtag.
  ///
  /// Authenticated, and one-way: the backend refuses it once a real handle is set.
  Future<String> claimZendtag(String zendtag) async {
    try {
      final response = await _dio.post(
        '/api/zend/zendtag/claim',
        data: {'zendtag': zendtag},
      );
      return (response.data as Map<String, dynamic>)['zendtag'] as String;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Replaces an existing zendtag. At most 2 changes, a year apart; the old
  /// tag is retired forever.
  Future<String> changeZendtag(String zendtag) async {
    try {
      final response = await _dio.post(
        '/api/zend/zendtag/change',
        data: {'zendtag': zendtag},
      );
      return (response.data as Map<String, dynamic>)['zendtag'] as String;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// `{changes_used, changes_left, next_change_at, can_change}`.
  Future<Map<String, dynamic>> getZendtagChangeStatus() async {
    try {
      final r = await _dio.get('/api/zend/zendtag/change');
      return r.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Optional profile details: `{birthdate: 'YYYY-MM-DD'?, phone?}`.
  Future<Map<String, dynamic>> getProfileDetails() async {
    try {
      final r = await _dio.get('/api/zend/user/details');
      return r.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<Map<String, dynamic>> putProfileDetails({
    String? birthdate,
    String? phone,
  }) async {
    try {
      final r = await _dio.put(
        '/api/zend/user/details',
        data: {'birthdate': birthdate, 'phone': phone},
      );
      return r.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Reads the whole salt once, so it can be split into shares.
  ///
  /// Only used during migration onto sharded custody, and gated server-side behind
  /// `SUI_ZKLOGIN_SALT_EXPORT_ENABLED`. After provisioning, the backend holds only
  /// one share and this can no longer return anything.
  Future<String> exportSuiZkLoginSalt({
    required String sessionId,
    required String idToken,
  }) async {
    try {
      final response = await _dio.post(
        '/api/zend/v1/sui/zklogin/salt/export',
        data: {'session_id': sessionId, 'id_token': idToken},
      );
      return (response.data as Map<String, dynamic>)['salt'] as String;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Hands share C of the sharded salt to the backend and moves the identity onto
  /// sharded custody.
  ///
  /// Call only after share B is confirmed durable in Drive: this is the call that
  /// flips the strategy, and doing it earlier would leave the account with two
  /// shares on the same device.
  Future<void> provisionSuiSaltShares({
    required String sessionId,
    required String idToken,
    required String shareC,
    bool rotating = false,
  }) async {
    try {
      await _dio.post(
        '/api/zend/v1/sui/zklogin/salt/shares/provision',
        data: {
          'session_id': sessionId,
          'id_token': idToken,
          'share_c': shareC,
          'rotating': rotating,
        },
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Retrieves share C so a new device can reconstruct the salt.
  ///
  /// The backend requires a freshly verified ID token — not the long-lived session
  /// — and rate-limits these, because this is the one call that hands out
  /// cryptographic material.
  Future<String> releaseSuiSaltShare({
    required String sessionId,
    required String idToken,
  }) async {
    try {
      final response = await _dio.post(
        '/api/zend/v1/sui/zklogin/salt/shares/release',
        data: {'session_id': sessionId, 'id_token': idToken},
      );
      return (response.data as Map<String, dynamic>)['share_c'] as String;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Registers a fresh Google re-authentication so a high-value transfer can go
  /// through. The grant is short-lived and consumed by a single transfer.
  Future<void> suiZkLoginStepUp({
    required String sessionId,
    required String idToken,
  }) async {
    try {
      await _dio.post(
        '/api/zend/v1/sui/zklogin/step-up',
        data: {'session_id': sessionId, 'id_token': idToken},
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Records that the user never wants to be asked to choose a zendtag again.
  ///
  /// Server-side so the decision survives a reinstall and applies on every
  /// device. Their email placeholder stays their handle indefinitely.
  Future<void> suppressZendtagPrompt() async {
    try {
      await _dio.post('/api/zend/zendtag/skip-prompt');
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  // ── Sui zkLogin identity ──────────────────────────────────────────────────

  /// Registers a pending session. The backend derives the nonce and maxEpoch.
  Future<SuiZkLoginSessionInit> createSuiZkLoginSession({
    required String extendedEphemeralPublicKey,
    required String jwtRandomness,
  }) async {
    try {
      final response = await _dio.post(
        '/api/zend/v1/sui/zklogin/sessions',
        data: {
          'ephemeral_public_key': extendedEphemeralPublicKey,
          'jwt_randomness': jwtRandomness,
        },
      );
      return SuiZkLoginSessionInit.fromJson(
        response.data as Map<String, dynamic>,
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Exchanges a nonce-bearing ID token for a linked Sui identity.
  Future<SuiZkLoginIdentity> redeemSuiZkLoginSession({
    required String sessionId,
    required String idToken,
  }) async {
    try {
      final response = await _dio.post(
        '/api/zend/v1/sui/zklogin/identity/redeem',
        data: {'session_id': sessionId, 'id_token': idToken},
        options: Options(receiveTimeout: const Duration(seconds: 60)),
      );
      final body = response.data as Map<String, dynamic>;
      return SuiZkLoginIdentity(
        linked: true,
        identityId: body['identity_id'] as String?,
        network: body['network'] as String?,
        suiAddress: body['sui_address'] as String?,
        addressSource: body['address_source'] as String?,
        saltBackedUp: body['salt_backed_up'] as bool? ?? false,
        saltStrategy: body['salt_strategy'] as String?,
        saltSharesProvisioned:
            body['salt_shares_provisioned'] as bool? ?? false,
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<SuiZkLoginIdentity> getSuiZkLoginIdentity() async {
    try {
      final response = await _dio.get('/api/zend/v1/sui/zklogin/identity');
      return SuiZkLoginIdentity.fromJson(response.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Requests a proof. Proof generation is compute-heavy, so the timeout is
  /// generous and the result is cached for the whole session by the caller.
  Future<SuiZkLoginProof> requestSuiZkLoginProof({
    required String sessionId,
    required String idToken,
    required String extendedEphemeralPublicKey,
    required String jwtRandomness,

    /// Reconstructed salt as a decimal string. Required for sharded custody,
    /// where the backend holds one share and cannot rebuild it; ignored for the
    /// other strategies, where the stored value stays authoritative.
    String? salt,
  }) async {
    try {
      final response = await _dio.post(
        '/api/zend/v1/sui/zklogin/proofs',
        data: {
          'session_id': sessionId,
          'id_token': idToken,
          'extended_ephemeral_public_key': extendedEphemeralPublicKey,
          // Null-aware element: the entry is omitted entirely when there is no
          // salt, which is what the backend expects for the non-sharded
          // strategies. An explicit null would be a different thing.
          'salt': ?salt,
          'jwt_randomness': jwtRandomness,
        },
        options: Options(receiveTimeout: const Duration(seconds: 90)),
      );
      return SuiZkLoginProof.fromJson(response.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Wraps an ephemeral signature plus the cached proof into a zkLogin
  /// signature. The backend owns the BCS authenticator layout.
  Future<String> assembleSuiZkLoginSignature({
    required String sessionId,
    required String idToken,
    required Map<String, dynamic> proof,
    required String ephemeralSignature,
    required String extendedEphemeralPublicKey,
  }) async {
    try {
      final response = await _dio.post(
        '/api/zend/v1/sui/zklogin/signatures',
        data: {
          'session_id': sessionId,
          'id_token': idToken,
          'proof': proof,
          'ephemeral_signature': ephemeralSignature,
          'ephemeral_public_key': extendedEphemeralPublicKey,
        },
      );
      return (response.data as Map<String, dynamic>)['signature'] as String;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<void> revokeAllSuiZkLoginSessions() async {
    try {
      await _dio.post('/api/zend/v1/sui/zklogin/sessions/revoke-all');
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<P2pCapabilities> getP2pCapabilities() async {
    try {
      final response = await _dio.get('/api/zend/v2/p2p/capabilities');
      return P2pCapabilities.fromJson(response.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<RailBalance> getP2pWalletBalance({
    required PaymentRail rail,
    required PaymentNetwork network,
  }) async {
    try {
      final response = await _dio.get(
        '/api/zend/v2/p2p/wallet/balance',
        queryParameters: {'rail': rail.wireName, 'network': network.wireName},
      );
      return RailBalance.fromJson(response.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Prepares the transaction that makes coin-object funds spendable.
  ///
  /// Sui holds value either in `Coin<T>` objects or in a per-address accumulator,
  /// and our gasless transfers can only withdraw from the accumulator. Funds
  /// arriving from an exchange, an external wallet, or a CCTP mint land as coin
  /// objects: visible in the balance, but unspendable until deposited.
  ///
  /// Not a transfer. Sender and recipient are the same address, no value moves, and
  /// nothing is written to transfer history — hence the `wallet/` path rather than
  /// `transfers/`.
  Future<SuiDepositPreparation> prepareSuiAddressBalanceDeposit({
    required PaymentRail rail,
    required PaymentNetwork network,
  }) async {
    try {
      final response = await _dio.post(
        '/api/zend/v2/p2p/wallet/deposit/prepare',
        data: {'rail': rail.wireName, 'network': network.wireName},
        options: Options(receiveTimeout: const Duration(seconds: 60)),
      );
      return SuiDepositPreparation.fromJson(
        response.data as Map<String, dynamic>,
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Submits the signed deposit and returns the transaction digest.
  Future<String> submitSuiAddressBalanceDeposit({
    required PaymentRail rail,
    required PaymentNetwork network,
    required String transactionDataBcs,
    required String signature,
  }) async {
    try {
      final response = await _dio.post(
        '/api/zend/v2/p2p/wallet/deposit/submit',
        data: {
          'rail': rail.wireName,
          'network': network.wireName,
          'envelope': {
            'type': 'sui_signed_transaction',
            'version': 1,
            // `kind` and `version` are repeated inside the payload for the same
            // reason as a transfer: the outer pair satisfies the shared envelope
            // check, and the Sui rail deserializes this payload separately and
            // requires its own `kind`.
            'payload': {
              'kind': 'sui_signed_transaction',
              'version': 1,
              'transaction_data_bcs': transactionDataBcs,
              'signatures': [signature],
            },
          },
        },
        options: Options(receiveTimeout: const Duration(seconds: 60)),
      );
      return (response.data as Map<String, dynamic>)['transaction_id']
          as String;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  // ── Zlinks ────────────────────────────────────────────────────────────────
  // Give links (escrow) and ask links. No method here ever carries a link key:
  // only the link's public key (create) and a link-key signature (claim).

  /// POST to a Zlinks endpoint and return the decoded JSON body.
  Future<Map<String, dynamic>> zlinkPost(
    String path, [
    Map<String, dynamic>? body,
    Duration receiveTimeout = const Duration(seconds: 60),
  ]) async {
    try {
      final response = await _dio.post(
        '/api/zend/v2/zlinks$path',
        data: body ?? const <String, dynamic>{},
        options: Options(receiveTimeout: receiveTimeout),
      );
      return Map<String, dynamic>.from(response.data as Map);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// ZendAppKit endpoints under `/api/zend/v2`.
  Future<Map<String, dynamic>> appkit(
    String method,
    String path, [
    Map<String, dynamic>? body,
  ]) async {
    try {
      final response = await _dio.request(
        '/api/zend/v2$path',
        data: body,
        options: Options(method: method),
      );
      return Map<String, dynamic>.from(response.data as Map);
    } on DioException catch (e) {
      // Validation endpoints (manifests, cards) list every problem in `errors`.
      final data = e.response?.data;
      if (data is Map && data['errors'] is List) {
        throw AppKitValidationException(
          (data['message'] as String?) ?? 'There are problems',
          (data['errors'] as List).map((x) => '$x').toList(),
        );
      }
      throw e.error ?? e;
    }
  }

  /// GET a Zlinks endpoint (list, or a public preview).
  Future<Map<String, dynamic>> zlinkGet(String path) async {
    try {
      final response = await _dio.get('/api/zend/v2/zlinks$path');
      return Map<String, dynamic>.from(response.data as Map);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<PreparedRailTransfer> prepareP2pTransfer({
    required PaymentRail rail,
    required PaymentNetwork network,
    required String recipientZendtag,
    required double amountUsdc,
    required PaymentAsset asset,
    required String idempotencyKey,
  }) async {
    try {
      final response = await _dio.post(
        '/api/zend/v2/p2p/transfers/prepare',
        data: {
          'rail': rail.wireName,
          'network': network.wireName,
          'recipient_zendtag': recipientZendtag,
          'amount_usdc': amountUsdc,
          'asset': asset.wireName,
        },
        options: Options(
          headers: {'Idempotency-Key': idempotencyKey},
          receiveTimeout: const Duration(seconds: 60),
          sendTimeout: const Duration(seconds: 30),
        ),
      );
      return PreparedRailTransfer.fromJson(
        response.data as Map<String, dynamic>,
        idempotencyKey: idempotencyKey,
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<RailSubmission> submitP2pTransfer({
    required PaymentRail rail,
    required PaymentNetwork network,
    required String recipientZendtag,
    required double amountUsdc,
    required String? note,
    required PaymentAsset asset,
    required RailEnvelope envelope,
    required String idempotencyKey,

    /// Sender's Activity visibility choice. Omitted from the body entirely when
    /// null, which the backend reads as "inherit my profile default" — distinct
    /// from an explicit `private`.
    TransferVisibility? visibility,
    String? appTicket,
  }) async {
    try {
      final response = await _dio.post(
        '/api/zend/v2/p2p/transfers/submit',
        data: {
          'rail': rail.wireName,
          'network': network.wireName,
          'recipient_zendtag': recipientZendtag,
          'amount_usdc': amountUsdc,
          'note': note,
          'asset': asset.wireName,
          'envelope': envelope.toJson(),
          if (visibility != null) 'visibility_preset': visibility.wireName,
          'app_ticket': ?appTicket,
        },
        options: Options(
          headers: {'Idempotency-Key': idempotencyKey},
          receiveTimeout: const Duration(seconds: 90),
          sendTimeout: const Duration(seconds: 30),
        ),
      );
      return RailSubmission.fromJson(response.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<RailHistory> getP2pTransferHistory({
    required PaymentRail rail,
    required PaymentNetwork network,
    String? cursor,
    int? limit,
  }) async {
    try {
      final response = await _dio.get(
        '/api/zend/v2/p2p/transfers/history',
        queryParameters: <String, dynamic>{
          'rail': rail.wireName,
          'network': network.wireName,
          'cursor': cursor,
          'limit': limit,
        }..removeWhere((_, value) => value == null),
      );
      return RailHistory.fromJson(response.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<RailTransferStatus> getP2pTransferStatus({
    required String transferId,
    required PaymentRail rail,
    required PaymentNetwork network,
  }) async {
    try {
      final response = await _dio.get(
        '/api/zend/v2/p2p/transfers/$transferId/status',
        queryParameters: {'rail': rail.wireName, 'network': network.wireName},
      );
      return RailTransferStatus.fromJson(response.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<FxPreviewResponse> getFxPreview(double amountUsd) async {
    try {
      final response = await _dio.get(
        '/api/zend/fx/preview',
        queryParameters: {'amount_usd': amountUsd},
      );
      return FxPreviewResponse.fromJson(response.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<UserProfileResponse> getCurrentUser() async {
    try {
      final response = await _dio.get('/api/zend/user/me');
      return UserProfileResponse.fromJson(
        response.data as Map<String, dynamic>,
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Upload a profile photo. Sends raw bytes with Content-Type header.
  /// Returns the CDN URL of the uploaded avatar.
  ///
  /// Takes bytes plus a filename rather than a `File` so it works on web, where
  /// image_picker returns a blob URL with no filesystem path. [fileName] is only
  /// used to pick the MIME type.
  Future<String> uploadAvatar(
    Uint8List bytes, {
    required String fileName,
  }) async {
    try {
      final mimeType = _mimeTypeFromPath(fileName);
      final response = await _dio.post(
        '/api/zend/user/avatar',
        data: bytes,
        options: Options(
          contentType: mimeType,
          receiveTimeout: const Duration(seconds: 60),
          sendTimeout: const Duration(seconds: 60),
        ),
      );
      final data = response.data as Map<String, dynamic>;
      return data['avatar_url'] as String;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Remove the current user's avatar.
  Future<void> deleteAvatar() async {
    try {
      await _dio.delete('/api/zend/user/avatar');
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  static String _mimeTypeFromPath(String path) {
    final lower = path.toLowerCase();
    if (lower.endsWith('.png')) return 'image/png';
    if (lower.endsWith('.webp')) return 'image/webp';
    return 'image/jpeg';
  }

  Future<void> registerFcmToken(String fcmToken) async {
    try {
      await _dio.post(
        '/api/zend/devices/register',
        data: {'fcm_token': fcmToken},
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Removes this device's FCM token from the backend. Called on sign-out
  /// so a signed-out device stops receiving the previous account's push
  /// notifications immediately, rather than only when FCM eventually
  /// reports the token as stale (which only happens reactively on the
  /// backend's *next* send attempt for that account).
  Future<void> unregisterFcmToken(String fcmToken) async {
    try {
      await _dio.post(
        '/api/zend/devices/unregister',
        data: {'fcm_token': fcmToken},
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Replaces the server-stored set of muted notification categories for
  /// the current user. Category keys must match
  /// [PushNotificationCategory.storageKey] on the client and
  /// `NotificationCategory::storage_key()` on the backend — currently
  /// 'transfers' | 'chat' | 'activity' | 'pools' | 'savings'.
  ///
  /// Muting client-side only suppresses the in-app banner; this call is
  /// what stops the backend from sending the FCM push in the first place.
  Future<void> updateNotificationPreferences(
    List<String> mutedCategories,
  ) async {
    try {
      await _dio.patch(
        '/api/zend/notifications/preferences',
        data: {'muted_categories': mutedCategories},
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Notification email settings: masked address and the three switches.
  Future<Map<String, dynamic>> getEmailSettings() async {
    try {
      final response = await _dio.get('/api/zend/notifications/email-settings');
      return response.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Partial update; only the given fields change. Returns the new settings.
  Future<Map<String, dynamic>> updateEmailSettings({
    bool? instant,
    bool? summary,
    bool? backup,
    bool? resubscribe,
    int? utcOffsetMinutes,
  }) async {
    try {
      final response = await _dio.put(
        '/api/zend/notifications/email-settings',
        data: {
          'instant': ?instant,
          'summary': ?summary,
          'backup': ?backup,
          'resubscribe': ?resubscribe,
          'utc_offset_minutes': ?utcOffsetMinutes,
        },
      );
      return response.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Emails a 6-digit code to [email]; the address is saved once it's confirmed.
  Future<void> requestNotificationEmailChange(String email) async {
    try {
      await _dio.post(
        '/api/zend/notifications/email/change',
        data: {'email': email},
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Confirms the code from [requestNotificationEmailChange]. Returns the new settings.
  Future<Map<String, dynamic>> confirmNotificationEmailChange(
    String code,
  ) async {
    try {
      final response = await _dio.post(
        '/api/zend/notifications/email/confirm',
        data: {'code': code},
      );
      return response.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// The muted categories as the server has them.
  Future<List<String>> getNotificationPreferences() async {
    try {
      final response = await _dio.get('/api/zend/notifications/preferences');
      final data = response.data as Map<String, dynamic>;
      return (data['muted_categories'] as List? ?? const [])
          .whereType<String>()
          .toList();
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// One page of the notifications inbox, newest first. Pass the previous
  /// page's `next_before` as [before] for the next page.
  Future<Map<String, dynamic>> getNotifications({
    String? before,
    int limit = 30,
  }) async {
    try {
      final response = await _dio.get(
        '/api/zend/notifications',
        queryParameters: {'limit': limit, 'before': ?before},
      );
      return response.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// One of the user's own notifications, for `app.usezend.app/n/{id}` links.
  Future<Map<String, dynamic>> getNotification(String id) async {
    try {
      final response = await _dio.get('/api/zend/notifications/$id');
      return response.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Marks [ids] read, or everything when [all] is true. Returns the new
  /// unread count.
  Future<int> markNotificationsRead({
    List<String> ids = const [],
    bool all = false,
  }) async {
    try {
      final response = await _dio.post(
        '/api/zend/notifications/read',
        data: {'ids': ids, 'all': all},
      );
      final data = response.data as Map<String, dynamic>;
      return (data['unread_count'] as num?)?.toInt() ?? 0;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<Map<String, dynamic>> createPaymentRequest({
    double? amountUsdc,
    String? description,
    DateTime? expiresAt,
    String? recipientZendtag,
    String? recipientEmail,
  }) async {
    try {
      final response = await _dio.post(
        '/api/zend/payment-requests',
        data: {
          'amount_usdc': amountUsdc,
          'description': description,
          'expires_at': expiresAt?.toIso8601String(),
          'recipient_zendtag': recipientZendtag,
          'recipient_email': recipientEmail,
        }..removeWhere((_, v) => v == null),
      );
      return response.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<Map<String, dynamic>> getPaymentRequests({String? status}) async {
    try {
      final response = await _dio.get(
        '/api/zend/payment-requests',
        queryParameters: <String, dynamic>{'status': status}
          ..removeWhere((_, v) => v == null),
      );
      return response.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<Map<String, dynamic>> getReceivedPaymentRequests({
    String? status,
  }) async {
    try {
      final response = await _dio.get(
        '/api/zend/payment-requests/received',
        queryParameters: <String, dynamic>{'status': status}
          ..removeWhere((_, v) => v == null),
      );
      return response.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<void> cancelPaymentRequest(String id) async {
    try {
      await _dio.delete('/api/zend/payment-requests/$id');
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<Map<String, dynamic>> getBankSendNgnRates() async {
    try {
      final response = await _dio.get('/api/zend/bank-send/ngn/rates');
      return response.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<List<dynamic>> getBankSendNgnBanks() async {
    try {
      final response = await _dio.get('/api/zend/bank-send/ngn/banks');
      final data = response.data as Map<String, dynamic>;
      return data['banks'] as List<dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<Map<String, dynamic>> resolveNgnBankAccount({
    required String bankId,
    required String accountNumber,
  }) async {
    try {
      final response = await _dio.post(
        '/api/zend/bank-send/ngn/resolve-account',
        data: {'bank_id': bankId, 'account_number': accountNumber},
        options: Options(receiveTimeout: const Duration(seconds: 90)),
      );
      return response.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<Map<String, dynamic>> prepareNgnBankSend({
    required double amountUsdc,
    required String bankId,
    required String accountNumber,
    String? savedAccountId,
  }) async {
    try {
      final response = await _dio.post(
        '/api/zend/bank-send/ngn/prepare',
        data: <String, dynamic>{
          'amount_usdc': amountUsdc,
          'bank_id': bankId,
          'account_number': accountNumber,
          'saved_account_id': savedAccountId,
        }..removeWhere((_, v) => v == null),
        options: Options(receiveTimeout: const Duration(seconds: 90)),
      );
      return response.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Confirms an NGN bank-send order.
  ///
  /// Two mutually exclusive shapes, keyed by the rail the prepare step resolved:
  /// the Solana rail co-signs a `partiallySignedTx`; the Sui rail submits a signed
  /// `sui_signed_transaction` [envelope]. Exactly one must be supplied.
  Future<Map<String, dynamic>> confirmBankSend({
    required String orderId,
    String? partiallySignedTx,
    RailEnvelope? envelope,
  }) async {
    assert(
      (partiallySignedTx == null) != (envelope == null),
      'confirmBankSend requires exactly one of partiallySignedTx or envelope',
    );
    try {
      final data = <String, dynamic>{'order_id': orderId};
      if (envelope != null) {
        data['envelope'] = envelope.toJson();
      } else {
        data['partially_signed_tx'] = partiallySignedTx;
      }
      final response = await _dio.post(
        '/api/zend/bank-send/ngn/confirm',
        data: data,
        options: Options(receiveTimeout: const Duration(seconds: 60)),
      );
      return response.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<List<dynamic>> getIntlSavedAccounts() async {
    try {
      final response = await _dio.get(
        '/api/zend/bank-send/intl/saved-accounts',
      );
      final data = response.data as Map<String, dynamic>;
      return data['accounts'] as List<dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<Map<String, dynamic>> addIntlBankAccount(
    Map<String, dynamic> data,
  ) async {
    try {
      final response = await _dio.post(
        '/api/zend/bank-send/intl/add-account',
        data: data,
        options: Options(receiveTimeout: const Duration(seconds: 60)),
      );
      return response.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<Map<String, dynamic>> prepareIntlBankSend({
    required double amountUsdc,
    required String savedAccountId,
  }) async {
    try {
      final response = await _dio.post(
        '/api/zend/bank-send/intl/prepare',
        data: {'amount_usdc': amountUsdc, 'saved_account_id': savedAccountId},
      );
      return response.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Confirms an intl (Bridge) bank-send order. Same two-shape contract as
  /// [confirmBankSend]: Solana co-signs `partiallySignedTx`, Sui submits a signed
  /// `sui_signed_transaction` [envelope]. Exactly one must be supplied.
  Future<Map<String, dynamic>> confirmIntlBankSend({
    required String orderId,
    String? partiallySignedTx,
    RailEnvelope? envelope,
  }) async {
    assert(
      (partiallySignedTx == null) != (envelope == null),
      'confirmIntlBankSend requires exactly one of partiallySignedTx or envelope',
    );
    try {
      final data = <String, dynamic>{'order_id': orderId};
      if (envelope != null) {
        data['envelope'] = envelope.toJson();
      } else {
        data['partially_signed_tx'] = partiallySignedTx;
      }
      final response = await _dio.post(
        '/api/zend/bank-send/intl/confirm',
        data: data,
        options: Options(receiveTimeout: const Duration(seconds: 60)),
      );
      return response.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<List<dynamic>> getBankSendOrders() async {
    try {
      final response = await _dio.get('/api/zend/bank-send/orders');
      return response.data as List<dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<List<dynamic>> getPayinOrders() async {
    try {
      final response = await _dio.get('/api/zend/payin/orders');
      return response.data as List<dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<List<dynamic>> getCryptoDepositHistory() async {
    try {
      final response = await _dio.get('/api/zend/crypto/deposits');
      return response.data as List<dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  // ── Add Cash (funding a balance from outside Zend) ───────────────────────
  //
  // These three sit on the *public*, zendtag-keyed routes rather than the
  // authenticated `/api/zend/...` namespace, because that's where the
  // backend put them — they were built for the zdfi.me payer-facing page.
  // Calling them from the app with the user's own handle works, with two
  // consequences worth knowing:
  //
  //   1. A user whose handle is still an email placeholder can't use them,
  //      since both resolve `WHERE zendtag = $1`. Callers must gate on
  //      `ZendAppModel.zendtagIsPlaceholder` and prompt for a handle first.
  //   2. There's no auth context, so no per-user rate limiting applies.
  //
  // Thin authenticated wrappers keyed on the session's user_id would fix
  // both; until those exist, this is the honest shape.

  /// Lists the chains a balance can be funded from.
  /// Public and unauthenticated — no handle needed.
  Future<List<DepositChain>> getDepositChains() async {
    try {
      final resp = await _dio.get('/api/v1/public/chains');
      return (resp.data as List)
          .cast<Map<String, dynamic>>()
          .map(DepositChain.fromJson)
          .toList();
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// The address to send [chainId] funds to in order to credit the signed-in
  /// account.
  ///
  /// For stablecoin chains this is a static per-user address, created on
  /// first request and reused thereafter. For others it resolves to the
  /// user's own wallet address.
  ///
  /// Authenticated, and deliberately not keyed on a handle. The public
  /// `/api/v1/public/zend/:zendtag/crypto-deposit-address` route still exists
  /// for funding *someone else*, but it resolves the recipient with
  /// `WHERE zendtag = $1 AND is_active`, so an account still on an
  /// email-placeholder handle had no handle to look up and could not be
  /// funded at all. Resolving server-side from the JWT removes that
  /// dependency.
  Future<DepositAddress> getDepositAddress({required int chainId}) async {
    try {
      final resp = await _dio.get(
        '/api/zend/crypto/deposit-address',
        queryParameters: {'chain_id': chainId},
      );
      return DepositAddress.fromJson(resp.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Requests NGN bank transfer instructions for funding the signed-in account
  /// with [amountUsd] of value.
  ///
  /// Each call provisions a provider order, so don't call it speculatively —
  /// only once the user has committed to an amount. That is also why this uses
  /// the authenticated route: the public equivalent creates a real PAJ order
  /// per call while the server's rate limiting is merchant-keyed, so it had no
  /// limit covering it.
  Future<NgnPayinInstructions> prepareNgnPayin({
    required double amountUsd,
  }) async {
    try {
      final resp = await _dio.post(
        '/api/zend/payin/ngn/prepare',
        data: {'amount_usd': amountUsd},
      );
      return NgnPayinInstructions.fromJson(resp.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  // Pay-in order history is already covered by [getPayinOrders] above — it
  // was wired before this flow existed, which is why deposits could appear in
  // history while nothing told the user how to make one.

  // ── Account deletion ────────────────────────────────────────────────────

  /// Whether the account can be deleted right now, and what's blocking it.
  ///
  /// Deletion destroys the zkLogin salt, and for accounts on the `random`
  /// strategy the server holds the only copy — so the server refuses while the
  /// wallet still holds value. Asking first means the UI can say so up front
  /// rather than presenting a delete button that fails.
  Future<DeletionReadiness> getDeletionReadiness() async {
    try {
      final resp = await _dio.get('/api/zend/account/deletion-readiness');
      return DeletionReadiness.fromJson(resp.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Deletes the account. Irreversible.
  ///
  /// [acknowledgePermanent] must be true; the server rejects the call
  /// otherwise. The destructive intent travels in the payload rather than being
  /// inferred from the route, so no accidental call can trigger it.
  Future<void> deleteAccount() async {
    try {
      await _dio.post(
        '/api/zend/account/delete',
        data: {'acknowledge_permanent': true},
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  // ── Activity Relationship Graph (Phase 2/3) ─────────────────────────────────
  // These calls sit alongside getTransferHistory() but are consumed
  // exclusively by ActivityDataService — fetchHistory() and everything it
  // powers remain completely untouched (Req 22.4 backward compatibility).

  Future<ActivityEdgesResponse> getActivityEdges({
    String? cursor,
    int? limit,
  }) async {
    try {
      final response = await _dio.get(
        '/api/zend/activity/edges',
        queryParameters: <String, dynamic>{'cursor': cursor, 'limit': limit}
          ..removeWhere((_, v) => v == null),
      );
      return ActivityEdgesResponse.fromJson(
        response.data as Map<String, dynamic>,
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<PoolContributorsResponse> getPoolContributors(String poolId) async {
    try {
      final response = await _dio.get(
        '/api/zend/activity/pools/$poolId/contributors',
      );
      return PoolContributorsResponse.fromJson(
        response.data as Map<String, dynamic>,
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// "This person's activity" — used by the Graph_View's node-tap detail
  /// view. Includes the caller's own edges with [userId] plus, when the
  /// caller is a Shared_Network_Viewer of [userId], that person's own
  /// Shared_Network edges with other people too.
  Future<ActivityEdgesResponse> getActivityEdgesForUser(
    String userId, {
    String? cursor,
    int? limit,
  }) async {
    try {
      final response = await _dio.get(
        '/api/zend/activity/users/$userId/edges',
        queryParameters: <String, dynamic>{'cursor': cursor, 'limit': limit}
          ..removeWhere((_, v) => v == null),
      );
      return ActivityEdgesResponse.fromJson(
        response.data as Map<String, dynamic>,
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<List<EdgeReactionCount>> getEdgeReactions(
    String edgeKind,
    String edgeId,
  ) async {
    try {
      final response = await _dio.get(
        '/api/zend/activity/edges/$edgeKind/$edgeId/reactions',
      );
      final data = response.data as Map<String, dynamic>;
      return (data['reactions'] as List<dynamic>? ?? [])
          .map((r) => EdgeReactionCount.fromJson(r as Map<String, dynamic>))
          .toList();
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<void> addEdgeReaction(
    String edgeKind,
    String edgeId,
    String emoji,
  ) async {
    try {
      await _dio.post(
        '/api/zend/activity/edges/$edgeKind/$edgeId/reactions',
        data: {'emoji': emoji},
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<void> removeEdgeReaction(
    String edgeKind,
    String edgeId,
    String emoji,
  ) async {
    try {
      await _dio.delete(
        '/api/zend/activity/edges/$edgeKind/$edgeId/reactions',
        data: {'emoji': emoji},
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<void> makeEdgePublic(
    String edgeKind,
    String edgeId, {
    String preset = 'share_activity_full',
  }) async {
    try {
      await _dio.post(
        '/api/zend/activity/edges/$edgeKind/$edgeId/make-public',
        data: {'preset': preset},
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Fetches a user's public social profile.
  Future<PublicUserProfile> getUserProfile(String zendtag) async {
    try {
      final tag = zendtag.startsWith('@') ? zendtag.substring(1) : zendtag;
      final response = await _dio.get('/api/zend/users/$tag/profile');
      return PublicUserProfile.fromJson(response.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Lists all DM threads for the current user.
  Future<Map<String, dynamic>> getDmThreads() async {
    try {
      final response = await _dio.get('/api/zend/dm');
      return response.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Fetches messages for a DM room.
  Future<Map<String, dynamic>> getDmMessages(
    String roomId, {
    String? cursor,
    int limit = 50,
  }) async {
    try {
      final response = await _dio.get(
        '/api/zend/dm/$roomId/messages',
        queryParameters: {'cursor': ?cursor, 'limit': limit},
      );
      return response.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Fetches the Vibe sticker catalog.
  Future<List<dynamic>> getVibeStickers() async {
    try {
      final response = await _dio.get('/api/zend/vibes/stickers');
      return (response.data['stickers'] as List<dynamic>?) ?? [];
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Sends a Vibe (sticker + micro-payment) in a DM room.
  Future<Map<String, dynamic>> sendVibe({
    required String roomId,
    required String stickerId,
    required double amountUsdc,
    required String clientId,
  }) async {
    try {
      final response = await _dio.post(
        '/api/zend/dm/$roomId/vibes',
        data: {
          'sticker_id': stickerId,
          'amount_usdc': amountUsdc,
          'client_id': clientId,
        },
        options: Options(receiveTimeout: const Duration(seconds: 30)),
      );
      return response.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Step 1 of the Vibe send: returns blockhash + ATAs so the client can sign.
  Future<Map<String, dynamic>> prepareVibe({
    required String roomId,
    required String stickerId,
    required double amountUsdc,
  }) async {
    try {
      final response = await _dio.post(
        '/api/zend/dm/$roomId/vibes/prepare',
        data: {'sticker_id': stickerId, 'amount_usdc': amountUsdc},
        options: Options(
          receiveTimeout: const Duration(seconds: 30),
          sendTimeout: const Duration(seconds: 15),
        ),
      );
      return response.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Step 2 of the Vibe send: submits the signed transaction.
  Future<Map<String, dynamic>> submitVibe({
    required String roomId,
    required String stickerId,
    required double amountUsdc,
    required String partiallySignedTx,
    required String clientId,
  }) async {
    try {
      final response = await _dio.post(
        '/api/zend/dm/$roomId/vibes',
        data: {
          'sticker_id': stickerId,
          'amount_usdc': amountUsdc,
          'partially_signed_tx': partiallySignedTx,
          'client_id': clientId,
        },
        options: Options(
          receiveTimeout: const Duration(seconds: 90),
          sendTimeout: const Duration(seconds: 30),
        ),
      );
      return response.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Fetches active payment streaks for the current user.
  Future<List<dynamic>> getStreaks() async {
    try {
      final response = await _dio.get('/api/zend/streaks');
      return (response.data['streaks'] as List<dynamic>?) ?? [];
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Step 1: Pool Vibe prepare — returns blockhash + ATAs.
  Future<Map<String, dynamic>> preparePoolVibe({
    required String poolId,
    required String stickerId,
    required double amountUsdc,
  }) async {
    try {
      final response = await _dio.post(
        '/api/zend/pools/$poolId/vibes/prepare',
        data: {'sticker_id': stickerId, 'amount_usdc': amountUsdc},
        options: Options(receiveTimeout: const Duration(seconds: 30)),
      );
      return response.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Step 2: Pool Vibe submit — broadcasts signed transaction.
  Future<Map<String, dynamic>> submitPoolVibe({
    required String poolId,
    required String stickerId,
    required double amountUsdc,
    required String partiallySignedTx,
    required String clientId,
  }) async {
    try {
      final response = await _dio.post(
        '/api/zend/pools/$poolId/vibes',
        data: {
          'sticker_id': stickerId,
          'amount_usdc': amountUsdc,
          'partially_signed_tx': partiallySignedTx,
          'client_id': clientId,
        },
        options: Options(
          receiveTimeout: const Duration(seconds: 90),
          sendTimeout: const Duration(seconds: 30),
        ),
      );
      return response.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Fetches suggested second-degree connections.
  Future<List<dynamic>> getSuggestedConnections() async {
    try {
      final response = await _dio.get('/api/zend/social/suggested-connections');
      return (response.data['suggestions'] as List<dynamic>?) ?? [];
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<void> blockUser(String userId) async {
    try {
      await _dio.post('/api/zend/users/$userId/block');
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<void> unblockUser(String userId) async {
    try {
      await _dio.delete('/api/zend/users/$userId/block');
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<void> reportUser(String userId, {required String reason}) async {
    try {
      await _dio.post(
        '/api/zend/users/$userId/report',
        data: {'reason': reason},
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Syncs user visibility preferences to the server.
  /// Currently only `notifyMutualsOnShare` — extend as needed.
  Future<void> updateVisibilitySettings({
    bool? notifyMutualsOnShare,
    String? defaultPreset,
  }) async {
    try {
      final body = <String, dynamic>{};
      if (defaultPreset != null) body['default_preset'] = defaultPreset;
      if (notifyMutualsOnShare != null) {
        body['notify_mutuals_on_share'] = notifyMutualsOnShare;
      }
      if (body.isEmpty) return;
      await _dio.patch('/api/zend/visibility/settings', data: body);
    } on DioException catch (_) {
      // Non-fatal — local preference is already saved; server will sync on next launch.
    }
  }

  /// Read access follows the edge's normal authorization (direct
  /// participant or Shared_Network_Viewer).
  Future<List<EdgeComment>> getEdgeComments(
    String edgeKind,
    String edgeId,
  ) async {
    try {
      final response = await _dio.get(
        '/api/zend/activity/edges/$edgeKind/$edgeId/comments',
      );
      final data = response.data as Map<String, dynamic>;
      return (data['comments'] as List<dynamic>? ?? [])
          .map((c) => EdgeComment.fromJson(c as Map<String, dynamic>))
          .toList();
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Write access is direct-participant-only (sender/recipient) — never
  /// extended to Shared_Network_Viewers.
  Future<void> addEdgeComment(
    String edgeKind,
    String edgeId,
    String body,
  ) async {
    try {
      await _dio.post(
        '/api/zend/activity/edges/$edgeKind/$edgeId/comments',
        data: {'body': body},
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Delete-your-own only — no editing, no moderator override in v1.
  Future<void> deleteEdgeComment(
    String edgeKind,
    String edgeId,
    String commentId,
  ) async {
    try {
      await _dio.delete(
        '/api/zend/activity/edges/$edgeKind/$edgeId/comments/$commentId',
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<Map<String, dynamic>> getBridgeKycStatus() async {
    try {
      final response = await _dio.get('/api/zend/bridge/kyc/status');
      return response.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  // ── Human badge ──

  Future<Map<String, dynamic>> getHumanVerification() async {
    try {
      final r = await _dio.get('/api/zend/verification/human');
      return r.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<Map<String, dynamic>> startHumanCheck() async {
    try {
      final r = await _dio.post('/api/zend/verification/human/start');
      return r.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<Map<String, dynamic>> completeHumanCheck({
    required String challengeId,
    required String nonce,
    required Map<String, dynamic> result,
  }) async {
    try {
      final r = await _dio.post(
        '/api/zend/verification/human/complete',
        data: {'challenge_id': challengeId, 'nonce': nonce, 'result': result},
      );
      return r.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  // ── Fiat providers and help ──

  Future<List<Map<String, dynamic>>> getProviders() async {
    try {
      final response = await _dio.get('/api/zend/providers');
      return ((response.data as Map)['providers'] as List)
          .cast<Map<String, dynamic>>();
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<void> setProviderActive(String id, bool active) async {
    try {
      await _dio.post(
        '/api/zend/providers/$id/${active ? 'activate' : 'deactivate'}',
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Asks Zend to look into a bank withdrawal.
  Future<void> requestOrderHelp(String orderId) async {
    try {
      await _dio.post('/api/zend/bank-send/orders/$orderId/help');
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// PAJ identity verification, required for bank transfers.
  Future<Map<String, dynamic>> getPajKycStatus() async {
    try {
      final response = await _dio.get('/api/zend/paj/kyc/status');
      return response.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Returns the status, plus a hosted verification `url` when one is needed.
  Future<Map<String, dynamic>> startPajKyc() async {
    try {
      final response = await _dio.post('/api/zend/paj/kyc/start');
      return response.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<Map<String, dynamic>> startBridgeKyc() async {
    try {
      final response = await _dio.post('/api/zend/bridge/kyc/start');
      return response.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<Map<String, dynamic>> getMyPageCustomisation() async {
    try {
      final response = await _dio.get('/api/zend/page/customisation');
      return response.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<Map<String, dynamic>> updateMyPageCustomisation(
    Map<String, dynamic> data,
  ) async {
    try {
      final response = await _dio.put(
        '/api/zend/page/customisation',
        data: data,
      );
      return response.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  // ── Pools v2 ────────────────────────────────────────────────────────────────

  Future<Pool> createPool({
    required String name,
    required double targetAmountUsdc,
    DateTime? deadline,
    required List<Map<String, dynamic>> participants,
    bool allowOpenContributions = false,
  }) async {
    try {
      final response = await _dio.post(
        '/api/zend/pools',
        data: <String, dynamic>{
          'name': name,
          'target_amount_usdc': targetAmountUsdc,
          'deadline': deadline?.toUtc().toIso8601String(),
          'participants': participants,
          'allow_open_contributions': allowOpenContributions,
        }..removeWhere((_, v) => v == null),
      );
      return Pool.fromJson(response.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<List<Pool>> listPools({String? cursor, int? limit}) async {
    try {
      final response = await _dio.get(
        '/api/zend/pools',
        queryParameters: <String, dynamic>{'cursor': cursor, 'limit': limit}
          ..removeWhere((_, v) => v == null),
      );
      final data = response.data as Map<String, dynamic>;
      final pools = (data['pools'] as List<dynamic>? ?? [])
          .map((p) => Pool.fromJson(p as Map<String, dynamic>))
          .toList();
      return pools;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<Pool> getPool(String poolId) async {
    try {
      final response = await _dio.get('/api/zend/pools/$poolId');
      return Pool.fromJson(response.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Looks up a pool by its share short code (zdfi.me/pool/{code}).
  Future<Pool> getPoolByShortCode(String shortCode) async {
    try {
      final response = await _dio.get(
        '/api/zend/pools/by-short-code/$shortCode',
      );
      return Pool.fromJson(response.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<void> cancelPool(String poolId) async {
    try {
      await _dio.delete('/api/zend/pools/$poolId');
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<PrepareTransferResponse> prepareContribution({
    required String poolId,
    required double amountUsdc,
  }) async {
    try {
      final response = await _dio.post(
        '/api/zend/pools/$poolId/contribute/prepare',
        data: {'amount_usdc': amountUsdc},
        options: Options(
          // ATA creation can take 15-30s for first-time recipients
          receiveTimeout: const Duration(seconds: 60),
          sendTimeout: const Duration(seconds: 30),
        ),
      );
      return PrepareTransferResponse.fromJson(
        response.data as Map<String, dynamic>,
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<Map<String, dynamic>> submitContribution({
    required String poolId,
    required double amountUsdc,
    required String partiallySignedTx,
    String? note,
  }) async {
    try {
      final response = await _dio.post(
        '/api/zend/pools/$poolId/contribute',
        data: <String, dynamic>{
          'amount_usdc': amountUsdc,
          'partially_signed_tx': partiallySignedTx,
          'note': note,
        }..removeWhere((_, v) => v == null),
        options: Options(
          receiveTimeout: const Duration(seconds: 90),
          sendTimeout: const Duration(seconds: 30),
        ),
      );
      return response.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<List<PoolMessage>> listMessages({
    required String poolId,
    String? beforeId,
    String? afterId,
    int? limit,
  }) async {
    try {
      final response = await _dio.get(
        '/api/zend/pools/$poolId/messages',
        queryParameters: <String, dynamic>{
          'before_id': beforeId,
          'after_id': afterId,
          'limit': limit,
        }..removeWhere((_, v) => v == null),
      );
      final data = response.data as Map<String, dynamic>;
      return (data['messages'] as List<dynamic>? ?? [])
          .map((m) => PoolMessage.fromJson(m as Map<String, dynamic>))
          .toList();
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  // postMessage (REST) was removed — pool text messages are sent exclusively
  // over WebSocket via PoolWebSocketService. The REST endpoint returns 404.

  /// Posts a voice note to a pool. Returns a flat [PoolMessage] JSON object
  /// (NOT wrapped in a `{ "messages": [...] }` envelope — unlike [listMessages]).
  Future<PoolMessage> postVoiceNote({
    required String poolId,
    required List<int> audioBytes,
    required String mimeType,
    required int durationSeconds,
  }) async {
    try {
      final response = await _dio.post(
        '/api/zend/pools/$poolId/messages/voice',
        queryParameters: {'duration_seconds': durationSeconds},
        data: audioBytes,
        options: Options(
          contentType: mimeType,
          receiveTimeout: const Duration(seconds: 60),
          sendTimeout: const Duration(seconds: 60),
        ),
      );
      return PoolMessage.fromJson(response.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<void> addReaction({
    required String poolId,
    required String messageId,
    required String emoji,
  }) async {
    try {
      await _dio.post(
        '/api/zend/pools/$poolId/messages/$messageId/react',
        data: {'emoji': emoji},
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<void> removeReaction({
    required String poolId,
    required String messageId,
    required String emoji,
  }) async {
    try {
      await _dio.delete(
        '/api/zend/pools/$poolId/messages/$messageId/react',
        data: {'emoji': emoji},
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  // ── Savings ─────────────────────────────────────────────────────────────────

  Future<SavingsMetrics> getSavingsMetrics() async {
    try {
      final response = await _dio.get('/api/zend/savings/metrics');
      return SavingsMetrics.fromJson(response.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<SavingsPosition> getSavingsPosition() async {
    try {
      final response = await _dio.get('/api/zend/savings/position');
      return SavingsPosition.fromJson(response.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<SavingsPrepareResponse> prepareSavingsDeposit(
    double amountUsdc, {
    String? pocketId,
  }) async {
    try {
      final data = <String, dynamic>{'amount_usdc': amountUsdc};
      if (pocketId != null) data['pocket_id'] = pocketId;
      final response = await _dio.post(
        '/api/zend/savings/deposit/prepare',
        data: data,
        options: Options(
          receiveTimeout: const Duration(seconds: 60),
          sendTimeout: const Duration(seconds: 30),
        ),
      );
      return SavingsPrepareResponse.fromJson(
        response.data as Map<String, dynamic>,
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<SavingsSubmitResult> submitSavingsDeposit(
    String partiallySignedTxB64, {
    String? pocketId,
    double? amountUsdc,
  }) async {
    try {
      final data = <String, dynamic>{
        'partially_signed_tx': partiallySignedTxB64,
      };
      if (pocketId != null) data['pocket_id'] = pocketId;
      if (amountUsdc != null) data['amount_usdc'] = amountUsdc;
      final response = await _dio.post(
        '/api/zend/savings/deposit/submit',
        data: data,
        options: Options(
          receiveTimeout: const Duration(seconds: 90),
          sendTimeout: const Duration(seconds: 30),
        ),
      );
      return SavingsSubmitResult.fromJson(
        response.data as Map<String, dynamic>,
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<SavingsPrepareResponse> prepareSavingsWithdraw() async {
    try {
      final response = await _dio.post(
        '/api/zend/savings/withdraw/prepare',
        options: Options(
          receiveTimeout: const Duration(seconds: 60),
          sendTimeout: const Duration(seconds: 30),
        ),
      );
      return SavingsPrepareResponse.fromJson(
        response.data as Map<String, dynamic>,
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<SavingsSubmitResult> submitSavingsWithdraw(
    String partiallySignedTxB64,
  ) async {
    try {
      final response = await _dio.post(
        '/api/zend/savings/withdraw/submit',
        data: {'partially_signed_tx': partiallySignedTxB64},
        options: Options(
          receiveTimeout: const Duration(seconds: 90),
          sendTimeout: const Duration(seconds: 30),
        ),
      );
      return SavingsSubmitResult.fromJson(
        response.data as Map<String, dynamic>,
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  // ── Savings Pockets ─────────────────────────────────────────────────────────

  Future<List<SavingsPocket>> listPockets() async {
    try {
      final response = await _dio.get(
        '/api/zend/savings/pockets',
        options: Options(receiveTimeout: const Duration(seconds: 15)),
      );
      final data = response.data as List<dynamic>;
      return data
          .map((p) => SavingsPocket.fromJson(p as Map<String, dynamic>))
          .toList();
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<SavingsPocket> getPocket(String id) async {
    try {
      final response = await _dio.get(
        '/api/zend/savings/pockets/$id',
        options: Options(receiveTimeout: const Duration(seconds: 15)),
      );
      return SavingsPocket.fromJson(response.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<SavingsPocket> createGoal(CreateGoalRequest req) async {
    try {
      final response = await _dio.post(
        '/api/zend/savings/pockets/goals',
        data: req.toJson(),
        options: Options(receiveTimeout: const Duration(seconds: 15)),
      );
      return SavingsPocket.fromJson(response.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<void> deleteGoal(String id) async {
    try {
      await _dio.delete(
        '/api/zend/savings/pockets/goals/$id',
        options: Options(receiveTimeout: const Duration(seconds: 15)),
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<SavingsPocket> createLock(CreateLockRequest req) async {
    try {
      final response = await _dio.post(
        '/api/zend/savings/pockets/lock',
        data: req.toJson(),
        options: Options(receiveTimeout: const Duration(seconds: 15)),
      );
      return SavingsPocket.fromJson(response.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<SavingsPrepareResponse> prepareFreeWithdraw(double amountUsd) async {
    try {
      final response = await _dio.post(
        '/api/zend/savings/pockets/free/withdraw/prepare',
        data: {'amount_usd': amountUsd},
        options: Options(receiveTimeout: const Duration(seconds: 60)),
      );
      return SavingsPrepareResponse.fromJson(
        response.data as Map<String, dynamic>,
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<SavingsSubmitResult> submitFreeWithdraw(String signedTx) async {
    try {
      final response = await _dio.post(
        '/api/zend/savings/pockets/free/withdraw/submit',
        data: {'partially_signed_tx': signedTx},
        options: Options(receiveTimeout: const Duration(seconds: 90)),
      );
      return SavingsSubmitResult.fromJson(
        response.data as Map<String, dynamic>,
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<SavingsPrepareResponse> prepareGoalWithdraw(String pocketId) async {
    try {
      final response = await _dio.post(
        '/api/zend/savings/pockets/goals/$pocketId/withdraw/prepare',
        options: Options(receiveTimeout: const Duration(seconds: 60)),
      );
      return SavingsPrepareResponse.fromJson(
        response.data as Map<String, dynamic>,
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<SavingsSubmitResult> submitGoalWithdraw(
    String pocketId,
    String signedTx,
  ) async {
    try {
      final response = await _dio.post(
        '/api/zend/savings/pockets/goals/$pocketId/withdraw/submit',
        data: {'partially_signed_tx': signedTx},
        options: Options(receiveTimeout: const Duration(seconds: 90)),
      );
      return SavingsSubmitResult.fromJson(
        response.data as Map<String, dynamic>,
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<SavingsPrepareResponse> prepareLockWithdraw() async {
    try {
      final response = await _dio.post(
        '/api/zend/savings/pockets/lock/withdraw/prepare',
        options: Options(receiveTimeout: const Duration(seconds: 60)),
      );
      return SavingsPrepareResponse.fromJson(
        response.data as Map<String, dynamic>,
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<SavingsSubmitResult> submitLockWithdraw(String signedTx) async {
    try {
      final response = await _dio.post(
        '/api/zend/savings/pockets/lock/withdraw/submit',
        data: {'partially_signed_tx': signedTx},
        options: Options(receiveTimeout: const Duration(seconds: 90)),
      );
      return SavingsSubmitResult.fromJson(
        response.data as Map<String, dynamic>,
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  // ── NGN Saved Accounts ───────────────────────────────────────────────────────

  Future<List<dynamic>> getNgnSavedAccounts() async {
    try {
      final response = await _dio.get('/api/zend/bank-send/ngn/saved-accounts');
      final data = response.data as Map<String, dynamic>;
      return data['accounts'] as List<dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<void> deleteNgnSavedAccount(String accountId) async {
    try {
      await _dio.delete('/api/zend/bank-send/ngn/saved-accounts/$accountId');
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  // ── Multichain Crypto Rails ──────────────────────────────────────────────────

  Future<List<Map<String, dynamic>>> getSupportedChains() async {
    try {
      final resp = await _dio.get('/api/v1/public/chains');
      return (resp.data as List).cast<Map<String, dynamic>>();
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<void> setOnboardingChains(List<int> chainIds) async {
    try {
      await _dio.post(
        '/api/zend/crypto/onboarding-chains',
        data: {'chain_ids': chainIds},
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<CryptoSendQuote> getCryptoSendQuote({
    required int chainId,
    required String destinationAddress,
    required double amountUsdc,
  }) async {
    try {
      final resp = await _dio.post(
        '/api/zend/crypto/send/quote',
        data: {
          'chain_id': chainId,
          'destination_address': destinationAddress,
          'amount_usdc': amountUsdc,
        },
      );
      return CryptoSendQuote.fromJson(resp.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Executes a crypto send. Two mutually exclusive shapes keyed by the rail the
  /// quote resolved: Solana co-signs a `partiallySignedTx`; Sui submits a signed
  /// `sui_signed_transaction` [envelope]. Exactly one must be supplied.
  Future<CryptoSendResult> executeCryptoSend({
    required String quoteId,
    String? partiallySignedTx,
    RailEnvelope? envelope,
  }) async {
    assert(
      (partiallySignedTx == null) != (envelope == null),
      'executeCryptoSend requires exactly one of partiallySignedTx or envelope',
    );
    try {
      final data = <String, dynamic>{'quote_id': quoteId};
      if (envelope != null) {
        data['envelope'] = envelope.toJson();
      } else {
        data['partially_signed_tx'] = partiallySignedTx;
      }
      final resp = await _dio.post('/api/zend/crypto/send/execute', data: data);
      return CryptoSendResult.fromJson(resp.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  // ── QR Pay — public request link resolution ─────────────────────────────────

  /// Fetches the public details of a payment request link.
  ///
  /// Returns [RequestLinkDetails] on success (HTTP 200).
  /// Throws [ApiException] with statusCode 404 if the request is not found,
  /// expired, or no longer pending.
  Future<RequestLinkDetails> getPublicUserRequestData(
    String zendtag,
    String requestLinkId,
  ) async {
    try {
      final resp = await _dio.get(
        '/api/v1/public/zend/$zendtag/$requestLinkId',
        options: Options(receiveTimeout: const Duration(seconds: 15)),
      );
      return RequestLinkDetails.fromJson(resp.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Unfiltered status lookup for a "Pay with Zend" payment request —
  /// unlike [getPublicUserRequestData], does NOT throw 404 for
  /// expired/paid/cancelled requests, so [DevPaymentModalSheet] can
  /// distinguish "never existed" from "exists but terminal" and show the
  /// correct terminal state (Requirements 4.4, 4.7).
  ///
  /// Also the mechanism by which a Return Token is lazily issued exactly
  /// once, on the first poll observing `status: paid` — see
  /// `get_public_request_status` in `src/user_payment_links.rs`.
  Future<DevRequestStatus> getPublicRequestStatus(
    String zendtag,
    String requestLinkId, {
    String platform = 'android',
  }) async {
    try {
      final resp = await _dio.get(
        '/api/v1/public/zend/$zendtag/$requestLinkId/status',
        queryParameters: {'platform': platform},
        options: Options(receiveTimeout: const Duration(seconds: 15)),
      );
      return DevRequestStatus.fromJson(resp.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Reports whether the post-confirmation return-redirect (to a
  /// Developer's `redirect_url`) succeeded, for per-platform tracking
  /// (Requirement 5.10). Best-effort — failures here are non-fatal.
  Future<void> reportReturnRedirectOutcome(
    String requestId, {
    required String platform,
    required bool success,
  }) async {
    try {
      await _dio.post(
        '/api/v1/public/zend/requests/$requestId/return-redirect-outcome',
        data: {'platform': platform, 'success': success},
        options: Options(receiveTimeout: const Duration(seconds: 10)),
      );
    } on DioException catch (_) {
      // Best-effort — never surface this failure to the user.
    }
  }

  /// Prepares a direct peer-to-peer transfer to settle a Developer-created
  /// ("Pay with Zend") payment request — mirrors [prepareTransfer]'s shape
  /// exactly, scoped to a specific request instead of an arbitrary
  /// recipient zendtag (Requirement 4.3: reuses existing signing, no new
  /// logic introduced).
  Future<PrepareTransferResponse> prepareDevRequestPayment(
    String zendtag,
    String requestLinkId,
  ) async {
    try {
      final response = await _dio.post(
        '/api/zend/dev-requests/$zendtag/$requestLinkId/prepare',
        options: Options(
          receiveTimeout: const Duration(seconds: 60),
          sendTimeout: const Duration(seconds: 30),
        ),
      );
      final data = response.data as Map<String, dynamic>;
      return PrepareTransferResponse.fromJson(data);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Submits the payer-signed transaction for a Developer-created payment
  /// request. On success, the backend marks the request paid, fires the
  /// Developer Webhook Event, and — if applicable — issues a Return Token
  /// returned in [DevRequestPaymentResult.returnToken].
  Future<DevRequestPaymentResult> submitDevRequestPayment(
    String zendtag,
    String requestLinkId,
    String partiallySignedTxB64, {
    required String platform,
  }) async {
    try {
      final response = await _dio.post(
        '/api/zend/dev-requests/$zendtag/$requestLinkId/submit',
        data: {
          'partially_signed_tx': partiallySignedTxB64,
          'platform': platform,
        },
        options: Options(
          receiveTimeout: const Duration(seconds: 90),
          sendTimeout: const Duration(seconds: 30),
        ),
      );
      return DevRequestPaymentResult.fromJson(
        response.data as Map<String, dynamic>,
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  // ── "Pay with Zend" CLI pairing (approval screen) ───────────────────────

  /// Fetches a CLI pairing session's status by its Pairing Code (from the
  /// `zdfi.me/cli-auth/{code}` deep link) — public endpoint, no auth header
  /// needed (the session isn't sensitive pre-approval). The response
  /// includes the session's database id, which the approval screen then
  /// uses for the subsequent approve/deny call
  /// (`cli_pairing::get_session_status` accepts either an id or a code in
  /// the same path segment).
  Future<CliPairingSessionStatus> getCliPairingSessionByCode(
    String code,
  ) async {
    try {
      final response = await _dio.get('/api/v1/dev/cli-auth/sessions/$code');
      return CliPairingSessionStatus.fromJson(
        response.data as Map<String, dynamic>,
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Approves a CLI pairing session, submitting the signature produced by
  /// [WalletService.signArbitraryMessage] over the pairing code.
  Future<void> approveCliPairingSession(
    String sessionId,
    String? signatureB64,
  ) async {
    try {
      await _dio.post(
        '/api/v1/dev/cli-auth/sessions/$sessionId/approve',
        // Google sign-in accounts send no signature; a fresh re-auth stands in.
        data: {'signature': ?signatureB64},
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Denies a CLI pairing session.
  Future<void> denyCliPairingSession(String sessionId) async {
    try {
      await _dio.post('/api/v1/dev/cli-auth/sessions/$sessionId/deny');
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  // ── Automated accounts ─────────────────────────────────────────────────────

  /// What the approval screen shows for a `zdfi.me/bot-auth/{code}` link.
  Future<Map<String, dynamic>> getBotSessionByCode(String code) async {
    try {
      final r = await _dio.get('/api/zend/bots/sessions/by-code/$code');
      return Map<String, dynamic>.from(r.data as Map);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<void> approveBotSession(String sessionId) async {
    try {
      await _dio.post('/api/zend/bots/sessions/$sessionId/approve');
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<void> denyBotSession(String sessionId) async {
    try {
      await _dio.post('/api/zend/bots/sessions/$sessionId/deny');
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  // ── Devices (ESP32, Arduino, Raspberry Pi boards that take payments for you) ──

  /// A device waiting to be added, by the code in its QR or the 6 characters on its screen.
  Future<Map<String, dynamic>> getDeviceSessionByCode(String code) async {
    try {
      final r = await _dio.get('/api/zend/devices/sessions/by-code/${Uri.encodeComponent(code)}');
      return Map<String, dynamic>.from(r.data as Map);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<void> approveDeviceSession(String sessionId, {String? name}) async {
    try {
      await _dio.post('/api/zend/devices/sessions/$sessionId/approve', data: {'name': ?name});
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<void> denyDeviceSession(String sessionId) async {
    try {
      await _dio.post('/api/zend/devices/sessions/$sessionId/deny');
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// `{devices: [...], groups: [...]}`: your devices and groups, and groups you're staff in.
  Future<Map<String, dynamic>> getMyDevices() async {
    try {
      final r = await _dio.get('/api/zend/devices');
      return Map<String, dynamic>.from(r.data as Map);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<void> updateDevice(
    String id, {
    String? name,
    bool? paused,
    double? maxRequestNgn,
    int? offlineAlertMins,
    String? groupId,
    bool ungroup = false,
  }) async {
    try {
      await _dio.patch('/api/zend/devices/$id', data: {
        'name': ?name,
        'paused': ?paused,
        'max_request_ngn': ?maxRequestNgn,
        'offline_alert_mins': ?offlineAlertMins,
        'group_id': ?groupId,
        if (ungroup) 'ungroup': true,
      });
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<void> _devicePost(String path, Object? data, {String method = 'POST'}) async {
    try {
      await _dio.request(path, data: data, options: Options(method: method));
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Replaces a device's own settings (prices, times). The device hears `config.updated`.
  Future<void> setDeviceConfig(String id, Map<String, dynamic> config) =>
      _devicePost('/api/zend/devices/$id/config', {'config': config}, method: 'PUT');

  Future<void> sendDeviceCommand(String id, String name, {Map<String, dynamic>? args}) =>
      _devicePost('/api/zend/devices/$id/commands', {'name': name, 'args': ?args});

  Future<List<Map<String, dynamic>>> getDeviceCommands(String id) async {
    try {
      final r = await _dio.get('/api/zend/devices/$id/commands');
      return ((r.data as Map)['commands'] as List).map((c) => Map<String, dynamic>.from(c as Map)).toList();
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// [shares]: up to 3 of `{handle, percent}`; empty to stop sharing.
  Future<void> setDeviceShares(String id, List<Map<String, dynamic>> shares) =>
      _devicePost('/api/zend/devices/$id/shares', {'shares': shares}, method: 'PUT');

  Future<void> setDeviceGroupShares(String groupId, List<Map<String, dynamic>> shares) =>
      _devicePost('/api/zend/devices/groups/$groupId/shares', {'shares': shares}, method: 'PUT');

  Future<String> createDeviceGroup(String name) async {
    try {
      final r = await _dio.post('/api/zend/devices/groups', data: {'name': name});
      return (r.data as Map)['id'] as String;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<void> updateDeviceGroup(String id, {String? name, Map<String, dynamic>? config}) =>
      _devicePost('/api/zend/devices/groups/$id', {'name': ?name, 'config': ?config}, method: 'PATCH');

  Future<void> removeDeviceGroup(String id) => _devicePost('/api/zend/devices/groups/$id/remove', null);

  Future<void> addDeviceGroupStaff(String id, String handle) =>
      _devicePost('/api/zend/devices/groups/$id/staff', {'handle': handle});

  Future<void> removeDeviceGroupStaff(String id, String handle) =>
      _devicePost('/api/zend/devices/groups/$id/staff/remove', {'handle': handle});

  /// What a device's check-in code is for (`zdfi.me/device-checkin/{code}`).
  Future<Map<String, dynamic>> getDeviceCheckin(String code) async {
    try {
      final r = await _dio.get('/api/zend/devices/checkins/${Uri.encodeComponent(code)}');
      return Map<String, dynamic>.from(r.data as Map);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<void> confirmDeviceCheckin(String code, {required bool shareName}) =>
      _devicePost('/api/zend/devices/checkins/${Uri.encodeComponent(code)}/confirm', {'share_name': shareName});

  Future<void> removeDevice(String id) async {
    try {
      await _dio.post('/api/zend/devices/$id/remove');
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// A settings change for one of your bots, asked for from the command line
  /// (`zdfi.me/bot-settings/{code}`): the bot and the changes in plain words.
  Future<Map<String, dynamic>> getBotSettingsRequestByCode(String code) async {
    try {
      final r = await _dio.get('/api/zend/bots/settings-requests/by-code/$code');
      return Map<String, dynamic>.from(r.data as Map);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<void> approveBotSettingsRequest(String requestId) async {
    try {
      await _dio.post('/api/zend/bots/settings-requests/$requestId/approve');
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<void> denyBotSettingsRequest(String requestId) async {
    try {
      await _dio.post('/api/zend/bots/settings-requests/$requestId/deny');
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  // ── Email intents ────────────────────────────────────────────────────────────

  /// Creates a new email intent (pending USDC send to an email address).
  ///
  /// [claimLink] is pre-constructed by the mobile app with `ek_priv` embedded
  /// and is used in the notification email only — never stored in the DB.
  Future<Map<String, dynamic>> getDelegationParams() async {
    try {
      final resp = await _dio.get('/api/zend/email-intents/delegation-params');
      return resp.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Fetches a fresh blockhash for building the SPL Approve transaction.
  Future<Map<String, dynamic>> prepareApproveTransaction({
    required double amountUsdc,
    required String feePayerPubkey,
  }) async {
    try {
      final resp = await _dio.post(
        '/api/zend/email-intents/prepare-approve',
        data: {'amount_usdc': amountUsdc, 'fee_payer': feePayerPubkey},
      );
      return resp.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Submits the partially-signed SPL Approve transaction.
  /// The backend fee payer co-signs and broadcasts.
  Future<Map<String, dynamic>> submitApproveTransaction({
    required String txB64,
  }) async {
    try {
      final resp = await _dio.post(
        '/api/zend/email-intents/submit-approve',
        data: {'partially_signed_tx': txB64},
        options: Options(receiveTimeout: const Duration(seconds: 60)),
      );
      return resp.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<CreateIntentResult> createEmailIntent({
    required String recipientEmail,
    required double amountUsdc,
    required String encryptedDelegation,
    required String ekPub,
    required String ekPrivForLink,
    String? note,
  }) async {
    try {
      final resp = await _dio.post(
        '/api/zend/email-intents',
        data: <String, dynamic>{
          'recipient_email': recipientEmail,
          'amount_usdc': amountUsdc,
          'encrypted_delegation': encryptedDelegation,
          'ek_pub': ekPub,
          'ek_priv_for_link': ekPrivForLink,
          'note': note,
        }..removeWhere((_, v) => v == null),
      );
      return CreateIntentResult.fromJson(resp.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Returns all email intents created by the authenticated user.
  Future<List<EmailIntent>> listEmailIntents() async {
    try {
      final resp = await _dio.get('/api/zend/email-intents');
      final list = resp.data as List<dynamic>;
      return list
          .map((e) => EmailIntent.fromJson(e as Map<String, dynamic>))
          .toList();
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Cancels a pending email intent.
  ///
  /// Throws [ApiException] with code `FORBIDDEN` if the intent doesn't belong
  /// to the caller, or `INTENT_NOT_CANCELLABLE` if it isn't pending.
  Future<void> cancelEmailIntent(String intentId) async {
    try {
      await _dio.delete('/api/zend/email-intents/$intentId');
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Returns the public preview of an email intent claim (no auth required).
  Future<IntentPreview> getIntentPreview(String intentId) async {
    try {
      final resp = await _dio.get('/api/zend/claim/$intentId/preview');
      return IntentPreview.fromJson(resp.data as Map<String, dynamic>);
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Executes a claim — submits ek_priv and recipient wallet address.
  /// This is a public endpoint; no session token is required.
  Future<Map<String, dynamic>> executeClaim({
    required String intentId,
    required String ekPriv,
    required String walletAddress,
  }) async {
    try {
      final resp = await _dio.post(
        '/api/zend/claim/$intentId',
        data: {'ek_priv': ekPriv, 'wallet_address': walletAddress},
        options: Options(receiveTimeout: const Duration(seconds: 60)),
      );
      return resp.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  // ── Recovery endpoints ──────────────────────────────────────────────────────

  /// Sends a 6-digit OTP to the user's email for PIN recovery.
  /// Returns `{ otp_sent: true, expires_at: "..." }`.
  Future<Map<String, dynamic>> recoveryInit() async {
    try {
      final resp = await _dio.post('/api/zend/recovery/init');
      return resp.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Verifies the OTP and returns a single-use `recovery_token` JWT (15 min).
  /// Returns `{ recovery_token: "...", expires_at: "..." }`.
  Future<Map<String, dynamic>> recoveryVerify(String otp) async {
    try {
      final resp = await _dio.post(
        '/api/zend/recovery/verify',
        data: {'otp': otp},
      );
      return resp.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Resets the wallet backup using a `recovery_token` (not the user JWT).
  /// Accepts the new 112-byte encrypted keypair (base64) and 12-byte nonce (base64).
  /// Returns `{ success: true }`.
  Future<void> recoveryResetPin({
    required String recoveryToken,
    required String encryptedKeypair,
    required String nonce,
  }) async {
    try {
      await _dio.post(
        '/api/zend/recovery/reset-pin',
        data: {
          'recovery_token': recoveryToken,
          'encrypted_keypair': encryptedKeypair,
          'nonce': nonce,
        },
        // Explicitly clear Authorization header — this endpoint uses recovery_token in body
        options: Options(headers: {'Authorization': null}),
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  // ── Drop ────────────────────────────────────────────────────────────────────

  Future<BeaconGenerateResponse> generateBeacon() async {
    try {
      final response = await _dio.post('/api/zend/drop/beacon/generate');
      return BeaconGenerateResponse.fromJson(
        response.data as Map<String, dynamic>,
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<BeaconPreviewResponse> previewBeacon(String nonce) async {
    try {
      final response = await _dio.get(
        '/api/zend/drop/beacon/preview',
        queryParameters: {'nonce': nonce},
      );
      return BeaconPreviewResponse.fromJson(
        response.data as Map<String, dynamic>,
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  Future<PrepareTransferResponse> prepareDropTransfer({
    required double amountUsdc,
    required String receiverZendtag,
  }) async {
    return prepareTransfer(
      recipientZendtag: receiverZendtag,
      amountUsdc: amountUsdc,
    );
  }

  Future<DropExecuteResponse> executeDropTransfer({
    required GattPayload beacon,
    required double amountUsdc,
    required String partiallySignedTxB64,
    String? note,
  }) async {
    try {
      final response = await _dio.post(
        '/api/zend/drop/execute',
        data: <String, dynamic>{
          'beacon_payload': beacon.toJson(),
          'amount_usdc': amountUsdc,
          'partially_signed_tx': partiallySignedTxB64,
          'note': note,
        }..removeWhere((_, v) => v == null),
        options: Options(
          receiveTimeout: const Duration(seconds: 90),
          sendTimeout: const Duration(seconds: 30),
        ),
      );
      return DropExecuteResponse.fromJson(
        response.data as Map<String, dynamic>,
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  // ── Telegram integration ───────────────────────────────────────────────────

  /// Create a Telegram pending intent (send to a non-Zend TG user).
  Future<Map<String, dynamic>> createTelegramIntent({
    required String recipientTgUsername,
    required double amountUsdc,
    required String encryptedDelegation,
    required String ekPub,
    required String ekPrivForLink,
    String? note,
  }) async {
    try {
      final response = await _dio.post(
        '/api/zend/tg/intents',
        data: {
          'recipient_tg_username': recipientTgUsername,
          'amount_usdc': amountUsdc,
          'encrypted_delegation': encryptedDelegation,
          'ek_pub': ekPub,
          'ek_priv_for_link': ekPrivForLink,
          'note': note,
        }..removeWhere((_, v) => v == null),
        options: Options(receiveTimeout: const Duration(seconds: 30)),
      );
      return response.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }

  /// Store a pending signed tx for the native app signing bridge.
  Future<void> storePendingSignedTx({
    required String sessionId,
    required String partiallySignedTx,
  }) async {
    try {
      await _dio.post(
        '/api/zend/tg/pending-tx',
        data: {
          'session_id': sessionId,
          'partially_signed_tx': partiallySignedTx,
        },
      );
    } on DioException catch (e) {
      throw e.error ?? e;
    }
  }
}

/// A network exception that carries the original underlying error for debugging.
class _DetailedNetworkException extends NetworkException {
  _DetailedNetworkException(this._message, this.innerError);

  final String _message;
  final Object? innerError;

  @override
  String get userMessage => _message;

  @override
  String toString() => 'NetworkException($innerError): $_message';
}

/// A ZendAppKit validation failure with every problem listed.
class AppKitValidationException implements Exception {
  const AppKitValidationException(this.message, this.errors);
  final String message;
  final List<String> errors;
  @override
  String toString() => message;
}

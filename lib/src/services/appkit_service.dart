import '../models/discover_models.dart';
import 'api_client.dart';

/// What the client needs to open a ZApp (from `/apps/by-slug/:slug`).
class ZAppDescriptor {
  ZAppDescriptor(this.raw);
  final Map<String, dynamic> raw;

  String get slug => raw['slug'] as String;
  String get name => raw['name'] as String;
  String? get iconUrl => raw['icon_url'] as String?;
  bool get reviewed => raw['reviewed'] == true;

  /// The app's own colour (`#rrggbb`) from its manifest, when it has one.
  String? get brandColor => raw['brand_color'] as String?;

  /// True when the app allows Zend's frame, so it can open at `<slug>.z.usezend.app`.
  bool get standalone => raw['standalone'] == true;

  /// "Made by Tunde. Not checked by Zend." for unreviewed apps; null when reviewed.
  String? get trustLabel => raw['trust_label'] as String?;

  /// Who made it, from the manifest's `developer.name` (public apps).
  String? get developerName => (raw['developer'] as Map?)?['name'] as String?;

  /// `app` | `checked` | `none`: how results are decided.
  String get results => raw['results'] as String? ?? 'none';

  /// Plain-language line about results, or null when there are none.
  String? get resultsLine => switch (results) {
    'checked' => 'Checked afterwards so nobody can cheat',
    'app' => 'Results decided by $name',
    _ => null,
  };
  /// @handle of the app's own bot, which may message people who connect the app.
  String? get botHandle => (raw['bot'] as Map?)?['handle'] as String?;
  String get custody => raw['custody'] as String? ?? 'contract';
  List<String> get origins => (raw['origins'] as List? ?? []).cast<String>();
  List<String> get permissions =>
      (raw['permissions'] as List? ?? []).cast<String>();
  String get entry => raw['entry'] as String? ?? '/';
  List<Map<String, dynamic>> get chatActions =>
      (raw['chat_actions'] as List? ?? []).cast<Map<String, dynamic>>();

  Uri entryUri([String? path]) =>
      Uri.parse(origins.first).resolve(path ?? entry);

  /// True only for URLs on one of the app's registered origins.
  bool allows(Uri uri) => origins.any((o) {
    final u = Uri.parse(o);
    return uri.scheme == u.scheme && uri.host == u.host && uri.port == u.port;
  });
}

class ZAppPayCheck {
  const ZAppPayCheck({
    required this.ticket,
    required this.amountUsd,
    this.priceNgn,
    this.allowanceOk = false,
  });
  final String ticket;
  final double amountUsd;
  final double? priceNgn;

  /// The person's allowance for this app covers this payment (R6), so it can
  /// go through without the confirm sheet. Decided by Zend's server.
  final bool allowanceOk;
}

class AppKitService {
  AppKitService(this._api);
  final ApiClient _api;

  Future<ZAppDescriptor> descriptor(String slug) async =>
      ZAppDescriptor(await _api.appkit('GET', '/apps/by-slug/$slug'));

  /// Returns a session, or `{needs_consent: true}` on first use.
  Future<Map<String, dynamic>> session(String slug) =>
      _api.appkit('GET', '/apps/by-slug/$slug/session');

  Future<Map<String, dynamic>> connect(
    String slug, {
    required List<String> scopes,
    required bool allowPosting,
    bool shareWithFriends = false,
  }) => _api.appkit('POST', '/apps/by-slug/$slug/connect', {
    'scopes': scopes,
    'allow_posting': allowPosting,
    'share_with_friends': allowPosting && shareWithFriends,
  });

  /// Lets friends see (or stops them seeing) this app's feed cards for the user.
  Future<void> setShareWithFriends(String slug, bool value) => _api.appkit(
    'PATCH',
    '/me/connected-apps/$slug',
    {'share_with_friends': value},
  );

  Future<void> disconnect(String slug) =>
      _api.appkit('DELETE', '/apps/by-slug/$slug/grant');

  /// The Discover tab: the same shelves as the web store, with this person's
  /// "your people" and "connected" fields filled in (zend-discover D8).
  Future<StoreHome> discoverHome() async =>
      StoreHome.fromJson(await _api.appkit('GET', '/apps/store/home'));

  /// One app's detail page.
  Future<StoreDetail> storeApp(String slug) async => StoreDetail.fromJson(
    await _api.appkit('GET', '/apps/store/apps/${Uri.encodeComponent(slug)}'),
  );

  /// A public listing page, for the welcome screen before sign-in (works signed out).
  Future<StoreDetail> publicStoreApp(String slug) async => StoreDetail.fromJson(
    await _api.appkit('GET', '/store/apps/${Uri.encodeComponent(slug)}'),
  );

  /// Apps in one category, 24 at a time. `sort` is popular, new or name.
  Future<StorePage> storeApps({
    String? category,
    String sort = 'popular',
    String? cursor,
  }) async {
    final q = {
      'category': ?category,
      'sort': sort,
      'cursor': ?cursor,
      'limit': '24',
    };
    return StorePage.fromJson(
      await _api.appkit('GET', '/store/apps?${Uri(queryParameters: q).query}'),
    );
  }

  /// Search by name, developer, category and description. Ranking is the server's.
  Future<List<StoreCard>> storeSearch(String term, {int limit = 24}) async {
    final r = await _api.appkit(
      'GET',
      '/store/search?${Uri(queryParameters: {'q': term, 'limit': '$limit'}).query}',
    );
    return [
      for (final a in (r['apps'] as List? ?? const []))
        if (a is Map) StoreCard.fromJson(Map<String, dynamic>.from(a)),
    ];
  }

  /// Approves signing in to Zend Discover on the web. Returns where to send the
  /// person: the store's own address, with a one-time code (design D6).
  Future<String> authorizeDiscover({
    required String state,
    required String challenge,
    required String returnTo,
  }) async {
    final r = await _api.appkit('POST', '/apps/store/authorize', {
      'state': state,
      'code_challenge': challenge,
      'redirect_uri': returnTo,
    });
    return r['redirect_to'] as String;
  }

  /// Browsers the person is signed in to Discover on.
  Future<List<Map<String, dynamic>>> discoverSessions() async =>
      ((await _api.appkit('GET', '/apps/store/sessions'))['sessions']
                  as List? ??
              [])
          .cast<Map<String, dynamic>>();

  Future<void> signOutDiscoverSession(String id) =>
      _api.appkit('DELETE', '/apps/store/sessions/$id');

  Future<void> signOutDiscoverEverywhere() =>
      _api.appkit('DELETE', '/apps/store/sessions');

  Future<List<Map<String, dynamic>>> connectedApps() async =>
      ((await _api.appkit('GET', '/me/connected-apps'))['apps'] as List? ?? [])
          .cast<Map<String, dynamic>>();

  Future<Map<String, dynamic>> createInteraction(
    String slug,
    Map<String, dynamic> params,
  ) => _api.appkit('POST', '/apps/interactions', {...params, 'app': slug});

  Future<Map<String, dynamic>> getInteraction(String id) =>
      _api.appkit('GET', '/apps/interactions/$id');

  Future<Map<String, dynamic>> updateInteraction(
    String id,
    Map<String, dynamic> params,
  ) => _api.appkit('PATCH', '/apps/interactions/$id', params);

  Future<Map<String, dynamic>> postCard(Map<String, dynamic> params) =>
      _api.appkit('POST', '/apps/cards', params);

  /// Adds someone the user shared [interactionId] with (owambe-core R1).
  Future<Map<String, dynamic>> connectPerson(
    String slug, {
    required String appUserId,
    required String interactionId,
    String? note,
  }) => _api.appkit('POST', '/apps/people/connect', {
    'app': slug,
    'app_user_id': appUserId,
    'interaction_id': interactionId,
    'note': ?note,
  });

  /// The chat with someone the user already chats with: `room_id` and
  /// `counterparty`, for the client only (owambe-core R2).
  Future<Map<String, dynamic>> chatWith(String slug, String appUserId) =>
      _api.appkit('POST', '/apps/people/chat', {
        'app': slug,
        'app_user_id': appUserId,
      });

  Future<List<Map<String, dynamic>>> feed() async =>
      ((await _api.appkit('GET', '/apps/feed'))['cards'] as List? ?? [])
          .cast<Map<String, dynamic>>();

  /// Returns a one-time ticket, or throws if the app's limits don't allow it.
  /// Checks an app payment against its limits and returns the ticket plus the
  /// exact dollar amount to send. With [priceNgn], Zend converts at the current
  /// rate and the result also carries the Naira price.
  Future<ZAppPayCheck> payCheck(
    String slug, {
    double? amountUsd,
    double? priceNgn,
    required String to,
    String? reference,
    String? interactionId,
  }) async {
    final r = await _api.appkit('POST', '/apps/by-slug/$slug/pay-check', {
      'amount_usd': ?amountUsd,
      'price_ngn': ?priceNgn,
      'to': to,
      'reference': ?reference,
      'interaction_id': ?interactionId,
    });
    return ZAppPayCheck(
      ticket: r['ticket'] as String,
      amountUsd: (r['amount_usd'] as num).toDouble(),
      priceNgn: (r['price_ngn'] as num?)?.toDouble(),
      allowanceOk: r['allowance_ok'] == true,
    );
  }

  /// Spend allowances (R6).
  Future<Map<String, dynamic>?> getAllowance(String slug) async =>
      (await _api.appkit('GET', '/apps/by-slug/$slug/allowance'))['allowance']
          as Map<String, dynamic>?;
  Future<Map<String, dynamic>?> setAllowance(
    String slug, {
    required double perPaymentNgn,
    required double perDayNgn,
  }) async =>
      (await _api.appkit('POST', '/apps/by-slug/$slug/allowance', {
            'per_payment_ngn': perPaymentNgn,
            'per_day_ngn': perDayNgn,
          }))['allowance']
          as Map<String, dynamic>?;
  Future<void> revokeAllowance(String slug) =>
      _api.appkit('DELETE', '/apps/by-slug/$slug/allowance');

  Future<void> payReport(
    String slug, {
    required String ticket,
    required String transferId,
  }) => _api.appkit('POST', '/apps/by-slug/$slug/pay-report', {
    'ticket': ticket,
    'transfer_id': transferId,
  });
}

/// What `GET /apps/store/home` and `/apps/store/apps/:slug` return (zend-discover design D2, D8).
/// The server builds these; the screens only draw them. Parsing is forgiving: a missing or odd
/// field becomes an empty value, never a crash.
library;

List<T> _list<T>(Object? v, T Function(Map<String, dynamic>) f) => v is List
    ? [for (final e in v) if (e is Map) f(Map<String, dynamic>.from(e))]
    : <T>[];

String? _str(Object? v) => v is String && v.trim().isNotEmpty ? v : null;

class StoreDeveloper {
  const StoreDeveloper({required this.name, required this.slug});
  final String name;
  final String slug;

  static StoreDeveloper? from(Object? v) {
    if (v is! Map) return null;
    final name = _str(v['name']);
    final slug = _str(v['slug']);
    return name == null || slug == null
        ? null
        : StoreDeveloper(name: name, slug: slug);
  }
}

/// One app in a shelf, list or search result.
class StoreCard {
  const StoreCard({
    required this.slug,
    required this.name,
    this.tagline,
    this.iconUrl,
    this.category = 'tools',
    this.developer,
    this.peopleUsing = 0,
    this.peopleLabel = 'New',
    this.results,
    this.preview,
    this.brandColor,
    this.friendsUsing = 0,
    this.connected = false,
  });

  final String slug;
  final String name;
  final String? tagline;
  final String? iconUrl;
  final String category;
  final StoreDeveloper? developer;
  final int peopleUsing;

  /// "New", "128 people use this", "1.2K people use this". Written by the server.
  final String peopleLabel;

  /// `app`, `checked` or null.
  final String? results;

  /// 480 px preview of the first screenshot.
  final String? preview;

  /// The app's own colour (`#rrggbb`), when its manifest sets one.
  final String? brandColor;
  final int friendsUsing;
  final bool connected;

  /// "3 of your people" when the viewer has people on it, otherwise the server's label.
  String get socialLine => friendsUsing > 0
      ? (friendsUsing == 1
            ? '1 of your people uses this'
            : '$friendsUsing of your people use this')
      : peopleLabel;

  factory StoreCard.fromJson(Map<String, dynamic> j) => StoreCard(
    slug: j['slug'] as String? ?? '',
    name: j['name'] as String? ?? '',
    tagline: _str(j['tagline']),
    iconUrl: _str(j['icon_url']),
    category: _str(j['category']) ?? 'tools',
    developer: StoreDeveloper.from(j['developer']),
    peopleUsing: (j['people_using'] as num?)?.toInt() ?? 0,
    peopleLabel: _str(j['people_label']) ?? 'New',
    results: _str(j['results']),
    preview: _str(j['preview']),
    brandColor: _str(j['brand_color']),
    friendsUsing: (j['friends_using'] as num?)?.toInt() ?? 0,
    connected: j['connected'] == true,
  );
}

class StoreHero {
  const StoreHero({required this.card, this.blurb});
  final StoreCard card;
  final String? blurb;

  factory StoreHero.fromJson(Map<String, dynamic> j) =>
      StoreHero(card: StoreCard.fromJson(j), blurb: _str(j['blurb']));
}

class StoreShelf {
  const StoreShelf({
    required this.key,
    required this.title,
    required this.total,
    required this.apps,
  });
  final String key;
  final String title;
  final int total;
  final List<StoreCard> apps;

  factory StoreShelf.fromJson(Map<String, dynamic> j) => StoreShelf(
    key: j['key'] as String? ?? '',
    title: j['title'] as String? ?? '',
    total: (j['total'] as num?)?.toInt() ?? 0,
    apps: _list(j['apps'], StoreCard.fromJson),
  );
}

class StoreCollection {
  const StoreCollection({
    required this.slug,
    required this.title,
    this.subtitle,
    required this.apps,
  });
  final String slug;
  final String title;
  final String? subtitle;
  final List<StoreCard> apps;

  factory StoreCollection.fromJson(Map<String, dynamic> j) => StoreCollection(
    slug: j['slug'] as String? ?? '',
    title: j['title'] as String? ?? '',
    subtitle: _str(j['subtitle']),
    apps: _list(j['apps'], StoreCard.fromJson),
  );
}

class StoreNav {
  const StoreNav({required this.key, required this.title, required this.count});
  final String key;
  final String title;
  final int count;

  factory StoreNav.fromJson(Map<String, dynamic> j) => StoreNav(
    key: j['key'] as String? ?? '',
    title: j['title'] as String? ?? '',
    count: (j['count'] as num?)?.toInt() ?? 0,
  );
}

class StoreHome {
  const StoreHome({
    this.featured = const [],
    this.yourPeople = const [],
    this.fresh = const [],
    this.popular = const [],
    this.categories = const [],
    this.collections = const [],
    this.all,
    this.nav = const [],
    this.total = 0,
  });

  final List<StoreHero> featured;
  final List<StoreCard> yourPeople;

  /// "New and noteworthy" (`new` on the wire).
  final List<StoreCard> fresh;
  final List<StoreCard> popular;
  final List<StoreShelf> categories;
  final List<StoreCollection> collections;

  /// Set instead of the shelves when fewer than 6 apps are listed.
  final List<StoreCard>? all;
  final List<StoreNav> nav;
  final int total;

  factory StoreHome.fromJson(Map<String, dynamic> j) => StoreHome(
    featured: _list(j['featured'], StoreHero.fromJson),
    yourPeople: _list(j['your_people'], StoreCard.fromJson),
    fresh: _list(j['new'], StoreCard.fromJson),
    popular: _list(j['popular'], StoreCard.fromJson),
    categories: _list(j['categories'], StoreShelf.fromJson),
    collections: _list(j['collections'], StoreCollection.fromJson),
    all: j['all'] is List ? _list(j['all'], StoreCard.fromJson) : null,
    nav: _list(j['nav'], StoreNav.fromJson),
    total: (j['total'] as num?)?.toInt() ?? 0,
  );
}

class StoreFact {
  const StoreFact({required this.value, required this.label});
  final String value;
  final String label;
}

class StoreShot {
  const StoreShot({
    required this.url,
    required this.thumbUrl,
    required this.width,
    required this.height,
  });
  final String url;
  final String thumbUrl;
  final int width;
  final int height;

  double get aspect => height == 0 ? 0.5 : width / height;
}

class StoreSafety {
  const StoreSafety({
    required this.reviewLabel,
    this.reviewDate,
    required this.money,
    this.lines = const [],
    this.results,
    this.bot,
  });
  final String reviewLabel;
  final String? reviewDate;
  final String money;
  final List<String> lines;
  final String? results;
  final String? bot;

  /// Whether the first line is the reassuring "can't move your money" one.
  bool get nothingMoves => money.contains("can't move your money");

  factory StoreSafety.fromJson(Map<String, dynamic> j) {
    final review = j['review'] is Map ? j['review'] as Map : const {};
    return StoreSafety(
      reviewLabel: _str(review['label']) ?? 'Checked by Zend',
      reviewDate: _str(review['date']),
      money: _str(j['money']) ?? '',
      lines: [
        for (final l in (j['lines'] as List? ?? const []))
          if (l is String) l,
      ],
      results: _str(j['results']),
      bot: _str(j['bot']),
    );
  }
}

class StoreInfo {
  const StoreInfo({
    this.developer,
    this.categoryTitle = '',
    this.listedSince,
    this.version,
    this.website,
    this.support,
    this.privacy,
  });
  final StoreDeveloper? developer;
  final String categoryTitle;
  final String? listedSince;
  final String? version;
  final String? website;
  final String? support;
  final String? privacy;

  factory StoreInfo.fromJson(Map<String, dynamic> j) => StoreInfo(
    developer: StoreDeveloper.from(j['developer']),
    categoryTitle: j['category_title'] as String? ?? '',
    listedSince: _str(j['listed_since']),
    version: _str(j['version']),
    website: _str(j['website']),
    support: _str(j['support']),
    privacy: _str(j['privacy']),
  );
}

class StoreWhatsNew {
  const StoreWhatsNew({this.version, required this.date, required this.text});
  final String? version;
  final String date;
  final String text;
}

class StoreDetail {
  const StoreDetail({
    required this.card,
    this.about,
    this.whatsNew,
    this.screenshots = const [],
    this.facts = const [],
    required this.safety,
    this.info = const StoreInfo(),
    this.moreFromDeveloper = const [],
    this.similar = const [],
    this.shareUrl = '',
    this.standalone = false,
  });

  final StoreCard card;
  final String? about;
  final StoreWhatsNew? whatsNew;
  final List<StoreShot> screenshots;
  final List<StoreFact> facts;
  final StoreSafety safety;
  final StoreInfo info;
  final List<StoreCard> moreFromDeveloper;
  final List<StoreCard> similar;
  final String shareUrl;

  /// Opens at `<slug>.z.usezend.app` (the app allows Zend's frame).
  final bool standalone;

  factory StoreDetail.fromJson(Map<String, dynamic> j) {
    final wn = j['whats_new'];
    return StoreDetail(
      card: StoreCard.fromJson(j),
      about: _str(j['about']),
      whatsNew: wn is Map && _str(wn['text']) != null
          ? StoreWhatsNew(
              version: _str(wn['version']),
              date: wn['date'] as String? ?? '',
              text: wn['text'] as String,
            )
          : null,
      screenshots: _list(
        j['screenshots'],
        (s) => StoreShot(
          url: s['url'] as String? ?? '',
          thumbUrl: s['thumb_url'] as String? ?? s['url'] as String? ?? '',
          width: (s['width'] as num?)?.toInt() ?? 0,
          height: (s['height'] as num?)?.toInt() ?? 0,
        ),
      ),
      facts: _list(
        j['facts'],
        (f) => StoreFact(
          value: f['value'] as String? ?? '',
          label: f['label'] as String? ?? '',
        ),
      ),
      safety: StoreSafety.fromJson(
        j['safety'] is Map ? Map<String, dynamic>.from(j['safety'] as Map) : {},
      ),
      info: j['information'] is Map
          ? StoreInfo.fromJson(Map<String, dynamic>.from(j['information'] as Map))
          : const StoreInfo(),
      moreFromDeveloper: _list(j['more_from_developer'], StoreCard.fromJson),
      similar: _list(j['similar'], StoreCard.fromJson),
      shareUrl: j['share_url'] as String? ?? '',
      standalone: j['standalone'] == true,
    );
  }
}

/// A page of apps from `GET /store/apps` (category pages and "See all").
class StorePage {
  const StorePage({required this.apps, required this.total, this.nextCursor});
  final List<StoreCard> apps;
  final int total;
  final String? nextCursor;

  factory StorePage.fromJson(Map<String, dynamic> j) => StorePage(
    apps: _list(j['apps'], StoreCard.fromJson),
    total: (j['total'] as num?)?.toInt() ?? 0,
    nextCursor: _str(j['next_cursor']),
  );
}

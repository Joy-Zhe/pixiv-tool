import '../../domain/contracts.dart';
import '../../domain/models.dart';
import '../network/pixiv_http_client.dart';
import '../network/request_cancellation.dart';

class PixivApiClient implements PixivApi {
  PixivApiClient(
    this._http, {
    String baseUrl = 'https://www.pixiv.net',
    this.detailCacheTtl = const Duration(minutes: 2),
  }) : _base = baseUrl.replaceFirst(RegExp(r'/$'), '');

  final PixivHttpClient _http;
  final String _base;
  final Duration detailCacheTtl;
  final _details = <String, (DateTime, IllustDetail)>{};
  final _inFlight = <String, _PendingDetail>{};
  int? _detailSession;

  @override
  Future<AccountProfile> getCurrentAccount() async {
    final json = await _http.getJson(
      Uri.parse('$_base/ajax/user/extra?lang=en'),
    );
    final body = _map(json['body']);
    final cookieId = RegExp(r'(?:^|;\s*)PHPSESSID=(\d+)_')
        .firstMatch(_http.cookie)
        ?.group(1);
    final id = _text(
      body['userId'] ?? body['id'] ?? json['userId'] ?? cookieId,
    );
    if (id.isEmpty) {
      throw const FormatException(
        'Unable to identify the current Pixiv account',
      );
    }
    var name = _text(body['userName'] ?? body['name']);
    var avatar = _text(
      body['profileImageUrl'] ?? body['imageBig'] ?? body['image'],
    );
    if (name.isEmpty) {
      try {
        final profileJson = await _http.getJson(
          Uri.parse('$_base/ajax/user/$id?full=1&lang=en'),
        );
        final profile = _map(profileJson['body']);
        name = _text(profile['name'] ?? profile['userName']);
        avatar = _text(profile['imageBig'] ?? profile['image'] ?? avatar);
      } on Object {
        // The session is valid even when the optional profile endpoint fails.
      }
    }
    return AccountProfile(
      id: id,
      name: name.isEmpty ? id : name,
      avatarUrl: avatar,
    );
  }

  @override
  Future<IllustDetail> getIllust(
    String pid, {
    RequestCancellation? cancellation,
  }) async {
    cancellation?.throwIfCancelled();
    if (!RegExp(r'^\d+$').hasMatch(pid)) {
      throw const FormatException('PID must contain digits only');
    }
    final generation = _http.sessionGeneration;
    if (_detailSession != generation) {
      _detailSession = generation;
      _details.clear();
      _inFlight.clear();
    }
    final cached = _details.remove(pid);
    if (cached != null && DateTime.now().isBefore(cached.$1)) {
      _details[pid] = cached;
      return cached.$2;
    }

    final pending = _inFlight.putIfAbsent(pid, () {
      final entry = _PendingDetail();
      entry.future = _fetchDetail(pid, entry.token)
          .then((detail) {
            // A missing count should still be retried on the next lookup.
            if (generation == _http.sessionGeneration &&
                !entry.token.isCancelled &&
                detail.likeCount != null &&
                detail.bookmarkCount != null) {
              _details[pid] = (DateTime.now().add(detailCacheTtl), detail);
              if (_details.length > 500) _details.remove(_details.keys.first);
            }
            return detail;
          })
          .whenComplete(() {
            if (_inFlight[pid] == entry) _inFlight.remove(pid);
          });
      return entry;
    });
    pending.readers++;
    try {
      return await (cancellation?.bind(pending.future) ?? pending.future);
    } finally {
      // A search and a download can share the same HTTP request.
      if (--pending.readers == 0 && _inFlight[pid] == pending) {
        _inFlight.remove(pid);
        pending.token.cancel();
      }
    }
  }

  Future<IllustDetail> _fetchDetail(
    String pid,
    RequestCancellation token,
  ) async {
    final json = await _http.getJson(
      Uri.parse('$_base/ajax/illust/$pid'),
      cancellation: token,
    );
    final body = _map(json['body']);
    final urls = _map(body['urls']);
    return IllustDetail(
      pid: _text(body['illustId'] ?? pid),
      title: _text(body['title']),
      authorId: _text(body['userId']),
      authorName: _text(body['userName']),
      pageCount: _integer(body['pageCount'], fallback: 1),
      type: _type(body['illustType']),
      thumbnailUrl: _text(
        urls['regular'] ?? urls['small'] ?? urls['thumb'] ?? urls['original'],
      ),
      likeCount: _nullableInteger(body['likeCount']),
      bookmarkCount: _nullableInteger(body['bookmarkCount']),
    );
  }

  @override
  Future<List<IllustPage>> getIllustPages(
    String pid, {
    RequestCancellation? cancellation,
  }) async {
    final json = await _http.getJson(
      Uri.parse('$_base/ajax/illust/$pid/pages'),
      cancellation: cancellation,
    );
    final body = json['body'];
    if (body is! List)
      throw const FormatException('Pixiv pages response is invalid');
    return body.indexed
        .map((entry) {
          final item = _map(entry.$2);
          final urls = _map(item['urls']);
          final original = _text(urls['original']);
          if (original.isEmpty)
            throw const FormatException('Original image URL is missing');
          return IllustPage(
            index: entry.$1,
            originalUrl: original,
            regularUrl: _text(urls['regular']).trim(),
          );
        })
        .toList(growable: false);
  }

  @override
  Future<PageResult<RankingItem>> getRanking(RankingQuery query) async {
    if (query.startPage < 1 || query.endPage < query.startPage) {
      throw const FormatException('Invalid ranking page range');
    }
    final items = <RankingItem>[];
    for (var page = query.startPage; page <= query.endPage; page++) {
      final mode = '${query.mode.name}${query.r18 ? '_r18' : ''}';
      final params = <String, String>{
        'mode': mode,
        'p': '$page',
        'format': 'json',
      };
      if (query.content != RankingContent.all)
        params['content'] = query.content.name;
      final json = await _http.getJson(
        Uri.parse('$_base/ranking.php').replace(queryParameters: params),
      );
      final contents = json['contents'];
      if (contents is! List) break;
      for (final raw in contents) {
        final item = _map(raw);
        items.add(
          RankingItem(
            pid: _text(item['illust_id']),
            title: _text(item['title']),
            rank: _integer(item['rank']),
            authorId: _text(item['user_id']),
            authorName: _text(item['user_name']),
            thumbnailUrl: _text(item['url']),
            type: _type(item['illust_type']),
          ),
        );
      }
      if (_isFalse(json['next'])) break;
    }
    return PageResult(items: items, total: items.length, hasMore: false);
  }

  @override
  Future<PageResult<BookmarkItem>> getBookmarks(BookmarkQuery query) async {
    final uri =
        Uri.parse('$_base/ajax/user/${query.accountId}/illusts/bookmarks')
            .replace(
              queryParameters: {
                'tag': query.tag,
                'offset': '${query.offset}',
                'limit': '${query.limit}',
                'rest': query.visibility == BookmarkVisibility.public
                    ? 'show'
                    : 'hide',
                'lang': 'en',
              },
            );
    final json = await _http.getJson(uri);
    final body = _map(json['body']);
    final works = body['works'];
    final total = int.tryParse(_text(body['total']));
    // A missing or truncated page must never be treated as an empty library.
    if (works is! List ||
        total == null ||
        total < 0 ||
        query.offset + works.length > total ||
        (works.isEmpty && query.offset < total)) {
      throw const FormatException('Pixiv bookmarks response is incomplete');
    }
    final items = <BookmarkItem>[];
    for (final raw in works) {
      final item = _map(raw);
      final pid = _text(item['id'] ?? item['illustId']);
      if (int.tryParse(pid) == null) {
        throw const FormatException('Invalid bookmark PID');
      }
      items.add(
        BookmarkItem(
          accountId: query.accountId,
          pid: pid,
          visibility: query.visibility,
          title: _text(item['title']),
          authorId: _text(item['userId']),
          authorName: _text(item['userName']),
          pageCount: _integer(item['pageCount'], fallback: 1),
          type: _type(item['illustType']),
          thumbnailUrl: _text(item['url'] ?? item['profileImageUrl']),
          tags: _tags(item['tags']),
        ),
      );
    }
    return PageResult(
      items: items,
      total: total,
      hasMore: query.offset + items.length < total,
    );
  }

  @override
  Future<PageResult<SearchItem>> search(
    SearchQuery query, {
    RequestCancellation? cancellation,
  }) async {
    if (query.keyword.trim().isEmpty) {
      throw const FormatException('Search keyword cannot be empty');
    }
    if (query.page < 1) {
      throw const FormatException('Search page must be positive');
    }
    final uri =
        Uri.parse(
          '$_base/ajax/search/artworks/${Uri.encodeComponent(query.keyword.trim())}',
        ).replace(
          queryParameters: {
            'word': query.keyword.trim(),
            'order': 'date_d',
            'mode': query.includeR18 ? 'all' : 'safe',
            'p': '${query.page}',
            's_mode': switch (query.mode) {
              SearchMode.tagPartial => 's_tag',
              SearchMode.tagExact => 's_tag_full',
              SearchMode.titleOrDescription => 's_tc',
            },
            'type': 'all',
            'ai_type': query.includeAi ? '0' : '1',
            'lang': 'en',
          },
        );
    final json = await _http.getJson(uri, cancellation: cancellation);
    final body = _map(json['body']);
    final section = _map(
      body['illustManga'] ?? body['illusts'] ?? body['works'],
    );
    final rawItems = section['data'] ?? section['works'] ?? body['data'];
    if (rawItems is! List) {
      throw const FormatException('Pixiv search response is invalid');
    }
    final items = <SearchItem>[];
    for (final raw in rawItems) {
      final item = _map(raw);
      final pid = _text(item['id'] ?? item['illustId'] ?? item['illust_id']);
      if (pid.isEmpty) continue;
      final urls = _map(item['urls'] ?? item['imageUrls']);
      items.add(
        SearchItem(
          pid: pid,
          title: _text(item['title']),
          authorId: _text(item['userId'] ?? item['user_id']),
          authorName: _text(item['userName'] ?? item['user_name']),
          pageCount: _integer(item['pageCount'], fallback: 1),
          type: _type(item['illustType'] ?? item['illust_type']),
          thumbnailUrl: _text(
            item['url'] ??
                urls['regular'] ??
                urls['small'] ??
                urls['thumb'] ??
                urls['original'],
          ),
          tags: _tags(item['tags']),
          likeCount: _nullableInteger(item['likeCount']),
          bookmarkCount: _nullableInteger(item['bookmarkCount']),
        ),
      );
    }
    final total = _integer(section['total'] ?? body['total']);
    final nextUrl = _text(
      section['nextUrl'] ?? section['next_url'] ?? body['nextUrl'],
    );
    final explicitHasMore = section['hasNext'] ?? section['hasMore'];
    final lastPage = _nullableInteger(
      section['lastPage'] ?? section['last_page'] ?? body['lastPage'],
    );
    const pageSize = 60;
    final hasMore = lastPage != null
        ? query.page < lastPage
        : explicitHasMore is bool
        ? explicitHasMore
        : nextUrl.isNotEmpty ||
              (total > 0
                  ? rawItems.isNotEmpty && query.page * pageSize < total
                  : rawItems.length >= pageSize);
    return PageResult(items: items, total: total, hasMore: hasMore);
  }

  static Map<String, dynamic> _map(Object? value) =>
      value is Map ? Map<String, dynamic>.from(value) : <String, dynamic>{};

  static String _text(Object? value) => value?.toString() ?? '';

  static int _integer(Object? value, {int fallback = 0}) =>
      value is num ? value.toInt() : int.tryParse(_text(value)) ?? fallback;

  static int? _nullableInteger(Object? value) {
    if (value == null) return null;
    if (value is num) return value.toInt();
    final parsed = int.tryParse(_text(value));
    return parsed;
  }

  static IllustType _type(Object? value) {
    final raw = _text(value).toLowerCase();
    if (raw == '2' || raw == 'ugoira') return IllustType.ugoira;
    if (raw == '1' || raw == 'manga') return IllustType.manga;
    return IllustType.illust;
  }

  static List<String> _tags(Object? value) {
    if (value is! List) return const [];
    return value
        .map((tag) {
          if (tag is Map) return _text(tag['tag'] ?? tag['name']);
          return _text(tag);
        })
        .where((tag) => tag.isNotEmpty)
        .toList(growable: false);
  }

  static bool _isFalse(Object? value) =>
      value == null || value == false || value == 'false';
}

class _PendingDetail {
  final token = RequestCancellation();
  late final Future<IllustDetail> future;
  int readers = 0;
}

/// Non-HTTP implementations can still use the original PixivApi contract.
extension CancellablePixivApi on PixivApi {
  Future<IllustDetail> fetchIllust(
    String pid,
    RequestCancellation cancellation,
  ) {
    final api = this;
    return api is PixivApiClient
        ? api.getIllust(pid, cancellation: cancellation)
        : api.getIllust(pid);
  }

  Future<List<IllustPage>> fetchIllustPages(
    String pid,
    RequestCancellation cancellation,
  ) {
    final api = this;
    return api is PixivApiClient
        ? api.getIllustPages(pid, cancellation: cancellation)
        : api.getIllustPages(pid);
  }

  Future<PageResult<SearchItem>> fetchSearch(
    SearchQuery query,
    RequestCancellation cancellation,
  ) {
    final api = this;
    return api is PixivApiClient
        ? api.search(query, cancellation: cancellation)
        : api.search(query);
  }
}

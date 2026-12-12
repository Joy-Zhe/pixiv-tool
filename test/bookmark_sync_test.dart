import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:pixiv_tool/domain/contracts.dart';
import 'package:pixiv_tool/domain/models.dart';
import 'package:pixiv_tool/infrastructure/database/app_database.dart';
import 'package:pixiv_tool/infrastructure/network/pixiv_http_client.dart';
import 'package:pixiv_tool/infrastructure/pixiv/bookmark_repository_impl.dart';
import 'package:pixiv_tool/infrastructure/pixiv/pixiv_api_client.dart';

class _Api extends Mock implements PixivApi {}

class _Http extends Mock implements PixivHttpClient {}

const _query = BookmarkQuery(
  accountId: '42',
  visibility: BookmarkVisibility.public,
);
const _all = BookmarkFilter(
  accountId: '42',
  visibility: BookmarkVisibility.public,
);
const _tag = 'red "100%"';

BookmarkItem _item(
  String pid, {
  IllustType type = IllustType.illust,
  String tag = _tag,
}) => BookmarkItem(
  accountId: '42',
  pid: pid,
  visibility: BookmarkVisibility.public,
  title: pid,
  authorId: '7',
  authorName: 'artist',
  pageCount: 1,
  type: type,
  thumbnailUrl: '',
  tags: [tag],
);

PageResult<BookmarkItem> _page(
  List<BookmarkItem> items, {
  int? total,
  bool more = false,
}) => PageResult(items: items, total: total ?? items.length, hasMore: more);

void main() {
  setUpAll(() {
    registerFallbackValue(_query);
    registerFallbackValue(Uri());
  });

  test(
    'bookmark responses distinguish an empty library from malformed data',
    () async {
      final http = _Http();
      final client = PixivApiClient(http);
      for (final body in [
        {'total': 0},
        {'works': []},
        {'total': 3, 'works': []},
        {'total': -1, 'works': []},
        {
          'total': 1,
          'works': [{}],
        },
        {
          'total': 0,
          'works': [
            {'id': '1'},
          ],
        },
      ]) {
        when(() => http.getJson(any())).thenAnswer((_) async => {'body': body});
        await expectLater(client.getBookmarks(_query), throwsFormatException);
      }
      when(() => http.getJson(any())).thenAnswer(
        (_) async => {
          'body': {'total': '0', 'works': []},
        },
      );
      expect((await client.getBookmarks(_query)).items, isEmpty);
    },
  );

  group('atomic bookmark sync', () {
    late _Api api;
    late BookmarkRepositoryImpl repo;
    late AppDatabase db;

    setUp(() async {
      db = AppDatabase(executor: NativeDatabase.memory());
      addTearDown(db.close);
      api = _Api();
      repo = BookmarkRepositoryImpl(db, api);
      when(() => api.getBookmarks(any()))
          .thenAnswer((_) async => _page([_item('old')]));
      await repo.syncAll(_all);
    });

    test('only changed bookmarks are rewritten and tags follow updates and deletions', () async {
      expect(await repo.cachedTags(_all), [_tag]);
      await db.customStatement('CREATE TEMP TABLE changed(pid TEXT)');
      await db.customStatement(
        'CREATE TEMP TRIGGER log_writes AFTER UPDATE ON bookmarks '
        'BEGIN INSERT INTO changed VALUES (NEW.pid); END',
      );
      await repo.syncAll(_all);
      expect(await db.customSelect('SELECT * FROM changed').get(), isEmpty);
      when(() => api.getBookmarks(any()))
          .thenAnswer((_) async => _page([_item('old', tag: 'blue')]));
      await repo.syncAll(_all);
      expect(
        await db.customSelect('SELECT * FROM changed').get(),
        hasLength(1),
      );
      expect(await repo.cachedTags(_all), ['blue']);
      await repo.clearAccount('42');
      expect(await repo.cachedTags(_all), isEmpty);
    });

    test(
      'tagged downloads use current server pages and local type filter only',
      () async {
        const tagged = BookmarkFilter(
          accountId: '42',
          visibility: BookmarkVisibility.public,
          tag: _tag,
          type: IllustType.illust,
        );
        final offsets = <int>[];
        when(() => api.getBookmarks(any())).thenAnswer((invocation) async {
          final query = invocation.positionalArguments.single as BookmarkQuery;
          offsets.add(query.offset);
          expect(query.tag, _tag);
          return query.offset == 0
              ? _page(
                  [_item('manga', type: IllustType.manga)],
                  total: 2,
                  more: true,
                )
              : _page([_item('new')], total: 2);
        });
        final items = await repo.snapshotAll(tagged);
        expect(offsets, [0, 1]);
        expect(items.map((e) => e.pid), ['new']);
        // A partial tag query cannot evict a cached bookmark globally.
        expect((await repo.watchCached(_all).first).length, 3);
        expect(
          (await repo.watchCached(tagged).first).map((e) => e.pid),
          unorderedEquals(['old', 'new']),
        );
        const partialTag = BookmarkFilter(
          accountId: '42',
          visibility: BookmarkVisibility.public,
          tag: 'red',
        );
        expect(await repo.watchCached(partialTag).first, isEmpty);
      },
    );

    test('truncation, duplicate PIDs and total changes preserve the original cache', () async {
      for (final lastPage in [
        _page([], total: 2),
        _page([], total: 2, more: true),
        _page([_item('1')], total: 2),
        _page([_item('2')], total: 3, more: true),
      ]) {
        when(() => api.getBookmarks(any())).thenAnswer((invocation) async {
          final query = invocation.positionalArguments.single as BookmarkQuery;
          return query.offset == 0
              ? _page([_item('1')], total: 2, more: true)
              : lastPage;
        });
        await expectLater(repo.syncAll(_all), throwsFormatException);
        expect((await repo.watchCached(_all).first).single.pid, 'old');
      }
    });

    test(
      'stale filter does not fetch another page or replace the cache',
      () async {
        var current = true;
        var calls = 0;
        when(() => api.getBookmarks(any())).thenAnswer((_) async {
          calls++;
          current = false;
          return _page([_item('1')], total: 2, more: true);
        });
        await expectLater(
          repo.syncSnapshot(_all, isCurrent: () => current),
          throwsStateError,
        );
        expect(calls, 1);
        expect((await repo.watchCached(_all).first).single.pid, 'old');
      },
    );

    test('large and empty snapshots replace only the matching rows', () async {
      const count = 1100;
      when(() => api.getBookmarks(any())).thenAnswer((invocation) async {
        final query = invocation.positionalArguments.single as BookmarkQuery;
        final end = (query.offset + query.limit).clamp(0, count);
        return _page(
          [for (var i = query.offset; i < end; i++) _item('$i')],
          total: count,
          more: end < count,
        );
      });
      final result = await repo.syncAll(_all);
      expect(result.removed, 1);
      expect(result.received, count);
      final cached = <String>{};
      while (true) {
        final page = await repo.cachedPage(_all, cached.length);
        expect(page.items.length, page.hasMore ? 48 : count % 48);
        for (final item in page.items) {
          expect(cached.add(item.pid), isTrue);
        }
        if (!page.hasMore) break;
      }
      expect(cached.length, count);
      expect(await repo.cachedTags(_all), [_tag]);
      when(() => api.getBookmarks(any())).thenAnswer((_) async => _page([]));
      expect((await repo.syncAll(_all)).removed, count);
      expect(await repo.watchCached(_all).first, isEmpty);
    });
  });
}

import 'dart:convert';
import 'dart:math';

import 'package:drift/drift.dart';

import '../../domain/contracts.dart';
import '../../domain/models.dart';
import '../database/app_database.dart';

class BookmarkRepositoryImpl implements BookmarkRepository {
  BookmarkRepositoryImpl(this._database, this._api);

  final AppDatabase _database;
  final PixivApi _api;

  @override
  Stream<List<BookmarkItem>> watchCached(BookmarkFilter filter) =>
      _cachedQuery(filter).watch();

  Future<({List<BookmarkItem> items, bool hasMore})> cachedPage(
    BookmarkFilter filter,
    int offset,
  ) async {
    const limit = 48;
    final rows = await _cachedQuery(
      filter,
      limit: limit + 1,
      offset: offset,
    ).get();
    return (
      items: rows.length > limit ? rows.sublist(0, limit) : rows,
      hasMore: rows.length > limit,
    );
  }

  Future<List<String>> cachedTags(BookmarkFilter filter) => _database
      .customSelect(
        'SELECT DISTINCT tag FROM bookmark_tags WHERE account_id = ? AND visibility = ?',
        variables: [
          Variable.withString(filter.accountId),
          Variable.withString(filter.visibility.name),
        ],
      )
      .map((row) => row.read<String>('tag'))
      .get();

  Selectable<BookmarkItem> _cachedQuery(
    BookmarkFilter filter, {
    int? limit,
    int offset = 0,
  }) {
    final table = _database.bookmarks;
    final conditions = [
      'account_id = ?',
      'visibility = ?',
      if (filter.type != null) 'illust_type = ?',
      if (filter.tag.isNotEmpty) 'pid IN (SELECT pid FROM bookmark_tags WHERE account_id = ? AND visibility = ? AND tag = ?)',
    ];
    return _database
        .customSelect(
          'SELECT * FROM bookmarks WHERE ${conditions.join(' AND ')} '
          'ORDER BY synced_at DESC, rowid DESC '
          "${limit == null ? '' : 'LIMIT ? OFFSET ?'}",
          variables: [
            Variable.withString(filter.accountId),
            Variable.withString(filter.visibility.name),
            if (filter.type case final type?) Variable.withString(type.name),
            if (filter.tag.isNotEmpty) ...[
              Variable.withString(filter.accountId),
              Variable.withString(filter.visibility.name),
              Variable.withString(filter.tag),
            ],
            if (limit != null) ...[
              Variable.withInt(limit),
              Variable.withInt(offset),
            ],
          ],
          readsFrom: {table},
        )
        .map((row) => _fromRow(table.map(row.data)));
  }

  Future<PageResult<BookmarkItem>> _fetch(BookmarkFilter filter, int offset) =>
      _api.getBookmarks(
        BookmarkQuery(
          accountId: filter.accountId,
          visibility: filter.visibility,
          tag: filter.tag,
          offset: offset,
        ),
      );

  Future<PageResult<BookmarkItem>> loadPage(
    BookmarkFilter filter,
    int offset, {
    bool Function()? isCurrent,
  }) async {
    final result = await _fetch(filter, offset);
    if (isCurrent?.call() == false) return result;
    await _upsert(result.items);
    // The AJAX offset advances by the raw page size, before type filtering.
    return result;
  }

  @override
  Future<PageResult<BookmarkItem>> refreshFirstPage(BookmarkFilter filter) =>
      loadPage(filter, 0);

  @override
  Future<BookmarkSyncResult> syncAll(BookmarkFilter filter) async =>
      (await syncSnapshot(filter)).summary;

  Future<List<BookmarkItem>> snapshotAll(BookmarkFilter filter) async =>
      (await syncSnapshot(filter)).items;

  /// Keep network calls outside the transaction. Only a complete server
  /// snapshot can replace cached data or be submitted to the download queue.
  Future<({BookmarkSyncResult summary, List<BookmarkItem> items})> syncSnapshot(
    BookmarkFilter filter, {
    bool Function()? isCurrent,
  }) async {
    void checkCurrent() {
      if (isCurrent?.call() == false) {
        throw StateError('Bookmark request was superseded');
      }
    }

    final items = <BookmarkItem>[];
    final pids = <String>{};
    int? total;
    while (true) {
      checkCurrent();
      final page = await _fetch(filter, items.length);
      checkCurrent();
      total ??= page.total;
      final next = items.length + page.items.length;
      if (page.total != total ||
          next > total ||
          page.hasMore != (next < total) ||
          (page.hasMore && page.items.isEmpty) ||
          page.items.any((item) => !pids.add(item.pid))) {
        throw const FormatException('Inconsistent bookmark pagination');
      }
      items.addAll(page.items);
      if (!page.hasMore) break;
    }

    final removed = await _database.transaction(() async {
      // Bound the size of each Drift batch and notify watchers only on commit.
      const batchSize = 512;
      for (var offset = 0; offset < items.length; offset += batchSize) {
        checkCurrent();
        await _upsert(
          items.getRange(offset, min(offset + batchSize, items.length)),
        );
      }
      checkCurrent();
      if (filter.tag.isNotEmpty) return 0;
      // One parameter avoids SQLite's variable limit on large libraries.
      return _database.customUpdate(
        'DELETE FROM bookmarks WHERE account_id = ? AND visibility = ? '
        'AND pid NOT IN (SELECT value FROM json_each(?))',
        variables: [
          Variable.withString(filter.accountId),
          Variable.withString(filter.visibility.name),
          Variable.withString(jsonEncode(pids.toList(growable: false))),
        ],
        updates: {_database.bookmarks},
      );
    });
    return (
      summary: BookmarkSyncResult(received: items.length, removed: removed),
      items: filter.type == null
          ? items
          : items
                .where((item) => item.type == filter.type)
                .toList(growable: false),
    );
  }

  Future<void> clearAccount(String accountId) => (_database.delete(
    _database.bookmarks,
  )..where((row) => row.accountId.equals(accountId))).go();

  Future<void> _upsert(Iterable<BookmarkItem> items) async {
    final now = DateTime.now();
    await _database.batch((batch) {
      for (final item in items) {
        final row = BookmarksCompanion.insert(
          accountId: item.accountId,
          pid: item.pid,
          visibility: item.visibility.name,
          title: item.title,
          authorId: item.authorId,
          authorName: item.authorName,
          pageCount: item.pageCount,
          illustType: item.type.name,
          thumbnailUrl: item.thumbnailUrl,
          tagsJson: Value(jsonEncode(item.tags)),
          syncedAt: now,
        );
        batch.insert(
          _database.bookmarks,
          row,
          onConflict: DoUpdate<$BookmarksTable, Bookmark>.withExcluded(
            (_, _) => row,
            where: (old, next) =>
                (old.title.equalsExp(next.title) &
                        old.authorId.equalsExp(next.authorId) &
                        old.authorName.equalsExp(next.authorName) &
                        old.pageCount.equalsExp(next.pageCount) &
                        old.illustType.equalsExp(next.illustType) &
                        old.thumbnailUrl.equalsExp(next.thumbnailUrl) &
                        old.tagsJson.equalsExp(next.tagsJson))
                    .not(),
          ),
        );
      }
    });
  }

  static BookmarkItem _fromRow(Bookmark row) => BookmarkItem(
    accountId: row.accountId,
    pid: row.pid,
    visibility: BookmarkVisibility.values.byName(row.visibility),
    title: row.title,
    authorId: row.authorId,
    authorName: row.authorName,
    pageCount: row.pageCount,
    type: IllustType.values.byName(row.illustType),
    thumbnailUrl: row.thumbnailUrl,
    tags: (jsonDecode(row.tagsJson) as List).cast<String>(),
  );
}

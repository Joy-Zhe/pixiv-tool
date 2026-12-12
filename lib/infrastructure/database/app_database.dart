import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

part 'app_database.g.dart';

class Accounts extends Table {
  TextColumn get id => text()();
  TextColumn get name => text()();
  TextColumn get avatarUrl => text().withDefault(const Constant(''))();
  DateTimeColumn get updatedAt => dateTime()();

  @override
  Set<Column<Object>> get primaryKey => {id};
}

class Bookmarks extends Table {
  TextColumn get accountId => text()();
  TextColumn get pid => text()();
  TextColumn get visibility => text()();
  TextColumn get title => text()();
  TextColumn get authorId => text()();
  TextColumn get authorName => text()();
  IntColumn get pageCount => integer()();
  TextColumn get illustType => text()();
  TextColumn get thumbnailUrl => text()();
  TextColumn get tagsJson => text().withDefault(const Constant('[]'))();
  DateTimeColumn get syncedAt => dateTime()();

  @override
  Set<Column<Object>> get primaryKey => {accountId, pid, visibility};
}

class DownloadJobs extends Table {
  TextColumn get id => text()();
  TextColumn get accountId => text().nullable()();
  TextColumn get source => text()();
  TextColumn get pid => text()();
  TextColumn get title => text()();
  TextColumn get authorId => text()();
  TextColumn get authorName => text()();
  TextColumn get rootPath => text()();
  TextColumn get pathPrefix => text().withDefault(const Constant(''))();
  TextColumn get status => text()();
  TextColumn get errorCode => text().nullable()();
  TextColumn get errorMessage => text().withDefault(const Constant(''))();
  DateTimeColumn get createdAt => dateTime()();
  DateTimeColumn get updatedAt => dateTime()();

  @override
  Set<Column<Object>> get primaryKey => {id};
}

class DownloadFiles extends Table {
  TextColumn get id => text()();
  TextColumn get jobId => text().references(DownloadJobs, #id)();
  IntColumn get pageIndex => integer()();
  TextColumn get sourceUrl => text()();
  TextColumn get targetPath => text()();
  TextColumn get temporaryPath => text()();
  IntColumn get downloadedBytes => integer().withDefault(const Constant(0))();
  IntColumn get totalBytes => integer().withDefault(const Constant(0))();
  TextColumn get etag => text().nullable()();
  TextColumn get lastModified => text().nullable()();
  TextColumn get status => text()();
  IntColumn get retryCount => integer().withDefault(const Constant(0))();
  TextColumn get errorCode => text().nullable()();
  TextColumn get errorMessage => text().withDefault(const Constant(''))();

  @override
  Set<Column<Object>> get primaryKey => {id};
}

class Preferences extends Table {
  TextColumn get key => text()();
  TextColumn get value => text()();

  @override
  Set<Column<Object>> get primaryKey => {key};
}

@DriftDatabase(
  tables: [Accounts, Bookmarks, DownloadJobs, DownloadFiles, Preferences],
)
class AppDatabase extends _$AppDatabase {
  AppDatabase({QueryExecutor? executor}) : super(executor ?? _openConnection());

  @override
  int get schemaVersion => 2;

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (m) async {
      await m.createAll();
      await _createIndexes();
    },
    onUpgrade: (m, from, to) async {
      if (from < 2) {
        await transaction(() async {
          // Retain completed pages first, otherwise the most advanced copy.
          // Only remove duplicate metadata, never touch files on disk.
          await customStatement('''
            DELETE FROM download_files WHERE rowid IN (
              SELECT rid FROM (
                SELECT rowid AS rid, ROW_NUMBER() OVER (
                  PARTITION BY job_id, page_index
                  ORDER BY (status = 'completed') DESC, downloaded_bytes DESC, rowid DESC
                ) AS ordinal FROM download_files
              ) WHERE ordinal > 1
            )
          ''');
          await _createIndexes();
        });
      }
    },
  );

  Future<void> _createIndexes() async {
    await customStatement(
      'CREATE UNIQUE INDEX download_page '
      'ON download_files(job_id, page_index)',
    );
    await customStatement(
      'CREATE INDEX download_target '
      'ON download_files(target_path, status)',
    );
    await customStatement(
      'CREATE INDEX download_schedule '
      'ON download_jobs(account_id, status, created_at)',
    );
    await customStatement(
      'CREATE INDEX download_history '
      'ON download_jobs(account_id, created_at)',
    );
    await customStatement(
      'CREATE INDEX bookmark_listing '
      'ON bookmarks(account_id, visibility, synced_at)',
    );
    // Keep a searchable projection of the JSON tags, including v1 bookmarks.
    // SQLite maintains it in the same transaction as each cache write.
    await customStatement('''
      CREATE TABLE bookmark_tags (
        account_id TEXT NOT NULL, visibility TEXT NOT NULL,
        tag TEXT NOT NULL, pid TEXT NOT NULL,
        PRIMARY KEY(account_id, visibility, tag, pid)
      ) WITHOUT ROWID
    ''');
    await customStatement(
      'CREATE INDEX bookmark_tags_by_pid '
      'ON bookmark_tags(account_id, visibility, pid)',
    );
    await customStatement('''
      INSERT OR IGNORE INTO bookmark_tags
      SELECT b.account_id, b.visibility, tags.value, b.pid
      FROM bookmarks b, json_each(
        CASE WHEN json_valid(b.tags_json) THEN b.tags_json ELSE '[]' END
      ) tags WHERE tags.type = 'text'
    ''');
    const addTags = '''
      INSERT OR IGNORE INTO bookmark_tags
      SELECT NEW.account_id, NEW.visibility, value, NEW.pid
      FROM json_each(NEW.tags_json) WHERE type = 'text';
    ''';
    const removeTags = '''
      DELETE FROM bookmark_tags WHERE account_id = OLD.account_id
        AND visibility = OLD.visibility AND pid = OLD.pid;
    ''';
    await customStatement(
      'CREATE TRIGGER insert_bookmark_tags AFTER INSERT ON bookmarks BEGIN $addTags END',
    );
    await customStatement(
      'CREATE TRIGGER delete_bookmark_tags AFTER DELETE ON bookmarks BEGIN $removeTags END',
    );
    await customStatement('''
      CREATE TRIGGER update_bookmark_tags AFTER UPDATE OF tags_json ON bookmarks
      WHEN OLD.tags_json <> NEW.tags_json BEGIN $removeTags $addTags END
    ''');
  }

  Future<void> recoverInterruptedJobs() async {
    await (update(
      downloadJobs,
    )..where((row) => row.status.isIn(['resolving', 'downloading']))).write(
      DownloadJobsCompanion(
        status: const Value('paused'),
        updatedAt: Value(DateTime.now()),
      ),
    );
    await (update(downloadFiles)
          ..where((row) => row.status.equals('downloading')))
        .write(const DownloadFilesCompanion(status: Value('paused')));
  }

  static LazyDatabase _openConnection() => LazyDatabase(() async {
    final base = await getApplicationSupportDirectory();
    final directory = Directory(p.join(base.path, 'PixivTool'));
    await directory.create(recursive: true);
    return NativeDatabase.createInBackground(
      File(p.join(directory.path, 'pixiv_tool.sqlite')),
    );
  });
}

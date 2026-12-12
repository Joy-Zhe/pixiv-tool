import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:pixiv_tool/domain/contracts.dart';
import 'package:pixiv_tool/domain/models.dart';
import 'package:pixiv_tool/infrastructure/database/app_database.dart';
import 'package:pixiv_tool/infrastructure/downloads/persistent_download_queue.dart';
import 'package:pixiv_tool/infrastructure/network/pixiv_http_client.dart';

class _Api extends Mock implements PixivApi {}

class _V1Database extends AppDatabase {
  _V1Database(File file) : super(executor: NativeDatabase(file));
  @override
  int get schemaVersion => 1;
  @override
  MigrationStrategy get migration => MigrationStrategy();
}

DownloadJobsCompanion _job(String id, String status, {String owner = 'A'}) =>
    DownloadJobsCompanion.insert(
      id: id,
      accountId: Value(owner),
      source: 'pid',
      pid: id,
      title: id,
      authorId: '7',
      authorName: 'artist',
      rootPath: '.',
      status: status,
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
    );

DownloadFilesCompanion _file(String id, String status, int bytes) =>
    DownloadFilesCompanion.insert(
      id: id,
      jobId: '1',
      pageIndex: 0,
      sourceUrl: 'https://example.invalid/p0',
      targetPath: 'p0.jpg',
      temporaryPath: 'p0.jpg.part',
      status: status,
      downloadedBytes: Value(bytes),
      totalBytes: const Value(256),
    );

void main() {
  test(
    'v1 migration retains the best page and enforces one record per page',
    () async {
      final dir = await Directory.systemTemp.createTemp('pixiv-migration-');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/v1.sqlite');
      final old = _V1Database(file);
      await old
          .into(old.bookmarks)
          .insert(
            BookmarksCompanion.insert(
              accountId: 'A',
              pid: '1',
              visibility: 'public',
              title: 'legacy',
              authorId: '7',
              authorName: 'artist',
              pageCount: 1,
              illustType: 'illust',
              thumbnailUrl: '',
              tagsJson: const Value('["red", "red", "蓝"]'),
              syncedAt: DateTime.utc(2026),
            ),
          );
      await old.into(old.downloadJobs).insert(_job('1', 'paused'));
      await old.into(old.downloadFiles).insert(_file('good', 'completed', 256));
      await old.into(old.downloadFiles).insert(_file('stale', 'paused', 32));
      await old.close();
      final upgraded = AppDatabase(executor: NativeDatabase(file));
      addTearDown(upgraded.close);
      final tags = await upgraded
          .customSelect('SELECT tag FROM bookmark_tags')
          .get();
      expect(
        tags.map((row) => row.read<String>('tag')),
        unorderedEquals(['red', '蓝']),
      );
      expect(
        (await upgraded.select(upgraded.downloadFiles).getSingle()).id,
        'good',
      );
      expect(
        (await upgraded.select(upgraded.downloadJobs).getSingle()).status,
        'paused',
      );
      await expectLater(
        upgraded
            .into(upgraded.downloadFiles)
            .insert(_file('dupe', 'pending', 0)),
        throwsA(anything),
      );
      expect(
        await upgraded
            .customSelect('PRAGMA integrity_check')
            .getSingle()
            .then((row) => row.data.values.single),
        'ok',
      );
    },
  );

  group('account-aware queue', () {
    late AppDatabase db;
    late PersistentDownloadQueue queue;
    late _Api api;
    setUp(() {
      db = AppDatabase(executor: NativeDatabase.memory());
      addTearDown(db.close);
      final http = PixivHttpClient(
        proxy: const ProxyConfig(mode: ProxyMode.direct),
      );
      addTearDown(http.close);
      api = _Api();
      when(() => api.getIllust(any())).thenAnswer(
        (call) async => IllustDetail(
          pid: call.positionalArguments.single as String,
          title: '',
          authorId: '7',
          authorName: '',
          pageCount: 1,
          type: IllustType.ugoira,
          thumbnailUrl: '',
        ),
      );
      queue = PersistentDownloadQueue(
        database: db,
        api: api,
        http: http,
        requireAccount: true,
      );
      addTearDown(queue.dispose);
    });

    test(
      'login starts only matching pending and authentication jobs',
      () async {
        await db.batch(
          (batch) => batch.insertAll(db.downloadJobs, [
            _job('1', 'paused'),
            _job('2', 'waitingForAuth'),
            _job('3', 'waitingForAuth', owner: 'B'),
            _job('4', 'pending', owner: 'B'),
            _job('5', 'downloading'),
          ]),
        );
        expect((await queue.watch().first).jobs, isEmpty);
        await queue.setAccount('A');
        await queue.resume('3');
        await queue.remove('4', deletePartialFiles: false);
        final view = await queue
            .watch()
            .firstWhere((x) => x.totals[DownloadStatus.skipped] == 1)
            .timeout(const Duration(seconds: 5));
        expect(view.jobs.map((j) => j.pid), unorderedEquals(['1', '2', '5']));
        expect(view.totals[DownloadStatus.paused], 2);
        expect(
          (await db.select(db.downloadJobs).get())
              .where((j) => j.accountId == 'B')
              .map((j) => j.status),
          unorderedEquals(['pending', 'waitingForAuth']),
        );
        await queue.setAccount('B');
        final other = await queue
            .watch()
            .firstWhere((x) => x.totals[DownloadStatus.skipped] == 2)
            .timeout(const Duration(seconds: 5));
        expect(other.jobs.map((j) => j.pid), unorderedEquals(['3', '4']));
        await queue.setAccount(null);
        expect((await queue.watch().first).jobs, isEmpty);
        verifyNever(() => api.getIllust('1'));
        verifyNever(() => api.getIllust('5'));
      },
    );

    test(
      'logout while resolving does not commit results from the old account',
      () async {
        final started = Completer<void>();
        final result = Completer<IllustDetail>();
        when(() => api.getIllust('10')).thenAnswer((_) {
          started.complete();
          return result.future;
        });
        await db.into(db.downloadJobs).insert(_job('10', 'pending'));
        await queue.setAccount('A');
        await started.future.timeout(const Duration(seconds: 3));
        await queue.setAccount(null);
        await queue.setAccount('B');
        result.complete(
          const IllustDetail(
            pid: '10',
            title: '',
            authorId: '7',
            authorName: '',
            pageCount: 1,
            type: IllustType.illust,
            thumbnailUrl: '',
          ),
        );
        expect((await queue.watch().first).jobs, isEmpty);
        expect(
          (await db.select(db.downloadJobs).getSingle()).status,
          'waitingForAuth',
        );
        verifyNever(() => api.getIllustPages(any()));
      },
    );

    test(
      'PID and search share work but a different root keeps its own job',
      () async {
        await db.into(db.downloadJobs).insert(_job('1', 'paused'));
        await queue.setAccount('A');
        DownloadRequest request(String root, {String owner = 'A'}) =>
            DownloadRequest(
              source: DownloadSource.search,
              rootPath: root,
              accountId: owner,
              candidates: const [
                DownloadCandidate(
                  pid: '1',
                  title: '',
                  authorId: '7',
                  authorName: 'artist',
                  type: IllustType.illust,
                ),
              ],
            );
        expect(await queue.enqueue(request('./')), ['1']);
        await expectLater(
          queue.enqueue(request('.', owner: 'B')),
          throwsStateError,
        );
        expect((await queue.enqueue(request('other'))).single, isNot('1'));
        final snapshot = await queue
            .watch()
            .firstWhere((x) => x.totals[DownloadStatus.skipped] == 1)
            .timeout(const Duration(seconds: 5));
        expect(snapshot.totalJobs, 2);
        expect(snapshot.totals[DownloadStatus.paused], 1);
      },
    );

    test(
      'pagination reports account-wide totals and stops polling when idle',
      () async {
        await db.batch(
          (batch) => batch.insertAll(db.downloadJobs, [
            for (int i = 1; i <= 105; i++) _job('$i', 'completed'),
            _job('106', 'completed', owner: 'B'),
          ]),
        );
        await db.into(db.downloadFiles).insert(_file('good', 'completed', 256));
        await queue.setAccount('A');
        final snapshots = <DownloadQueueSnapshot>[];
        final sub = queue.watch(page: 2).listen(snapshots.add);
        addTearDown(sub.cancel);
        await Future<void>.delayed(const Duration(milliseconds: 500));
        expect(snapshots.single.totalJobs, 105);
        expect(snapshots.single.jobs.length, 5);
        expect(snapshots.single.jobs.last.completedBytes, 256);
        await queue.remove('1', deletePartialFiles: false);
        expect((await queue.watch(page: 2).first).jobs.length, 4);
      },
    );
  });
}

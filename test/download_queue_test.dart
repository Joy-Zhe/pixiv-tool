import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:pixiv_tool/domain/contracts.dart';
import 'package:pixiv_tool/domain/models.dart';
import 'package:pixiv_tool/infrastructure/database/app_database.dart';
import 'package:pixiv_tool/infrastructure/downloads/persistent_download_queue.dart';
import 'package:pixiv_tool/infrastructure/network/pixiv_http_client.dart';

void main() {
  test('streams a file through the persistent queue', () async {
    final bytes = Uint8List.fromList(
      List.generate(256 * 1024, (index) => index % 251),
    );
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      request.response
        ..statusCode = HttpStatus.ok
        ..contentLength = bytes.length
        ..add(bytes);
      await request.response.close();
    });
    final temp = await Directory.systemTemp.createTemp('pixiv-tool-queue-');
    addTearDown(() => temp.delete(recursive: true));
    final database = AppDatabase(executor: NativeDatabase.memory());
    addTearDown(database.close);
    final http = PixivHttpClient(
      proxy: const ProxyConfig(mode: ProxyMode.direct),
      cookie: 'PHPSESSID=test',
    );
    final api = _DownloadApi(
      'http://${server.address.host}:${server.port}/100_p0.jpg',
    );
    final queue = PersistentDownloadQueue(
      database: database,
      api: api,
      http: http,
    );
    addTearDown(queue.dispose);

    final ids = await queue.enqueue(
      DownloadRequest(
        source: DownloadSource.pid,
        rootPath: temp.path,
        candidates: const [
          DownloadCandidate(
            pid: '100',
            title: 'test',
            authorId: '7',
            authorName: 'artist',
            type: IllustType.illust,
          ),
        ],
      ),
    );
    final snapshot = await queue
        .watch()
        .firstWhere(
          (value) => value.jobs.any(
            (job) =>
                job.id == ids.single && job.status == DownloadStatus.completed,
          ),
        )
        .timeout(const Duration(seconds: 10));
    final job = snapshot.jobs.singleWhere((item) => item.id == ids.single);
    expect(job.completedFiles, 1);
    final file = File(p.join(temp.path, '100', '100_p0.jpg'));
    expect(await file.readAsBytes(), bytes);
    expect(await File('${file.path}.part').exists(), isFalse);
  });

  test('search downloads use the PID root layout', () async {
    final bytes = Uint8List.fromList(
      List.generate(1024, (index) => index % 251),
    );
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      request.response
        ..statusCode = HttpStatus.ok
        ..contentLength = bytes.length
        ..add(bytes);
      await request.response.close();
    });
    final temp = await Directory.systemTemp.createTemp('pixiv-tool-search-');
    addTearDown(() => temp.delete(recursive: true));
    final database = AppDatabase(executor: NativeDatabase.memory());
    addTearDown(database.close);
    final http = PixivHttpClient(
      proxy: const ProxyConfig(mode: ProxyMode.direct),
      cookie: 'PHPSESSID=test',
    );
    final queue = PersistentDownloadQueue(
      database: database,
      api: _DownloadApi(
        'http://${server.address.host}:${server.port}/123_p0.jpg',
      ),
      http: http,
    );
    addTearDown(queue.dispose);

    final ids = await queue.enqueue(
      DownloadRequest(
        source: DownloadSource.search,
        rootPath: temp.path,
        candidates: const [
          DownloadCandidate(
            pid: '123',
            title: 'search result',
            authorId: '7',
            authorName: 'artist',
            type: IllustType.illust,
          ),
        ],
      ),
    );
    await queue
        .watch()
        .firstWhere(
          (value) => value.jobs.any(
            (job) =>
                job.id == ids.single && job.status == DownloadStatus.completed,
          ),
        )
        .timeout(const Duration(seconds: 10));
    expect(
      await File(p.join(temp.path, '123', '123_p0.jpg')).readAsBytes(),
      bytes,
    );
  });

  test('ugoira is recorded as skipped without an HTTP request', () async {
    final database = AppDatabase(executor: NativeDatabase.memory());
    addTearDown(database.close);
    final http = PixivHttpClient(
      proxy: const ProxyConfig(mode: ProxyMode.direct),
    );
    final queue = PersistentDownloadQueue(
      database: database,
      api: _DownloadApi(''),
      http: http,
    );
    addTearDown(queue.dispose);
    final ids = await queue.enqueue(
      const DownloadRequest(
        source: DownloadSource.bookmarkSelection,
        rootPath: '.',
        candidates: [
          DownloadCandidate(
            pid: '200',
            title: 'animation',
            authorId: '7',
            authorName: 'artist',
            type: IllustType.ugoira,
          ),
        ],
      ),
    );
    final value = await queue.watch().first;
    final job = value.jobs.singleWhere((item) => item.id == ids.single);
    expect(job.status, DownloadStatus.skipped);
    expect(job.errorCode, DownloadErrorCode.unsupportedType);
  });

  test('repairs a partial manifest and resumes its original page', () async {
    final bytes = Uint8List.fromList(
      List.generate(512 * 1024, (index) => index % 239),
    );
    const partialLength = 96 * 1024;
    String? receivedRange;
    String? receivedValidator;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      if (request.uri.path != '/300_p0.jpg') {
        request.response
          ..contentLength = bytes.length
          ..add(bytes);
        await request.response.close();
        return;
      }
      receivedRange = request.headers.value(HttpHeaders.rangeHeader);
      receivedValidator = request.headers.value(HttpHeaders.ifRangeHeader);
      request.response
        ..statusCode = HttpStatus.partialContent
        ..contentLength = bytes.length - partialLength
        ..headers.set(HttpHeaders.etagHeader, '"fixture-v1"')
        ..headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $partialLength-${bytes.length - 1}/${bytes.length}',
        )
        ..add(bytes.sublist(partialLength));
      await request.response.close();
    });
    final temp = await Directory.systemTemp.createTemp('pixiv-tool-resume-');
    addTearDown(() => temp.delete(recursive: true));
    final target = File(p.join(temp.path, '300', '300_p0.jpg'));
    final partial = File('${target.path}.part');
    await partial.parent.create(recursive: true);
    await partial.writeAsBytes(bytes.sublist(0, partialLength));
    final database = AppDatabase(executor: NativeDatabase.memory());
    addTearDown(database.close);
    final now = DateTime.now();
    await database
        .into(database.downloadJobs)
        .insert(
          DownloadJobsCompanion.insert(
            id: 'resume-job',
            source: DownloadSource.pid.name,
            pid: '300',
            title: 'resume',
            authorId: '7',
            authorName: 'artist',
            rootPath: temp.path,
            status: DownloadStatus.paused.name,
            createdAt: now,
            updatedAt: now,
          ),
        );
    await database
        .into(database.downloadFiles)
        .insert(
          DownloadFilesCompanion.insert(
            id: 'resume-file',
            jobId: 'resume-job',
            pageIndex: 0,
            sourceUrl:
                'http://${server.address.host}:${server.port}/300_p0.jpg',
            targetPath: target.path,
            temporaryPath: partial.path,
            downloadedBytes: const Value(partialLength),
            totalBytes: Value(bytes.length),
            etag: const Value('"fixture-v1"'),
            status: DownloadStatus.paused.name,
          ),
        );
    final http = PixivHttpClient(
      proxy: const ProxyConfig(mode: ProxyMode.direct),
      cookie: 'PHPSESSID=test',
    );
    final queue = PersistentDownloadQueue(
      database: database,
      api: _DownloadApi(
        'http://${server.address.host}:${server.port}/300_p0.jpg',
        pageCount: 3,
      ),
      http: http,
    );
    addTearDown(http.close);
    addTearDown(queue.dispose);

    await queue.initialize();
    await queue.resume('resume-job');
    await queue
        .watch()
        .firstWhere(
          (value) => value.jobs.any(
            (job) =>
                job.id == 'resume-job' &&
                job.status == DownloadStatus.completed,
          ),
        )
        .timeout(const Duration(seconds: 10));

    expect(receivedRange, 'bytes=$partialLength-');
    expect(receivedValidator, '"fixture-v1"');
    expect(await target.readAsBytes(), bytes);
    final view = (await queue.watch().first).jobs.single;
    expect(view.totalFiles, 3);
    expect(view.completedFiles, 3);
    for (var i = 1; i < 3; i++) {
      expect(
        await File(p.join(temp.path, '300', '300_p$i.jpg')).readAsBytes(),
        bytes,
      );
    }
  });

  group('persistent transfer recovery', () {
    late HttpServer server;
    late AppDatabase database;
    late Directory temp;
    late File target;
    late File partial;
    late String url;
    late PersistentDownloadQueue queue;

    setUp(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      url = 'http://${server.address.host}:${server.port}/400_p0.jpg';
      database = AppDatabase(executor: NativeDatabase.memory());
      addTearDown(database.close);
      temp = await Directory.systemTemp.createTemp('pixiv-tool-recovery-');
      addTearDown(() => temp.delete(recursive: true));
      target = File(p.join(temp.path, '400', '400_p0.jpg'));
      partial = File('${target.path}.part');
      await target.parent.create(recursive: true);
    });

    Future<void> seed(
      String id, {
      DownloadSource source = DownloadSource.pid,
    }) async {
      final now = DateTime.now();
      await database
          .into(database.downloadJobs)
          .insert(
            DownloadJobsCompanion.insert(
              id: id,
              source: source.name,
              pid: '400',
              title: 'fixture',
              authorId: '7',
              authorName: 'artist',
              rootPath: temp.path,
              status: DownloadStatus.pending.name,
              createdAt: now,
              updatedAt: now,
            ),
          );
    }

    Future<void> start({int pageCount = 1}) async {
      final http = PixivHttpClient(
        proxy: const ProxyConfig(mode: ProxyMode.direct),
        cookie: 'PHPSESSID=test',
      );
      addTearDown(http.close);
      queue = PersistentDownloadQueue(
        database: database,
        api: _DownloadApi(url, pageCount: pageCount),
        http: http,
      );
      addTearDown(queue.dispose);
      await queue.initialize();
    }

    Future<List<DownloadJobView>> finished() async {
      final value = await queue
          .watch()
          .firstWhere(
            (snapshot) =>
                snapshot.jobs.isNotEmpty &&
                snapshot.jobs.every(
                  (job) =>
                      job.status == DownloadStatus.completed ||
                      job.status == DownloadStatus.failed,
                ),
          )
          .timeout(const Duration(seconds: 10));
      return value.jobs;
    }

    test('rejects an empty manifest', () async {
      await seed('empty');
      await start(pageCount: 0);
      final job = (await finished()).single;
      expect(job.status, DownloadStatus.failed);
      expect(job.errorCode, DownloadErrorCode.invalidResponse);
      expect(job.totalFiles, 0);
    });

    test('a failed insert rolls back the whole manifest', () async {
      await seed('rollback');
      await database.customStatement('''
        CREATE TRIGGER fail_manifest_insert BEFORE INSERT ON download_files
        WHEN NEW.page_index = 1
        BEGIN SELECT RAISE(ABORT, 'fixture'); END;
      ''');
      await start(pageCount: 3);
      expect((await finished()).single.status, DownloadStatus.failed);
      expect(await database.select(database.downloadFiles).get(), isEmpty);
    });

    test(
      'legacy PID and search jobs share one write to the same path',
      () async {
        await seed('pid');
        await seed('search', source: DownloadSource.search);
        var requests = 0;
        server.listen((request) async {
          requests++;
          await Future<void>.delayed(const Duration(milliseconds: 50));
          request.response
            ..contentLength = 3
            ..add([1, 2, 3]);
          await request.response.close();
        });
        await start();
        final jobs = await finished();
        expect(jobs, hasLength(2));
        expect(
          jobs.map((job) => job.status),
          everyElement(DownloadStatus.completed),
        );
        expect(requests, 1);
        expect(await target.readAsBytes(), [1, 2, 3]);
        expect(await partial.exists(), isFalse);
      },
    );

    for (final issue in [
      'wrong start',
      'changed ETag',
      '416',
      'ignored range',
    ]) {
      test('restarts without mixing versions on $issue', () async {
        await seed('old');
        await partial.writeAsBytes([9, 9]);
        await database
            .into(database.downloadFiles)
            .insert(
              DownloadFilesCompanion.insert(
                id: 'old-page',
                jobId: 'old',
                pageIndex: 0,
                sourceUrl: url,
                targetPath: target.path,
                temporaryPath: partial.path,
                downloadedBytes: const Value(2),
                totalBytes: const Value(4),
                etag: const Value('"v1"'),
                status: DownloadStatus.pending.name,
              ),
            );
        final ranges = <String?>[];
        server.listen((request) async {
          final range = request.headers.value(HttpHeaders.rangeHeader);
          ranges.add(range);
          final response = request.response;
          if (range == null || issue == 'ignored range') {
            response
              ..contentLength = 4
              ..add([1, 2, 3, 4]);
          } else if (issue == '416') {
            response.statusCode = 416;
          } else {
            response
              ..statusCode = HttpStatus.partialContent
              ..headers.set(
                HttpHeaders.contentRangeHeader,
                issue == 'wrong start' ? 'bytes 1-2/4' : 'bytes 2-3/4',
              )
              ..headers.set(
                HttpHeaders.etagHeader,
                issue == 'changed ETag' ? '"v2"' : '"v1"',
              )
              ..contentLength = 2
              ..add([3, 4]);
          }
          await response.close();
        });
        await start();
        expect((await finished()).single.status, DownloadStatus.completed);
        expect(ranges, ['bytes=2-', if (issue != 'ignored range') null]);
        expect(await target.readAsBytes(), [1, 2, 3, 4]);
        expect(await partial.exists(), isFalse);
      });
    }

    test(
      'retries a truncated body from the written offset and new ETag',
      () async {
        await seed('interrupted');
        final ranges = <String?>[];
        String? validator;
        server.listen((request) async {
          ranges.add(request.headers.value(HttpHeaders.rangeHeader));
          if (ranges.length == 1) {
            // Close before the advertised Content-Length to simulate a dropped connection.
            final socket = await request.response.detachSocket(
              writeHeaders: false,
            );
            socket.add(
              ascii.encode(
                'HTTP/1.1 200 OK\r\nContent-Length: 6\r\nETag: "v1"\r\n'
                'Connection: close\r\n\r\nabc',
              ),
            );
            await socket.flush();
            await socket.close();
            return;
          }
          validator = request.headers.value(HttpHeaders.ifRangeHeader);
          request.response
            ..statusCode = HttpStatus.partialContent
            ..headers.set(HttpHeaders.contentRangeHeader, 'bytes 3-5/6')
            ..headers.set(HttpHeaders.etagHeader, '"v1"')
            ..contentLength = 3
            ..add(ascii.encode('def'));
          await request.response.close();
        });
        await start();
        final job = (await finished()).single;
        expect(job.status, DownloadStatus.completed, reason: job.errorMessage);
        expect(ranges, [null, 'bytes=3-']);
        expect(validator, '"v1"');
        expect(await target.readAsString(), 'abcdef');
        expect(await partial.exists(), isFalse);
      },
    );

    test(
      'can cancel a stalled response without deleting an existing target',
      () async {
        await seed('cancel');
        await target.writeAsBytes([7, 8, 9]);
        final started = Completer<void>();
        server.listen((request) async {
          request.response
            ..contentLength = 6
            ..add([1, 2, 3]);
          await request.response.flush();
          started.complete();
        });
        await start();
        await started.future.timeout(const Duration(seconds: 5));
        await queue
            .remove('cancel', deletePartialFiles: true)
            .timeout(const Duration(seconds: 5));
        expect(await target.readAsBytes(), [7, 8, 9]);
        expect(await partial.exists(), isFalse);
        expect((await queue.watch().first).jobs, isEmpty);
      },
    );
  });
}

class _DownloadApi implements PixivApi {
  _DownloadApi(this.url, {this.pageCount = 1});
  final String url;
  final int pageCount;

  @override
  Future<IllustDetail> getIllust(String pid) async => IllustDetail(
    pid: pid,
    title: 'test',
    authorId: '7',
    authorName: 'artist',
    pageCount: pageCount,
    type: IllustType.illust,
    thumbnailUrl: '',
  );

  @override
  Future<List<IllustPage>> getIllustPages(String pid) async => [
    for (var index = 0; index < pageCount; index++)
      IllustPage(
        index: index,
        originalUrl: url.replaceFirst('_p0.', '_p$index.'),
      ),
  ];

  @override
  Future<PageResult<BookmarkItem>> getBookmarks(BookmarkQuery query) =>
      throw UnimplementedError();
  @override
  Future<AccountProfile> getCurrentAccount() => throw UnimplementedError();
  @override
  Future<PageResult<RankingItem>> getRanking(RankingQuery query) =>
      throw UnimplementedError();
  @override
  Future<PageResult<SearchItem>> search(SearchQuery query) =>
      throw UnimplementedError();
}

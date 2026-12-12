import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math';

import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../domain/contracts.dart';
import '../../domain/models.dart';
import '../database/app_database.dart';
import '../network/pixiv_http_client.dart';
import '../network/request_cancellation.dart';
import '../pixiv/pixiv_api_client.dart';

class PersistentDownloadQueue implements DownloadQueue {
  PersistentDownloadQueue({
    required AppDatabase database,
    required PixivApi api,
    required PixivHttpClient http,
    int concurrency = 4,
    String? accountId,
    this.requireAccount = false,
  }) : _database = database,
       _api = api,
       _http = http,
       _accountId = accountId,
       _concurrency = concurrency.clamp(1, 8) {
    _filePermits = _PermitPool(_concurrency);
  }

  final AppDatabase _database;
  PixivApi _api;
  PixivHttpClient _http;
  final bool requireAccount;
  String? _accountId;
  int _concurrency;
  final _uuid = const Uuid();
  final _random = Random();
  final _metadataPermits = _PermitPool(2);
  late final _PermitPool _filePermits;
  final _updates = StreamController<void>.broadcast();
  final _controls = <String, _JobControl>{};
  final _targetLocks = <String, _PermitPool>{};
  Timer? _progressTimer;
  int _bytesSinceTick = 0;
  int _lastBytesPerSecond = 0;
  final _speedClock = Stopwatch();
  Future<void>? _initialization;
  bool _disposed = false;
  bool _pumping = false;
  bool _pumpAgain = false;
  bool _switching = false;

  bool get _enabled =>
      !_disposed && !_switching && (!requireAccount || _accountId != null);

  Expression<bool> _owned($DownloadJobsTable row) => _accountId == null
      ? row.accountId.isNull()
      : row.accountId.equals(_accountId!);

  Future<void> reconfigure({
    required PixivApi api,
    required PixivHttpClient http,
    int? concurrency,
  }) async {
    await pauseAll();
    _api = api;
    _http = http;
    if (concurrency != null) setConcurrency(concurrency);
  }

  void setConcurrency(int value) {
    _concurrency = value.clamp(1, 8);
    _filePermits.limit = _concurrency;
    unawaited(_pump());
  }

  Future<void> initialize() => _initialization ??= _initialize();

  Future<void> _initialize() async {
    await _database.recoverInterruptedJobs();
    if (_accountId != null) {
      await _resumeStatuses(['waitingForAuth']);
    } else {
      unawaited(_pump());
    }
  }

  /// Login may restart jobs blocked by authentication, never manual pauses.
  Future<void> setAccount(String? accountId) async {
    await initialize();
    if (_accountId != accountId) {
      _switching = true;
      try {
        for (final control in _controls.values) {
          control.stop();
        }
        await (_database.update(_database.downloadJobs)..where(
              (row) =>
                  _owned(row) & row.status.isIn(['resolving', 'downloading']),
            ))
            .write(
              DownloadJobsCompanion(
                status: const Value('waitingForAuth'),
                updatedAt: Value(DateTime.now()),
              ),
            );
        _accountId = accountId;
        _bytesSinceTick = _lastBytesPerSecond = 0;
      } finally {
        _switching = false;
      }
    }
    if (accountId != null) await _resumeStatuses(['waitingForAuth']);
    _notify();
  }

  @override
  Stream<DownloadQueueSnapshot> watch({int? page, int pageSize = 100}) {
    if (pageSize < 1) throw RangeError.value(pageSize, 'pageSize');
    // Subscribe before the first read, so a fast completion cannot be lost.
    return Stream<void>.multi((events) {
      final subscription = _updates.stream.listen(
        events.add,
        onDone: events.close,
        onError: events.addError,
      );
      events.onCancel = subscription.cancel;
      events.add(null);
    }).asyncMap((_) async {
      await initialize();
      return _database.transaction(() => _snapshot(page, pageSize));
    });
  }

  @override
  Future<List<String>> enqueue(DownloadRequest request) async {
    await initialize();
    if (!_enabled || request.accountId != _accountId) {
      throw StateError('The active Pixiv account has changed');
    }
    final now = DateTime.now();
    final ids = <String>[];
    // PID and search share their root. Bookmarks have a separate author folder.
    final bookmark = request.source.name.startsWith('bookmark');
    final root = p.canonicalize(p.join(request.rootPath, request.pathPrefix));
    await _database.transaction(() async {
      final active =
          await (_database.select(_database.downloadJobs)..where(
                (row) =>
                    _owned(row) &
                    row.status.isIn([
                      'pending',
                      'resolving',
                      'downloading',
                      'paused',
                      'waitingForAuth',
                    ]),
              ))
              .get();
      final known = <String, String>{
        for (final job in active)
          if (job.source.startsWith('bookmark') == bookmark &&
              p.equals(
                root,
                p.canonicalize(p.join(job.rootPath, job.pathPrefix)),
              ))
            job.pid: job.id,
      };
      final rows = <DownloadJobsCompanion>[];
      for (final candidate in request.candidates) {
        final previous = known[candidate.pid];
        if (previous != null) {
          ids.add(previous);
          continue;
        }
        final id = _uuid.v4();
        ids.add(id);
        known[candidate.pid] = id;
        final unsupported = candidate.type == IllustType.ugoira;
        rows.add(
          DownloadJobsCompanion.insert(
            id: id,
            accountId: Value(request.accountId),
            source: request.source.name,
            pid: candidate.pid,
            title: candidate.title,
            authorId: candidate.authorId,
            authorName: candidate.authorName,
            rootPath: request.rootPath,
            pathPrefix: Value(request.pathPrefix),
            status: unsupported
                ? DownloadStatus.skipped.name
                : DownloadStatus.pending.name,
            errorCode: unsupported
                ? Value(DownloadErrorCode.unsupportedType.name)
                : const Value.absent(),
            errorMessage: unsupported
                ? const Value(
                    'Ugoira download is not supported in this release',
                  )
                : const Value.absent(),
            createdAt: now,
            updatedAt: now,
          ),
        );
      }
      if (!_enabled || request.accountId != _accountId) {
        throw StateError('The active Pixiv account has changed');
      }
      if (rows.isNotEmpty) {
        await _database.batch(
          (batch) => batch.insertAll(_database.downloadJobs, rows),
        );
      }
    });
    _notify();
    unawaited(_pump());
    return ids;
  }

  @override
  Future<void> pause(String jobId) => _stopJobs(jobId: jobId);

  @override
  Future<void> resume(String jobId) => _resumeStatuses([
    'paused',
    'waitingForAuth',
    'failed',
    'cancelled',
  ], jobId: jobId);

  @override
  Future<void> cancel(String jobId) => _stopJobs(jobId: jobId, cancel: true);

  @override
  Future<void> retry(String jobId) => resume(jobId);

  @override
  Future<void> pauseAll() => _stopJobs();

  @override
  Future<void> resumeAll() => _resumeStatuses(['paused', 'waitingForAuth']);

  Future<void> _stopJobs({String? jobId, bool cancel = false}) async {
    if (!_enabled) return;
    for (final entry in _controls.entries) {
      if (jobId == null || entry.key == jobId) entry.value.stop();
    }
    await (_database.update(_database.downloadJobs)..where(
          (row) =>
              _owned(row) &
              (jobId == null ? const Constant(true) : row.id.equals(jobId)) &
              row.status.isIn([
                'pending',
                'resolving',
                'downloading',
                if (cancel) 'paused',
              ]),
        ))
        .write(
          DownloadJobsCompanion(
            status: Value(cancel ? 'cancelled' : 'paused'),
            updatedAt: Value(DateTime.now()),
          ),
        );
    _notify();
  }

  Future<void> _resumeStatuses(List<String> statuses, {String? jobId}) async {
    if (!_enabled) return;
    final owner = _accountId;
    final jobs = _database.downloadJobs;
    final condition =
        _owned(jobs) &
        jobs.status.isIn(statuses) &
        (jobId == null ? const Constant(true) : jobs.id.equals(jobId));
    await _database.transaction(() async {
      if (owner != _accountId || !_enabled) return;
      final matching = _database.selectOnly(jobs)
        ..addColumns([jobs.id])
        ..where(condition);
      await (_database.update(_database.downloadFiles)..where(
            (row) =>
                row.jobId.isInQuery(matching) &
                row.status.equals('completed').not(),
          ))
          .write(
            const DownloadFilesCompanion(
              status: Value('pending'),
              retryCount: Value(0),
              errorCode: Value(null),
              errorMessage: Value(''),
            ),
          );
      await (_database.update(jobs)..where((_) => condition)).write(
        DownloadJobsCompanion(
          status: const Value('pending'),
          errorCode: const Value(null),
          errorMessage: const Value(''),
          updatedAt: Value(DateTime.now()),
        ),
      );
    });
    _notify();
    unawaited(_pump());
  }

  @override
  Future<void> remove(String jobId, {required bool deletePartialFiles}) async {
    if (!_enabled) return;
    final owner = _accountId;
    final job = await (_database.select(
      _database.downloadJobs,
    )..where((row) => _owned(row) & row.id.equals(jobId))).getSingleOrNull();
    if (job == null || owner != _accountId) return;
    await cancel(jobId);
    final control = _controls[jobId];
    if (control != null)
      await control.done.future.timeout(const Duration(seconds: 30));
    if (deletePartialFiles) {
      final files = await (_database.select(
        _database.downloadFiles,
      )..where((row) => row.jobId.equals(jobId))).get();
      for (final file in files) {
        final partial = File(file.temporaryPath);
        if (!await partial.exists()) continue;
        if (p.basename(file.temporaryPath) == '${file.id}.part') {
          await partial.delete();
          continue;
        }
        // Pre-v2 jobs may refer to the same temporary path.
        await _withTargetLock(file.targetPath, () async {
          final others =
              await (_database.select(_database.downloadFiles)
                    ..where(
                      (row) =>
                          row.temporaryPath.equals(file.temporaryPath) &
                          row.jobId.equals(jobId).not(),
                    )
                    ..limit(1))
                  .get();
          if (others.isNotEmpty) return;
          if (await partial.exists()) await partial.delete();
        });
      }
    }
    await _database.transaction(() async {
      await (_database.delete(
        _database.downloadFiles,
      )..where((row) => row.jobId.equals(jobId))).go();
      await (_database.delete(
        _database.downloadJobs,
      )..where((row) => row.id.equals(jobId))).go();
    });
    _notify();
  }

  Future<void> _pump() async {
    if (_initialization == null || !_enabled) return;
    if (_pumping) {
      _pumpAgain = true;
      return;
    }
    _pumping = true;
    try {
      while (_enabled && _controls.length < _concurrency) {
        final owner = _accountId;
        final job =
            await (_database.select(_database.downloadJobs)
                  ..where(
                    (row) =>
                        _owned(row) &
                        row.status.equals('pending') &
                        (_controls.isEmpty
                            ? const Constant(true)
                            : row.id.isNotIn(_controls.keys.toList())),
                  )
                  ..orderBy([
                    (row) => OrderingTerm.asc(row.createdAt),
                    (row) => OrderingTerm.asc(row.rowId),
                  ])
                  ..limit(1))
                .getSingleOrNull();
        if (job == null || !_enabled || owner != _accountId) return;
        final control = _JobControl();
        _controls[job.id] = control;
        final claimed =
            await (_database.update(_database.downloadJobs)..where(
                  (row) => row.id.equals(job.id) & row.status.equals('pending'),
                ))
                .write(
                  DownloadJobsCompanion(
                    status: const Value('resolving'),
                    updatedAt: Value(DateTime.now()),
                  ),
                );
        if (claimed == 0 || control.cancellation.isCancelled) {
          _controls.remove(job.id);
          control.done.complete();
          continue;
        }
        _notify();
        unawaited(
          _runJob(job).whenComplete(() {
            _controls.remove(job.id);
            control.done.complete();
            unawaited(_pump());
          }),
        );
      }
    } finally {
      _pumping = false;
      if (_pumpAgain) {
        _pumpAgain = false;
        unawaited(_pump());
      }
    }
  }

  Future<void> _runJob(DownloadJob job) async {
    final control = _controls[job.id]!;
    try {
      await _executeJob(job, control);
    } on RequestCancelled {
      // Pause, cancellation and account changes persist their own status.
      if (!control.cancellation.isCancelled) {
        await _failJob(
          job.id,
          DownloadStatus.failed,
          DownloadErrorCode.network,
          'Request cancelled',
        );
      }
    } on PixivHttpException catch (error) {
      final status = error.errorCode == DownloadErrorCode.authExpired
          ? DownloadStatus.waitingForAuth
          : DownloadStatus.failed;
      await _failJob(job.id, status, error.errorCode, error.message);
    } on FileSystemException catch (error) {
      await _failJob(
        job.id,
        DownloadStatus.failed,
        DownloadErrorCode.disk,
        error.message,
      );
    } on Object catch (error) {
      await _failJob(
        job.id,
        DownloadStatus.failed,
        DownloadErrorCode.invalidResponse,
        error.toString(),
      );
    }
  }

  Future<void> _executeJob(DownloadJob job, _JobControl control) async {
    _checkControl(control);
    late final IllustDetail detail;
    late final List<IllustPage> pages;
    await _metadataPermits.acquire(control.cancellation);
    try {
      _checkControl(control);
      detail = await _api.fetchIllust(job.pid, control.cancellation);
      _checkControl(control);
      if (detail.type == IllustType.ugoira) {
        await _failJob(
          job.id,
          DownloadStatus.skipped,
          DownloadErrorCode.unsupportedType,
          'Ugoira download is not supported in this release',
        );
        return;
      }
      pages = await _api.fetchIllustPages(job.pid, control.cancellation);
      _checkControl(control);
    } finally {
      _metadataPermits.release();
    }
    final files = await _ensureFileRows(job, detail, pages);
    _checkControl(control);
    await _setJobStatus(job.id, DownloadStatus.downloading);
    await Future.wait(
      files.map(
        (file) => _withTargetLock(file.targetPath, () async {
          _checkControl(control);
          if (await _isComplete(file)) return;
          await _filePermits.acquire(control.cancellation);
          try {
            _checkControl(control);
            await _downloadFile(file, control);
          } finally {
            _filePermits.release();
          }
        }, cancellation: control.cancellation),
      ),
    );
    _checkControl(control);
    final finished = await _jobFiles(job.id);
    if (finished.length != pages.length) {
      throw const FormatException('Incomplete download page list');
    }
    for (final (index, file) in finished.indexed) {
      if (file.pageIndex != index || !await _isComplete(file)) {
        throw FileSystemException(
          'Downloaded page missing or incomplete',
          file.targetPath,
        );
      }
    }
    _checkControl(control);
    await _setJobStatus(job.id, DownloadStatus.completed, clearError: true);
  }

  Future<List<DownloadFile>> _jobFiles(String jobId) =>
      (_database.select(_database.downloadFiles)
            ..where((row) => row.jobId.equals(jobId))
            ..orderBy([(row) => OrderingTerm.asc(row.pageIndex)]))
          .get();

  Future<List<DownloadFile>> _ensureFileRows(
    DownloadJob job,
    IllustDetail detail,
    List<IllustPage> pages,
  ) => _database.transaction(() async {
    if (pages.isEmpty ||
        pages.length != detail.pageCount ||
        pages.indexed.any((entry) => entry.$1 != entry.$2.index)) {
      throw const FormatException('Invalid or incomplete Pixiv page list');
    }
    final existing = await _jobFiles(job.id);
    final saved = {for (final file in existing) file.pageIndex: file};
    if (saved.length != existing.length ||
        saved.keys.any((index) => index < 0 || index >= pages.length)) {
      throw const FormatException('Stored page list conflicts with Pixiv');
    }
    final author =
        '${_safe(detail.authorName.isEmpty ? job.authorName : detail.authorName)}_'
        '${_safe(detail.authorId.isEmpty ? job.authorId : detail.authorId)}';
    // Retain the original location even when an author changed their name.
    final directory = existing.isNotEmpty
        ? p.dirname(existing.first.targetPath)
        : p.joinAll([
            job.rootPath,
            if (job.pathPrefix.isNotEmpty) ...p.split(job.pathPrefix),
            if (job.source.startsWith('bookmark')) author,
            job.pid,
          ]);
    final targets = <String>{};
    final missing = <DownloadFilesCompanion>[];
    for (final page in pages) {
      final stored = saved[page.index];
      final target =
          stored?.targetPath ??
          p.join(
            directory,
            _safe(p.basename(Uri.parse(page.originalUrl).path)),
          );
      if (!targets.add(_targetKey(target))) {
        throw const FormatException('Multiple pages share one target file');
      }
      if (stored != null) continue;
      final fileId = _uuid.v4();
      missing.add(
        DownloadFilesCompanion.insert(
          id: fileId,
          jobId: job.id,
          pageIndex: page.index,
          sourceUrl: page.originalUrl,
          targetPath: target,
          // New jobs never append to a different account's partial file.
          temporaryPath: p.join(directory, '$fileId.part'),
          status: DownloadStatus.pending.name,
        ),
      );
    }
    if (missing.isEmpty) return existing;
    await _database.batch(
      (batch) => batch.insertAll(_database.downloadFiles, missing),
    );
    return _jobFiles(job.id);
  });

  String _targetKey(String path) {
    final normalized = p.normalize(p.absolute(path));
    return Platform.isWindows || Platform.isMacOS
        ? normalized.toLowerCase()
        : normalized;
  }

  Future<void> _withTargetLock(
    String targetPath,
    Future<void> Function() action, {
    RequestCancellation? cancellation,
  }) async {
    final key = _targetKey(targetPath);
    final lock = _targetLocks.putIfAbsent(key, () => _PermitPool(1));
    try {
      await lock.acquire(cancellation);
      try {
        await action();
      } finally {
        lock.release();
      }
    } finally {
      if (lock.idle) _targetLocks.remove(key);
    }
  }

  Future<void> _downloadFile(DownloadFile row, _JobControl control) async {
    final partial = File(row.temporaryPath);
    final target = File(row.targetPath);
    await partial.parent.create(recursive: true);
    // Another job may have finished this file while we waited for the lock.
    if (await target.exists()) {
      final size = await target.length();
      final matching =
          await (_database.select(_database.downloadFiles)
                ..where(
                  (file) =>
                      file.targetPath.equals(row.targetPath) &
                      file.sourceUrl.equals(row.sourceUrl) &
                      file.status.equals(DownloadStatus.completed.name) &
                      file.totalBytes.equals(size),
                )
                ..limit(1))
              .getSingleOrNull();
      if (size > 0 && matching != null) {
        await _completeFile(row.id, size);
        return;
      }
    }

    var current = row;
    for (var attempt = row.retryCount; ; attempt++) {
      _checkControl(control);
      try {
        final bytes = await _downloadAttempt(current, partial, control);
        _checkControl(control);
        // Keep the previous file in place until the replacement is complete.
        await partial.rename(target.path);
        await _completeFile(row.id, bytes);
        return;
      } on PixivHttpException catch (error) {
        _checkControl(control);
        if (!_retryable(error.statusCode) || attempt >= 4) rethrow;
        await _setFileRetry(row.id, attempt + 1, error);
        await control.cancellation.delay(
          error.retryAfter ??
              Duration(
                milliseconds: (1 << attempt) * 1000 + _random.nextInt(350),
              ),
        );
        // A failed body may have left both new validators and useful bytes.
        current = await (_database.select(
          _database.downloadFiles,
        )..where((file) => file.id.equals(row.id))).getSingle();
      }
    }
  }

  Future<int> _downloadAttempt(
    DownloadFile row,
    File partial,
    _JobControl control,
  ) async {
    var offset = await partial.exists() ? await partial.length() : 0;
    if (row.totalBytes > 0 && offset == row.totalBytes) return offset;
    final etag = row.etag;
    final validator = etag != null && etag.isNotEmpty && !etag.startsWith('W/')
        ? etag
        : row.lastModified;
    if (validator == null ||
        validator.isEmpty ||
        (row.totalBytes > 0 && offset > row.totalBytes)) {
      offset = 0;
    }

    while (true) {
      _checkControl(control);
      final HttpClientResponse response;
      try {
        response = await _http.open(
          'GET',
          Uri.parse(row.sourceUrl),
          cancellation: control.cancellation,
          headers: {
            HttpHeaders.acceptHeader:
                'image/avif,image/webp,image/apng,image/*,*/*;q=0.8',
            HttpHeaders.acceptEncodingHeader: 'identity',
            if (offset > 0) ...{
              HttpHeaders.rangeHeader: 'bytes=$offset-',
              HttpHeaders.ifRangeHeader: validator!,
            },
          },
        );
      } on PixivHttpException catch (error) {
        if (error.statusCode != 416 || offset == 0) rethrow;
        offset = 0;
        continue;
      }

      var reading = false;
      try {
        _checkControl(control);
        final int total;
        if (response.statusCode == HttpStatus.partialContent) {
          if (offset == 0) {
            throw const FormatException('Unexpected partial response');
          }
          final rangeTotal = _validatedRangeTotal(response, row, offset);
          if (rangeTotal == null) {
            // Retry without Range. Never append an unverified suffix.
            offset = 0;
            continue;
          }
          total = rangeTotal;
        } else if (response.statusCode == HttpStatus.ok) {
          offset = 0;
          total = max(0, response.contentLength);
        } else {
          throw FormatException(
            'Unexpected file response: ${response.statusCode}',
          );
        }
        final output = await partial.open(
          mode: offset == 0 ? FileMode.write : FileMode.append,
        );
        try {
          await (_database.update(
            _database.downloadFiles,
          )..where((file) => file.id.equals(row.id))).write(
            DownloadFilesCompanion(
              status: Value(DownloadStatus.downloading.name),
              downloadedBytes: Value(offset),
              totalBytes: Value(total),
              etag: Value(
                response.headers.value(HttpHeaders.etagHeader) ??
                    (offset > 0 ? row.etag : null),
              ),
              lastModified: Value(
                response.headers.value(HttpHeaders.lastModifiedHeader) ??
                    (offset > 0 ? row.lastModified : null),
              ),
            ),
          );
          reading = true;
          return await _writeBody(
            row.id,
            output,
            response,
            control,
            offset,
            total,
          );
        } finally {
          await output.close();
        }
      } finally {
        if (!reading) await response.listen(null).cancel();
      }
    }
  }

  int? _validatedRangeTotal(
    HttpClientResponse response,
    DownloadFile row,
    int offset,
  ) {
    final headers = response.headers;
    final range = RegExp(
      r'^bytes (\d+)-(\d+)/(\d+)$',
      caseSensitive: false,
    ).firstMatch(headers.value(HttpHeaders.contentRangeHeader) ?? '');
    if (range == null) return null;
    final start = int.tryParse(range[1]!);
    final end = int.tryParse(range[2]!);
    final total = int.tryParse(range[3]!);
    final etag = headers.value(HttpHeaders.etagHeader);
    final modified = headers.value(HttpHeaders.lastModifiedHeader);
    if (start != offset ||
        total == null ||
        total <= offset ||
        end != total - 1 ||
        (row.totalBytes > 0 && row.totalBytes != total) ||
        (response.contentLength >= 0 &&
            response.contentLength != total - offset) ||
        (row.etag != null && etag != null && row.etag != etag) ||
        (row.lastModified != null &&
            modified != null &&
            row.lastModified != modified)) {
      return null;
    }
    return total;
  }

  Future<int> _writeBody(
    String fileId,
    RandomAccessFile output,
    HttpClientResponse response,
    _JobControl control,
    int downloaded,
    int total,
  ) async {
    final chunks = StreamIterator(
      response.timeout(_http.responseIdleTimeout).handleError((Object error) {
        throw PixivHttpException(0, 'Interrupted file transfer: $error');
      }),
    );
    final lastPersisted = Stopwatch()..start();
    try {
      while (await control.cancellation.bind(chunks.moveNext())) {
        _checkControl(control);
        final chunk = chunks.current;
        if (total > 0 && downloaded + chunk.length > total) {
          throw const FormatException('File exceeds expected size');
        }
        await output.writeFrom(chunk);
        downloaded += chunk.length;
        _recordBytes(chunk.length);
        if (lastPersisted.elapsedMilliseconds >= 200) {
          await (_database.update(
            _database.downloadFiles,
          )..where((file) => file.id.equals(fileId))).write(
            DownloadFilesCompanion(downloadedBytes: Value(downloaded)),
          );
          lastPersisted.reset();
        }
      }
    } finally {
      await chunks.cancel();
    }
    if (downloaded == 0 || (total > 0 && downloaded != total)) {
      throw PixivHttpException(
        0,
        'Incomplete file: received $downloaded of $total bytes',
      );
    }
    return downloaded;
  }

  Future<bool> _isComplete(DownloadFile file) async {
    if (file.status != DownloadStatus.completed.name || file.totalBytes <= 0) {
      return false;
    }
    final target = File(file.targetPath);
    return await target.exists() && await target.length() == file.totalBytes;
  }

  Future<void> _completeFile(String id, int bytes) =>
      (_database.update(
        _database.downloadFiles,
      )..where((row) => row.id.equals(id))).write(
        DownloadFilesCompanion(
          status: Value(DownloadStatus.completed.name),
          downloadedBytes: Value(bytes),
          totalBytes: Value(bytes),
          errorCode: const Value(null),
          errorMessage: const Value(''),
        ),
      );

  Future<void> _setFileRetry(String id, int retry, PixivHttpException error) =>
      (_database.update(
        _database.downloadFiles,
      )..where((row) => row.id.equals(id))).write(
        DownloadFilesCompanion(
          retryCount: Value(retry),
          errorCode: Value(error.errorCode.name),
          errorMessage: Value(error.message),
        ),
      );

  Future<void> _setJobStatus(
    String id,
    DownloadStatus status, {
    bool clearError = false,
  }) async {
    if (_controls[id]?.cancellation.isCancelled ?? false) return;
    await (_database.update(
      _database.downloadJobs,
    )..where((row) => row.id.equals(id))).write(
      DownloadJobsCompanion(
        status: Value(status.name),
        errorCode: clearError ? const Value(null) : const Value.absent(),
        errorMessage: clearError ? const Value('') : const Value.absent(),
        updatedAt: Value(DateTime.now()),
      ),
    );
    _notify();
  }

  Future<void> _failJob(
    String id,
    DownloadStatus status,
    DownloadErrorCode code,
    String message,
  ) async {
    if (_controls[id]?.cancellation.isCancelled ?? false) return;
    await (_database.update(
      _database.downloadJobs,
    )..where((row) => row.id.equals(id))).write(
      DownloadJobsCompanion(
        status: Value(status.name),
        errorCode: Value(code.name),
        errorMessage: Value(message),
        updatedAt: Value(DateTime.now()),
      ),
    );
    _notify();
  }

  void _checkControl(_JobControl control) {
    control.cancellation.throwIfCancelled();
  }

  bool _retryable(int status) =>
      status == 0 || status == 408 || status == 429 || status >= 500;

  Future<DownloadQueueSnapshot> _snapshot(int? page, int pageSize) async {
    const empty = DownloadQueueSnapshot(jobs: [], bytesPerSecond: 0);
    if (!_enabled) return empty;
    final owner = _accountId;
    final table = _database.downloadJobs;
    final count = table.id.count();
    final counts =
        await (_database.selectOnly(table)
              ..addColumns([table.status, count])
              ..where(_owned(table))
              ..groupBy([table.status]))
            .get();
    final totals = {
      for (final row in counts)
        DownloadStatus.values.byName(row.read(table.status)!): row.read(count)!,
    };
    final total = totals.values.fold(0, (sum, n) => sum + n);
    if (total == 0 || owner != _accountId || !_enabled) return empty;
    final current = (page ?? 1).clamp(1, (total + pageSize - 1) ~/ pageSize);
    final query = _database.select(table)
      ..where(_owned)
      ..orderBy([
        (row) => OrderingTerm.desc(row.createdAt),
        (row) => OrderingTerm.desc(row.rowId),
      ]);
    if (page != null) query.limit(pageSize, offset: (current - 1) * pageSize);
    final jobs = await query.get();
    final groups = <String, List<DownloadFile>>{};
    // Below SQLite's parameter limit even for unpaged consumers.
    for (var start = 0; start < jobs.length; start += 500) {
      final ids = jobs.skip(start).take(500).map((job) => job.id);
      final files =
          await (_database.select(_database.downloadFiles)
                ..where((row) => row.jobId.isIn(ids))
                ..orderBy([(row) => OrderingTerm.asc(row.pageIndex)]))
              .get();
      for (final file in files) {
        (groups[file.jobId] ??= []).add(file);
      }
    }
    if (owner != _accountId || !_enabled) return empty;
    final views = jobs
        .map((job) {
          final own = groups[job.id] ?? const <DownloadFile>[];
          return DownloadJobView(
            id: job.id,
            pid: job.pid,
            title: job.title,
            status: DownloadStatus.values.byName(job.status),
            completedBytes: own.fold(
              0,
              (sum, file) => sum + file.downloadedBytes,
            ),
            totalBytes: own.fold(0, (sum, file) => sum + file.totalBytes),
            completedFiles: own
                .where((file) => file.status == DownloadStatus.completed.name)
                .length,
            totalFiles: own.length,
            rootPath: job.rootPath,
            firstFilePath: own.isEmpty ? null : own.first.targetPath,
            errorCode: job.errorCode == null
                ? null
                : DownloadErrorCode.values.byName(job.errorCode!),
            errorMessage: job.errorMessage,
          );
        })
        .toList(growable: false);
    return DownloadQueueSnapshot(
      jobs: views,
      bytesPerSecond: _lastBytesPerSecond,
      totals: totals,
      page: current,
    );
  }

  void _recordBytes(int byteCount) {
    if (!_updates.hasListener) return;
    _bytesSinceTick += byteCount;
    _notify();
  }

  // A burst of updates costs at most one refresh per interval. No idle polling.
  void _notify() {
    if (_disposed || !_updates.hasListener || _progressTimer != null) return;
    _speedClock
      ..reset()
      ..start();
    _progressTimer = Timer(const Duration(milliseconds: 200), () {
      _progressTimer = null;
      _speedClock.stop();
      _lastBytesPerSecond =
          (_bytesSinceTick * 1000000) ~/
          max(1, _speedClock.elapsedMicroseconds);
      _bytesSinceTick = 0;
      if (_disposed || !_updates.hasListener) {
        _lastBytesPerSecond = 0;
        return;
      }
      _updates.add(null);
      if (_lastBytesPerSecond > 0) _notify();
    });
  }

  static String _safe(String value) {
    final cleaned = value
        .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_')
        .trim();
    final noTrailingDots = cleaned.replaceAll(RegExp(r'[. ]+$'), '');
    if (noTrailingDots.isEmpty) return 'unknown';
    return noTrailingDots.length > 100
        ? noTrailingDots.substring(0, 100)
        : noTrailingDots;
  }

  Future<void> dispose() async {
    _disposed = true;
    _progressTimer?.cancel();
    final controls = _controls.values.toList();
    for (final control in controls) {
      control.stop();
    }
    await Future.wait(controls.map((control) => control.done.future));
    await _updates.close();
  }
}

class _JobControl {
  final cancellation = RequestCancellation();
  final done = Completer<void>();
  void stop() => cancellation.cancel();
}

class _PermitPool {
  _PermitPool(this._limit);

  int _limit;
  int _inUse = 0;
  final Queue<Completer<void>> _waiting = Queue();

  set limit(int value) {
    _limit = value;
    _wake();
  }

  bool get idle => _inUse == 0 && _waiting.isEmpty;

  Future<void> acquire([RequestCancellation? cancellation]) async {
    cancellation?.throwIfCancelled();
    if (_inUse < _limit) {
      _inUse++;
      return;
    }
    final completer = Completer<void>();
    _waiting.add(completer);
    try {
      await (cancellation?.bind(completer.future) ?? completer.future);
    } on RequestCancelled {
      // _wake may already have transferred this permit to us.
      if (!_waiting.remove(completer)) release();
      rethrow;
    }
  }

  void release() {
    if (_inUse > 0) _inUse--;
    _wake();
  }

  void _wake() {
    while (_waiting.isNotEmpty && _inUse < _limit) {
      _inUse++;
      _waiting.removeFirst().complete();
    }
  }
}

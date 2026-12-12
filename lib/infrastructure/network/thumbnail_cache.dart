import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'request_cancellation.dart';

/// One cache per authenticated session. Only the in-memory index knows URLs.
class ThumbnailCache {
  ThumbnailCache({
    Directory? directory,
    int memoryBytes = 24 * 1024 * 1024,
    int diskBytes = 96 * 1024 * 1024,
  }) : _directory = directory,
       _memory = _Lru(128, memoryBytes),
       _disk = _Lru(512, diskBytes, onEvict: _delete);

  final Directory? _directory;
  final _Lru<Uint8List> _memory;
  final _Lru<Future<File?>> _disk;
  final _pending = <String, Future<Uint8List>>{};
  final _lifetime = RequestCancellation();
  Future<Directory?>? _folder;
  Future<void>? _closing;
  int _nextId = 0;

  Future<Uint8List> load(
    String key,
    Future<Uint8List> Function(RequestCancellation) fetch,
  ) async {
    _lifetime.throwIfCancelled();
    final hit = _memory.get(key);
    if (hit != null) return hit;
    return _pending.putIfAbsent(
      key,
      () => _load(key, fetch).whenComplete(() {
        _pending.remove(key);
      }),
    );
  }

  Future<Uint8List> _load(
    String key,
    Future<Uint8List> Function(RequestCancellation) fetch,
  ) async {
    final cached = _disk.get(key);
    if (cached != null) {
      final file = await cached;
      if (file != null) {
        try {
          final bytes = await file.readAsBytes();
          _lifetime.throwIfCancelled();
          if (bytes.length == _disk.sizeOf(key)) {
            _memory.add(key, bytes, bytes.length);
            return bytes;
          }
        } on FileSystemException {
          // The OS may reclaim temporary files at any time.
        }
      }
      _disk.remove(key);
    }
    _lifetime.throwIfCancelled();
    final bytes = await fetch(_lifetime);
    _lifetime.throwIfCancelled();
    if (bytes.isEmpty) throw StateError('Thumbnail response is empty');
    _memory.add(key, bytes, bytes.length);
    if (bytes.length <= _disk.maxBytes) {
      // The first display does not wait for the disk write.
      _disk.add(key, _save(bytes), bytes.length);
    }
    return bytes;
  }

  Future<Directory?> _createFolder() async {
    try {
      final root =
          _directory ??
          Directory(p.join(Directory.systemTemp.path, 'pixivtool-thumbnails'));
      await root.create(recursive: true);
      unawaited(_prune(root));
      return await root.createTemp('session-');
    } on FileSystemException {
      return null;
    }
  }

  static Future<void> _prune(Directory root) async {
    final cutoff = DateTime.now().subtract(const Duration(days: 1));
    try {
      await for (final item in root.list(followLinks: false)) {
        if (item is Directory &&
            p.basename(item.path).startsWith('session-') &&
            (await item.stat()).modified.isBefore(cutoff)) {
          await item.delete(recursive: true);
        }
      }
    } on FileSystemException {
      // Best effort after a crash or concurrent cleanup.
    }
  }

  Future<File?> _save(Uint8List bytes) async {
    final folder = await (_folder ??= _createFolder());
    if (folder == null || _lifetime.isCancelled) return null;
    final file = File(p.join(folder.path, '${_nextId++}.bin'));
    try {
      return await file.writeAsBytes(bytes);
    } on FileSystemException {
      return null;
    }
  }

  static Future<void> _delete(Future<File?> pending) async {
    try {
      final file = await pending;
      if (file != null) await file.delete();
    } on FileSystemException {
      // A concurrent session cleanup may have removed the file.
    }
  }

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _lifetime.cancel();
    _memory.clear();
    _pending.clear();
    await Future.wait(_disk.values);
    _disk.clear();
    final folder = await _folder;
    try {
      if (folder != null) await folder.delete(recursive: true);
    } on FileSystemException {
      // A later session can prune leftovers.
    }
  }
}

class _Lru<T> {
  _Lru(this.maxEntries, this.maxBytes, {this.onEvict});

  final int maxEntries;
  final int maxBytes;
  final Future<void> Function(T)? onEvict;
  final _entries = <String, (T, int)>{};
  int _bytes = 0;

  Iterable<T> get values => _entries.values.map((entry) => entry.$1);
  int? sizeOf(String key) => _entries[key]?.$2;

  T? get(String key) {
    final entry = _entries.remove(key);
    if (entry != null) _entries[key] = entry;
    return entry?.$1;
  }

  void add(String key, T value, int size) {
    if (size > maxBytes) return;
    _entries[key] = (value, size);
    _bytes += size;
    while (_entries.length > maxEntries || _bytes > maxBytes) {
      remove(_entries.keys.first);
    }
  }

  void remove(String key) {
    final entry = _entries.remove(key);
    if (entry == null) return;
    _bytes -= entry.$2;
    unawaited(onEvict?.call(entry.$1));
  }

  void clear() {
    _entries.clear();
    _bytes = 0;
  }
}

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pixiv_tool/domain/models.dart';
import 'package:pixiv_tool/features/common/common_widgets.dart';
import 'package:pixiv_tool/infrastructure/network/pixiv_http_client.dart';
import 'package:pixiv_tool/infrastructure/network/request_cancellation.dart';
import 'package:pixiv_tool/infrastructure/network/thumbnail_cache.dart';

void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('pixivtool-test-');
  });
  tearDown(() => temp.delete(recursive: true));

  test(
    'disk entries survive memory eviction, stay bounded and are cleared',
    () async {
      final cache = ThumbnailCache(
        directory: temp,
        memoryBytes: 2,
        diskBytes: 4,
      );
      addTearDown(cache.close);
      var requests = 0;
      Future<Uint8List> fetch(RequestCancellation _) async =>
          Uint8List.fromList([++requests, 0]);
      const url = 'https://example.test/private?token=secret';
      await cache.load(url, fetch);
      await cache.load('b', fetch);
      expect(await cache.load(url, fetch), [1, 0]);
      expect(requests, 2);
      final files = await temp
          .list(recursive: true)
          .where((e) => e is File)
          .toList();
      expect(files, isNotEmpty);
      expect(
        files.every(
          (e) => !e.path.contains('private') && !e.path.contains('secret'),
        ),
        isTrue,
      );
      await cache.load('c', fetch);
      await cache.load('b', fetch);
      expect(requests, 4);
      await cache.close();
      expect(await temp.list().isEmpty, isTrue);
      await expectLater(
        cache.load(url, fetch),
        throwsA(isA<RequestCancelled>()),
      );
    },
  );

  test(
    'missing or unavailable disk storage falls back to the network',
    () async {
      final blocked = File('${temp.path}/not-a-folder');
      await blocked.writeAsString('fixture');
      final cache = ThumbnailCache(
        directory: Directory(blocked.path),
        memoryBytes: 0,
      );
      addTearDown(cache.close);
      var requests = 0;
      Future<Uint8List> fetch(RequestCancellation _) async =>
          Uint8List.fromList([++requests]);
      expect(await cache.load('a', fetch), [1]);
      expect(await cache.load('a', fetch), [2]);
    },
  );

  test(
    'concurrent loads share a request, but different sessions never do',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var requests = 0;
      server.listen((request) async {
        request.response.add([++requests]);
        await request.response.close();
      });
      final url = 'http://${server.address.host}:${server.port}/image';
      final http = PixivHttpClient(
        proxy: const ProxyConfig(mode: ProxyMode.direct),
        cookie: 'a',
      );
      addTearDown(http.close);
      Future<Uint8List> load() => loadPixivImageBytes(http, url);
      await Future.wait([load(), load()]);
      expect(await load(), [1]);
      http.cookie = 'b';
      expect(await load(), [2]);
      http.cookie = '';
      http.cookie = 'b';
      expect(await load(), [3]);
      http.close();
      await expectLater(load(), throwsA(isA<RequestCancelled>()));
    },
  );

  test('a failed load is retryable and logout cancels pending reads', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var requests = 0;
    final pending = Completer<void>();
    server.listen((request) async {
      if (++requests == 1) {
        await request.response.close();
      } else {
        request.response.write('incomplete');
        await request.response.flush();
        pending.complete();
      }
    });
    final url = 'http://${server.address.host}:${server.port}/image';
    final http = PixivHttpClient(
      proxy: const ProxyConfig(mode: ProxyMode.direct),
      cookie: 'a',
    );
    addTearDown(http.close);
    await expectLater(loadPixivImageBytes(http, url), throwsStateError);
    final work = loadPixivImageBytes(http, url);
    await pending.future.timeout(const Duration(seconds: 3));
    http.cookie = '';
    await expectLater(work, throwsA(isA<RequestCancelled>()));
  });
}

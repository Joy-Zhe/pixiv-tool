import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pixiv_tool/domain/models.dart';
import 'package:pixiv_tool/infrastructure/network/pixiv_http_client.dart';
import 'package:pixiv_tool/infrastructure/network/request_cancellation.dart';
import 'package:pixiv_tool/infrastructure/pixiv/pixiv_api_client.dart';

void main() {
  late HttpServer server;
  late PixivHttpClient http;
  late Uri base;
  const proxy = ProxyConfig(mode: ProxyMode.direct);

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = Uri.parse('http://${server.address.host}:${server.port}');
    http = PixivHttpClient(proxy: proxy, cookie: 'PHPSESSID=fixture');
  });

  tearDown(() async {
    http.close();
    await server.close(force: true);
  });

  test(
    'maps each regular URL without replacing original download URLs',
    () async {
      server.listen((request) async {
        request.response.write(
          jsonEncode({
            'body': [
              {
                'urls': {'regular': 'preview-0', 'original': 'original-0'},
              },
              {
                'urls': {'original': 'original-1'},
              },
            ],
          }),
        );
        await request.response.close();
      });
      final api = PixivApiClient(http, baseUrl: base.toString());
      final pages = await api.getIllustPages('100');
      expect(pages.map((page) => page.index), [0, 1]);
      expect(pages.map((page) => page.regularUrl), ['preview-0', '']);
      expect(pages.map((page) => page.originalUrl), [
        'original-0',
        'original-1',
      ]);
    },
  );

  test('uses session headers and bypasses thumbnail caches', () async {
    await http.configureThumbnailCache(true);
    final cookies = <String?>[];
    final referers = <String?>[];
    server.listen((request) async {
      cookies.add(request.headers.value(HttpHeaders.cookieHeader));
      referers.add(request.headers.value(HttpHeaders.refererHeader));
      request.response.add([cookies.length]);
      await request.response.close();
    });
    final image = base.resolve('/image');
    final token = RequestCancellation();
    expect(await http.getPreview(image, cancellation: token), [1]);
    expect(await http.getPreview(image, cancellation: token), [2]);
    expect(cookies, everyElement('PHPSESSID=fixture'));
    expect(referers, everyElement('https://www.pixiv.net/'));
  });

  test(
    'bounds both declared and chunked preview bodies, allowing the exact limit',
    () async {
      expect(http.previewByteLimit, 64 * 1024 * 1024);
      final small = PixivHttpClient(proxy: proxy, previewByteLimit: 4);
      addTearDown(small.close);
      server.listen((request) async {
        final response = request.response;
        if (request.uri.path == '/declared') response.contentLength = 5;
        if (request.uri.path != '/empty') response.add([1, 2, 3, 4]);
        if (request.uri.path == '/chunked') await response.flush();
        if (request.uri.path == '/declared' || request.uri.path == '/chunked') {
          response.add([5]);
        }
        await response.close();
      });
      final token = RequestCancellation();
      for (final path in ['/declared', '/chunked']) {
        await expectLater(
          small.getPreview(base.resolve(path), cancellation: token),
          throwsA(isA<PreviewTooLarge>()),
        );
      }
      await expectLater(
        small.getPreview(base.resolve('/empty'), cancellation: token),
        throwsA(allOf(isA<FormatException>(), isNot(isA<PreviewTooLarge>()))),
      );
      expect(
        await small.getPreview(base.resolve('/exact'), cancellation: token),
        [1, 2, 3, 4],
      );
    },
  );

  test('the viewer can cancel while receiving a preview', () async {
    final started = Completer<void>();
    server.listen((request) async {
      request.response.add([1]);
      await request.response.flush();
      started.complete();
    });
    final token = RequestCancellation();
    final work = http.getPreview(base, cancellation: token);
    await started.future.timeout(const Duration(seconds: 3));
    token.cancel();
    await expectLater(
      work.timeout(const Duration(seconds: 2)),
      throwsA(isA<RequestCancelled>()),
    );
  });

  test('preview bodies respect the configured idle timeout', () async {
    final short = PixivHttpClient(
      proxy: proxy,
      responseIdleTimeout: const Duration(milliseconds: 100),
    );
    addTearDown(short.close);
    server.listen((request) async {
      request.response.add([1]);
      await request.response.flush();
    });
    await expectLater(
      short.getPreview(base, cancellation: RequestCancellation()),
      throwsA(isA<TimeoutException>()),
    );
  });

  test('does not deliver an old account preview to the next session', () async {
    server.listen((request) async {
      http.cookie = 'PHPSESSID=next';
      request.response.add([1]);
      await request.response.close();
    });
    await expectLater(
      http.getPreview(base, cancellation: RequestCancellation()),
      throwsA(isA<PixivHttpException>()),
    );
  });
}

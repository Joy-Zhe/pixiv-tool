import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pixiv_tool/domain/models.dart';
import 'package:pixiv_tool/features/search/search_controller.dart';
import 'package:pixiv_tool/infrastructure/network/pixiv_http_client.dart';
import 'package:pixiv_tool/infrastructure/network/request_cancellation.dart';
import 'package:pixiv_tool/infrastructure/pixiv/pixiv_api_client.dart';

void main() {
  late HttpServer server;
  late PixivHttpClient http;
  late String baseUrl;
  const proxy = ProxyConfig(mode: ProxyMode.direct);

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    http = PixivHttpClient(proxy: proxy, cookie: 'PHPSESSID=fixture');
    baseUrl = 'http://${server.address.host}:${server.port}';
  });

  tearDown(() async {
    http.close();
    await server.close(force: true);
  });

  test(
    'stopping a search releases both blocked HTTP detail requests',
    () async {
      final blocked = Completer<void>();
      var active = 0;
      server.listen((request) async {
        if (request.uri.path.startsWith('/ajax/search/')) {
          final first = request.uri.queryParameters['word'] == 'old';
          request.response.write(
            jsonEncode({
              'body': {
                'illustManga': {
                  'data': [
                    for (final pid in first ? ['1', '2'] : ['3']) {'id': pid},
                  ],
                  'lastPage': 1,
                },
              },
            }),
          );
          await request.response.close();
        } else if (request.uri.path.endsWith('/3')) {
          request.response.write('{"body":{"likeCount":5,"bookmarkCount":7}}');
          await request.response.close();
        } else {
          // One request waits for headers, the other for the rest of the JSON.
          if (request.uri.path.endsWith('/1')) {
            request.response.write('{"body":');
            await request.response.flush();
          }
          if (++active == 2) blocked.complete();
        }
      });
      final api = PixivApiClient(http, baseUrl: baseUrl);
      final controller = PixivSearchController(apiProvider: () => api);
      addTearDown(controller.dispose);
      const filter = SearchFilter(minLikeCount: 1);
      final old = controller.search(const SearchQuery(keyword: 'old'), filter);
      await blocked.future.timeout(const Duration(seconds: 3));
      controller.stop();
      final fresh = controller.search(
        const SearchQuery(keyword: 'new'),
        filter,
      );
      await Future.wait([old, fresh]).timeout(const Duration(seconds: 3));
      expect(controller.state.items.single.pid, '3');
      expect(controller.state.failedDetails, 0);
    },
  );

  test('cancellation interrupts a long server retry delay', () async {
    final sent = Completer<void>();
    server.listen((request) async {
      request.response.statusCode = 429;
      request.response.headers.set(HttpHeaders.retryAfterHeader, '60');
      await request.response.close();
      sent.complete();
    });
    final token = RequestCancellation();
    final work = http.getJson(Uri.parse(baseUrl), cancellation: token);
    await sent.future;
    await Future<void>.delayed(const Duration(milliseconds: 40));
    token.cancel();
    await expectLater(
      work.timeout(const Duration(seconds: 2)),
      throwsA(isA<RequestCancelled>()),
    );
  });

  test('a stalled response body times out', () async {
    final shortTimeout = PixivHttpClient(
      proxy: proxy,
      cookie: 'PHPSESSID=fixture',
      responseIdleTimeout: const Duration(milliseconds: 100),
    );
    addTearDown(shortTimeout.close);
    server.listen((request) async {
      request.response.write('{"body":');
      await request.response.flush();
    });
    await expectLater(
      shortTimeout.getJson(Uri.parse(baseUrl)),
      throwsA(isA<TimeoutException>()),
    );
  });

  test('retry never adopts the next session cookie', () async {
    final cookies = <String?>[];
    server.listen((request) async {
      cookies.add(request.headers.value(HttpHeaders.cookieHeader));
      if (cookies.length == 1) {
        http.cookie = 'PHPSESSID=new';
        request.response.statusCode = 429;
        request.response.headers.set(HttpHeaders.retryAfterHeader, '1');
      } else {
        request.response.write('{"body":{}}');
      }
      await request.response.close();
    });
    await expectLater(
      http.getJson(Uri.parse(baseUrl)),
      throwsA(isA<PixivHttpException>()),
    );
    expect(cookies, ['PHPSESSID=fixture']);
  });
}

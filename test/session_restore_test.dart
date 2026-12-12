import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:pixiv_tool/domain/contracts.dart';
import 'package:pixiv_tool/infrastructure/network/pixiv_http_client.dart';
import 'package:pixiv_tool/infrastructure/pixiv/pixiv_session_impl.dart';

class _Store extends Mock implements CredentialStore {}

class _Http extends Mock implements PixivHttpClient {}

void main() {
  late _Store store;
  late _Http http;
  late PixivSessionImpl session;
  setUpAll(() => registerFallbackValue(Uri.parse('https://example.invalid/')));
  setUp(() {
    store = _Store();
    http = _Http();
    when(() => store.readCookie()).thenAnswer((_) async => 'fixture');
    when(() => store.clearSession()).thenAnswer((_) async {});
    when(() => http.cookie).thenReturn('fixture');
    session = PixivSessionImpl(http: http, credentials: store);
  });

  for (final status in [0, 429, 503, 401]) {
    test(
      'restoring after HTTP $status clears only confirmed expiration',
      () async {
        when(() => http.getJson(any()))
            .thenThrow(PixivHttpException(status, 'test'));
        expect(await session.restore(), isNull);
        verify(() => http.cookie = '').called(1);
        expect(session.canRetryRestore, status != 401);
        if (status == 401) {
          verify(() => store.clearSession()).called(1);
        } else {
          verifyNever(() => store.clearSession());
          when(() => http.getJson(any())).thenAnswer(
            (_) async => {
              'body': {'userId': '7', 'userName': 'artist'},
            },
          );
          expect((await session.restore())?.profile.id, '7');
          expect(session.canRetryRestore, isFalse);
          verifyNever(() => store.writeCookie(any()));
        }
      },
    );
  }

  test('invalid profile data retains saved credentials for retry', () async {
    when(() => http.getJson(any())).thenAnswer((_) async => {'body': {}});
    expect(await session.restore(), isNull);
    expect(session.canRetryRestore, isTrue);
    verifyNever(() => store.clearSession());
  });

  test('a rejected login does not replace the working cookie', () async {
    final candidate = _Http();
    when(() => http.forSession('bad')).thenReturn(candidate);
    when(() => candidate.getJson(any()))
        .thenThrow(const PixivHttpException(401, 'invalid'));
    await expectLater(
      session.loginWithCookie('bad'),
      throwsA(isA<PixivHttpException>()),
    );
    verifyNever(() => http.cookie = any());
    verifyNever(() => store.writeCookie(any()));
    verify(() => candidate.close()).called(1);
  });
}

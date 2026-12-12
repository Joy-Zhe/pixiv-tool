import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import 'package:pixiv_tool/app/app_services.dart';
import 'package:pixiv_tool/app/providers.dart';
import 'package:pixiv_tool/domain/models.dart';
import 'package:pixiv_tool/features/common/common_widgets.dart';
import 'package:pixiv_tool/features/pid/pid_page.dart';
import 'package:pixiv_tool/infrastructure/network/pixiv_http_client.dart';
import 'package:pixiv_tool/infrastructure/network/request_cancellation.dart';
import 'package:pixiv_tool/infrastructure/pixiv/pixiv_api_client.dart';
import 'package:pixiv_tool/l10n/app_localizations.dart';

class _Services extends Mock implements AppServices {}

class _Api extends Mock implements PixivApiClient {}

class _Http extends Mock implements PixivHttpClient {}

final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
);
const _pages = [
  IllustPage(
    index: 0,
    regularUrl: '//img.test/regular.jpg',
    originalUrl: 'https://img.test/first.png',
  ),
  IllustPage(index: 1, originalUrl: 'https://img.test/second.png'),
];

void main() {
  late _Services services;
  late _Api api;
  late _Http http;
  late ValueNotifier<AccountSession?> account;
  late List<Uri> requests;
  late List<RequestCancellation> tokens;
  late Future<Uint8List> Function(Uri) fetch;

  setUpAll(() {
    registerFallbackValue(Uri());
    registerFallbackValue(RequestCancellation());
  });

  setUp(() {
    services = _Services();
    api = _Api();
    http = _Http();
    requests = [];
    tokens = [];
    account = ValueNotifier<AccountSession?>(
      const AccountSession(
        profile: AccountProfile(id: '42', name: 'test'),
        cookie: 'fixture',
      ),
    );
    addTearDown(account.dispose);
    when(() => services.accountState).thenReturn(account);
    when(() => services.api).thenReturn(api);
    when(() => services.http).thenReturn(http);
    when(() => http.sessionGeneration).thenReturn(0);
    when(() => api.getIllust('123')).thenAnswer(
      (_) async => const IllustDetail(
        pid: '123',
        title: 'An artwork',
        authorId: '44',
        authorName: 'artist',
        pageCount: 2,
        type: IllustType.illust,
        thumbnailUrl: '',
      ),
    );
    when(
      () => api.getIllustPages('123', cancellation: any(named: 'cancellation')),
    ).thenAnswer((_) async => _pages);
    fetch = (_) async => _png;
    when(() => http.getPreview(any(), cancellation: any(named: 'cancellation')))
        .thenAnswer((inv) {
          final uri = inv.positionalArguments.single as Uri;
          requests.add(uri);
          tokens.add(inv.namedArguments[#cancellation] as RequestCancellation);
          return fetch(uri);
        });
  });

  Future<void> open(WidgetTester tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [appServicesProvider.overrideWithValue(services)],
        child: const MaterialApp(
          locale: Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: PidPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '123');
    await tester.tap(find.byIcon(Icons.visibility));
    await tester.pumpAndSettle();
    expect(requests, isEmpty);
    await tester.tap(find.byType(PixivImage));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byType(Dialog), findsOneWidget);
  }

  Future<void> waitForImage(WidgetTester tester) async {
    // ImageDescriptor and codecs complete on an engine thread.
    for (
      int i = 0;
      i < 100 && find.byType(InteractiveViewer).evaluate().isEmpty;
      i++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(find.byType(InteractiveViewer), findsOneWidget);
    await tester.pumpAndSettle();
  }

  testWidgets(
    'PID opens a real image, switches resolution and navigates pages',
    (tester) async {
      await open(tester);
      await waitForImage(tester);
      expect(requests.single.toString(), 'https://img.test/regular.jpg');
      expect(find.text('1 / 2'), findsOneWidget);
      await tester.tap(find.byTooltip('Zoom in'));
      await tester.pumpAndSettle();
      expect(find.text('125%'), findsOneWidget);
      await tester.tap(find.byIcon(Icons.fit_screen_outlined));
      await tester.pumpAndSettle();
      expect(find.text('100%'), findsOneWidget);
      await tester.tap(find.byType(InteractiveViewer));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.byType(InteractiveViewer));
      await tester.pumpAndSettle();
      expect(find.text('200%'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.digit0);
      await tester.pumpAndSettle();
      expect(find.text('100%'), findsOneWidget);

      await tester.tap(find.text('Original'));
      await tester.pump();
      await waitForImage(tester);
      expect(requests.last.path, '/first.png');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      await waitForImage(tester);
      expect(find.text('2 / 2'), findsOneWidget);
      expect(requests.last.path, '/second.png');
      await tester.tap(find.byTooltip('Previous page'));
      await tester.pump();
      await waitForImage(tester);
      expect(find.text('1 / 2'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsNothing);
      expect(find.text('An artwork'), findsOneWidget);
    },
  );

  testWidgets('oversized previews do not start another original transfer', (
    tester,
  ) async {
    fetch = (_) async => throw const PreviewTooLarge();
    await open(tester);
    expect(find.textContaining('64 MiB'), findsOneWidget);
    expect(requests, hasLength(1));
    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();
  });

  testWidgets(
    'preview failures offer retry and missing regular images use the original',
    (tester) async {
      fetch = (_) async => throw const PixivHttpException(503, 'offline');
      await open(tester);
      expect(find.text('Retry'), findsOneWidget);
      fetch = (uri) async {
        if (uri.path == '/regular.jpg')
          throw const PixivHttpException(404, 'gone');
        return _png;
      };
      await tester.tap(find.text('Retry'));
      await tester.pump();
      await waitForImage(tester);
      expect(requests.last.path, '/first.png');
      expect(
        tester.widget<FilterChip>(find.byType(FilterChip)).selected,
        isTrue,
      );
      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();
      expect(tokens.every((token) => token.isCancelled), isTrue);
    },
  );

  testWidgets(
    'changing pages and account cancels pending requests and ignores late data',
    (tester) async {
      final pending = Completer<Uint8List>();
      fetch = (_) => pending.future;
      await open(tester);
      await tester.tap(find.byTooltip('Next page'));
      await tester.pump();
      expect(tokens.first.isCancelled, isTrue);
      expect(tokens.last.isCancelled, isFalse);
      expect(find.text('2 / 2'), findsOneWidget);
      account.value = null;
      await tester.pumpAndSettle();
      expect(tokens.last.isCancelled, isTrue);
      expect(find.byType(Dialog), findsNothing);
      pending.complete(_png);
      await tester.pump();
      expect(tester.takeException(), isNull);
    },
  );
}

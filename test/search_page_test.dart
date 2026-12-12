import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:pixiv_tool/app/app_services.dart';
import 'package:pixiv_tool/app/providers.dart';
import 'package:pixiv_tool/domain/models.dart';
import 'package:pixiv_tool/features/common/common_widgets.dart';
import 'package:pixiv_tool/features/search/search_page.dart';
import 'package:pixiv_tool/infrastructure/downloads/persistent_download_queue.dart';
import 'package:pixiv_tool/infrastructure/network/pixiv_http_client.dart';
import 'package:pixiv_tool/infrastructure/network/request_cancellation.dart';
import 'package:pixiv_tool/infrastructure/pixiv/pixiv_api_client.dart';
import 'package:pixiv_tool/l10n/app_localizations.dart';

class _Services extends Mock implements AppServices {}

class _Api extends Mock implements PixivApiClient {}

class _Queue extends Mock implements PersistentDownloadQueue {}

Future<PageResult<SearchItem>> _search(_Api api, SearchQuery query) =>
    api.search(query, cancellation: any(named: 'cancellation'));

void main() {
  setUpAll(() {
    registerFallbackValue(RequestCancellation());
    registerFallbackValue(const SearchQuery(keyword: 'tag'));
    registerFallbackValue(
      const DownloadRequest(
        source: DownloadSource.search,
        rootPath: '/tmp',
        candidates: [],
      ),
    );
  });

  Future<(_Api, _Queue)> mount(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final services = _Services();
    final api = _Api();
    final queue = _Queue();
    final account = ValueNotifier<AccountSession?>(
      const AccountSession(
        profile: AccountProfile(id: '42', name: 'tester'),
        cookie: 'fixture',
      ),
    );
    final prefs = ValueNotifier<AppPreferences?>(
      const AppPreferences(
        pidRoot: '/tmp/search-test',
        rankingRoot: '/tmp/ranking',
        bookmarkRoot: '/tmp/bookmarks',
      ),
    );
    final http = PixivHttpClient(
      proxy: const ProxyConfig(mode: ProxyMode.direct),
    );
    when(() => services.accountState).thenReturn(account);
    when(() => services.preferenceState).thenReturn(prefs);
    when(() => services.api).thenReturn(api);
    when(() => services.downloads).thenReturn(queue);
    when(() => services.http).thenReturn(http);
    addTearDown(() {
      account.dispose();
      prefs.dispose();
      http.close();
    });
    await tester.pumpWidget(
      ProviderScope(
        overrides: [appServicesProvider.overrideWithValue(services)],
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const SearchPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return (api, queue);
  }

  testWidgets(
    'validates empty keywords and invalid thresholds before requesting',
    (tester) async {
      final (api, _) = await mount(tester);
      await tester.tap(find.byIcon(Icons.search));
      await tester.pump();
      expect(find.text('Enter a tag or keyword'), findsOneWidget);
      await tester.enterText(find.byType(TextField).at(0), 'tag');
      await tester.enterText(find.byType(TextField).at(1), '-1');
      await tester.tap(find.byIcon(Icons.search));
      await tester.pump();
      expect(
        find.text('Enter non-negative integers for likes or bookmarks'),
        findsOneWidget,
      );
      verifyNever(() => _search(api, any()));
    },
  );

  const searchResult = PageResult<SearchItem>(
    items: [
      SearchItem(
        pid: '100',
        title: 'Found work',
        authorId: '7',
        authorName: 'artist',
        pageCount: 1,
        type: IllustType.illust,
        thumbnailUrl: '',
        likeCount: 12,
        bookmarkCount: 34,
      ),
    ],
    total: 1,
    hasMore: false,
  );

  testWidgets(
    'search preview can close during loading without changing selection',
    (tester) async {
      final (api, queue) = await mount(tester);
      when(() => _search(api, any())).thenAnswer((_) async => searchResult);
      final pages = Completer<List<IllustPage>>();
      when(
        () =>
            api.getIllustPages('100', cancellation: any(named: 'cancellation')),
      ).thenAnswer((_) => pages.future);
      await tester.enterText(find.byType(TextField).first, 'tag');
      await tester.tap(find.byIcon(Icons.search));
      await tester.pumpAndSettle();

      await tester.tap(find.byType(PixivImage));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.byType(Dialog), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump();
      expect(find.byType(Dialog), findsNothing);
      pages.complete([]);
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsNothing);
      expect(find.text('0 selected'), findsOneWidget);

      await tester.tap(find.byType(Checkbox));
      await tester.pumpAndSettle();
      expect(find.text('1 selected'), findsOneWidget);
      await tester.tap(find.text('Found work'));
      await tester.pumpAndSettle();
      expect(find.text('0 selected'), findsOneWidget);
      expect(find.byType(Dialog), findsNothing);
      verify(
        () =>
            api.getIllustPages('100', cancellation: any(named: 'cancellation')),
      ).called(1);
      verifyNever(() => queue.enqueue(any()));
    },
  );

  testWidgets(
    'displays counts and sends selected works to the PID download root',
    (tester) async {
      final (api, queue) = await mount(tester);
      when(() => _search(api, any())).thenAnswer((_) async => searchResult);
      when(() => queue.enqueue(any())).thenAnswer((_) async => ['job']);
      await tester.enterText(find.byType(TextField).at(0), 'tag');
      await tester.tap(find.byIcon(Icons.search));
      await tester.pumpAndSettle();
      expect(find.text('Found work'), findsOneWidget);
      expect(find.text('Likes: 12 · Bookmarks: 34'), findsOneWidget);
      await tester.tap(find.text('Select loaded'));
      await tester.pump();
      await tester.tap(find.text('Download selected'));
      await tester.pumpAndSettle();
      final request =
          verify(() => queue.enqueue(captureAny())).captured.single
              as DownloadRequest;
      expect(request.source, DownloadSource.search);
      expect(request.rootPath, '/tmp/search-test');
      expect(request.candidates.single.pid, '100');
      verifyNever(
        () => api.getIllust(any(), cancellation: any(named: 'cancellation')),
      );
    },
  );

  testWidgets('submits AI and R18 inclusion and disables chips while busy', (
    tester,
  ) async {
    final (api, _) = await mount(tester);
    final pending = Completer<PageResult<SearchItem>>();
    when(() => _search(api, any())).thenAnswer((_) => pending.future);
    final aiChip = find.widgetWithText(
      FilterChip,
      'Include AI-generated works',
    );
    final r18Chip = find.widgetWithText(FilterChip, 'Include R18 works');

    expect(tester.widget<FilterChip>(aiChip).selected, isFalse);
    expect(tester.widget<FilterChip>(r18Chip).selected, isFalse);
    await tester.tap(aiChip);
    await tester.tap(r18Chip);
    await tester.enterText(find.byType(TextField).at(0), 'tag');
    await tester.tap(find.byIcon(Icons.search));
    await tester.pump();

    final query =
        verify(() => _search(api, captureAny())).captured.single as SearchQuery;
    expect(query.includeAi, isTrue);
    expect(query.includeR18, isTrue);
    expect(tester.widget<FilterChip>(aiChip).onSelected, isNull);
    expect(tester.widget<FilterChip>(r18Chip).onSelected, isNull);

    pending.complete(const PageResult(items: [], total: 0, hasMore: false));
    await tester.pumpAndSettle();
  });

  testWidgets('tightening filters hides old results and restarts pagination', (
    tester,
  ) async {
    final (api, _) = await mount(tester);
    when(() => _search(api, any())).thenAnswer(
      (_) async => const PageResult(
        items: [
          SearchItem(
            pid: '100',
            title: 'Old result',
            authorId: '7',
            authorName: 'artist',
            pageCount: 1,
            type: IllustType.illust,
            thumbnailUrl: '',
          ),
        ],
        total: 2,
        hasMore: true,
      ),
    );
    final r18 = find.widgetWithText(FilterChip, 'Include R18 works');
    await tester.tap(r18);
    await tester.enterText(find.byType(TextField).first, 'tag');
    await tester.tap(find.byIcon(Icons.search));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Select loaded'));
    await tester.pump();
    expect(find.text('Continue searching'), findsOneWidget);
    await tester.tap(r18);
    await tester.pumpAndSettle();
    expect(find.text('Old result'), findsNothing);
    expect(find.text('Continue searching'), findsNothing);
    expect(
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, 'Download selected'),
          )
          .onPressed,
      isNull,
    );
    await tester.tap(find.byIcon(Icons.search));
    await tester.pumpAndSettle();
    final queries = verify(() => _search(api, captureAny())).captured
        .cast<SearchQuery>();
    expect(queries.map((query) => query.includeR18), [true, false]);
    expect(queries.map((query) => query.page), [1, 1]);
  });

  testWidgets('can stop a pending first search and continue it', (
    tester,
  ) async {
    final (api, _) = await mount(tester);
    final pending = Completer<PageResult<SearchItem>>();
    when(() => _search(api, any())).thenAnswer((_) => pending.future);
    await tester.enterText(find.byType(TextField).at(0), 'tag');
    await tester.tap(find.byIcon(Icons.search));
    await tester.pump();
    await tester.tap(find.text('Stop search'));
    await tester.pump();
    expect(find.text('Continue searching'), findsOneWidget);
    pending.complete(const PageResult(items: [], total: 0, hasMore: false));
    await tester.pumpAndSettle();
    expect(find.text('Continue searching'), findsOneWidget);
  });
}

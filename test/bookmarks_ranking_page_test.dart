import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:pixiv_tool/app/app_services.dart';
import 'package:pixiv_tool/app/providers.dart';
import 'package:pixiv_tool/domain/models.dart';
import 'package:pixiv_tool/features/bookmarks/bookmarks_page.dart';
import 'package:pixiv_tool/features/common/common_widgets.dart';
import 'package:pixiv_tool/features/ranking/ranking_page.dart';
import 'package:pixiv_tool/infrastructure/downloads/persistent_download_queue.dart';
import 'package:pixiv_tool/infrastructure/network/pixiv_http_client.dart';
import 'package:pixiv_tool/infrastructure/network/request_cancellation.dart';
import 'package:pixiv_tool/infrastructure/pixiv/bookmark_repository_impl.dart';
import 'package:pixiv_tool/infrastructure/pixiv/pixiv_api_client.dart';
import 'package:pixiv_tool/l10n/app_localizations.dart';

class _Services extends Mock implements AppServices {}

class _Api extends Mock implements PixivApiClient {}

class _Queue extends Mock implements PersistentDownloadQueue {}

class _Bookmarks extends Mock implements BookmarkRepositoryImpl {}

AccountSession _session(String id) => AccountSession(
  profile: AccountProfile(id: id, name: 'tester'),
  cookie: 'test',
);

const _ranking = PageResult<RankingItem>(
  items: [
    RankingItem(
      pid: '1',
      title: 'Daily result',
      rank: 1,
      authorId: '7',
      authorName: 'artist',
      thumbnailUrl: '',
      type: IllustType.illust,
    ),
  ],
  total: 1,
  hasMore: false,
);

const _bookmark = BookmarkItem(
  accountId: '42',
  pid: '1',
  visibility: BookmarkVisibility.public,
  title: 'Public result',
  authorId: '7',
  authorName: 'artist',
  pageCount: 1,
  type: IllustType.illust,
  thumbnailUrl: '',
);

void main() {
  late _Api api;
  late _Queue queue;
  late _Bookmarks bookmarks;
  late ValueNotifier<AccountSession?> account;

  setUpAll(() {
    registerFallbackValue(RequestCancellation());
    registerFallbackValue(const RankingQuery());
    registerFallbackValue(
      const BookmarkFilter(
        accountId: '42',
        visibility: BookmarkVisibility.public,
      ),
    );
    registerFallbackValue(
      const DownloadRequest(
        source: DownloadSource.ranking,
        rootPath: '/tmp',
        candidates: [],
      ),
    );
  });

  Future<void> mount(WidgetTester tester, Widget page) async {
    tester.view.physicalSize = const Size(1500, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final services = _Services();
    api = _Api();
    queue = _Queue();
    bookmarks = _Bookmarks();
    account = ValueNotifier(_session('42'));
    final http = PixivHttpClient(
      proxy: const ProxyConfig(mode: ProxyMode.direct),
    );
    final prefs = ValueNotifier<AppPreferences?>(
      const AppPreferences(
        pidRoot: '/tmp/pid',
        rankingRoot: '/tmp/rank',
        bookmarkRoot: '/tmp/bookmark',
      ),
    );
    when(() => services.accountState).thenReturn(account);
    when(() => services.api).thenReturn(api);
    when(() => services.bookmarks).thenReturn(bookmarks);
    when(() => services.downloads).thenReturn(queue);
    when(() => services.http).thenReturn(http);
    when(() => services.preferenceState).thenReturn(prefs);
    when(() => bookmarks.cachedTags(any())).thenAnswer((_) async => []);
    when(() => bookmarks.cachedPage(any(), any()))
        .thenAnswer((_) async => (items: <BookmarkItem>[], hasMore: false));
    when(
      () =>
          bookmarks.loadPage(any(), any(), isCurrent: any(named: 'isCurrent')),
    ).thenAnswer(
      (_) async => const PageResult(items: [], total: 0, hasMore: false),
    );
    when(() => queue.enqueue(any())).thenAnswer((_) async => ['job']);
    addTearDown(() {
      account.dispose();
      http.close();
      prefs.dispose();
    });
    await tester.pumpWidget(
      ProviderScope(
        overrides: [appServicesProvider.overrideWithValue(services)],
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: page,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> checkPreviewAndSelection(
    WidgetTester tester,
    String title,
  ) async {
    when(
      () => api.getIllustPages('1', cancellation: any(named: 'cancellation')),
    ).thenAnswer((_) async => []);
    await tester.tap(find.byType(PixivImage));
    await tester.pumpAndSettle();
    expect(find.byType(Dialog), findsOneWidget);
    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();
    expect(find.byType(Dialog), findsNothing);
    expect(find.text('0 selected'), findsOneWidget);

    await tester.tap(find.byType(Checkbox));
    await tester.pumpAndSettle();
    expect(find.text('1 selected'), findsOneWidget);
    await tester.tap(find.text(title));
    await tester.pumpAndSettle();
    expect(find.text('0 selected'), findsOneWidget);
    expect(find.byType(Dialog), findsNothing);
    verify(
      () => api.getIllustPages('1', cancellation: any(named: 'cancellation')),
    ).called(1);
    verifyNever(() => queue.enqueue(any()));
  }

  testWidgets(
    'bookmark thumbnail opens the viewer without selecting the work',
    (tester) async {
      await mount(tester, const BookmarksPage());
      when(
        () => bookmarks.loadPage(any(), 0, isCurrent: any(named: 'isCurrent')),
      ).thenAnswer(
        (_) async =>
            const PageResult(items: [_bookmark], total: 1, hasMore: false),
      );
      await tester.tap(find.byTooltip('Refresh'));
      await tester.pumpAndSettle();
      await checkPreviewAndSelection(tester, _bookmark.title);
    },
  );

  testWidgets('ranking thumbnail opens the viewer without selecting the work', (
    tester,
  ) async {
    await mount(tester, const RankingPage());
    when(() => api.getRanking(any())).thenAnswer((_) async => _ranking);
    await tester.tap(find.text('Preview'));
    await tester.pumpAndSettle();
    await checkPreviewAndSelection(tester, _ranking.items.single.title);
  });

  testWidgets(
    'leaving bookmarks removes listeners without reading a disposed ref',
    (tester) async {
      await mount(tester, const BookmarksPage());
      await tester.pumpWidget(const SizedBox());
      account.value = null;
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('changing visibility discards a pending filtered download', (
    tester,
  ) async {
    await mount(tester, const BookmarksPage());
    final pending =
        Completer<({BookmarkSyncResult summary, List<BookmarkItem> items})>();
    when(
      () => bookmarks.syncSnapshot(any(), isCurrent: any(named: 'isCurrent')),
    ).thenAnswer((_) => pending.future);
    await tester.tap(find.text('Download all filtered'));
    await tester.pump();
    await tester.tap(find.text('Private'));
    await tester.pumpAndSettle();
    pending.complete((
      summary: const BookmarkSyncResult(received: 1, removed: 0),
      items: const [_bookmark],
    ));
    await tester.pumpAndSettle();
    expect(find.text('Public result'), findsNothing);
    verifyNever(() => queue.enqueue(any()));
  });

  testWidgets('account changes drop stale ranking ranges', (tester) async {
    await mount(tester, const RankingPage());
    final pending = Completer<PageResult<RankingItem>>();
    when(() => api.getRanking(any())).thenAnswer((_) => pending.future);
    await tester.tap(find.text('Download page range'));
    await tester.pump();
    account.value = _session('43');
    pending.complete(_ranking);
    await tester.pumpAndSettle();
    verifyNever(() => queue.enqueue(any()));
  });

  testWidgets(
    'offline pagination keeps using local offsets and all cached tags',
    (tester) async {
      await mount(tester, const BookmarksPage());
      when(() => bookmarks.cachedTags(any()))
          .thenAnswer((_) async => ['another page']);
      final offsets = <int>[];
      when(() => bookmarks.cachedPage(any(), any())).thenAnswer((call) async {
        final offset = call.positionalArguments[1] as int;
        offsets.add(offset);
        return (
          items: offset == 0 ? [_bookmark] : <BookmarkItem>[],
          hasMore: offset == 0,
        );
      });
      when(
        () => bookmarks.loadPage(
          any(),
          any(),
          isCurrent: any(named: 'isCurrent'),
        ),
      ).thenThrow(StateError('offline'));
      account.value = _session('42');
      await tester.pumpAndSettle();
      expect(find.text('Public result'), findsOneWidget);
      await tester.tap(find.text('Next page'));
      await tester.pumpAndSettle();
      expect(offsets, [0, 1]);
      expect(find.text('Next page'), findsNothing);
      await tester.tap(find.text('Bookmark tag'));
      await tester.pumpAndSettle();
      expect(find.text('another page'), findsOneWidget);
    },
  );

  testWidgets(
    'ranking selections persist across pages but clear on a new chart',
    (tester) async {
      await mount(tester, const RankingPage());
      when(() => api.getRanking(any())).thenAnswer((_) async => _ranking);
      await tester.tap(find.text('Preview'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Select loaded'));
      await tester.pump();
      await tester.tap(find.byTooltip('Next page'));
      await tester.pumpAndSettle();
      expect(find.text('1 selected'), findsOneWidget);
      await tester.tap(find.text('Weekly'));
      await tester.pumpAndSettle();
      expect(find.text('0 selected'), findsOneWidget);
      expect(find.text('Daily result'), findsNothing);
      verifyNever(() => queue.enqueue(any()));
    },
  );
}

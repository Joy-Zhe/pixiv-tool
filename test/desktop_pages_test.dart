import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:pixiv_tool/app/app_services.dart';
import 'package:pixiv_tool/app/providers.dart';
import 'package:pixiv_tool/domain/models.dart';
import 'package:pixiv_tool/features/downloads/downloads_page.dart';
import 'package:pixiv_tool/features/pid/pid_page.dart';
import 'package:pixiv_tool/features/settings/settings_page.dart';
import 'package:pixiv_tool/infrastructure/downloads/persistent_download_queue.dart';
import 'package:pixiv_tool/infrastructure/pixiv/pixiv_api_client.dart';
import 'package:pixiv_tool/l10n/app_localizations.dart';

class _Services extends Mock implements AppServices {}

class _Api extends Mock implements PixivApiClient {}

class _Queue extends Mock implements PersistentDownloadQueue {}

const _prefs = AppPreferences(
  pidRoot: 'pid',
  rankingRoot: 'ranking',
  bookmarkRoot: 'bookmarks',
);
AccountSession _session(String id) => AccountSession(
  profile: AccountProfile(id: id, name: 'test'),
  cookie: 'fixture',
);

void main() {
  late _Services services;
  late _Queue queue;
  late ValueNotifier<AccountSession?> account;
  setUpAll(() {
    registerFallbackValue(_prefs);
    registerFallbackValue(
      const DownloadRequest(
        source: DownloadSource.pid,
        rootPath: 'pid',
        candidates: [],
      ),
    );
  });
  setUp(() {
    services = _Services();
    queue = _Queue();
    account = ValueNotifier<AccountSession?>(_session('A'));
    final prefs = ValueNotifier<AppPreferences?>(_prefs);
    when(() => services.accountState).thenReturn(account);
    when(() => services.preferenceState).thenReturn(prefs);
    when(() => services.downloads).thenReturn(queue);
    addTearDown(account.dispose);
    addTearDown(prefs.dispose);
  });
  Future<void> mount(WidgetTester tester, Widget child) async {
    tester.view.physicalSize = const Size(1200, 1100);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [appServicesProvider.overrideWithValue(services)],
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: child,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('queue pages keep account totals and switch rows', (
    tester,
  ) async {
    for (final page in [1, 2]) {
      when(() => queue.watch(page: page, pageSize: 100)).thenAnswer(
        (_) => Stream.value(
          DownloadQueueSnapshot(
            jobs: [
              DownloadJobView(
                id: '$page',
                pid: '$page',
                title: 'page $page',
                status: DownloadStatus.paused,
                completedBytes: 0,
                totalBytes: 0,
                completedFiles: 0,
                totalFiles: 0,
                rootPath: 'pid',
              ),
            ],
            bytesPerSecond: 0,
            totals: const {DownloadStatus.paused: 101},
            page: page,
          ),
        ),
      );
    }
    await mount(tester, const DownloadsPage());
    expect(find.text('101 tasks'), findsOneWidget);
    expect(find.text('page 1'), findsOneWidget);
    await tester.tap(find.byTooltip('Next page'));
    await tester.pumpAndSettle();
    expect(find.text('page 2'), findsOneWidget);
    expect(find.text('page 1'), findsNothing);
    expect(find.text('101 tasks'), findsOneWidget);
  });
  testWidgets('PID request cannot enqueue after the account changes', (
    tester,
  ) async {
    final api = _Api();
    when(() => services.api).thenReturn(api);
    final detail = Completer<IllustDetail>();
    when(() => api.getIllust('123')).thenAnswer((_) => detail.future);
    await mount(tester, const PidPage());
    await tester.enterText(find.byType(TextField), '123');
    await tester.tap(find.byIcon(Icons.download));
    await tester.pump();
    verify(() => api.getIllust('123')).called(1);
    account.value = _session('B');
    detail.complete(
      const IllustDetail(
        pid: '123',
        title: 'test',
        authorId: '7',
        authorName: 'artist',
        pageCount: 1,
        type: IllustType.illust,
        thumbnailUrl: '',
      ),
    );
    await tester.pumpAndSettle();
    verifyNever(() => queue.enqueue(any()));
    expect(find.text('123'), findsNothing);
  });
  testWidgets('disk preview storage is opt-in and saved in preferences', (
    tester,
  ) async {
    when(
      () => services.savePreferences(
        any(),
        proxyPassword: any(named: 'proxyPassword'),
      ),
    ).thenAnswer((_) async {});
    await mount(tester, const SettingsPage());
    expect(
      tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
      isFalse,
    );
    await tester.tap(find.text('Cache thumbnails on disk'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byIcon(Icons.save));
    await tester.tap(find.byIcon(Icons.save));
    await tester.pumpAndSettle();
    final next =
        verify(() => services.savePreferences(captureAny(), proxyPassword: ''))
                .captured
                .single
            as AppPreferences;
    expect(next.cacheThumbnailsOnDisk, isTrue);
  });
}

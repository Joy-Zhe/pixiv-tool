import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';

import '../domain/models.dart';
import '../infrastructure/credentials/secure_credential_store.dart';
import '../infrastructure/database/app_database.dart';
import '../infrastructure/database/preferences_repository.dart';
import '../infrastructure/downloads/persistent_download_queue.dart';
import '../infrastructure/network/pixiv_http_client.dart';
import '../infrastructure/network/system_proxy_resolver.dart';
import '../infrastructure/pixiv/bookmark_repository_impl.dart';
import '../infrastructure/pixiv/pixiv_api_client.dart';
import '../infrastructure/pixiv/pixiv_session_impl.dart';

class AppServices {
  AppServices._();

  late final AppDatabase database;
  late final SecureCredentialStore credentials;
  late final DriftPreferencesRepository preferences;
  late PixivHttpClient http;
  late PixivApiClient api;
  late PixivSessionImpl session;
  late BookmarkRepositoryImpl bookmarks;
  late PersistentDownloadQueue downloads;

  final preferenceState = ValueNotifier<AppPreferences?>(null);
  final accountState = ValueNotifier<AccountSession?>(null);

  static Future<AppServices> create() async {
    final services = AppServices._();
    services.database = AppDatabase();
    services.credentials = SecureCredentialStore();
    services.preferences = DriftPreferencesRepository(services.database);
    final prefs = await services.preferences.load();
    final password = await services.credentials.readProxyPassword() ?? '';
    final systemProxy = await loadSystemProxySettings();
    services.http = PixivHttpClient(
      proxy: prefs.proxy,
      proxyPassword: password,
      systemProxy: systemProxy,
    );
    await services.http.configureThumbnailCache(prefs.cacheThumbnailsOnDisk);
    services.api = PixivApiClient(services.http);
    services.session = PixivSessionImpl(
      http: services.http,
      credentials: services.credentials,
    );
    services.bookmarks = BookmarkRepositoryImpl(
      services.database,
      services.api,
    );
    services.downloads = PersistentDownloadQueue(
      database: services.database,
      api: services.api,
      http: services.http,
      concurrency: prefs.concurrentDownloads,
      requireAccount: true,
    );
    services.preferenceState.value = prefs;
    await services.downloads.initialize();
    await services.restoreSession();
    return services;
  }

  Future<AccountSession?> restoreSession() => _changeSession(session.restore);

  Future<AccountSession> loginWithCookie(String cookie) =>
      _changeSession(() => session.loginWithCookie(cookie));

  Future<AccountSession> loginWithWebView() =>
      _changeSession(session.loginWithWebView);

  bool _changingSession = false;

  Future<T> _exclusive<T>(Future<T> Function() action) async {
    if (_changingSession) throw StateError('Account change in progress');
    _changingSession = true;
    try {
      return await action();
    } finally {
      _changingSession = false;
    }
  }

  Future<T> _changeSession<T extends AccountSession?>(
    Future<T> Function() authenticate,
  ) => _exclusive<T>(() => _applySession<T>(authenticate));

  Future<T> _applySession<T extends AccountSession?>(
    Future<T> Function() authenticate,
  ) async {
    if (accountState.value != null) await downloads.setAccount(null);
    try {
      final result = await authenticate();
      if (result != null) await _storeAccount(result);
      return result;
    } finally {
      await downloads.setAccount(session.current?.profile.id);
      accountState.value = session.current;
    }
  }

  Future<void> logout() => _changeSession<AccountSession?>(() async {
    await session.logout();
    return null;
  });

  Future<void> savePreferences(
    AppPreferences next, {
    String proxyPassword = '',
  }) => _exclusive(() async {
    final previous = preferenceState.value!;
    await preferences.save(next);
    if (proxyPassword.isNotEmpty) {
      await credentials.writeProxyPassword(proxyPassword);
    }
    final proxyChanged =
        previous.proxy.mode != next.proxy.mode ||
        previous.proxy.host != next.proxy.host ||
        previous.proxy.port != next.proxy.port ||
        previous.proxy.username != next.proxy.username ||
        proxyPassword.isNotEmpty;
    if (proxyChanged) {
      final effectiveProxyPassword = proxyPassword.isNotEmpty
          ? proxyPassword
          : await credentials.readProxyPassword() ?? '';
      final oldHttp = http;
      final systemProxy = await loadSystemProxySettings();
      http = PixivHttpClient(
        proxy: next.proxy,
        proxyPassword: effectiveProxyPassword,
        systemProxy: systemProxy,
      );
      api = PixivApiClient(http);
      session = PixivSessionImpl(http: http, credentials: credentials);
      bookmarks = BookmarkRepositoryImpl(database, api);
      await downloads.reconfigure(api: api, http: http);
      oldHttp.close();
      await _applySession(session.restore);
    }
    await http.configureThumbnailCache(next.cacheThumbnailsOnDisk);
    if (previous.concurrentDownloads != next.concurrentDownloads) {
      downloads.setConcurrency(next.concurrentDownloads);
    }
    preferenceState.value = next;
  });

  Future<void> dispose() async {
    await downloads.dispose();
    http.close();
    await database.close();
    preferenceState.dispose();
    accountState.dispose();
  }

  Future<void> _storeAccount(AccountSession account) => database
      .into(database.accounts)
      .insertOnConflictUpdate(
        AccountsCompanion.insert(
          id: account.profile.id,
          name: account.profile.name,
          avatarUrl: Value(account.profile.avatarUrl),
          updatedAt: DateTime.now(),
        ),
      );
}

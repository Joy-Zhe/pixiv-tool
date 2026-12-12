import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../../domain/models.dart';
import 'request_cancellation.dart';
import 'system_proxy_resolver.dart';
import 'thumbnail_cache.dart';

class PreviewTooLarge extends FormatException {
  const PreviewTooLarge() : super('Preview exceeds the image size limit');
}

class PixivHttpException implements Exception {
  const PixivHttpException(
    this.statusCode,
    this.message, {
    this.uri,
    this.retryAfter,
  });

  final int statusCode;
  final String message;
  final Uri? uri;
  final Duration? retryAfter;

  DownloadErrorCode get errorCode => switch (statusCode) {
    401 => DownloadErrorCode.authExpired,
    403 => DownloadErrorCode.forbidden,
    404 => DownloadErrorCode.notFound,
    429 => DownloadErrorCode.rateLimited,
    _ => DownloadErrorCode.network,
  };

  @override
  String toString() => 'PixivHttpException($statusCode): $message';
}

class PixivHttpClient {
  PixivHttpClient({
    required ProxyConfig proxy,
    String proxyPassword = '',
    String cookie = '',
    HttpClient? client,
    this.systemProxy = const SystemProxySettings(),
    this.responseIdleTimeout = const Duration(seconds: 30),
    this.previewByteLimit = 64 * 1024 * 1024,
  }) : _proxy = proxy,
       _proxyPassword = proxyPassword,
       _cookie = cookie,
       _client = client ?? HttpClient() {
    _configureProxy();
    _client.connectionTimeout = const Duration(seconds: 20);
    _client.idleTimeout = const Duration(seconds: 30);
    _client.maxConnectionsPerHost = 8;
  }

  static const userAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/123.0.0.0 Safari/537.36';

  final ProxyConfig _proxy;
  final SystemProxySettings systemProxy;
  final Duration responseIdleTimeout;
  final int previewByteLimit;
  final String _proxyPassword;
  final HttpClient _client;
  final Random _random = Random();
  String _cookie;
  int _sessionGeneration = 0;
  bool _cacheOnDisk = false;
  ThumbnailCache _thumbnails = ThumbnailCache(diskBytes: 0);
  bool _closed = false;

  HttpClient get rawClient => _client;
  String get cookie => _cookie;
  int get sessionGeneration => _sessionGeneration;

  set cookie(String value) {
    final next = value.trim();
    if (next == _cookie) return;
    _cookie = next;
    _sessionGeneration++;
    unawaited(clearThumbnails());
  }

  Future<void> configureThumbnailCache(bool cacheOnDisk) async {
    if (_cacheOnDisk == cacheOnDisk) return;
    _cacheOnDisk = cacheOnDisk;
    await clearThumbnails();
  }

  Future<void> clearThumbnails() {
    final previous = _thumbnails;
    if (!_closed) {
      _thumbnails = _cacheOnDisk
          ? ThumbnailCache()
          : ThumbnailCache(diskBytes: 0);
    }
    return previous.close();
  }

  PixivHttpClient forSession(String cookie) => PixivHttpClient(
    proxy: _proxy,
    proxyPassword: _proxyPassword,
    systemProxy: systemProxy,
    responseIdleTimeout: responseIdleTimeout,
    previewByteLimit: previewByteLimit,
    cookie: cookie,
  );

  void _checkSession(int generation) {
    if (generation != _sessionGeneration) {
      throw const PixivHttpException(401, 'Pixiv session changed');
    }
  }

  void _configureProxy() {
    _client.findProxy = switch (_proxy.mode) {
      ProxyMode.direct => (_) => 'DIRECT',
      ProxyMode.manual => (_) => 'PROXY ${_proxy.host}:${_proxy.port}',
      ProxyMode.system =>
        (uri) => _hasEnvironmentProxy
            ? HttpClient.findProxyFromEnvironment(uri)
            : systemProxy.findProxy(uri),
    };
    if (_proxy.mode == ProxyMode.manual && _proxy.username.isNotEmpty) {
      _client.authenticateProxy = (host, port, scheme, realm) async {
        _client.addProxyCredentials(
          host,
          port,
          realm ?? '',
          HttpClientBasicCredentials(_proxy.username, _proxyPassword),
        );
        return true;
      };
    }
  }

  bool get _hasEnvironmentProxy => const [
    'HTTP_PROXY',
    'HTTPS_PROXY',
    'ALL_PROXY',
    'http_proxy',
    'https_proxy',
    'all_proxy',
  ].any((key) => Platform.environment[key]?.isNotEmpty ?? false);

  Future<Map<String, dynamic>> getJson(
    Uri uri, {
    bool requireAuth = true,
    RequestCancellation? cancellation,
  }) async {
    final token = cancellation ?? RequestCancellation();
    final generation = _sessionGeneration;
    final response = await open(
      'GET',
      uri,
      requireAuth: requireAuth,
      retry: true,
      cancellation: token,
    );
    try {
      final body = utf8.decode(await _readBody(response, token));
      _checkSession(generation);
      final decoded = jsonDecode(body);
      if (decoded is! Map<String, dynamic>) {
        throw PixivHttpException(
          response.statusCode,
          'Expected a JSON object',
          uri: uri,
        );
      }
      if (decoded['error'] == true) {
        throw PixivHttpException(
          response.statusCode,
          decoded['message']?.toString() ?? 'Pixiv rejected the request',
          uri: uri,
        );
      }
      return decoded;
    } on FormatException catch (error) {
      throw PixivHttpException(
        response.statusCode,
        'Invalid JSON: $error',
        uri: uri,
      );
    }
  }

  Future<Uint8List> getThumbnail(Uri uri) =>
      _thumbnails.load(uri.toString(), (token) async {
        final response = await open(
          'GET',
          uri,
          requireAuth: false,
          retry: true,
          cancellation: token,
          headers: const {
            HttpHeaders.acceptHeader: 'image/avif,image/webp,image/*,*/*;q=0.8',
          },
        );
        return _readBody(response, token);
      });

  /// Full previews belong to the viewer and never enter the thumbnail cache.
  Future<Uint8List> getPreview(
    Uri uri, {
    required RequestCancellation cancellation,
  }) async {
    final generation = _sessionGeneration;
    final response = await open(
      'GET',
      uri,
      requireAuth: false,
      cancellation: cancellation,
      headers: const {
        HttpHeaders.acceptHeader: 'image/avif,image/webp,image/*,*/*;q=0.8',
      },
    );
    final bytes = await _readBody(
      response,
      cancellation,
      maxBytes: previewByteLimit,
    );
    _checkSession(generation);
    if (bytes.isEmpty) throw const FormatException('Preview response is empty');
    return bytes;
  }

  Future<Uint8List> _readBody(
    HttpClientResponse response,
    RequestCancellation token, {
    bool discard = false,
    int? maxBytes,
  }) async {
    final bytes = BytesBuilder(copy: false);
    Stream<List<int>> stream = response.timeout(responseIdleTimeout);
    if (maxBytes != null) {
      const tooLarge = PreviewTooLarge();
      if (response.contentLength > maxBytes) {
        await response.listen(null).cancel();
        throw tooLarge;
      }
      // Chunked or compressed responses cannot be bounded by Content-Length.
      stream = stream.map((chunk) {
        if (bytes.length + chunk.length > maxBytes) throw tooLarge;
        return chunk;
      });
    }
    final done = Completer<void>();
    final subscription = stream.listen(
      discard ? null : bytes.add,
      onError: done.completeError,
      onDone: done.complete,
      cancelOnError: true,
    );
    await token.bind(
      done.future,
      onCancel: () => unawaited(subscription.cancel()),
    );
    return bytes.takeBytes();
  }

  Future<HttpClientResponse> open(
    String method,
    Uri uri, {
    bool requireAuth = true,
    bool retry = false,
    Map<String, String> headers = const {},
    RequestCancellation? cancellation,
  }) async {
    final generation = _sessionGeneration;
    final token = cancellation ?? RequestCancellation();
    if (requireAuth && _cookie.isEmpty) {
      throw PixivHttpException(
        401,
        'Pixiv session is not configured',
        uri: uri,
      );
    }
    Object? lastError;
    final attempts = retry ? 5 : 1;
    for (var attempt = 0; attempt < attempts; attempt++) {
      token.throwIfCancelled();
      _checkSession(generation);
      try {
        // openUrl has no abort handle until the connection is established.
        final connection = _client.openUrl(method, uri).then((request) {
          if (token.isCancelled || generation != _sessionGeneration) {
            request.done.ignore();
            request.abort();
          }
          return request;
        });
        final request = await token.bind(connection);
        token.throwIfCancelled();
        _checkSession(generation);
        request.headers.set(HttpHeaders.userAgentHeader, userAgent);
        request.headers.set(
          HttpHeaders.refererHeader,
          'https://www.pixiv.net/',
        );
        request.headers.set('Origin', 'https://www.pixiv.net');
        request.headers.set(
          HttpHeaders.acceptLanguageHeader,
          'zh-CN,zh;q=0.9,en;q=0.8',
        );
        if (_cookie.isNotEmpty)
          request.headers.set(HttpHeaders.cookieHeader, _cookie);
        headers.forEach(request.headers.set);
        final response = await token.bind(
          request.close().timeout(
            const Duration(seconds: 30),
            onTimeout: () {
              request.abort();
              throw TimeoutException('Timed out waiting for response headers');
            },
          ),
          onCancel: () => request.abort(const RequestCancelled()),
        );
        if (response.statusCode >= 200 && response.statusCode < 300)
          return response;
        if (!_isRetryable(response.statusCode) || attempt == attempts - 1) {
          await _readBody(response, token, discard: true);
          throw PixivHttpException(
            response.statusCode,
            response.reasonPhrase,
            uri: uri,
            retryAfter: _retryAfter(
              response.headers.value(HttpHeaders.retryAfterHeader),
            ),
          );
        }
        final delay = _retryDelay(
          attempt,
          response.headers.value(HttpHeaders.retryAfterHeader),
        );
        await _readBody(response, token, discard: true);
        await token.delay(delay);
      } on RequestCancelled {
        rethrow;
      } on PixivHttpException {
        rethrow;
      } on Object catch (error) {
        lastError = error;
        if (attempt == attempts - 1) break;
        await token.delay(_retryDelay(attempt, null));
      }
    }
    throw PixivHttpException(0, 'Network request failed: $lastError', uri: uri);
  }

  bool _isRetryable(int code) => code == 408 || code == 429 || code >= 500;

  Duration _retryDelay(int attempt, String? retryAfter) {
    final serverDelay = _retryAfter(retryAfter);
    if (serverDelay != null) return serverDelay;
    final base = 1 << attempt.clamp(0, 3);
    return Duration(milliseconds: base * 1000 + _random.nextInt(350));
  }

  Duration? _retryAfter(String? value) {
    final seconds = int.tryParse(value ?? '');
    return seconds == null ? null : Duration(seconds: seconds.clamp(1, 60));
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _sessionGeneration++;
    unawaited(_thumbnails.close());
    _client.close(force: false);
  }
}

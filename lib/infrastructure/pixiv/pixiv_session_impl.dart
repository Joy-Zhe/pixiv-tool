import '../../domain/contracts.dart';
import '../../domain/models.dart';
import '../credentials/secure_credential_store.dart';
import '../network/pixiv_http_client.dart';
import 'pixiv_api_client.dart';

typedef WebLoginCookieProvider = Future<String?> Function();

class PixivSessionImpl implements PixivSession {
  PixivSessionImpl({
    required PixivHttpClient http,
    CredentialStore? credentials,
    WebLoginCookieProvider? webLogin,
  }) : _http = http,
       _credentials = credentials ?? SecureCredentialStore(),
       _webLogin = webLogin;

  final PixivHttpClient _http;
  final CredentialStore _credentials;
  WebLoginCookieProvider? _webLogin;
  AccountSession? _current;
  bool _canRetryRestore = false;

  AccountSession? get current => _current;
  bool get canRetryRestore => _canRetryRestore;

  set webLoginProvider(WebLoginCookieProvider provider) => _webLogin = provider;

  @override
  Future<AccountSession> loginWithWebView() async {
    final cookie = await _webLogin?.call();
    if (cookie == null || cookie.trim().isEmpty) {
      throw StateError('Web login was cancelled or returned no Pixiv cookie');
    }
    return loginWithCookie(cookie);
  }

  @override
  Future<AccountSession> loginWithCookie(String rawCookie) async {
    final cookie = rawCookie.trim();
    if (cookie.isEmpty) throw const FormatException('Empty Pixiv cookie');
    // Do not expose an unverified cookie to concurrent downloads or searches.
    final candidate = _http.forSession(cookie);
    try {
      final profile = await PixivApiClient(candidate).getCurrentAccount();
      await _credentials.writeCookie(cookie);
      _http.cookie = cookie;
      _canRetryRestore = false;
      return _current = AccountSession(profile: profile, cookie: cookie);
    } finally {
      candidate.close();
    }
  }

  @override
  Future<AccountSession?> restore() async {
    if (_current != null) return _current;
    final cookie = await _credentials.readCookie();
    _canRetryRestore = false;
    if (cookie == null || cookie.trim().isEmpty) return null;
    _http.cookie = cookie;
    try {
      final profile = await PixivApiClient(_http).getCurrentAccount();
      return _current = AccountSession(profile: profile, cookie: cookie);
    } on PixivHttpException catch (error) {
      if (error.statusCode == 401) {
        await _credentials.clearSession();
      } else {
        _canRetryRestore = true;
      }
    } on Object {
      _canRetryRestore = true;
    }
    _http.cookie = '';
    return null;
  }

  @override
  Future<void> logout() async {
    _canRetryRestore = false;
    _current = null;
    _http.cookie = '';
    await _credentials.clearSession();
  }
}

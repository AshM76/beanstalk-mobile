// lib/services/api/api_service.dart
//
// Single HTTP client for the Beanstalk backend.
//
// Auth model (for now): the app has no login screen, so we persist:
//   - api_user_id : a device-scoped UUID (auto-generated on first use) that
//                    stands in for an authenticated user until a real login
//                    flow exists. Call [setAuth] to replace it with the real
//                    user_id once the app has one.
//   - api_jwt     : optional bearer token, attached as Authorization header
//                    when present.
//
// The backend currently enforces `req.user.user_id === :userId` on all
// portfolio routes, so running this against a real server will 401 until a
// JWT is wired up. That's a backend/auth concern, not this client's concern.

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'auth_token_storage.dart';

import '../../config/app_config.dart';

/// Result of an API call. Either a success with parsed payload, or a failure
/// with a human-readable error message. Mirrors the `null == ok, String == err`
/// contract that PortfolioService.buy/sell originally used.
class ApiResult<T> {
  final T? data;
  final String? error;
  final int? statusCode;

  const ApiResult.ok(this.data)
      : error = null,
        statusCode = 200;
  const ApiResult.fail(this.error, {this.statusCode}) : data = null;

  bool get isOk => error == null;
}

class ApiService {
  // ── Configuration ────────────────────────────────────────────────────────
  //
  // Base URL comes from AppConfig (the single source of truth), which reads
  // --dart-define=API_BASE_URL and defaults to the production Fly.io host.
  // Override at runtime via init(baseUrlOverride:) — used by tests. For local
  // development, pass --dart-define=API_BASE_URL=http://localhost:8080
  // (start-demo.sh does this automatically).
  static const String _defaultBaseUrl = AppConfig.apiBaseUrl;

  static const _kUserIdKey = 'api_user_id';
  static const _kJwtKey = 'api_jwt';
  static const _kUserNameKey = 'api_user_name';
  static const _kRememberMeKey = 'auth_remember_me';

  // ── Singleton setup ──────────────────────────────────────────────────────
  static final ApiService _instance = ApiService._();
  factory ApiService() => _instance;
  ApiService._();

  String _baseUrl = _defaultBaseUrl;
  String? _userId;
  String? _jwt;
  String? _userName;
  bool _initialized = false;

  /// Invoked when a protected request returns 401 (missing/expired/invalid
  /// token). main.dart wires this up to clear the UI and route back to login.
  /// Left null in tests / headless use.
  void Function()? onUnauthorized;
  bool _handlingUnauthorized = false;

  /// Public auth routes — a 401 here means bad credentials, not an expired
  /// session, so it must NOT trigger the sign-out/redirect handler.
  static const _publicAuthPaths = {'/api/auth/login', '/api/auth/register'};

  String get baseUrl => _baseUrl;

  /// "Keep me signed in": whether a session persists across launches.
  /// Governs PERSISTENCE only — the password is never stored either way.
  /// A plain boolean, so it lives in SharedPreferences. Defaults to true.
  static Future<bool> rememberMe() async =>
      (await SharedPreferences.getInstance()).getBool(_kRememberMeKey) ?? true;

  static Future<void> setRememberMe(bool value) async =>
      (await SharedPreferences.getInstance()).setBool(_kRememberMeKey, value);

  /// Must be called once at app start (e.g. in main()) before using other
  /// methods. Loads the persisted userId + JWT and generates a device-scoped
  /// UUID if this is the first launch. Idempotent.
  Future<void> init({String? baseUrlOverride}) async {
    if (_initialized && baseUrlOverride == null) return;
    if (baseUrlOverride != null) _baseUrl = baseUrlOverride;

    final p = await SharedPreferences.getInstance();
    // Pre-secure-storage builds kept the auth keys in SharedPreferences;
    // move them over once before the first read.
    final store = AuthTokenStorage.instance;
    await store.migrateLegacyAuth(p);
    _userId = await store.read(AuthTokenStorage.kUserId);
    if (_userId == null || _userId!.isEmpty) {
      _userId = _generateDeviceId();
      await store.write(AuthTokenStorage.kUserId, _userId!);
      debugPrint('[ApiService] generated new device userId=$_userId');
    }
    _jwt = await store.read(AuthTokenStorage.kJwt);
    _userName = await store.read(AuthTokenStorage.kUserName);
    _initialized = true;

    // Refresh-on-launch: every cold start restarts the 30-day clock, and a
    // token that expired within the server's grace window is renewed BEFORE
    // the boot data loads can 401 on it. Awaited so that ordering holds, but
    // it can never block boot beyond its short timeout: any failure (offline,
    // server down, beyond grace, persistence off) falls through to the
    // existing token and boot proceeds.
    if (_jwt != null && _jwt!.isNotEmpty) {
      await _attemptTokenRefresh();
    }
  }

  /// Set the authenticated user. Call from a real login flow when it exists.
  Future<void> setAuth({required String userId, String? jwt, String? name}) async {
    final p = await SharedPreferences.getInstance();

    // If a *different* identity is signing in than the one previously
    // persisted, clear the device-global `profile_display_name` so the new
    // user falls through to their real auth-response name instead of
    // inheriting the previous user's hand-edited nickname. The in-app
    // Logout button already does this on its own (see profile_page.dart
    // `_logout`), but that path is bypassed by:
    //   - kDebugMode auth wipes in main.dart (clears the JWT + userId but
    //     leaves profile_display_name behind),
    //   - any "sign in as someone else" flow that doesn't go through
    //     Logout first.
    // We only clear when the userId actually changed; same-user re-logins
    // keep their custom display name.
    final store = AuthTokenStorage.instance;
    final priorUserId = await store.read(AuthTokenStorage.kUserId);
    if (priorUserId == null || priorUserId.isEmpty || priorUserId != userId) {
      await p.remove('profile_display_name');
    }

    _userId = userId;
    _jwt = jwt;
    _userName = name;
    // A fresh sign-in re-arms the 401 handler for the new session.
    _handlingUnauthorized = false;
    if (!(p.getBool(_kRememberMeKey) ?? true)) {
      // Session-only mode: the token stays in memory for this run, and any
      // previously persisted session is dropped so it can't resurrect on
      // the next cold start.
      await store.deleteAll();
      return;
    }
    await store.write(AuthTokenStorage.kUserId, userId);
    if (jwt != null) {
      await store.write(AuthTokenStorage.kJwt, jwt);
    } else {
      await store.delete(AuthTokenStorage.kJwt);
    }
    if (name != null && name.isNotEmpty) {
      await store.write(AuthTokenStorage.kUserName, name);
    } else {
      await store.delete(AuthTokenStorage.kUserName);
    }
  }

  /// Display name from the last successful auth response, or null if the user
  /// authenticated before name capture was wired up (legacy sessions).
  String? get userName => _userName;

  /// True when the user has authenticated (JWT is present).
  bool get isAuthenticated => _jwt != null && _jwt!.isNotEmpty;

  /// Current user id (device-scoped UUID until a real login is wired up).
  String get currentUserId {
    assert(_initialized, 'ApiService.init() must be called before use');
    return _userId!;
  }

  // ── Auth endpoints ──────────────────────────────────────────────────────

  /// Register a new account. On success, persists the returned JWT + userId
  /// so subsequent API calls are authenticated. Returns null on success or
  /// an error string on failure.
  Future<String?> register({
    required String name,
    required String email,
    required String password,
  }) async {
    final r = await _post('/api/auth/register', {
      'name': name,
      'email': email,
      'password': password,
    });
    if (!r.isOk) return r.error ?? 'Registration failed';
    final d = r.data as Map;
    await setAuth(
      userId: d['user_id'] as String,
      jwt: d['token'] as String?,
      name: d['name'] as String?,
    );
    return null;
  }

  /// Log in with email + password. On success, persists the JWT + userId.
  /// Returns null on success or an error string on failure.
  Future<String?> login({
    required String email,
    required String password,
  }) async {
    final r = await _post('/api/auth/login', {
      'email': email,
      'password': password,
    });
    if (!r.isOk) return r.error ?? 'Login failed';
    final d = r.data as Map;
    await setAuth(
      userId: d['user_id'] as String,
      jwt: d['token'] as String?,
      name: d['name'] as String?,
    );
    return null;
  }

  /// Request a password-reset code for [email].
  ///
  /// The backend always responds 200 and never reveals whether the account
  /// exists. In the demo backend (no SMTP configured) the response carries a
  /// `dev_code` so the flow is usable without email — callers may surface it.
  /// Returns the parsed response on success (possibly containing `dev_code`),
  /// or a failure with an error string on network trouble.
  Future<ApiResult<Map<String, dynamic>>> requestPasswordReset(String email) async {
    final r = await _post('/api/auth/password/forgot', {'email': email});
    if (!r.isOk) return ApiResult.fail(r.error, statusCode: r.statusCode);
    final data =
        (r.data is Map) ? (r.data as Map).cast<String, dynamic>() : <String, dynamic>{};
    return ApiResult.ok(data);
  }

  /// Complete a password reset with the [code] delivered to [email]. On
  /// success, persists the returned JWT + userId (same as login) so the app
  /// lands signed in, and returns null. On failure returns an error string.
  Future<String?> resetPassword({
    required String email,
    required String code,
    required String password,
  }) async {
    final r = await _post('/api/auth/password/reset', {
      'email': email,
      'code': code,
      'password': password,
    });
    if (!r.isOk) return r.error ?? 'Password reset failed';
    final d = r.data as Map;
    await setAuth(
      userId: d['user_id'] as String,
      jwt: d['token'] as String?,
      name: d['name'] as String?,
    );
    return null;
  }

  /// Sign out — clears persisted credentials.
  Future<void> logout() async {
    _jwt = null;
    _userId = null;
    _userName = null;
    await AuthTokenStorage.instance.deleteAll();
    // Belt-and-braces: clear any legacy plaintext copies from builds that
    // predate secure storage.
    final p = await SharedPreferences.getInstance();
    await p.remove(_kJwtKey);
    await p.remove(_kUserIdKey);
    await p.remove(_kUserNameKey);
  }

  // ── Push notifications ────────────────────────────────────────────────────

  /// Register this device's FCM token with the backend so the signed-in user
  /// can receive push notifications. No-op when unauthenticated (the endpoint
  /// requires a JWT). Safe to call on every launch and on token refresh.
  Future<void> registerPushToken(String token, {String? platform}) async {
    if (token.isEmpty || _jwt == null || _jwt!.isEmpty) return;
    await _post('/api/notifications/register-token', {
      'token': token,
      if (platform != null) 'platform': platform,
      // Stable per-install id: lets the server tell a genuinely new device
      // (→ "new sign-in" security email) apart from FCM token rotation.
      'device_id': await _installId(),
    });
  }

  static const _kInstallIdKey = 'device_install_id';

  /// Per-install identifier, generated once and kept in SharedPreferences.
  /// Deliberately NOT the auth userId (which changes at login) — this names
  /// the physical install for new-device detection.
  Future<String> _installId() async {
    final p = await SharedPreferences.getInstance();
    var id = p.getString(_kInstallIdKey);
    if (id == null || id.isEmpty) {
      id = _generateDeviceId();
      await p.setString(_kInstallIdKey, id);
    }
    return id;
  }

  // ── HTTP core ────────────────────────────────────────────────────────────

  Map<String, String> get _headers => {
        'Content-Type': 'application/json',
        if (_jwt != null && _jwt!.isNotEmpty) 'Authorization': 'Bearer $_jwt',
      };

  Uri _url(String path, [Map<String, dynamic>? query]) {
    final cleanPath = path.startsWith('/') ? path : '/$path';
    final base = Uri.parse('$_baseUrl$cleanPath');
    if (query == null || query.isEmpty) return base;

    // Drop null entries; http package accepts Map<String, String> or
    // Map<String, Iterable<String>>. We stringify everything for simplicity.
    final cleaned = <String, String>{};
    query.forEach((k, v) {
      if (v == null) return;
      cleaned[k] = v.toString();
    });
    return base.replace(queryParameters: cleaned);
  }

  Future<ApiResult<dynamic>> _get(
    String path, {
    Map<String, dynamic>? query,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    try {
      final resp = await http.get(_url(path, query), headers: _headers).timeout(timeout);
      return _parse(resp, path);
    } on TimeoutException {
      return const ApiResult.fail('Network timeout');
    } catch (e) {
      return ApiResult.fail('Network error: $e');
    }
  }

  Future<ApiResult<dynamic>> _post(
    String path,
    Object? body, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    try {
      final resp = await http
          .post(_url(path), headers: _headers, body: jsonEncode(body ?? {}))
          .timeout(timeout);
      return _parse(resp, path);
    } on TimeoutException {
      return const ApiResult.fail('Network timeout');
    } catch (e) {
      return ApiResult.fail('Network error: $e');
    }
  }

  ApiResult<dynamic> _parse(http.Response resp, String path) {
    dynamic decoded;
    try {
      decoded = resp.body.isEmpty ? null : jsonDecode(resp.body);
    } catch (_) {
      decoded = resp.body;
    }

    if (resp.statusCode >= 200 && resp.statusCode < 300) {
      return ApiResult.ok(decoded);
    }

    // A 401 on a protected route means the token is missing/expired/invalid
    // (the API uses 403 for permission/ownership, so this is unambiguous).
    // Clear the session and bounce to login. Public auth routes are excluded —
    // a 401 there is bad credentials and is surfaced inline by the caller.
    if (resp.statusCode == 401 && !_publicAuthPaths.contains(path)) {
      _handleUnauthorized();
    }

    String errMsg;
    if (decoded is Map && decoded['error'] is String) {
      errMsg = decoded['error'] as String;
    } else if (decoded is String && decoded.isNotEmpty) {
      errMsg = decoded;
    } else {
      errMsg = 'HTTP ${resp.statusCode}';
    }
    return ApiResult.fail(errMsg, statusCode: resp.statusCode);
  }

  /// Handle a 401 from a protected route. Guarded so a burst of concurrent
  /// 401s triggers at most one check; re-armed on the next setAuth().
  ///
  /// Softened so a single transient 401 — a flaky endpoint, or a race during
  /// the boot data-load — can't wipe a token that is actually still valid.
  /// Before signing out we re-verify the current token against GET
  /// /api/auth/me: only a confirmed 401 (or no token) logs the user out. A
  /// 2xx means the session is fine, so we keep it; a network error means we
  /// cannot tell, so we also keep it rather than punish connectivity. A
  /// confirmed-dead token then gets exactly one refresh attempt (the server
  /// honors a grace window past expiry) before the wipe-and-logout.
  Future<void> _handleUnauthorized() async {
    if (_handlingUnauthorized) return;
    _handlingUnauthorized = true;
    if (!await _sessionConfirmedInvalid()) {
      // Transient or unverifiable — keep the session and re-arm the guard.
      _handlingUnauthorized = false;
      return;
    }
    // Confirmed dead — most likely the 30-day expiry. The /auth/me re-verify
    // above already settled transient-401 doubt, so this adds exactly one
    // round-trip, and only on a genuinely dead session: within the server's
    // grace window the token is renewed and the session survives; a tampered
    // or beyond-grace token fails refresh and falls through to the wipe.
    if (await _attemptTokenRefresh()) {
      _handlingUnauthorized = false;
      return;
    }
    await logout();
    onUnauthorized?.call();
  }

  /// Re-check the current token directly, bypassing [_parse] so this can never
  /// re-enter the 401 handler. Returns true only when the server definitively
  /// rejects the token with a 401; false for a 2xx, any other status, or any
  /// network/timeout error (we never sign out on uncertainty).
  Future<bool> _sessionConfirmedInvalid() async {
    final jwt = _jwt;
    if (jwt == null || jwt.isEmpty) return true;
    try {
      final resp = await http
          .get(_url('/api/auth/me'), headers: _headers)
          .timeout(const Duration(seconds: 8));
      return resp.statusCode == 401;
    } catch (_) {
      // Network error / timeout — cannot confirm; keep the session.
      return false;
    }
  }

  /// Exchange the current token for a fresh 30-day one via
  /// POST /api/auth/refresh (the server accepts tokens expired within its
  /// grace window). Bypasses [_parse] so its own 401 can never re-enter the
  /// 401 handler.
  ///
  /// Only runs when "Keep me signed in" is ON: in session-only mode nothing
  /// may outlive the run, so silently extending the session would defeat the
  /// toggle. Returns true when a new token was obtained and persisted; false
  /// on ANY failure, leaving the existing token untouched — a slow or offline
  /// network must never cost a session or stall the caller past [timeout].
  Future<bool> _attemptTokenRefresh({
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final jwt = _jwt;
    if (jwt == null || jwt.isEmpty) return false;
    if (!await rememberMe()) return false;
    try {
      final resp = await http
          .post(_url('/api/auth/refresh'), headers: _headers)
          .timeout(timeout);
      if (resp.statusCode != 200) return false;
      final decoded = jsonDecode(resp.body);
      final newToken = decoded is Map ? decoded['token'] : null;
      if (newToken is! String || newToken.isEmpty) return false;
      _jwt = newToken;
      await AuthTokenStorage.instance.write(AuthTokenStorage.kJwt, newToken);
      return true;
    } catch (_) {
      // Timeout / network / parse error — keep the current token.
      return false;
    }
  }

  // ── Portfolio endpoints ──────────────────────────────────────────────────

  /// GET /api/portfolio/:userId
  Future<ApiResult<Map<String, dynamic>>> getMainPortfolio(String userId) async {
    final r = await _get('/api/portfolio/$userId');
    if (!r.isOk) return ApiResult.fail(r.error, statusCode: r.statusCode);
    return ApiResult.ok((r.data as Map).cast<String, dynamic>());
  }

  /// GET /api/portfolio/:userId?contest_id=:contestId
  ///
  /// Returns the user's portfolio for a specific contest (same response
  /// shape as getMainPortfolio — cash balance, positions, portfolio_id,
  /// portfolio_type, contest_id, etc.). Backend 404s if the user hasn't
  /// joined the contest.
  Future<ApiResult<Map<String, dynamic>>> getContestPortfolio(
    String userId,
    String contestId,
  ) async {
    final r = await _get(
      '/api/portfolio/$userId',
      query: {'contest_id': contestId},
    );
    if (!r.isOk) return ApiResult.fail(r.error, statusCode: r.statusCode);
    return ApiResult.ok((r.data as Map).cast<String, dynamic>());
  }

  /// POST /api/portfolio/:userId/trade
  ///
  /// [action] must be 'buy' or 'sell'. When [contestId] is non-null the
  /// backend routes the trade to that user's contest portfolio instead of
  /// their main portfolio. [portfolioId] takes precedence over [contestId]
  /// when both are provided.
  Future<ApiResult<Map<String, dynamic>>> executeTrade({
    required String userId,
    required String symbol,
    required String action,
    required num quantity,
    double? price,
    String? contestId,
    String? portfolioId,
  }) async {
    assert(action == 'buy' || action == 'sell');
    final body = <String, dynamic>{
      'action': action,
      'symbol': symbol,
      'quantity': quantity,
      if (price != null) 'price': price,
      if (contestId != null) 'contest_id': contestId,
      if (portfolioId != null) 'portfolio_id': portfolioId,
    };
    final r = await _post('/api/portfolio/$userId/trade', body);
    if (!r.isOk) return ApiResult.fail(r.error, statusCode: r.statusCode);
    return ApiResult.ok((r.data as Map).cast<String, dynamic>());
  }

  // ── Market data endpoints (Alpaca-backed) ───────────────────────────────

  /// GET /api/market/price/:symbol → latest Alpaca price for one symbol.
  /// Returns `{ok, symbol, price, timestamp}`.
  Future<ApiResult<Map<String, dynamic>>> getMarketPrice(String symbol) async {
    final r = await _get('/api/market/price/${symbol.toUpperCase()}');
    if (!r.isOk) return ApiResult.fail(r.error, statusCode: r.statusCode);
    return ApiResult.ok((r.data as Map).cast<String, dynamic>());
  }

  /// POST /api/market/prices → batch fetch. Returns `{ok, prices:[{symbol,price,timestamp}]}`.
  /// Preferred over N individual calls when loading the dashboard.
  Future<ApiResult<List<Map<String, dynamic>>>> getMarketPrices(
    List<String> symbols,
  ) async {
    if (symbols.isEmpty) return const ApiResult.ok(<Map<String, dynamic>>[]);
    final r = await _post('/api/market/prices', {
      'symbols': symbols.map((s) => s.toUpperCase()).toList(),
    });
    if (!r.isOk) return ApiResult.fail(r.error, statusCode: r.statusCode);
    final prices = ((r.data as Map)['prices'] as List?) ?? const [];
    return ApiResult.ok(
      prices.whereType<Map>().map((m) => m.cast<String, dynamic>()).toList(),
    );
  }

  /// GET /api/market/search?q=:query → Alpaca full-universe symbol/name
  /// search. Returns `{ok, results:[{symbol,name,exchange,...}]}`.
  Future<ApiResult<List<Map<String, dynamic>>>> searchMarket(String query) async {
    if (query.isEmpty) return const ApiResult.ok([]);
    final r = await _get('/api/market/search', query: {'q': query});
    if (!r.isOk) return ApiResult.fail(r.error, statusCode: r.statusCode);
    final results = ((r.data as Map)['results'] as List?) ?? const [];
    return ApiResult.ok(
      results.whereType<Map>().map((m) => m.cast<String, dynamic>()).toList(),
    );
  }

  // ── Contest endpoints ────────────────────────────────────────────────────

  /// GET /api/contests
  Future<ApiResult<List<Map<String, dynamic>>>> getContests({
    String? status,
    String? ageGroup,
    int limit = 20,
    int offset = 0,
  }) async {
    final r = await _get('/api/contests', query: {
      if (status != null) 'status': status,
      if (ageGroup != null) 'age_group': ageGroup,
      'limit': limit,
      'offset': offset,
    });
    if (!r.isOk) return ApiResult.fail(r.error, statusCode: r.statusCode);
    final payload = r.data;
    // Backend may return either a bare array or { contests: [...] }.
    List<dynamic> raw;
    if (payload is List) {
      raw = payload;
    } else if (payload is Map && payload['contests'] is List) {
      raw = payload['contests'] as List;
    } else {
      raw = const [];
    }
    return ApiResult.ok(raw.map((c) => (c as Map).cast<String, dynamic>()).toList());
  }

  /// GET /api/contests/:contestId/leaderboard
  ///
  /// Returns the age-group-keyed leaderboard payload:
  ///   { contest_id, leaderboards: { high_school: { rankings:[...] },
  ///     college: {...}, adults: {...} } }
  /// Each rankings entry carries rank, user_id, username, portfolio_value and
  /// return_percent. Parsing/merging of the age groups is the caller's job
  /// (see ContestService.fetchLeaderboard).
  Future<ApiResult<Map<String, dynamic>>> getLeaderboard(String contestId) async {
    final r = await _get('/api/contests/$contestId/leaderboard');
    if (!r.isOk) return ApiResult.fail(r.error, statusCode: r.statusCode);
    return ApiResult.ok((r.data as Map).cast<String, dynamic>());
  }

  /// GET /api/contests/:contestId/recap — the Cash-narrated contest recap.
  ///
  /// The backend serves a recap only once an admin has published it, and 404s
  /// otherwise. That 404 is the common, expected "not ready yet" case (not an
  /// error), so it's mapped to `ok(null)`; callers show a friendly waiting
  /// state. Any other non-2xx is a real failure.
  Future<ApiResult<Map<String, dynamic>?>> getContestRecap(String contestId) async {
    final r = await _get('/api/contests/$contestId/recap');
    if (r.statusCode == 404) return const ApiResult.ok(null);
    if (!r.isOk) return ApiResult.fail(r.error, statusCode: r.statusCode);
    return ApiResult.ok((r.data as Map).cast<String, dynamic>());
  }

  /// GET /api/contests/:contestId/recap/me — the signed-in user's private
  /// mini-recap. 404 (→ `ok(null)`) when the group recap isn't published yet or
  /// the user wasn't a participant; both are the expected "nothing to show"
  /// case, not an error.
  Future<ApiResult<Map<String, dynamic>?>> getMyContestRecap(String contestId) async {
    final r = await _get('/api/contests/$contestId/recap/me');
    if (r.statusCode == 404) return const ApiResult.ok(null);
    if (!r.isOk) return ApiResult.fail(r.error, statusCode: r.statusCode);
    return ApiResult.ok((r.data as Map).cast<String, dynamic>());
  }

  /// GET /api/contests/:contestId/messages — shared contest chat feed.
  Future<ApiResult<List<Map<String, dynamic>>>> getContestMessages(
    String contestId,
  ) async {
    final r = await _get('/api/contests/$contestId/messages');
    if (!r.isOk) return ApiResult.fail(r.error, statusCode: r.statusCode);
    final payload = r.data;
    final raw = (payload is Map && payload['messages'] is List)
        ? payload['messages'] as List
        : const [];
    return ApiResult.ok(
        raw.map((m) => (m as Map).cast<String, dynamic>()).toList());
  }

  /// POST /api/contests/:contestId/messages — send a chat message. The
  /// backend resolves the display name from the JWT.
  Future<ApiResult<Map<String, dynamic>>> postContestMessage(
    String contestId,
    String text,
  ) async {
    final r = await _post('/api/contests/$contestId/messages', {'text': text});
    if (!r.isOk) return ApiResult.fail(r.error, statusCode: r.statusCode);
    return ApiResult.ok((r.data as Map).cast<String, dynamic>());
  }

  /// POST /api/contests/:contestId/join
  Future<ApiResult<Map<String, dynamic>>> joinContest(
    String userId,
    String contestId, {
    String? ageGroup,
  }) async {
    final r = await _post('/api/contests/$contestId/join', {
      'user_id': userId,
      if (ageGroup != null) 'age_group': ageGroup,
    });
    if (!r.isOk) return ApiResult.fail(r.error, statusCode: r.statusCode);
    return ApiResult.ok((r.data as Map).cast<String, dynamic>());
  }

  // ── AI Advisor endpoints ─────────────────────────────────────────────────

  /// GET /api/ai/status → daily AI-advisor usage state for the current user.
  /// Backend shape: `{remaining, isPremium, usedToday}` (with snake_case
  /// fallbacks tolerated by the caller).
  Future<ApiResult<Map<String, dynamic>>> getAiStatus() async {
    final r = await _get('/api/ai/status');
    if (!r.isOk) return ApiResult.fail(r.error, statusCode: r.statusCode);
    return ApiResult.ok((r.data as Map).cast<String, dynamic>());
  }

  /// POST /api/ai/chat → next assistant reply for the running conversation.
  /// 429 propagates up so the caller can distinguish rate-limit from other
  /// failures.
  Future<ApiResult<Map<String, dynamic>>> sendAiChat(
    List<Map<String, dynamic>> messages,
  ) async {
    final r = await _post('/api/ai/chat', {'messages': messages});
    if (!r.isOk) return ApiResult.fail(r.error, statusCode: r.statusCode);
    return ApiResult.ok((r.data as Map).cast<String, dynamic>());
  }

  // ── Utilities ────────────────────────────────────────────────────────────

  // RFC 4122 v4 UUID using Random.secure(). Avoids pulling in the `uuid`
  // package just for device-id generation.
  String _generateDeviceId() {
    final rng = Random.secure();
    final bytes = List<int>.generate(16, (_) => rng.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40; // version 4
    bytes[8] = (bytes[8] & 0x3f) | 0x80; // variant 10
    String h(int i) => bytes[i].toRadixString(16).padLeft(2, '0');
    return '${h(0)}${h(1)}${h(2)}${h(3)}-'
        '${h(4)}${h(5)}-'
        '${h(6)}${h(7)}-'
        '${h(8)}${h(9)}-'
        '${h(10)}${h(11)}${h(12)}${h(13)}${h(14)}${h(15)}';
  }
}

// Token-refresh behaviour (A2 client side), driven against a real local
// HttpServer so the http-package plumbing, timeouts, and fallbacks are
// exercised end to end:
//
//  1. Boot-refresh fallback — a dead or silent network at launch must fall
//     through to the existing token and let init() complete; never block boot
//     past the refresh timeout, never cost the session.
//  2. Refresh-on-launch success — a 200 from /api/auth/refresh replaces the
//     persisted token.
//  3. "Keep me signed in" OFF — no refresh request is ever sent.
//  4. The 401 path — a confirmed-dead token is refreshed (session survives)
//     when the server grants one, and wiped only when refresh fails too.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:beanstalk/services/api/api_service.dart';
import 'package:beanstalk/services/api/auth_token_storage.dart';

const _origTok = 'original-token';

Future<void> _seedSignedInSession() async {
  AuthTokenStorage.useInMemoryForTesting();
  final store = AuthTokenStorage.instance;
  await store.write(AuthTokenStorage.kUserId, 'u1');
  await store.write(AuthTokenStorage.kJwt, _origTok);
  await store.write(AuthTokenStorage.kUserName, 'Tester');
}

Future<String?> _storedJwt() => AuthTokenStorage.instance.read(AuthTokenStorage.kJwt);

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('boot refresh falls through to the existing token when the server is unreachable', () async {
    await _seedSignedInSession();

    // Bind-then-close: connecting to this port now fails fast (refused).
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final deadPort = probe.port;
    await probe.close();

    await ApiService().init(baseUrlOverride: 'http://127.0.0.1:$deadPort');

    expect(ApiService().isAuthenticated, isTrue);
    expect(await _storedJwt(), _origTok);
  });

  test('boot refresh never blocks init past its timeout when the server hangs', () async {
    await _seedSignedInSession();

    // A server that accepts the connection and then says nothing, ever —
    // the worst-case "slow network". init() must still complete, bounded by
    // the refresh call's own timeout, with the session intact.
    final blackHole = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    blackHole.listen((_) {/* swallow the request; never respond */});

    final sw = Stopwatch()..start();
    await ApiService().init(baseUrlOverride: 'http://127.0.0.1:${blackHole.port}');
    sw.stop();

    expect(sw.elapsed, lessThan(const Duration(seconds: 10)),
        reason: 'boot must be bounded by the refresh timeout (5s), not hang');
    expect(ApiService().isAuthenticated, isTrue);
    expect(await _storedJwt(), _origTok);

    await blackHole.close(force: true);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('boot refresh stores the fresh token on a 200', () async {
    await _seedSignedInSession();

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) {
      expect(req.uri.path, '/api/auth/refresh');
      expect(req.headers.value('authorization'), 'Bearer $_origTok');
      req.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'token': 'fresh-token', 'user_id': 'u1'}))
        ..close();
    });

    await ApiService().init(baseUrlOverride: 'http://127.0.0.1:${server.port}');

    expect(ApiService().isAuthenticated, isTrue);
    expect(await _storedJwt(), 'fresh-token');

    await server.close(force: true);
  });

  test('no refresh request is sent when "Keep me signed in" is OFF', () async {
    SharedPreferences.setMockInitialValues({'auth_remember_me': false});
    await _seedSignedInSession();

    var hits = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) {
      hits++;
      req.response
        ..statusCode = 200
        ..write(jsonEncode({'token': 'should-never-be-used'}))
        ..close();
    });

    await ApiService().init(baseUrlOverride: 'http://127.0.0.1:${server.port}');
    // Give any stray request a moment to land before asserting none did.
    await Future<void>.delayed(const Duration(milliseconds: 200));

    expect(hits, 0);
    expect(await _storedJwt(), _origTok);

    await server.close(force: true);
  });

  test('a confirmed 401 refreshes within grace instead of logging out', () async {
    await _seedSignedInSession();

    // Protected route 401s, /auth/me confirms the token is dead, refresh
    // grants a new one → the session must survive with the fresh token.
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) {
      if (req.uri.path == '/api/auth/refresh') {
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'token': 'grace-token', 'user_id': 'u1'}));
      } else {
        req.response.statusCode = 401;
      }
      req.response.close();
    });
    final base = 'http://127.0.0.1:${server.port}';

    await ApiService().init(baseUrlOverride: base);
    // init()'s launch refresh already swapped the token; the 401 path below
    // must work regardless, so reset to a known stale one.
    await ApiService().setAuth(userId: 'u1', jwt: _origTok, name: 'Tester');

    final r = await ApiService().getMainPortfolio('u1');
    expect(r.isOk, isFalse); // the original call still failed…

    // …but the fire-and-forget 401 handler should refresh, not wipe.
    String? jwt;
    for (var i = 0; i < 50 && jwt != 'grace-token'; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      jwt = await _storedJwt();
    }
    expect(jwt, 'grace-token');
    expect(ApiService().isAuthenticated, isTrue);

    await server.close(force: true);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('a confirmed 401 still wipes the session when refresh is also rejected', () async {
    await _seedSignedInSession();

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) {
      req.response
        ..statusCode = 401
        ..close();
    });
    final base = 'http://127.0.0.1:${server.port}';

    // Skip init()'s launch refresh noise: seed the in-memory session directly.
    await ApiService().init(baseUrlOverride: base);
    await ApiService().setAuth(userId: 'u1', jwt: _origTok, name: 'Tester');

    await ApiService().getMainPortfolio('u1');

    var loggedOut = false;
    for (var i = 0; i < 50 && !loggedOut; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      loggedOut = !ApiService().isAuthenticated;
    }
    expect(loggedOut, isTrue);
    expect(await _storedJwt(), isNull);

    await server.close(force: true);
  }, timeout: const Timeout(Duration(seconds: 30)));
}

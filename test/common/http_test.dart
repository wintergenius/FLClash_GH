import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:fl_clash/common/constant.dart';
import 'package:fl_clash/common/http.dart';
import 'package:fl_clash/common/request.dart';
import 'package:fl_clash/common/webdav.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/state.dart';
import 'package:fl_clash/state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:riverpod/riverpod.dart';

class _FakeCertificate implements X509Certificate {
  @override
  String get issuer => 'CN=Untrusted';

  @override
  String get subject => 'CN=example.com';

  @override
  DateTime get startValidity => DateTime(2026);

  @override
  DateTime get endValidity => DateTime(2027);

  @override
  Uint8List get der => Uint8List(0);

  @override
  String get pem => '';

  @override
  Uint8List get sha1 => Uint8List(0);
}

/// Minimal loopback proxy mimicking Mihomo's HTTP proxy auth (`listener/http/proxy.go`
/// + `utils.go`): challenges unauthenticated requests with `407 Proxy-Authenticate: Basic`,
/// Base64-decodes `Proxy-Authorization: Basic` verbatim (no URL-decoding), splits on first `:`,
/// and responds `200 OK` on match or `403 Forbidden` (or `407` if [rejectWith407]) on mismatch.
class _FakeMihomoProxy {
  final ServerSocket _server;
  String? expectedCredential;
  Set<String>? acceptedCredentials;
  bool rejectWith407 = false;
  Future<void> Function(String requestLine, String? decodedCredential)?
  beforeResponse;
  String? Function(String requestLine, String? decodedCredential)?
  customResponse;
  final List<({String requestLine, String? decodedCredential})> requests = [];

  _FakeMihomoProxy._(this._server, this.expectedCredential) {
    _server.listen(_handle);
  }

  int get port => _server.port;

  static Future<_FakeMihomoProxy> start({String? expectedCredential}) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    return _FakeMihomoProxy._(server, expectedCredential);
  }

  static Future<_FakeMihomoProxy> startUnix(
    String socketPath, {
    String? expectedCredential,
  }) async {
    final server = await ServerSocket.bind(
      InternetAddress(socketPath, type: InternetAddressType.unix),
      0,
    );
    return _FakeMihomoProxy._(server, expectedCredential);
  }

  bool _isAuthorized(String decoded) {
    if (acceptedCredentials case final accepted?) {
      return accepted.contains(decoded);
    }
    return decoded == expectedCredential;
  }

  Future<void> _handle(Socket socket) async {
    try {
      final buffer = StringBuffer();
      await for (final chunk in socket) {
        buffer.write(latin1.decode(chunk));
        final raw = buffer.toString();
        if (!raw.contains('\r\n\r\n')) {
          continue;
        }
        final lines = raw.split('\r\n');
        final requestLine = lines.first;
        final authHeader = lines
            .where(
              (line) => line.toLowerCase().startsWith('proxy-authorization:'),
            )
            .firstOrNull;
        String? decoded;
        if (authHeader != null) {
          final value = authHeader
              .substring('proxy-authorization:'.length)
              .trim();
          if (value.toLowerCase().startsWith('basic ')) {
            decoded = utf8.decode(base64.decode(value.substring(6).trim()));
          }
        }
        requests.add((requestLine: requestLine, decodedCredential: decoded));

        if (beforeResponse case final hook?) {
          await hook(requestLine, decoded);
        }

        final requiresAuth =
            (acceptedCredentials != null && acceptedCredentials!.isNotEmpty) ||
            (expectedCredential != null && expectedCredential!.isNotEmpty);
        if (!requiresAuth) {
          socket.write(
            customResponse?.call(requestLine, decoded) ??
                'HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok',
          );
        } else if (decoded == null) {
          socket.write(
            'HTTP/1.1 407 Proxy Authentication Required\r\n'
            'Proxy-Authenticate: Basic\r\n'
            'Content-Length: 0\r\n'
            'Connection: close\r\n\r\n',
          );
        } else if (_isAuthorized(decoded)) {
          socket.write(
            customResponse?.call(requestLine, decoded) ??
                'HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok',
          );
        } else if (rejectWith407) {
          socket.write(
            'HTTP/1.1 407 Proxy Authentication Required\r\n'
            'Proxy-Authenticate: Basic\r\n'
            'Content-Length: 0\r\n'
            'Connection: close\r\n\r\n',
          );
        } else {
          socket.write(
            'HTTP/1.1 403 Forbidden\r\n'
            'Content-Length: 0\r\n'
            'Connection: close\r\n\r\n',
          );
        }
        await socket.flush();
        break;
      }
    } catch (_) {
    } finally {
      try {
        await socket.close();
      } catch (_) {}
    }
  }

  Future<void> close() => _server.close();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  ProviderContainer buildContainer({
    bool running = true,
    String? currentSsid,
    List<String> excludeSSIDs = const [],
    int mixedPort = 7890,
    bool checkCertificate = true,
    String androidSessionSecret = '',
    bool isAndroid = false,
    bool safeMode = false,
    bool allowLan = false,
    String androidSocketPath = '',
  }) {
    final container = ProviderContainer(
      overrides: [
        excludeSSIDsProvider.overrideWithValue(excludeSSIDs),
        androidPlatformProvider.overrideWithValue(isAndroid),
        safeModeProvider.overrideWithValue(safeMode),
        androidSessionProxySecretProvider.overrideWithValue(
          androidSessionSecret,
        ),
        androidLocalProxySocketPathProvider.overrideWithValue(
          androidSocketPath,
        ),
      ],
    )..listen(configProvider, (_, _) {});
    addTearDown(container.dispose);
    globalState.container = container;
    globalState.packageInfo = PackageInfo(
      appName: 'FlClash',
      packageName: 'com.follow.clash',
      version: '1.0.7',
      buildNumber: '1',
    );
    container.read(runTimeProvider.notifier).value = running ? 1 : null;
    container.read(currentSSIDProvider.notifier).value = currentSsid;
    container
        .read(patchClashConfigProvider.notifier)
        .value = const PatchClashConfig().copyWith(
      mixedPort: mixedPort,
      allowLan: allowLan,
    );
    container.read(appSettingProvider.notifier).value = const AppSettingProps()
        .copyWith(checkCertificate: checkCertificate);
    return container;
  }

  final remote = Uri.parse('https://example.com/path');

  test('loopback traffic always bypasses the proxy', () {
    final container = buildContainer();

    expect(
      FlClashHttpOverrides.findProxyFor(
        container,
        Uri.parse('http://$localhost:9090/ui'),
      ),
      'DIRECT',
    );
  });

  test(
    'routes through the mixed port without embedding credentials in PAC strings',
    () {
      final container = buildContainer(mixedPort: 7891);

      expect(
        FlClashHttpOverrides.findProxyFor(container, remote),
        'PROXY localhost:7891',
      );

      container
          .read(networkSettingProvider.notifier)
          .value = const NetworkProps().copyWith(
        authentication: const AuthenticationProps(
          enable: true,
          username: 'user',
          password: 'p@ss; DIRECT',
        ),
      );
      expect(
        FlClashHttpOverrides.findProxyFor(container, remote),
        'PROXY localhost:7891',
      );
    },
  );

  test('bypasses the proxy when the core is not running', () {
    final container = buildContainer(running: false);

    expect(FlClashHttpOverrides.findProxyFor(container, remote), 'DIRECT');
  });

  test('bypasses the proxy on an excluded SSID', () {
    final container = buildContainer(
      currentSsid: 'Office Wi-Fi',
      excludeSSIDs: const ['Office Wi-Fi'],
    );

    expect(FlClashHttpOverrides.findProxyFor(container, remote), 'DIRECT');
  });

  test('keeps proxying when the current SSID is not excluded', () {
    final container = buildContainer(
      currentSsid: 'Home Wi-Fi',
      excludeSSIDs: const ['Office Wi-Fi'],
    );

    expect(
      FlClashHttpOverrides.findProxyFor(container, remote),
      'PROXY localhost:7890',
    );
  });

  test('an untrusted certificate is rejected by default', () {
    final container = buildContainer();

    expect(
      FlClashHttpOverrides.allowBadCertificate(
        container,
        _FakeCertificate(),
        'example.com',
        443,
      ),
      isFalse,
    );
  });

  test('turning the check off accepts an untrusted certificate', () {
    final container = buildContainer(checkCertificate: false);

    expect(
      FlClashHttpOverrides.allowBadCertificate(
        container,
        _FakeCertificate(),
        'example.com',
        443,
      ),
      isTrue,
    );
  });

  test(
    'effectiveProxyCredentials protects Android loopback mixed-port unless LAN or user auth is set',
    () {
      final container = buildContainer(androidSessionSecret: 'ephemeral123');
      expect(container.read(effectiveProxyCredentialsProvider), [
        'gh:ephemeral123',
      ]);

      container
          .read(networkSettingProvider.notifier)
          .value = const NetworkProps().copyWith(
        authentication: const AuthenticationProps(
          enable: true,
          username: 'alice',
          password: 'custom',
        ),
      );
      expect(container.read(effectiveProxyCredentialsProvider), [
        'alice:custom',
      ]);

      container.read(networkSettingProvider.notifier).value =
          const NetworkProps();
      container.read(patchClashConfigProvider.notifier).value =
          const PatchClashConfig().copyWith(allowLan: true);
      expect(container.read(effectiveProxyCredentialsProvider), isEmpty);
    },
  );

  group('live loopback Basic proxy authentication (R2-P1-1)', () {
    test(
      'sends exact unencoded special-character Basic credentials for HTTP and HTTPS CONNECT',
      () async {
        const username = 'u@1; a';
        const password = 'p@ss;1:2+3%40 space';
        const expected = '$username:$password';
        final proxy = await _FakeMihomoProxy.start(
          expectedCredential: expected,
        );
        addTearDown(proxy.close);

        final container = buildContainer(mixedPort: proxy.port);
        container
            .read(networkSettingProvider.notifier)
            .value = const NetworkProps().copyWith(
          authentication: const AuthenticationProps(
            enable: true,
            username: username,
            password: password,
          ),
        );

        await HttpOverrides.runWithHttpOverrides(() async {
          final client = HttpClient();
          addTearDown(() => client.close(force: true));

          // 1. Plain HTTP through proxy -> 407 challenge -> verbatim unencoded Basic auth -> 200 OK.
          final req = await client.getUrl(Uri.parse('http://example.com/a'));
          final resp = await req.close();
          expect(resp.statusCode, 200);
          expect(await utf8.decoder.bind(resp).join(), 'ok');

          // 2. HTTPS CONNECT through proxy reuses exact unencoded Basic auth.
          try {
            final httpsReq = await client.getUrl(
              Uri.parse('https://example.com/b'),
            );
            await httpsReq.close();
          } on HandshakeException {
            // Expected: mock proxy returned HTTP 200 without a TLS server behind it.
          }
        }, FlClashHttpOverrides(container));

        expect(
          proxy.requests.map((r) => (r.requestLine, r.decodedCredential)),
          [
            ('GET http://example.com/a HTTP/1.1', null),
            ('GET http://example.com/a HTTP/1.1', expected),
            ('CONNECT example.com:443 HTTP/1.1', expected),
          ],
        );
      },
    );

    test(
      'wrong password terminates cleanly on Mihomo 403 and per-client guard blocks repeated authenticateProxy retries',
      () async {
        final proxy = await _FakeMihomoProxy.start(
          expectedCredential: 'different:secret',
        );
        addTearDown(proxy.close);

        final container = buildContainer(mixedPort: proxy.port);
        container
            .read(networkSettingProvider.notifier)
            .value = const NetworkProps().copyWith(
          authentication: const AuthenticationProps(
            enable: true,
            username: 'user',
            password: 'wrong;password',
          ),
        );

        // 1. Live wire test against Mihomo's 407 challenge -> 403 wrong-password response.
        final status = await HttpOverrides.runWithHttpOverrides(() async {
          final client = HttpClient();
          addTearDown(() => client.close(force: true));
          final req = await client.getUrl(Uri.parse('http://example.com/403'));
          final resp = await req.close();
          await resp.drain<void>();
          return resp.statusCode;
        }, FlClashHttpOverrides(container)).timeout(const Duration(seconds: 5));

        expect(status, 403);
        expect(proxy.requests, hasLength(2));
        expect(proxy.requests[0].decodedCredential, isNull);
        expect(proxy.requests[1].decodedCredential, 'user:wrong;password');

        // 2. Direct per-client retry guard test: authenticateProxy accepts only
        // once per (host, port, realm, credential) tuple and refuses repeats.
        final guardClient = _CapturingHttpClient();
        FlClashHttpOverrides.configureProxyAuth(guardClient, container.read);
        expect(
          await guardClient.capturedAuthenticateProxy!(
            'localhost',
            proxy.port,
            'Basic',
            null,
          ),
          isTrue,
        );
        expect(guardClient.addedCredentialsCount, 1);
        expect(
          await guardClient.capturedAuthenticateProxy!(
            'localhost',
            proxy.port,
            'Basic',
            null,
          ),
          isFalse,
        );
        expect(
          await guardClient.capturedAuthenticateProxy!(
            'LOCALHOST',
            proxy.port,
            'Basic',
            null,
          ),
          isFalse,
        );
        expect(guardClient.addedCredentialsCount, 1);
      },
    );

    test(
      'refuses to send local credentials to non-local hosts or wrong ports',
      () async {
        final proxy =
            await _FakeMihomoProxy.start(expectedCredential: 'user:secret')
              ..rejectWith407 = true;
        addTearDown(proxy.close);

        // Configure a different mixedPort than the proxy's listening port.
        final container = buildContainer(mixedPort: proxy.port + 1);
        container
            .read(networkSettingProvider.notifier)
            .value = const NetworkProps().copyWith(
          authentication: const AuthenticationProps(
            enable: true,
            username: 'user',
            password: 'secret',
          ),
        );

        final status = await HttpOverrides.runWithHttpOverrides(() async {
          final client = HttpClient()
            ..findProxy = (_) => 'PROXY localhost:${proxy.port}';
          FlClashHttpOverrides.configureProxyAuth(client, container.read);
          addTearDown(() => client.close(force: true));
          final req = await client.getUrl(Uri.parse('http://example.com/nope'));
          final resp = await req.close();
          await resp.drain<void>();
          return resp.statusCode;
        }, _PassthroughHttpOverrides());

        expect(status, 407);
        expect(proxy.requests, hasLength(1));
        expect(proxy.requests.single.decodedCredential, isNull);
      },
    );

    test(
      'Request rotates its HttpClient on runtime credential changes so new passwords never hit stale 403',
      () async {
        final proxy = await _FakeMihomoProxy.start(
          expectedCredential: 'user:first;p@ss+1',
        );
        addTearDown(proxy.close);

        final container = buildContainer(mixedPort: proxy.port);
        container
            .read(networkSettingProvider.notifier)
            .value = const NetworkProps().copyWith(
          authentication: const AuthenticationProps(
            enable: true,
            username: 'user',
            password: 'first;p@ss+1',
          ),
        );

        await HttpOverrides.runWithHttpOverrides(() async {
          final reqClient = Request()..attach(container.read);

          final first = await reqClient.getTextResponseForUrl(
            'http://example.com/one',
          );
          expect(first.statusCode, 200);
          expect(first.data, 'ok');

          // Rotate proxy password at runtime.
          proxy.expectedCredential = 'user:second;p@ss+2';
          container
              .read(networkSettingProvider.notifier)
              .value = const NetworkProps().copyWith(
            authentication: const AuthenticationProps(
              enable: true,
              username: 'user',
              password: 'second;p@ss+2',
            ),
          );

          final second = await reqClient.getTextResponseForUrl(
            'http://example.com/two',
          );
          expect(second.statusCode, 200);
          expect(second.data, 'ok');
        }, FlClashHttpOverrides(container));

        expect(
          proxy.requests.map((r) => r.decodedCredential).whereType<String>(),
          ['user:first;p@ss+1', 'user:second;p@ss+2'],
        );
      },
    );

    test(
      'cold-start HTTPS CONNECT on a brand-new HttpClient completes 407 -> authenticateProxy -> CONNECT 200 (R3-P2-2)',
      () async {
        const username = 'u@cold;1';
        const password = 'p@ss:cold+2%40 space';
        const expected = '$username:$password';
        final proxy = await _FakeMihomoProxy.start(
          expectedCredential: expected,
        );
        addTearDown(proxy.close);

        final container = buildContainer(mixedPort: proxy.port);
        container
            .read(networkSettingProvider.notifier)
            .value = const NetworkProps().copyWith(
          authentication: const AuthenticationProps(
            enable: true,
            username: username,
            password: password,
          ),
        );

        await HttpOverrides.runWithHttpOverrides(() async {
          final client = HttpClient();
          addTearDown(() => client.close(force: true));

          // First request on this HttpClient is HTTPS (no prior plain HTTP).
          try {
            final httpsReq = await client.getUrl(
              Uri.parse('https://example.com/cold-start'),
            );
            await httpsReq.close();
          } on HandshakeException {
            // Expected: mock proxy returned HTTP 200 without a TLS server behind it.
          }
        }, FlClashHttpOverrides(container));

        expect(
          proxy.requests.map((r) => (r.requestLine, r.decodedCredential)),
          [
            ('CONNECT example.com:443 HTTP/1.1', null),
            ('CONNECT example.com:443 HTTP/1.1', expected),
          ],
        );
      },
    );

    test(
      'ProxyAwareHttpClientAdapter drains in-flight 407 retry cleanly across credential rotation (RT3-P2-1)',
      () async {
        final first407Arrived = Completer<void>();
        final release407 = Completer<void>();
        final proxy =
            await _FakeMihomoProxy.start(expectedCredential: 'user:first;1')
              ..beforeResponse = (requestLine, decoded) async {
                if (requestLine.contains('/slow-407') &&
                    decoded == null &&
                    !first407Arrived.isCompleted) {
                  first407Arrived.complete();
                  await release407.future;
                }
              };
        addTearDown(proxy.close);

        final container = buildContainer(mixedPort: proxy.port);
        container
            .read(networkSettingProvider.notifier)
            .value = const NetworkProps().copyWith(
          authentication: const AuthenticationProps(
            enable: true,
            username: 'user',
            password: 'first;1',
          ),
        );

        await HttpOverrides.runWithHttpOverrides(() async {
          final reqClient = Request()..attach(container.read);
          final adapter =
              reqClient.clashDio.httpClientAdapter
                  as ProxyAwareHttpClientAdapter;

          // Request 1 enters flight on delegate 1 and stalls before the 407 reply.
          final req1Future = reqClient.getTextResponseForUrl(
            'http://example.com/slow-407',
          );
          await first407Arrived.future.timeout(const Duration(seconds: 5));

          // Rotate credentials while Request 1 is still awaiting its 407 challenge.
          proxy.expectedCredential = 'user:second;2';
          container
              .read(networkSettingProvider.notifier)
              .value = const NetworkProps().copyWith(
            authentication: const AuthenticationProps(
              enable: true,
              username: 'user',
              password: 'second;2',
            ),
          );

          // Request 2 rotates the adapter to delegate 2; delegate 1 must stay open
          // in the draining set until Request 1 finishes its 407 retry.
          final req2 = await reqClient.getTextResponseForUrl(
            'http://example.com/after-rotate',
          );
          expect(req2.statusCode, 200);
          expect(req2.data, 'ok');
          expect(adapter.drainingCount, 1);

          // Unblock Request 1's 407 challenge; its internal HttpClient retry must
          // succeed without `StateError: Bad state: Client is closed`.
          release407.complete();
          final req1 = await req1Future.timeout(const Duration(seconds: 5));
          expect(req1.statusCode, 200);
          expect(req1.data, 'ok');
          expect(adapter.drainingCount, 0);
        }, FlClashHttpOverrides(container));

        expect(
          proxy.requests.any(
            (r) =>
                r.requestLine == 'GET http://example.com/slow-407 HTTP/1.1' &&
                r.decodedCredential == 'user:second;2',
          ),
          isTrue,
        );
      },
    );

    test(
      'ProxyAwareHttpClientAdapter drains in-flight 302 redirect cleanly across credential rotation (RT3-P2-1)',
      () async {
        final redirectArrived = Completer<void>();
        final release302 = Completer<void>();
        final proxy =
            await _FakeMihomoProxy.start(expectedCredential: 'user:first;1')
              ..acceptedCredentials = {'user:first;1', 'user:second;2'}
              ..beforeResponse = (requestLine, decoded) async {
                if (requestLine.contains('/redirect-start') &&
                    decoded != null &&
                    !redirectArrived.isCompleted) {
                  redirectArrived.complete();
                  await release302.future;
                }
              }
              ..customResponse = (requestLine, decoded) {
                if (requestLine.contains('/redirect-start') &&
                    decoded != null) {
                  return 'HTTP/1.1 302 Found\r\n'
                      'Location: http://example.com/redirect-final\r\n'
                      'Content-Length: 0\r\n'
                      'Connection: close\r\n\r\n';
                }
                return null;
              };
        addTearDown(proxy.close);

        final container = buildContainer(mixedPort: proxy.port);
        container
            .read(networkSettingProvider.notifier)
            .value = const NetworkProps().copyWith(
          authentication: const AuthenticationProps(
            enable: true,
            username: 'user',
            password: 'first;1',
          ),
        );

        await HttpOverrides.runWithHttpOverrides(() async {
          final reqClient = Request()..attach(container.read);
          final adapter =
              reqClient.dio.httpClientAdapter as ProxyAwareHttpClientAdapter;

          // Warm delegate 1 so it caches `user:first;1`.
          final warm = await reqClient.dio.get<String>(
            'http://example.com/warm',
          );
          expect(warm.statusCode, 200);

          // Request 1 hits `/redirect-start` and pauses before receiving `302 Found`.
          final req1Future = reqClient.dio.get<String>(
            'http://example.com/redirect-start',
          );
          await redirectArrived.future.timeout(const Duration(seconds: 5));

          // Rotate credentials and issue Request 2 on delegate 2 while Request 1
          // has not yet followed its 302 Location redirect.
          container
              .read(networkSettingProvider.notifier)
              .value = const NetworkProps().copyWith(
            authentication: const AuthenticationProps(
              enable: true,
              username: 'user',
              password: 'second;2',
            ),
          );
          final req2 = await reqClient.dio.get<String>(
            'http://example.com/after-redirect-rotate',
          );
          expect(req2.statusCode, 200);
          expect(req2.data, 'ok');
          expect(adapter.drainingCount, 1);

          // Release the 302 response; delegate 1's HttpClient must follow
          // `/redirect-final` without `StateError: Bad state: Client is closed`.
          release302.complete();
          final req1 = await req1Future.timeout(const Duration(seconds: 5));
          expect(req1.statusCode, 200);
          expect(req1.data, 'ok');
          expect(adapter.drainingCount, 0);
        }, FlClashHttpOverrides(container));

        expect(
          proxy.requests.any(
            (r) =>
                r.requestLine ==
                    'GET http://example.com/redirect-final HTTP/1.1' &&
                r.decodedCredential == 'user:first;1',
          ),
          isTrue,
        );
        expect(
          proxy.requests.any(
            (r) =>
                r.requestLine ==
                    'GET http://example.com/after-redirect-rotate HTTP/1.1' &&
                r.decodedCredential == 'user:second;2',
          ),
          isTrue,
        );
      },
    );

    test(
      'DAVTransport default Dio rotates proxy credentials across runtime password updates (RT3-P2-5)',
      () async {
        final proxy = await _FakeMihomoProxy.start(
          expectedCredential: 'user:dav-pass-1',
        );
        addTearDown(proxy.close);

        final container = buildContainer(mixedPort: proxy.port);
        container
            .read(networkSettingProvider.notifier)
            .value = const NetworkProps().copyWith(
          authentication: const AuthenticationProps(
            enable: true,
            username: 'user',
            password: 'dav-pass-1',
          ),
        );

        request.attach(container.read);
        addTearDown(request.detach);

        await HttpOverrides.runWithHttpOverrides(() async {
          final transport = DAVTransport(
            uri: 'http://example.com/dav',
            user: 'dav-user',
            password: 'dav-secret',
          );

          await transport.options('/');

          proxy.expectedCredential = 'user:dav-pass-2';
          container
              .read(networkSettingProvider.notifier)
              .value = const NetworkProps().copyWith(
            authentication: const AuthenticationProps(
              enable: true,
              username: 'user',
              password: 'dav-pass-2',
            ),
          );

          await transport.options('/');
        }, FlClashHttpOverrides(container));

        expect(
          proxy.requests.map((r) => r.decodedCredential).whereType<String>(),
          ['user:dav-pass-1', 'user:dav-pass-2'],
        );
      },
    );

    test(
      'ProxyAwareHttpClientAdapter releases inFlight on receiveDataWhenStatusError: false error responses (R4-P2-3 / RT4-P2-2)',
      () async {
        final proxy =
            await _FakeMihomoProxy.start(expectedCredential: 'user:first;1')
              ..acceptedCredentials = {'user:first;1', 'user:second;2'}
              ..customResponse = (requestLine, decoded) {
                if (requestLine.contains('/not-found') && decoded != null) {
                  return 'HTTP/1.1 404 Not Found\r\n'
                      'Content-Length: 9\r\n'
                      'Connection: close\r\n\r\n'
                      'not found';
                }
                return null;
              };
        addTearDown(proxy.close);

        final container = buildContainer(mixedPort: proxy.port);
        container
            .read(networkSettingProvider.notifier)
            .value = const NetworkProps().copyWith(
          authentication: const AuthenticationProps(
            enable: true,
            username: 'user',
            password: 'first;1',
          ),
        );

        await HttpOverrides.runWithHttpOverrides(() async {
          final reqClient = Request()..attach(container.read);
          final adapter =
              reqClient.dio.httpClientAdapter as ProxyAwareHttpClientAdapter;

          await expectLater(
            reqClient.dio.get<String>(
              'http://example.com/not-found',
              options: Options(receiveDataWhenStatusError: false),
            ),
            throwsA(
              isA<DioException>().having(
                (e) => e.response?.statusCode,
                'statusCode',
                404,
              ),
            ),
          );

          // Rotate credentials so delegate 1 is retired; its ref-count must
          // already be 0 so it closes immediately rather than pinning `_draining`.
          container
              .read(networkSettingProvider.notifier)
              .value = const NetworkProps().copyWith(
            authentication: const AuthenticationProps(
              enable: true,
              username: 'user',
              password: 'second;2',
            ),
          );
          final ok = await reqClient.dio.get<String>(
            'http://example.com/after-404',
          );
          expect(ok.statusCode, 200);
          expect(adapter.drainingCount, 0);
        }, FlClashHttpOverrides(container));
      },
    );

    test(
      'ProxyAwareHttpClientAdapter releases inFlight when cancelFuture completes after fetch returns before listen (R4-P2-3 / RT4-P2-2)',
      () async {
        final proxy =
            await _FakeMihomoProxy.start(expectedCredential: 'user:first;1')
              ..acceptedCredentials = {
                'user:first;1',
                'user:second;2',
                'user:third;3',
              };
        addTearDown(proxy.close);

        final container = buildContainer(mixedPort: proxy.port);
        container
            .read(networkSettingProvider.notifier)
            .value = const NetworkProps().copyWith(
          authentication: const AuthenticationProps(
            enable: true,
            username: 'user',
            password: 'first;1',
          ),
        );

        await HttpOverrides.runWithHttpOverrides(() async {
          final reqClient = Request()..attach(container.read);
          final adapter =
              reqClient.dio.httpClientAdapter as ProxyAwareHttpClientAdapter;

          // Case 1: cancelFuture completes normally after headers return without listen().
          final cancel1 = Completer<void>();
          await adapter.fetch(
            RequestOptions(path: 'http://example.com/cancel-after-headers-1'),
            null,
            cancel1.future,
          );

          container
              .read(networkSettingProvider.notifier)
              .value = const NetworkProps().copyWith(
            authentication: const AuthenticationProps(
              enable: true,
              username: 'user',
              password: 'second;2',
            ),
          );
          final ok2 = await reqClient.dio.get<String>(
            'http://example.com/rotate-after-cancel-1',
          );
          expect(ok2.statusCode, 200);
          expect(adapter.drainingCount, 1);

          cancel1.complete();
          await Future<void>.delayed(Duration.zero);
          expect(adapter.drainingCount, 0);

          // Case 2: cancelFuture completes via CancelToken.whenCancel (value completion)
          // while fetch is already in flight or before fetch resolves.
          final cancelToken = CancelToken();
          final cancel2Future = adapter.fetch(
            RequestOptions(path: 'http://example.com/cancel-token'),
            null,
            cancelToken.whenCancel,
          );
          final body2 = await cancel2Future;
          expect(body2.statusCode, 200);

          container
              .read(networkSettingProvider.notifier)
              .value = const NetworkProps().copyWith(
            authentication: const AuthenticationProps(
              enable: true,
              username: 'user',
              password: 'third;3',
            ),
          );
          final ok3 = await reqClient.dio.get<String>(
            'http://example.com/rotate-after-cancel-2',
          );
          expect(ok3.statusCode, 200);
          expect(adapter.drainingCount, 1);

          cancelToken.cancel('aborted');
          await Future<void>.delayed(Duration.zero);
          expect(adapter.drainingCount, 0);
        }, FlClashHttpOverrides(container));
      },
    );

    test(
      'ProxyAwareHttpClientAdapter releases inFlight when consumer awaits StreamSubscription.asFuture() (R4-P2-3 / RT4-P2-2)',
      () async {
        final proxy =
            await _FakeMihomoProxy.start(expectedCredential: 'user:first;1')
              ..acceptedCredentials = {'user:first;1', 'user:second;2'};
        addTearDown(proxy.close);

        final container = buildContainer(mixedPort: proxy.port);
        container
            .read(networkSettingProvider.notifier)
            .value = const NetworkProps().copyWith(
          authentication: const AuthenticationProps(
            enable: true,
            username: 'user',
            password: 'first;1',
          ),
        );

        await HttpOverrides.runWithHttpOverrides(() async {
          final reqClient = Request()..attach(container.read);
          final adapter =
              reqClient.dio.httpClientAdapter as ProxyAwareHttpClientAdapter;

          final body = await adapter.fetch(
            RequestOptions(path: 'http://example.com/as-future'),
            null,
            null,
          );

          container
              .read(networkSettingProvider.notifier)
              .value = const NetworkProps().copyWith(
            authentication: const AuthenticationProps(
              enable: true,
              username: 'user',
              password: 'second;2',
            ),
          );
          final ok = await reqClient.dio.get<String>(
            'http://example.com/rotate-for-as-future',
          );
          expect(ok.statusCode, 200);
          expect(adapter.drainingCount, 1);

          final chunks = <Uint8List>[];
          await body.stream.listen(chunks.add).asFuture<void>();
          expect(utf8.decode(chunks.expand((c) => c).toList()), 'ok');
          expect(adapter.drainingCount, 0);
        }, FlClashHttpOverrides(container));
      },
    );
  });

  group('Android zero-port private Unix socket proxy transport (D1=A)', () {
    test(
      'useAndroidUnixProxyForReader, findProxyForReader, and proxyAuthCacheKeyForReader gate Unix mode cleanly',
      () {
        const sockPath = '/data/user/0/com.follow.clash/files/p.sock';
        final container = buildContainer(
          isAndroid: true,
          androidSocketPath: sockPath,
          androidSessionSecret: 'sess42',
        );

        expect(container.read(effectiveMixedPortProvider), 0);
        expect(
          FlClashHttpOverrides.useAndroidUnixProxyForReader(container.read),
          isTrue,
        );
        expect(
          FlClashHttpOverrides.findProxyFor(container, remote),
          'PROXY ${FlClashHttpOverrides.androidUnixProxyHost}:${FlClashHttpOverrides.androidUnixProxyPort}',
        );
        expect(
          FlClashHttpOverrides.findProxyFor(
            container,
            Uri.parse('http://$localhost:9090/ui'),
          ),
          'DIRECT',
        );
        final unixKey = FlClashHttpOverrides.proxyAuthCacheKeyForReader(
          container.read,
        );
        expect(unixKey, (true, 0, sockPath, 'gh:sess42'));

        // Stopping VPN flips proxyActive in the cache key (RT P1-3).
        container.read(runTimeProvider.notifier).value = null;
        final stoppedKey = FlClashHttpOverrides.proxyAuthCacheKeyForReader(
          container.read,
        );
        expect(stoppedKey, (false, 0, sockPath, 'gh:sess42'));
        expect(stoppedKey, isNot(unixKey));
        container.read(runTimeProvider.notifier).value = 1;
        expect(
          FlClashHttpOverrides.proxyAuthCacheKeyForReader(container.read),
          unixKey,
        );

        // Entering an excluded SSID (suspend == true) flips proxyActive too (RT P1-3).
        final ssidContainer = buildContainer(
          isAndroid: true,
          androidSocketPath: sockPath,
          androidSessionSecret: 'sess42',
          excludeSSIDs: const ['CorpWiFi'],
        );
        final activeSsidKey = FlClashHttpOverrides.proxyAuthCacheKeyForReader(
          ssidContainer.read,
        );
        expect(activeSsidKey, (true, 0, sockPath, 'gh:sess42'));
        ssidContainer.read(currentSSIDProvider.notifier).value = 'CorpWiFi';
        expect(ssidContainer.read(suspendProvider), isTrue);
        expect(
          FlClashHttpOverrides.proxyAuthCacheKeyForReader(ssidContainer.read),
          (false, 0, sockPath, 'gh:sess42'),
        );
        ssidContainer.read(currentSSIDProvider.notifier).value = 'OtherWiFi';
        expect(ssidContainer.read(suspendProvider), isFalse);
        expect(
          FlClashHttpOverrides.proxyAuthCacheKeyForReader(ssidContainer.read),
          activeSsidKey,
        );

        // Turning allowLan on exits zero-port mode and rotates the cache key.
        container
            .read(patchClashConfigProvider.notifier)
            .update((state) => state.copyWith(allowLan: true));
        expect(container.read(effectiveMixedPortProvider), 7890);
        expect(
          FlClashHttpOverrides.useAndroidUnixProxyForReader(container.read),
          isFalse,
        );
        expect(
          FlClashHttpOverrides.findProxyFor(container, remote),
          'PROXY localhost:7890',
        );
        expect(
          FlClashHttpOverrides.proxyAuthCacheKeyForReader(container.read),
          (true, 7890, '', ''),
        );

        // Stopped or suspended always falls back to DIRECT.
        container
            .read(patchClashConfigProvider.notifier)
            .update((state) => state.copyWith(allowLan: false));
        container.read(runTimeProvider.notifier).value = null;
        expect(FlClashHttpOverrides.findProxyFor(container, remote), 'DIRECT');

        // Empty or overlong (>= 104 UTF-8 bytes) socket path disables Unix proxy
        // and falls back to DIRECT because effectiveMixedPort == 0.
        final emptyPath = buildContainer(
          isAndroid: true,
          androidSocketPath: '',
        );
        expect(
          FlClashHttpOverrides.useAndroidUnixProxyForReader(emptyPath.read),
          isFalse,
        );
        expect(FlClashHttpOverrides.findProxyFor(emptyPath, remote), 'DIRECT');

        final overlongPath = buildContainer(
          isAndroid: true,
          androidSocketPath: '/${'a' * 103}',
        );
        expect(
          FlClashHttpOverrides.useAndroidUnixProxyForReader(overlongPath.read),
          isFalse,
        );
        expect(
          FlClashHttpOverrides.findProxyFor(overlongPath, remote),
          'DIRECT',
        );

        // Safe mode keeps TCP mixedPort and never activates Unix proxy.
        final safeContainer = buildContainer(
          isAndroid: true,
          safeMode: true,
          androidSocketPath: sockPath,
        );
        expect(safeContainer.read(effectiveMixedPortProvider), 7890);
        expect(
          FlClashHttpOverrides.useAndroidUnixProxyForReader(safeContainer.read),
          isFalse,
        );
        expect(
          FlClashHttpOverrides.findProxyFor(safeContainer, remote),
          'PROXY localhost:7890',
        );
      },
    );

    test(
      'configureProxyAuth isolates sentinel target from TCP loopback and refuses auth when port == 0 without Unix',
      () async {
        const sockPath = '/data/user/0/com.follow.clash/files/p.sock';
        final unixContainer = buildContainer(
          isAndroid: true,
          androidSocketPath: sockPath,
          androidSessionSecret: 'unix-secret',
        );
        final unixClient = _CapturingHttpClient();
        FlClashHttpOverrides.configureProxyAuth(unixClient, unixContainer.read);
        FlClashHttpOverrides.configureLocalProxyTransport(
          unixClient,
          unixContainer.read,
        );
        expect(unixClient.capturedConnectionFactory, isNotNull);

        // TCP localhost challenge must be rejected while Unix mode is active.
        expect(
          await unixClient.capturedAuthenticateProxy!(
            'localhost',
            7890,
            'Basic',
            null,
          ),
          isFalse,
        );
        // Sentinel host + port is accepted once.
        expect(
          await unixClient.capturedAuthenticateProxy!(
            FlClashHttpOverrides.androidUnixProxyHost,
            FlClashHttpOverrides.androidUnixProxyPort,
            'Basic',
            null,
          ),
          isTrue,
        );
        expect(
          await unixClient.capturedAuthenticateProxy!(
            FlClashHttpOverrides.androidUnixProxyHost,
            FlClashHttpOverrides.androidUnixProxyPort,
            'Basic',
            null,
          ),
          isFalse,
        );
        expect(unixClient.addedCredentialsCount, 1);

        // Without Unix socket and effectiveMixedPort == 0, refuse all proxy auth.
        final directContainer = buildContainer(
          isAndroid: true,
          androidSocketPath: '',
          androidSessionSecret: 'unix-secret',
        );
        final directClient = _CapturingHttpClient();
        FlClashHttpOverrides.configureProxyAuth(
          directClient,
          directContainer.read,
        );
        FlClashHttpOverrides.configureLocalProxyTransport(
          directClient,
          directContainer.read,
        );
        expect(directClient.capturedConnectionFactory, isNull);
        expect(
          await directClient.capturedAuthenticateProxy!(
            FlClashHttpOverrides.androidUnixProxyHost,
            FlClashHttpOverrides.androidUnixProxyPort,
            'Basic',
            null,
          ),
          isFalse,
        );
        expect(
          await directClient.capturedAuthenticateProxy!(
            'localhost',
            0,
            'Basic',
            null,
          ),
          isFalse,
        );

        // In TCP mode (allowLan: true), sentinel target must be rejected.
        final tcpContainer = buildContainer(
          isAndroid: true,
          allowLan: true,
          androidSocketPath: sockPath,
        );
        tcpContainer
            .read(networkSettingProvider.notifier)
            .value = const NetworkProps().copyWith(
          authentication: const AuthenticationProps(
            enable: true,
            username: 'u',
            password: 'p',
          ),
        );
        final tcpClient = _CapturingHttpClient();
        FlClashHttpOverrides.configureProxyAuth(tcpClient, tcpContainer.read);
        expect(
          await tcpClient.capturedAuthenticateProxy!(
            FlClashHttpOverrides.androidUnixProxyHost,
            FlClashHttpOverrides.androidUnixProxyPort,
            'Basic',
            null,
          ),
          isFalse,
        );
        expect(
          await tcpClient.capturedAuthenticateProxy!(
            'localhost',
            7890,
            'Basic',
            null,
          ),
          isTrue,
        );
      },
    );

    test(
      'live AF_UNIX p.sock proxies HTTP & HTTPS CONNECT with Basic auth and rotates cleanly with TCP on allowLan toggle',
      () async {
        final tempDir = Directory.systemTemp.createTempSync('gh_u_');
        addTearDown(() {
          if (tempDir.existsSync()) {
            tempDir.deleteSync(recursive: true);
          }
        });
        final sockPath = '${tempDir.path}${Platform.pathSeparator}p.sock';
        final unixProxy = await _FakeMihomoProxy.startUnix(
          sockPath,
          expectedCredential: 'gh:unix-tok',
        );
        addTearDown(unixProxy.close);

        final tcpProxy = await _FakeMihomoProxy.start();
        addTearDown(tcpProxy.close);

        final container = buildContainer(
          isAndroid: true,
          mixedPort: tcpProxy.port,
          androidSocketPath: sockPath,
          androidSessionSecret: 'unix-tok',
        );

        await HttpOverrides.runWithHttpOverrides(() async {
          final reqClient = Request()..attach(container.read);

          // 1. Android zero-port HTTP GET via p.sock with 407 -> Basic auth -> 200 OK.
          final res = await reqClient.getTextResponseForUrl(
            'http://example.com/unix-get',
          );
          expect(res.statusCode, 200);
          expect(res.data, 'ok');

          // 2. Plain HttpClient HTTPS CONNECT via FlClashHttpOverrides over p.sock.
          final client = HttpClient();
          addTearDown(() => client.close(force: true));
          try {
            final httpsReq = await client.getUrl(
              Uri.parse('https://example.com/unix-connect'),
            );
            await httpsReq.close();
          } on HandshakeException {
            // Expected: mock proxy returns 200 OK without a TLS backend.
          }

          // 3. Toggle allowLan=true -> ProxyAwareHttpClientAdapter rotates to TCP loopback.
          container
              .read(patchClashConfigProvider.notifier)
              .update((state) => state.copyWith(allowLan: true));
          final tcpRes = await reqClient.dio.get<String>(
            'http://example.com/tcp-after-lan',
          );
          expect(tcpRes.statusCode, 200);
          expect(tcpRes.data, 'ok');

          // 4. Toggle allowLan=false -> rotates back to Unix p.sock cleanly.
          container
              .read(patchClashConfigProvider.notifier)
              .update((state) => state.copyWith(allowLan: false));
          final unixRes2 = await reqClient.dio.get<String>(
            'http://example.com/unix-back',
          );
          expect(unixRes2.statusCode, 200);
          expect(unixRes2.data, 'ok');
        }, FlClashHttpOverrides(container));

        expect(
          unixProxy.requests.map((r) => (r.requestLine, r.decodedCredential)),
          containsAll(<(String, String?)>[
            ('GET http://example.com/unix-get HTTP/1.1', null),
            ('GET http://example.com/unix-get HTTP/1.1', 'gh:unix-tok'),
            ('CONNECT example.com:443 HTTP/1.1', 'gh:unix-tok'),
            ('GET http://example.com/unix-back HTTP/1.1', 'gh:unix-tok'),
          ]),
        );
        expect(
          tcpProxy.requests.map((r) => r.requestLine),
          contains('GET http://example.com/tcp-after-lan HTTP/1.1'),
        );
      },
    );

    test(
      'DIRECT HTTPS under Android Unix connectionFactory performs explicit TLS and releaseDio keeps strict cert rejection',
      () async {
        const sockPath = '/data/user/0/com.follow.clash/files/p.sock';

        // 1. Raw TCP server confirms DIRECT HTTPS initiates a TLS ClientHello
        // (0x16 0x03) instead of sending plaintext HTTP when connectionFactory is set.
        final firstBytes = Completer<List<int>>();
        final rawServer = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        addTearDown(rawServer.close);
        rawServer.listen((socket) {
          socket.listen((data) {
            if (!firstBytes.isCompleted && data.isNotEmpty) {
              firstBytes.complete(data.take(2).toList());
            }
            socket.destroy();
          }, onError: (_) {});
        });

        final stoppedContainer = buildContainer(
          running: false,
          isAndroid: true,
          checkCertificate: false,
          androidSocketPath: sockPath,
        );
        await HttpOverrides.runWithHttpOverrides(() async {
          final client = HttpClient();
          addTearDown(() => client.close(force: true));
          try {
            final req = await client.getUrl(
              Uri.parse('https://127.0.0.1:${rawServer.port}/tls-probe'),
            );
            await req.close();
          } catch (_) {}
        }, FlClashHttpOverrides(stoppedContainer));
        expect(await firstBytes.future.timeout(const Duration(seconds: 5)), [
          0x16,
          0x03,
        ]);

        // 2. Real SecureServerSocket with an ephemeral self-signed certificate
        // verifies checkCertificate on FlClashHttpOverrides and strict rejection
        // on releaseDio (even when checkCertificate == false and with/without attach).
        final tlsContext = _ephemeralSelfSignedServerContext();
        if (tlsContext == null) {
          return;
        }
        final tlsServer = await SecureServerSocket.bind(
          InternetAddress.loopbackIPv4,
          0,
          tlsContext,
        );
        addTearDown(tlsServer.close);
        tlsServer.listen((socket) {
          socket.listen((_) {
            socket.write(
              'HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok',
            );
            socket.close();
          }, onError: (_) {});
        }, onError: (_) {});
        final httpsUrl = 'https://127.0.0.1:${tlsServer.port}/self-signed';

        // checkCertificate == false allows self-signed on standard HttpClient / dio.
        await HttpOverrides.runWithHttpOverrides(() async {
          final reqClient = Request()..attach(stoppedContainer.read);
          final ok = await reqClient.dio.get<String>(httpsUrl);
          expect(ok.statusCode, 200);
          expect(ok.data, 'ok');

          // releaseDio MUST still refuse the untrusted cert even with checkCertificate == false!
          await expectLater(
            reqClient.releaseDio.get<String>(httpsUrl),
            throwsA(isA<DioException>()),
          );

          // Even an unattached Request's releaseDio MUST NOT inherit FlClashHttpOverrides's
          // permissive connectionFactory.
          final unattached = Request();
          await expectLater(
            unattached.releaseDio.get<String>(httpsUrl),
            throwsA(isA<DioException>()),
          );
        }, FlClashHttpOverrides(stoppedContainer));

        // checkCertificate == true rejects self-signed on standard dio too.
        final strictContainer = buildContainer(
          running: false,
          isAndroid: true,
          checkCertificate: true,
          androidSocketPath: sockPath,
        );
        await HttpOverrides.runWithHttpOverrides(() async {
          final reqClient = Request()..attach(strictContainer.read);
          await expectLater(
            reqClient.dio.get<String>(httpsUrl),
            throwsA(isA<DioException>()),
          );
        }, FlClashHttpOverrides(strictContainer));
      },
    );

    test(
      'long-lived HttpClient created while allowLan is true follows dynamic allowLan toggle into Android p.sock (REV P1-1 / RT P1-2)',
      () async {
        const sockPathPlaceholder =
            '/data/user/0/com.follow.clash/files/p.sock';

        // Unit: connectionFactory is installed on Android whenever socket path is valid,
        // even while allowLan or safeMode is active; stays null on desktop or invalid path.
        for (final ({
              bool isAndroid,
              bool allowLan,
              bool safeMode,
              String path,
              bool expectFactory,
            })
            caseItem
            in const [
              (
                isAndroid: true,
                allowLan: true,
                safeMode: false,
                path: sockPathPlaceholder,
                expectFactory: true,
              ),
              (
                isAndroid: true,
                allowLan: false,
                safeMode: true,
                path: sockPathPlaceholder,
                expectFactory: true,
              ),
              (
                isAndroid: false,
                allowLan: false,
                safeMode: false,
                path: sockPathPlaceholder,
                expectFactory: false,
              ),
              (
                isAndroid: true,
                allowLan: true,
                safeMode: false,
                path: '',
                expectFactory: false,
              ),
            ]) {
          final c = buildContainer(
            isAndroid: caseItem.isAndroid,
            allowLan: caseItem.allowLan,
            safeMode: caseItem.safeMode,
            androidSocketPath: caseItem.path,
          );
          final fake = _CapturingHttpClient();
          FlClashHttpOverrides.configureLocalProxyTransport(fake, c.read);
          expect(
            fake.capturedConnectionFactory != null,
            caseItem.expectFactory,
            reason: '$caseItem',
          );
        }

        // Live: a single HttpClient constructed while allowLan == true seamlessly switches
        // TCP -> p.sock (with Basic auth) -> TCP when allowLan is toggled at runtime.
        final tempDir = Directory.systemTemp.createTempSync('gh_ll_');
        addTearDown(() {
          if (tempDir.existsSync()) {
            tempDir.deleteSync(recursive: true);
          }
        });
        final sockPath = '${tempDir.path}${Platform.pathSeparator}p.sock';
        final unixProxy = await _FakeMihomoProxy.startUnix(
          sockPath,
          expectedCredential: 'gh:longlived',
        );
        addTearDown(unixProxy.close);

        final tcpProxy = await _FakeMihomoProxy.start();
        addTearDown(tcpProxy.close);

        final container = buildContainer(
          isAndroid: true,
          allowLan: true,
          mixedPort: tcpProxy.port,
          androidSocketPath: sockPath,
          androidSessionSecret: 'longlived',
        );

        await HttpOverrides.runWithHttpOverrides(() async {
          final longLived = HttpClient();
          addTearDown(() => longLived.close(force: true));

          Future<String> fetch(String url) async {
            final req = await longLived.getUrl(Uri.parse(url));
            final resp = await req.close();
            expect(resp.statusCode, 200);
            return utf8.decode(
              await resp.fold<List<int>>([], (a, b) => a..addAll(b)),
            );
          }

          // 1. Created under allowLan=true -> routes via TCP proxy.
          expect(await fetch('http://example.com/step1-tcp'), 'ok');

          // 2. Toggle allowLan=false -> SAME HttpClient dials p.sock via sentinel without DNS failure.
          container
              .read(patchClashConfigProvider.notifier)
              .update((state) => state.copyWith(allowLan: false));
          expect(await fetch('http://example.com/step2-unix'), 'ok');

          // 3. Toggle allowLan=true again -> SAME HttpClient returns to TCP proxy.
          container
              .read(patchClashConfigProvider.notifier)
              .update((state) => state.copyWith(allowLan: true));
          expect(await fetch('http://example.com/step3-tcp-again'), 'ok');
        }, FlClashHttpOverrides(container));

        expect(
          tcpProxy.requests.map((r) => r.requestLine),
          containsAll(<String>[
            'GET http://example.com/step1-tcp HTTP/1.1',
            'GET http://example.com/step3-tcp-again HTTP/1.1',
          ]),
        );
        expect(
          unixProxy.requests.map((r) => (r.requestLine, r.decodedCredential)),
          containsAll(<(String, String?)>[
            ('GET http://example.com/step2-unix HTTP/1.1', null),
            ('GET http://example.com/step2-unix HTTP/1.1', 'gh:longlived'),
          ]),
        );
      },
    );

    test(
      'ProxyAwareHttpClientAdapter rotates HttpClient across p.sock <-> DIRECT transitions so keep-alive pools never cross proxy boundaries (RT P1-3)',
      () async {
        final tempDir = Directory.systemTemp.createTempSync('gh_ka_');
        addTearDown(() {
          if (tempDir.existsSync()) {
            tempDir.deleteSync(recursive: true);
          }
        });
        final sockPath = '${tempDir.path}${Platform.pathSeparator}p.sock';

        // Keep-alive AF_UNIX proxy server: keeps each accepted socket open across requests.
        final unixRequests = <String>[];
        final unixSockets = <Socket>[];
        final unixServer = await ServerSocket.bind(
          InternetAddress(sockPath, type: InternetAddressType.unix),
          0,
        );
        addTearDown(() async {
          for (final s in unixSockets) {
            s.destroy();
          }
          await unixServer.close();
        });
        unixServer.listen((socket) {
          unixSockets.add(socket);
          var pending = '';
          socket.listen((chunk) {
            pending += latin1.decode(chunk);
            while (pending.contains('\r\n\r\n')) {
              final end = pending.indexOf('\r\n\r\n');
              final head = pending.substring(0, end);
              pending = pending.substring(end + 4);
              final line = head.split('\r\n').first;
              unixRequests.add(line);
              socket.write(
                'HTTP/1.1 200 OK\r\n'
                'Content-Length: 4\r\n'
                'Connection: keep-alive\r\n\r\n'
                'unix',
              );
            }
          }, onError: (_) {});
        });

        // Direct dual-stack server answering `localhost` (not in `[localhost]` bypass list because
        // constant `localhost == '127.0.0.1'`), replying `direct` with keep-alive on both IPv4 & IPv6.
        final directPaths = <String>[];
        final directServer = await HttpServer.bind(
          InternetAddress.anyIPv6,
          0,
          v6Only: false,
        );
        addTearDown(() => directServer.close(force: true));
        directServer.listen((req) {
          directPaths.add(req.uri.path);
          req.response
            ..statusCode = HttpStatus.ok
            ..headers.set(HttpHeaders.connectionHeader, 'keep-alive')
            ..write('direct');
          req.response.close();
        });

        final container = buildContainer(
          isAndroid: true,
          running: true,
          excludeSSIDs: const ['HomeWiFi'],
          androidSocketPath: sockPath,
        );
        final baseUrl = 'http://localhost:${directServer.port}';

        await HttpOverrides.runWithHttpOverrides(() async {
          final reqClient = Request()..attach(container.read);

          // 1. VPN active -> routes over p.sock and leaves keep-alive socket idle in pool.
          final r1 = await reqClient.dio.get<String>('$baseUrl/probe-1');
          expect(r1.data, 'unix');

          // 2. Excluded SSID -> suspend=true -> proxyActive flips false -> HttpClient rotates -> DIRECT.
          container.read(currentSSIDProvider.notifier).value = 'HomeWiFi';
          final r2 = await reqClient.dio.get<String>('$baseUrl/probe-2');
          expect(r2.data, 'direct');

          // 3. Leave excluded SSID -> suspend=false -> proxyActive flips true -> rotates back to p.sock.
          container.read(currentSSIDProvider.notifier).value = null;
          final r3 = await reqClient.dio.get<String>('$baseUrl/probe-3');
          expect(r3.data, 'unix');

          // 4. Stop VPN -> isStart=false -> proxyActive flips false -> rotates back to DIRECT.
          container.read(runTimeProvider.notifier).value = null;
          final r4 = await reqClient.dio.get<String>('$baseUrl/probe-4');
          expect(r4.data, 'direct');
        }, FlClashHttpOverrides(container));

        expect(unixRequests, [
          'GET $baseUrl/probe-1 HTTP/1.1',
          'GET $baseUrl/probe-3 HTTP/1.1',
        ]);
        expect(directPaths, ['/probe-2', '/probe-4']);
      },
    );

    test(
      'connectionFactory rejects non-HTTP(S) schemes for both DIRECT and proxied requests while keeping empty-scheme proxy CONNECT tunnels working (RT P2-4 / REV2 P2-2)',
      () async {
        const sockPath = '/data/user/0/com.follow.clash/files/p.sock';
        final container = buildContainer(
          isAndroid: true,
          androidSocketPath: sockPath,
        );
        final capturing = _CapturingHttpClient();
        FlClashHttpOverrides.configureLocalProxyTransport(
          capturing,
          container.read,
        );
        final factory = capturing.capturedConnectionFactory!;

        for (final ({String label, String? proxyHost, int? proxyPort}) target
            in const [
              (label: 'DIRECT', proxyHost: null, proxyPort: null),
              (
                label: 'Android Unix proxy',
                proxyHost: FlClashHttpOverrides.androidUnixProxyHost,
                proxyPort: FlClashHttpOverrides.androidUnixProxyPort,
              ),
              (label: 'TCP proxy', proxyHost: 'localhost', proxyPort: 7890),
            ]) {
          for (final raw in const [
            'ftp://example.com/file.bin',
            'file:///etc/hosts',
            'ws://example.com/socket',
            'custom://example.com/path',
          ]) {
            final uri = Uri.parse(raw);
            expect(
              () => factory(uri, target.proxyHost, target.proxyPort),
              throwsA(
                isA<ArgumentError>().having(
                  (e) => e.message.toString(),
                  'message',
                  contains("Unsupported scheme '${uri.scheme}'"),
                ),
              ),
              reason: '${target.label}: $raw',
            );
          }
        }

        // Empty scheme on DIRECT (proxyHost == null) is also rejected.
        expect(
          () => factory(Uri(host: 'example.com', port: 80), null, null),
          throwsA(
            isA<ArgumentError>().having(
              (e) => e.message.toString(),
              'message',
              contains("Unsupported scheme ''"),
            ),
          ),
        );

        // HTTPS CONNECT tunnels invoke connectionFactory with empty scheme and non-null proxyHost/proxyPort.
        final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(server.close);
        server.listen((s) => s.destroy());
        final task = await factory(
          Uri(host: 'example.com', port: 443),
          '127.0.0.1',
          server.port,
        );
        final socket = await task.socket;
        socket.destroy();
      },
    );
  });
}

SecurityContext? _ephemeralSelfSignedServerContext() {
  final candidates = [
    'openssl',
    if (Platform.isWindows) r'C:\Program Files\Git\usr\bin\openssl.exe',
  ];
  for (final bin in candidates) {
    try {
      final result = Process.runSync(bin, const [
        'req',
        '-x509',
        '-newkey',
        'ec',
        '-pkeyopt',
        'ec_paramgen_curve:prime256v1',
        '-nodes',
        '-keyout',
        '-',
        '-subj',
        '/CN=127.0.0.1',
        '-addext',
        'subjectAltName=IP:127.0.0.1,DNS:localhost',
        '-days',
        '1',
      ]);
      final combined = '${result.stdout}\n${result.stderr}';
      final keyMatch = RegExp(
        r'-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]+?-----END [A-Z ]*PRIVATE KEY-----',
      ).firstMatch(combined);
      final certMatch = RegExp(
        r'-----BEGIN CERTIFICATE-----[\s\S]+?-----END CERTIFICATE-----',
      ).firstMatch(combined);
      if (keyMatch != null && certMatch != null) {
        return SecurityContext()
          ..useCertificateChainBytes(utf8.encode('${certMatch.group(0)!}\n'))
          ..usePrivateKeyBytes(utf8.encode('${keyMatch.group(0)!}\n'));
      }
    } catch (_) {}
  }
  return null;
}

class _PassthroughHttpOverrides extends HttpOverrides {}

class _CapturingHttpClient extends Fake implements HttpClient {
  Future<bool> Function(String host, int port, String scheme, String? realm)?
  capturedAuthenticateProxy;
  Future<ConnectionTask<Socket>> Function(
    Uri url,
    String? proxyHost,
    int? proxyPort,
  )?
  capturedConnectionFactory;
  int addedCredentialsCount = 0;

  @override
  set authenticateProxy(
    Future<bool> Function(String host, int port, String scheme, String? realm)?
    f,
  ) {
    capturedAuthenticateProxy = f;
  }

  @override
  set connectionFactory(
    Future<ConnectionTask<Socket>> Function(
      Uri url,
      String? proxyHost,
      int? proxyPort,
    )?
    f,
  ) {
    capturedConnectionFactory = f;
  }

  @override
  void addProxyCredentials(
    String host,
    int port,
    String realm,
    HttpClientCredentials credentials,
  ) {
    addedCredentialsCount++;
  }
}

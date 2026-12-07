import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/state.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class FlClashHttpOverrides extends HttpOverrides {
  final ProviderContainer _container;

  FlClashHttpOverrides(this._container);

  static const _coreRootsAsset =
      'core/Clash.Meta/component/ca/ca-certificates.crt';

  /// RFC 2606 sentinel host signalling [configureLocalProxyTransport] to dial
  /// Android's private `<homeDir>/p.sock` Unix domain socket instead of TCP.
  static const androidUnixProxyHost = 'local.flclash.invalid';
  static const androidUnixProxyPort = 1;
  static const maxAndroidUnixProxySocketPathBytes = 104;

  /// The bundle the core embeds; only release CI fills it.
  static Future<void> trustCoreRoots() async {
    try {
      final data = await rootBundle.load(_coreRootsAsset);
      if (data.lengthInBytes == 0) return;
      SecurityContext.defaultContext.setTrustedCertificatesBytes(
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
      );
    } catch (e) {
      commonPrint.log(
        'trustCoreRoots error ${compactError(e)}',
        logLevel: LogLevel.warning,
      );
    }
  }

  static bool _hasValidAndroidUnixProxySocketPath(String socketPath) {
    return socketPath.isNotEmpty &&
        utf8.encode(socketPath).length < maxAndroidUnixProxySocketPathBytes;
  }

  static bool useAndroidUnixProxyForReader(ProviderReader read) {
    if (!read(androidPlatformProvider) || read(safeModeProvider)) {
      return false;
    }
    if (read(effectiveMixedPortProvider) != 0) {
      return false;
    }
    return _hasValidAndroidUnixProxySocketPath(
      read(androidLocalProxySocketPathProvider),
    );
  }

  static String findProxyFor(ProviderContainer container, Uri url) {
    return findProxyForReader(container.read, url);
  }

  static String findProxyForReader(ProviderReader read, Uri url) {
    if ([localhost].contains(url.host)) {
      return 'DIRECT';
    }
    final isStart = read(isStartProvider);
    final suspend = read(suspendProvider);
    if (!isStart || suspend) return 'DIRECT';
    if (useAndroidUnixProxyForReader(read)) {
      return 'PROXY $androidUnixProxyHost:$androidUnixProxyPort';
    }
    final effectivePort = read(effectiveMixedPortProvider);
    if (effectivePort <= 0) {
      return 'DIRECT';
    }
    return 'PROXY localhost:$effectivePort';
  }

  /// Splits a `username:password` credential string on the first `:` without
  /// percent-encoding (matching Mihomo's `decodeBasicProxyAuthorization`).
  static ({String username, String password})? parseProxyCredential(
    String credential,
  ) {
    final sep = credential.indexOf(':');
    if (sep < 0) {
      return null;
    }
    return (
      username: credential.substring(0, sep),
      password: credential.substring(sep + 1),
    );
  }

  /// Snapshot key representing the active local proxy routing state, target,
  /// and credentials; callers reusing a long-lived [HttpClient] rotate it when
  /// this key changes so Dart's append-only `addProxyCredentials` cache never
  /// sends stale auth and `p.sock <-> DIRECT` or `Unix <-> TCP` transitions
  /// never reuse pooled sockets across proxy boundaries.
  static Object proxyAuthCacheKeyForReader(ProviderReader read) {
    final proxyActive = read(isStartProvider) && !read(suspendProvider);
    final effectivePort = read(effectiveMixedPortProvider);
    final useUnix = useAndroidUnixProxyForReader(read);
    final socketPath = useUnix ? read(androidLocalProxySocketPathProvider) : '';
    final credentials = read(effectiveProxyCredentialsProvider);
    return (
      proxyActive,
      effectivePort,
      socketPath,
      credentials.isNotEmpty ? credentials.first : '',
    );
  }

  static bool _isAndroidUnixProxyTarget(String host, int port) {
    return port == androidUnixProxyPort &&
        host.toLowerCase() == androidUnixProxyHost;
  }

  static bool _isLocalProxyTarget(String host, int port, int mixedPort) {
    if (port != mixedPort) {
      return false;
    }
    final normalized = host.toLowerCase();
    return normalized == 'localhost' ||
        normalized == localhost ||
        normalized == '127.0.0.1' ||
        normalized == '::1';
  }

  /// Configures [HttpClient.authenticateProxy] to supply raw Basic credentials
  /// from [effectiveProxyCredentialsProvider] strictly to the active local
  /// proxy target (either Android's Unix proxy sentinel or loopback on
  /// `effectiveMixedPort`), with a per-client retry guard so rejected `407`
  /// challenges never infinite-loop.
  static void configureProxyAuth(HttpClient client, ProviderReader read) {
    (String, int, String, String)? attemptedKey;
    client.authenticateProxy = (host, port, scheme, realm) async {
      if (scheme.toLowerCase() != 'basic') {
        return false;
      }
      final useUnix = useAndroidUnixProxyForReader(read);
      final effectivePort = read(effectiveMixedPortProvider);
      final matchesTarget = useUnix
          ? _isAndroidUnixProxyTarget(host, port)
          : effectivePort > 0 && _isLocalProxyTarget(host, port, effectivePort);
      if (!matchesTarget) {
        return false;
      }
      final credentials = read(effectiveProxyCredentialsProvider);
      if (credentials.isEmpty) {
        return false;
      }
      final parsed = parseProxyCredential(credentials.first);
      if (parsed == null) {
        return false;
      }
      final key = (host.toLowerCase(), port, realm ?? '', credentials.first);
      if (attemptedKey == key) {
        return false;
      }
      attemptedKey = key;
      client.addProxyCredentials(
        host,
        port,
        realm ?? '',
        HttpClientBasicCredentials(parsed.username, parsed.password),
      );
      return true;
    };
  }

  /// Installs [HttpClient.connectionFactory] whenever Android has a valid
  /// `<homeDir>/p.sock` socket path (regardless of current `allowLan`/`safeMode`
  /// so long-lived clients created under TCP mode seamlessly follow dynamic
  /// `findProxy` switches to [androidUnixProxyHost]:[androidUnixProxyPort]).
  /// Non-`http`/`https` schemes are rejected for both proxied and `DIRECT`
  /// connections (preserving empty-scheme proxy `CONNECT` tunnels), and
  /// `DIRECT` HTTPS explicitly uses [SecureSocket.startConnect] with [context]
  /// and [badCertificateCallback].
  static void configureLocalProxyTransport(
    HttpClient client,
    ProviderReader read, {
    SecurityContext? context,
    bool Function(X509Certificate, String, int)? badCertificateCallback,
  }) {
    final initialSocketPath = read(androidLocalProxySocketPathProvider);
    if (!read(androidPlatformProvider) ||
        !_hasValidAndroidUnixProxySocketPath(initialSocketPath)) {
      client.connectionFactory = null;
      return;
    }
    client.connectionFactory = (uri, proxyHost, proxyPort) {
      if (uri.scheme.isNotEmpty &&
          !uri.isScheme('http') &&
          !uri.isScheme('https')) {
        throw ArgumentError("Unsupported scheme '${uri.scheme}' in URI $uri");
      }
      if (proxyHost?.toLowerCase() == androidUnixProxyHost &&
          proxyPort == androidUnixProxyPort) {
        final socketPath = read(androidLocalProxySocketPathProvider);
        if (!_hasValidAndroidUnixProxySocketPath(socketPath)) {
          throw const SocketException(
            'Android local proxy Unix socket path is unavailable',
          );
        }
        return Socket.startConnect(
          InternetAddress(socketPath, type: InternetAddressType.unix),
          0,
        );
      }
      if (proxyHost != null && proxyPort != null) {
        return Socket.startConnect(proxyHost, proxyPort);
      }
      if (!uri.isScheme('http') && !uri.isScheme('https')) {
        throw ArgumentError("Unsupported scheme '${uri.scheme}' in URI $uri");
      }
      final port = uri.hasPort && uri.port != 0
          ? uri.port
          : (uri.isScheme('https') ? 443 : 80);
      if (uri.isScheme('https')) {
        return SecureSocket.startConnect(
          uri.host,
          port,
          context: context,
          onBadCertificate: (certificate) =>
              badCertificateCallback?.call(certificate, uri.host, port) ??
              false,
        );
      }
      return Socket.startConnect(uri.host, port);
    };
  }

  static bool allowBadCertificate(
    ProviderContainer container,
    X509Certificate certificate,
    String host,
    int port,
  ) {
    return allowBadCertificateForReader(
      container.read,
      certificate,
      host,
      port,
    );
  }

  static bool allowBadCertificateForReader(
    ProviderReader read,
    X509Certificate certificate,
    String host,
    int port,
  ) {
    final checkCertificate = read(
      appSettingProvider.select((state) => state.checkCertificate),
    );
    commonPrint.log(
      'untrusted certificate for $host:$port issued by ${certificate.issuer}, '
      'check: $checkCertificate',
      logLevel: LogLevel.warning,
    );
    return !checkCertificate;
  }

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context);
    bool badCert(X509Certificate certificate, String host, int port) =>
        allowBadCertificate(_container, certificate, host, port);
    client.badCertificateCallback = badCert;
    client.findProxy = (url) => findProxyFor(_container, url);
    configureProxyAuth(client, _container.read);
    configureLocalProxyTransport(
      client,
      _container.read,
      context: context,
      badCertificateCallback: badCert,
    );
    return client;
  }
}

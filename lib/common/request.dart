import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/common/release_asset.dart';
import 'package:fl_clash/common/release_version.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/plugins/app.dart';
import 'package:fl_clash/state.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' show join;

class Request {
  static const _releasesPerPage = 100;
  static const _releasePages = 5;

  late final Dio dio;
  late final Dio _clashDio;

  @visibleForTesting
  Dio get clashDio => _clashDio;

  /// Refuses an untrusted certificate even with the certificate check turned
  /// off, because what it fetches is installed, on Windows as administrator.
  @visibleForTesting
  late final Dio releaseDio;
  String? userAgent;

  ProviderReader? _read;

  void attach(ProviderReader read) {
    _read = read;
  }

  @visibleForTesting
  void detach() {
    _read = null;
  }

  Request() {
    dio = createProxyAwareDio(BaseOptions(headers: {'User-Agent': browserUa}));
    _clashDio = Dio();
    _clashDio.httpClientAdapter = ProxyAwareHttpClientAdapter(
      cacheKey: _proxyCacheKey,
      createHttpClient: () {
        final client = HttpClient();
        client.findProxy = (Uri uri) {
          client.userAgent = globalState.ua;
          return _findProxy(uri);
        };
        if (_read case final read?) {
          FlClashHttpOverrides.configureProxyAuth(client, read);
          FlClashHttpOverrides.configureLocalProxyTransport(
            client,
            read,
            badCertificateCallback: (certificate, host, port) =>
                FlClashHttpOverrides.allowBadCertificateForReader(
                  read,
                  certificate,
                  host,
                  port,
                ),
          );
        }
        return client;
      },
    );
    releaseDio = Dio(BaseOptions(headers: {'User-Agent': browserUa}));
    releaseDio.httpClientAdapter = ProxyAwareHttpClientAdapter(
      cacheKey: _proxyCacheKey,
      createHttpClient: () {
        bool rejectBadCert(X509Certificate _, String _, int _) => false;
        final client = HttpClient()
          ..connectionFactory = null
          ..badCertificateCallback = rejectBadCert
          ..findProxy = _findProxy;
        if (_read case final read?) {
          FlClashHttpOverrides.configureProxyAuth(client, read);
          FlClashHttpOverrides.configureLocalProxyTransport(
            client,
            read,
            badCertificateCallback: rejectBadCert,
          );
        }
        return client;
      },
    );
  }

  /// Creates a [Dio] instance backed by [ProxyAwareHttpClientAdapter] so
  /// long-lived callers (such as WebDAV) rotate their [HttpClient] cleanly
  /// whenever local proxy credentials or mixed-port settings change.
  Dio createProxyAwareDio([BaseOptions? options]) {
    final client = Dio(options);
    client.httpClientAdapter = ProxyAwareHttpClientAdapter(
      cacheKey: _proxyCacheKey,
      createHttpClient: () {
        final httpClient = HttpClient();
        if (_read case final read?) {
          httpClient.findProxy = _findProxy;
          FlClashHttpOverrides.configureProxyAuth(httpClient, read);
          FlClashHttpOverrides.configureLocalProxyTransport(
            httpClient,
            read,
            badCertificateCallback: (certificate, host, port) =>
                FlClashHttpOverrides.allowBadCertificateForReader(
                  read,
                  certificate,
                  host,
                  port,
                ),
          );
        }
        return httpClient;
      },
    );
    return client;
  }

  Object? _proxyCacheKey() {
    final read = _read;
    if (read == null) {
      return null;
    }
    return FlClashHttpOverrides.proxyAuthCacheKeyForReader(read);
  }

  String _findProxy(Uri uri) {
    final read = _read;
    if (read == null) {
      return 'DIRECT';
    }
    return FlClashHttpOverrides.findProxyForReader(read, uri);
  }

  Future<Response<T>> _download<T>(String url, ResponseType responseType) {
    final target = downloadTarget(url);
    final cancelToken = CancelToken();
    return _clashDio
        .getUri<T>(
          target.uri,
          options: Options(responseType: responseType, headers: target.headers),
          cancelToken: cancelToken,
        )
        .timeout(
          downloadTimeoutDuration,
          onTimeout: () {
            cancelToken.cancel();
            throw DioException.receiveTimeout(
              timeout: downloadTimeoutDuration,
              requestOptions: RequestOptions(path: url),
            );
          },
        );
  }

  Future<Map<String, String>?> _subscriptionHeaders(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.scheme.toLowerCase() != 'https') {
      return null;
    }
    return hwidManager.getHeaders();
  }

  Future<Response<Uint8List>> getFileResponseForUrl(
    String url, {
    bool Function(Uri target)? validateRedirect,
  }) async {
    try {
      final initialUri = Uri.tryParse(url);
      var currentUrl = url;
      var currentUri = initialUri;
      final initialHeaders = await _subscriptionHeaders(url);

      for (var hop = 0; hop <= 3; hop++) {
        final target = downloadTarget(currentUrl);
        final attachSubHeaders =
            initialHeaders != null &&
            currentUri != null &&
            currentUri.scheme.toLowerCase() == 'https' &&
            initialUri != null &&
            currentUri.authority.toLowerCase() ==
                initialUri.authority.toLowerCase();

        final mergedHeaders = <String, Object>{
          ...target.headers,
          if (attachSubHeaders) ...initialHeaders,
        };
        final cancelToken = CancelToken();
        final response = await _clashDio
            .getUri<Uint8List>(
              target.uri,
              options: Options(
                responseType: ResponseType.bytes,
                headers: mergedHeaders.isEmpty ? null : mergedHeaders,
                followRedirects: false,
                validateStatus: (status) =>
                    status != null && status >= 200 && status < 400,
              ),
              cancelToken: cancelToken,
            )
            .timeout(
              downloadTimeoutDuration,
              onTimeout: () {
                cancelToken.cancel();
                throw DioException.receiveTimeout(
                  timeout: downloadTimeoutDuration,
                  requestOptions: RequestOptions(path: currentUrl),
                );
              },
            );

        final statusCode = response.statusCode ?? 0;
        if (statusCode >= 300 && statusCode < 400) {
          final location = response.headers.value(HttpHeaders.locationHeader);
          if (location == null || location.trim().isEmpty || hop == 3) {
            throw DioException.badResponse(
              statusCode: statusCode,
              requestOptions: response.requestOptions,
              response: response,
            );
          }
          final resolvedUri = (currentUri ?? Uri.parse(currentUrl)).resolve(
            location.trim(),
          );
          if (initialUri?.scheme.toLowerCase() == 'https' &&
              resolvedUri.scheme.toLowerCase() != 'https') {
            throw DioException(
              requestOptions: response.requestOptions,
              response: response,
              type: DioExceptionType.badResponse,
              error: 'Refusing insecure HTTPS-to-HTTP subscription redirect',
            );
          }
          if (validateRedirect != null && !validateRedirect(resolvedUri)) {
            throw DioException(
              requestOptions: response.requestOptions,
              response: response,
              type: DioExceptionType.badResponse,
              error: 'Refusing untrusted subscription redirect',
            );
          }
          currentUri = resolvedUri;
          currentUrl = resolvedUri.toString();
          continue;
        }
        return response;
      }
      throw StateError('Redirect loop exceeded');
    } catch (e) {
      commonPrint.log(
        'getFileResponseForUrl error ${compactError(e)}',
        logLevel: LogLevel.warning,
      );
      rethrow;
    }
  }

  Future<Response<String>> getTextResponseForUrl(String url) async {
    try {
      return await _download<String>(url, ResponseType.plain);
    } catch (e) {
      commonPrint.log(
        'getTextResponseForUrl error ${compactError(e)}',
        logLevel: LogLevel.warning,
      );
      rethrow;
    }
  }

  /// Null when this build is current; throws when GitHub cannot be asked.
  Future<Map<String, dynamic>?> checkForUpdate(UpdateChannel channel) async {
    final release = await newestRelease(channel);
    final remote = ReleaseVersion.tryParse(release['tag_name'] as String);
    final installed = installedReleaseVersion(globalState.packageInfo.version);
    return remote != null && remote > installed ? release : null;
  }

  Future<Map<String, dynamic>> newestRelease(UpdateChannel channel) {
    return switch (channel) {
      UpdateChannel.stable => latestRelease(),
      UpdateChannel.pre => newestOfAllReleases(),
    };
  }

  /// `releases/latest` never names a prerelease, so this reads the list. The
  /// feed answers without the hourly API quota but carries no release body,
  /// and holds only GitHub's ten newest entries, so each can be probed.
  Future<Map<String, dynamic>> newestOfAllReleases() async {
    try {
      for (var page = 1; page <= _releasePages; page++) {
        final response = await dio.get<List<dynamic>>(
          'https://api.github.com/repos/$repository/releases',
          queryParameters: {'per_page': _releasesPerPage, 'page': page},
          options: Options(responseType: ResponseType.json),
        );
        final listed = response.data!;
        final releases = {
          for (final release in listed)
            if (release case {'draft': false, 'tag_name': final String tag})
              tag: release as Map<String, dynamic>,
        };
        for (final tag in _candidates(releases.keys)) {
          if (releases[tag] case {
            'assets': final List<dynamic> assets,
          } when _namesChecksums(assets, tag)) {
            return releases[tag]!;
          }
        }
        if (listed.length < _releasesPerPage) {
          break;
        }
      }
      throw FormatException('No ${appReleaseLine.name} release in the list');
    } on DioException catch (error) {
      commonPrint.log(
        'release list API failed: ${compactError(error)}',
        logLevel: LogLevel.warning,
      );
    }
    final response = await dio.get<String>(
      'https://github.com/$repository/releases.atom',
      options: Options(responseType: ResponseType.plain),
    );
    for (final tag in _candidates(releaseTagsOfFeed(response.data ?? ''))) {
      if (await _hasChecksums(tag)) return {'tag_name': tag};
    }
    throw FormatException('No ${appReleaseLine.name} release in the feed');
  }

  Iterable<String> _candidates(Iterable<String> tags) =>
      releaseTagsNewestFirst(tags, appReleaseLine).where(namesReleaseFiles);

  bool _namesChecksums(List<dynamic> assets, String tag) {
    final name = updateChecksumsName(tag);
    return assets.any((asset) => asset is Map && asset['name'] == name);
  }

  /// The feed lists bare tags too, such as one whose release is still building.
  Future<bool> _hasChecksums(String tag) async {
    try {
      await dio.headUri<void>(
        releaseAssetUri(tag, updateChecksumsName(tag)),
        options: Options(
          followRedirects: false,
          validateStatus: (status) => status != null && status < 400,
        ),
      );
      return true;
    } on DioException catch (error) {
      if (error.response?.statusCode == HttpStatus.notFound) return false;
      rethrow;
    }
  }

  /// The release page redirect still answers once the hourly API quota is spent.
  Future<Map<String, dynamic>> latestRelease() async {
    try {
      final response = await dio.get<Map<String, dynamic>>(
        'https://api.github.com/repos/$repository/releases/latest',
        options: Options(responseType: ResponseType.json),
      );
      return response.data!;
    } on DioException catch (error) {
      commonPrint.log(
        'latest release API failed: ${compactError(error)}',
        logLevel: LogLevel.warning,
      );
    }
    final response = await dio.get<void>(
      'https://github.com/$repository/releases/latest',
      options: Options(
        followRedirects: false,
        validateStatus: (status) => status != null && status < 400,
      ),
    );
    final location = response.headers.value(HttpHeaders.locationHeader);
    final segments = Uri.tryParse(location ?? '')?.pathSegments ?? const [];
    final tagIndex = segments.indexOf('tag') + 1;
    if (tagIndex == 0 || tagIndex >= segments.length) {
      throw FormatException('No release tag in the redirect', location);
    }
    return {'tag_name': segments[tagIndex]};
  }

  Future<String> downloadVerifiedRelease({
    required String tag,
    required String name,
    required String directory,
    ProgressCallback? onReceiveProgress,
    CancelToken? cancelToken,
  }) async {
    final checksums = updateChecksumsName(tag);
    final sums = await _releaseFile(
      checksums,
      () => releaseDio.getUri<String>(
        releaseAssetUri(tag, checksums),
        options: Options(responseType: ResponseType.plain),
        cancelToken: cancelToken,
      ),
    );
    final expected = releaseChecksum(sums.data ?? '', name);
    if (expected == null) {
      throw ReleaseFileMissingException(name);
    }
    final path = join(directory, name);
    final uri = releaseAssetUri(tag, name);
    await _releaseFile(name, () async {
      if (app case final android?) {
        await android.downloadFile(
          uri,
          path,
          title: name,
          onReceiveProgress: onReceiveProgress ?? (_, _) {},
          cancelToken: cancelToken ?? CancelToken(),
        );
      } else {
        await releaseDio.downloadUri(
          uri,
          path,
          onReceiveProgress: onReceiveProgress,
          cancelToken: cancelToken,
        );
      }
    });
    if (await fileSha256(path) != expected) {
      throw ReleaseNotVerifiedException(name);
    }
    return path;
  }
}

// DownloadManager reports an HTTP failure by its status code.
Future<T> _releaseFile<T>(String name, Future<T> Function() fetch) async {
  try {
    return await fetch();
  } on DioException catch (error) {
    if (error.response?.statusCode == HttpStatus.notFound) {
      throw ReleaseFileMissingException(name);
    }
    rethrow;
  } on SystemDownloadException catch (error) {
    if (error.reason == HttpStatus.notFound) {
      throw ReleaseFileMissingException(name);
    }
    rethrow;
  }
}

final request = Request();

class _TrackedProxyDelegate {
  _TrackedProxyDelegate(this.adapter);

  final IOHttpClientAdapter adapter;
  int inFlight = 0;
  bool retired = false;
  bool closed = false;

  void retire() {
    retired = true;
    if (inFlight == 0) {
      close(force: false);
    }
  }

  void release() {
    if (inFlight > 0) {
      inFlight--;
    }
    if (retired && inFlight == 0) {
      close(force: false);
    }
  }

  void close({required bool force}) {
    if (closed) {
      return;
    }
    closed = true;
    adapter.close(force: force);
  }
}

/// Recreates its backing [IOHttpClientAdapter] whenever the local proxy port or
/// credentials change so Dart's append-only `HttpClient.addProxyCredentials`
/// cache never keeps sending stale `Proxy-Authorization` headers, while
/// ref-counting in-flight requests so superseded clients drain cleanly
/// (including internal `407` retries and `3xx` redirects) before closing.
class ProxyAwareHttpClientAdapter implements HttpClientAdapter {
  ProxyAwareHttpClientAdapter({
    required HttpClient Function() createHttpClient,
    required Object? Function() cacheKey,
  }) : _createHttpClient = createHttpClient,
       _cacheKey = cacheKey;

  final HttpClient Function() _createHttpClient;
  final Object? Function() _cacheKey;
  _TrackedProxyDelegate? _active;
  final Set<_TrackedProxyDelegate> _draining = {};
  Object? _lastKey;
  bool _closed = false;

  @visibleForTesting
  int get drainingCount => _draining.length;

  _TrackedProxyDelegate _currentDelegate() {
    final key = _cacheKey();
    final existing = _active;
    if (existing != null && key == _lastKey) {
      return existing;
    }
    if (existing != null) {
      existing.retire();
      if (!existing.closed) {
        _draining.add(existing);
      }
    }
    _lastKey = key;
    return _active = _TrackedProxyDelegate(
      IOHttpClientAdapter(createHttpClient: _createHttpClient),
    );
  }

  void _release(_TrackedProxyDelegate delegate) {
    delegate.release();
    if (delegate.closed) {
      _draining.remove(delegate);
    }
  }

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (_closed) {
      throw StateError('HttpClientAdapter is closed');
    }
    final delegate = _currentDelegate();
    delegate.inFlight++;
    var cancelled = false;
    var listened = false;
    var abandoned = false;
    var released = false;
    ResponseBody? fetchedBody;

    void releaseOnce() {
      if (released) {
        return;
      }
      released = true;
      _release(delegate);
    }

    void abandonUnlistenedBody() {
      final raw = fetchedBody;
      if (raw == null || listened || abandoned || released) {
        return;
      }
      abandoned = true;
      unawaited(
        raw.stream
            .listen((_) {}, onError: (_, _) {})
            .cancel()
            .catchError((_) {}),
      );
      releaseOnce();
    }

    if (cancelFuture case final cancel?) {
      unawaited(
        cancel.then<void>(
          (_) {
            cancelled = true;
            abandonUnlistenedBody();
          },
          onError: (_, _) {
            cancelled = true;
            abandonUnlistenedBody();
          },
        ),
      );
    }

    final ResponseBody body;
    try {
      body = await delegate.adapter.fetch(options, requestStream, cancelFuture);
    } catch (_) {
      releaseOnce();
      rethrow;
    }
    fetchedBody = body;

    if (cancelled) {
      abandonUnlistenedBody();
      return ResponseBody(
        const Stream<Uint8List>.empty(),
        body.statusCode,
        headers: body.headers,
        statusMessage: body.statusMessage,
        isRedirect: body.isRedirect,
        redirects: body.redirects,
      )..extra = body.extra;
    }

    return ResponseBody(
      _ReleaseOnFinishStream(
        body.stream,
        releaseOnce,
        onListen: () {
          listened = true;
        },
        isAbandoned: () => abandoned,
      ),
      body.statusCode,
      headers: body.headers,
      statusMessage: body.statusMessage,
      isRedirect: body.isRedirect,
      redirects: body.redirects,
      onClose: () {
        if (!listened) {
          abandonUnlistenedBody();
          return;
        }
        releaseOnce();
      },
    )..extra = body.extra;
  }

  @override
  void close({bool force = false}) {
    _closed = true;
    _active?.close(force: force);
    _active = null;
    for (final delegate in [..._draining]) {
      delegate.close(force: force);
    }
    _draining.clear();
  }
}

class _ReleaseOnFinishStream extends Stream<Uint8List> {
  _ReleaseOnFinishStream(
    this._source,
    this._onFinish, {
    this.onListen,
    this.isAbandoned,
  });

  final Stream<Uint8List> _source;
  final void Function() _onFinish;
  final void Function()? onListen;
  final bool Function()? isAbandoned;

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    if (isAbandoned?.call() ?? false) {
      return const Stream<Uint8List>.empty().listen(
        onData,
        onError: onError,
        onDone: onDone,
        cancelOnError: cancelOnError,
      );
    }
    onListen?.call();
    var finished = false;
    void finishOnce() {
      if (finished) {
        return;
      }
      finished = true;
      _onFinish();
    }

    final cancelOnErr = cancelOnError ?? false;
    return _ReleaseOnCancelSubscription(
      _source.listen(
        onData,
        onError: (Object error, StackTrace stackTrace) {
          if (cancelOnErr) {
            finishOnce();
          }
          if (onError is void Function(Object, StackTrace)) {
            onError(error, stackTrace);
          } else if (onError is void Function(Object)) {
            onError(error);
          } else {
            Zone.current.handleUncaughtError(error, stackTrace);
          }
        },
        onDone: () {
          finishOnce();
          onDone?.call();
        },
        cancelOnError: cancelOnErr,
      ),
      finishOnce,
      cancelOnErr,
    );
  }
}

class _ReleaseOnCancelSubscription implements StreamSubscription<Uint8List> {
  _ReleaseOnCancelSubscription(
    this._inner,
    this._finishOnce,
    this._cancelOnErr,
  );

  final StreamSubscription<Uint8List> _inner;
  final void Function() _finishOnce;
  final bool _cancelOnErr;

  @override
  Future<void> cancel() {
    return _inner.cancel().whenComplete(_finishOnce);
  }

  @override
  void onData(void Function(Uint8List data)? handleData) =>
      _inner.onData(handleData);

  @override
  void onError(Function? handleError) {
    _inner.onError((Object error, StackTrace stackTrace) {
      if (_cancelOnErr) {
        _finishOnce();
      }
      if (handleError is void Function(Object, StackTrace)) {
        handleError(error, stackTrace);
      } else if (handleError is void Function(Object)) {
        handleError(error);
      } else {
        Zone.current.handleUncaughtError(error, stackTrace);
      }
    });
  }

  @override
  void onDone(void Function()? handleDone) {
    _inner.onDone(() {
      _finishOnce();
      handleDone?.call();
    });
  }

  @override
  void pause([Future<void>? resumeSignal]) => _inner.pause(resumeSignal);

  @override
  void resume() => _inner.resume();

  @override
  bool get isPaused => _inner.isPaused;

  @override
  Future<E> asFuture<E>([E? futureValue]) =>
      _inner.asFuture(futureValue).whenComplete(_finishOnce);
}

final _feedLink = RegExp(r'<link\b[^>]*\bhref="([^"]+)"');

@visibleForTesting
Iterable<String> releaseTagsOfFeed(String feed) sync* {
  for (final match in _feedLink.allMatches(feed)) {
    final segments = Uri.tryParse(match[1]!)?.pathSegments ?? const [];
    final tagIndex = segments.indexOf('tag') + 1;
    if (tagIndex > 0 && tagIndex < segments.length) {
      yield segments[tagIndex];
    }
  }
}

/// Some subscription servers send a gzip or zlib body without saying so in
/// Content-Encoding, which is the only signal dart:io decompresses on.
Uint8List decompressUnlabeled(Uint8List bytes) {
  final codec = switch (bytes) {
    [0x1f, 0x8b, ...] => gzip,
    [0x78, final flags, ...] when (0x78 << 8 | flags) % 31 == 0 => zlib,
    _ => null,
  };
  if (codec == null) {
    return bytes;
  }
  try {
    return Uint8List.fromList(codec.decode(bytes));
  } on FormatException {
    return bytes;
  }
}

/// dart:io turns [Uri.userInfo] into Basic credentials still percent-encoded.
@visibleForTesting
({Uri uri, Map<String, Object> headers}) downloadTarget(String url) {
  final uri = url.webUri ?? Uri.parse(url);
  if (uri.userInfo.isEmpty) {
    return (uri: uri, headers: const {});
  }
  final credentials = uri.userInfo.split(':').map(_decodeUserInfo).join(':');
  return (
    uri: uri.replace(userInfo: ''),
    headers: {
      HttpHeaders.authorizationHeader:
          'Basic ${base64.encode(utf8.encode(credentials))}',
    },
  );
}

String _decodeUserInfo(String value) {
  try {
    return Uri.decodeComponent(value);
  } on ArgumentError {
    return value;
  }
}

String? getFileNameForDisposition(String? disposition) {
  if (disposition == null) return null;
  final parseValue = HeaderValue.parse(disposition);
  final parameters = parseValue.parameters;
  final fileNamePointKey = parameters.keys.firstWhere(
    (key) => key == 'filename*',
    orElse: () => '',
  );
  if (fileNamePointKey.isNotEmpty) {
    final res = parameters[fileNamePointKey]?.split("''") ?? [];
    if (res.length >= 2) {
      return Uri.decodeComponent(res[1]);
    }
  }
  final fileNameKey = parameters.keys.firstWhere(
    (key) => key == 'filename',
    orElse: () => '',
  );
  if (fileNameKey.isEmpty) return null;
  return parameters[fileNameKey];
}

String? decodeProfileTitle(String? raw) {
  if (raw == null) return null;
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  if (trimmed.toLowerCase().startsWith('base64:')) {
    final encoded = trimmed.substring(7).trim();
    if (encoded.isEmpty) return null;
    try {
      final decoded = utf8
          .decode(
            base64.decode(base64.normalize(encoded)),
            allowMalformed: true,
          )
          .trim();
      return decoded.isEmpty ? null : decoded;
    } catch (_) {
      return null;
    }
  }
  return trimmed;
}

Duration? parseProfileUpdateInterval(String? raw) {
  if (raw == null) return null;
  final hours = int.tryParse(raw.trim());
  if (hours == null || hours < 1 || hours > 168) {
    return null;
  }
  return Duration(hours: hours);
}

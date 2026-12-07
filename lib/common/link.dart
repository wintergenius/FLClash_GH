import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:rust_api/link.dart';

import 'constant.dart';
import 'print.dart';
import 'protocol.dart';
import 'string.dart';

typedef InstallConfigCallBack = void Function(String url);
typedef InstallConfigWithNameCallBack = void Function(String url, String? name);

String? profileUrlFromQrCodes(Iterable<String?> values) {
  for (final value in values) {
    final text = value?.trim();
    if (text == null || text.isEmpty) {
      continue;
    }
    if (text.isUrl || text.isShareLink) {
      return text;
    }
    final uri = Uri.tryParse(text);
    if (uri == null || !protocolSchemes.contains(uri.scheme)) {
      continue;
    }
    final url = _installConfigUrl(uri);
    if (url != null && url.isUrl) {
      return url;
    }
  }
  return null;
}

String? _installConfigUrl(Uri uri) {
  if (uri.host != 'install-config') {
    return null;
  }
  final url = uri.queryParameters['url']?.trim();
  return url == null || url.isEmpty ? null : url;
}

final _dnsLabelPattern = RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$');

/// Returns true only for HTTPS URLs hosted on `ghosthop.net` or any valid
/// subdomain of `ghosthop.net` (case-insensitive) on the default HTTPS port
/// (`443` or omitted) with no credentials/userinfo and strict RFC-1123 DNS
/// labels. Rejects HTTP downgrades, non-443 ports, userinfo injection,
/// percent-encoded/backslash hosts, suffix/prefix spoofing, and malformed hosts.
bool isTrustedGhostHopConfigUrl(String rawUrl) {
  final trimmed = rawUrl.trim();
  if (trimmed.isEmpty) {
    return false;
  }
  final uri = Uri.tryParse(trimmed);
  if (uri == null ||
      uri.scheme.toLowerCase() != 'https' ||
      !uri.hasAuthority ||
      uri.userInfo.isNotEmpty ||
      (uri.hasPort && uri.port != 443)) {
    return false;
  }
  final schemeEnd = trimmed.indexOf('://');
  if (schemeEnd < 0) {
    return false;
  }
  final afterScheme = trimmed.substring(schemeEnd + 3);
  final rawAuthority = afterScheme.split(RegExp(r'[/?#]')).first;
  if (rawAuthority.isEmpty ||
      rawAuthority.contains('@') ||
      rawAuthority.contains('%') ||
      rawAuthority.contains('\\')) {
    return false;
  }
  final host = uri.host.toLowerCase();
  if (host.isEmpty || host.length > 253) {
    return false;
  }
  final labels = host.split('.');
  if (labels.any((label) => !_dnsLabelPattern.hasMatch(label))) {
    return false;
  }
  return host == 'ghosthop.net' || host.endsWith('.ghosthop.net');
}

const _linkChannel = MethodChannel('$packageName/link');

/// The links Android hands MainActivity. The plugin holds those that come
/// before `takeLinks` and pushes the rest, holding again any nobody takes.
@visibleForTesting
Stream<Uri> androidLinks([MethodChannel channel = _linkChannel]) {
  late final StreamController<Uri> controller;
  void add(Object? link) {
    final uri = link is String ? Uri.tryParse(link) : null;
    if (uri != null) {
      controller.add(uri);
    }
  }

  controller = StreamController<Uri>(
    onListen: () async {
      channel.setMethodCallHandler((call) async {
        if (call.method != 'link') {
          throw MissingPluginException();
        }
        add(call.arguments);
      });
      final pending = await channel.invokeListMethod<String>('takeLinks');
      pending?.forEach(add);
    },
    onCancel: () {
      channel.setMethodCallHandler(null);
      return controller.close();
    },
  );
  return controller.stream;
}

class LinkManager {
  static LinkManager? _instance;
  StreamSubscription? subscription;

  LinkManager._internal();

  @visibleForTesting
  Stream<Uri> Function() uriLinkStream = () =>
      Platform.isAndroid ? androidLinks() : desktopLinks();

  Future<void> initAppLinksListen(
    Function(String url) installConfigCallBack, {
    InstallConfigWithNameCallBack? onInstallConfig,
  }) async {
    commonPrint.log('initAppLinksListen');
    destroy();
    subscription = uriLinkStream().listen((uri) {
      _handle(uri, installConfigCallBack, onInstallConfig);
    });
  }

  void _handle(
    Uri uri,
    Function(String url) installConfigCallBack,
    InstallConfigWithNameCallBack? onInstallConfig,
  ) {
    if (!protocolSchemes.contains(uri.scheme)) {
      return;
    }
    final safeLog = uri.host == 'install-config'
        ? '${uri.scheme}://${uri.host}${uri.path}?hasUrl=${uri.queryParameters.containsKey("url")}'
        : '${uri.scheme}://${uri.host}${uri.path}';
    commonPrint.log('onAppLink: $safeLog');
    final url = _installConfigUrl(uri);
    if (url != null) {
      final rawName = uri.queryParameters['name']?.trim();
      final name = (rawName != null && rawName.isNotEmpty) ? rawName : null;
      if (onInstallConfig != null) {
        onInstallConfig(url, name);
      } else {
        installConfigCallBack(url);
      }
    }
  }

  void destroy() {
    if (subscription != null) {
      subscription?.cancel();
      subscription = null;
    }
  }

  factory LinkManager() {
    _instance ??= LinkManager._internal();
    return _instance!;
  }
}

final linkManager = LinkManager();

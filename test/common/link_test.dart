import 'dart:async';

import 'package:fl_clash/common/link.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late StreamController<Uri> links;
  late List<String> received;

  setUp(() {
    links = StreamController<Uri>.broadcast();
    received = [];
    linkManager.uriLinkStream = () => links.stream;
  });

  tearDown(() async {
    linkManager.destroy();
    await links.close();
  });

  Future<void> listen() async {
    await linkManager.initAppLinksListen(received.add);
  }

  Future<void> emit(String uri) async {
    links.add(Uri.parse(uri));
    await Future<void>.delayed(Duration.zero);
  }

  test('LinkManager is a singleton', () {
    expect(LinkManager(), same(linkManager));
  });

  test('an install-config link reports its url', () async {
    await listen();

    await emit('flclash://install-config?url=https://example.com/a.yaml');

    expect(received, ['https://example.com/a.yaml']);
  });

  test('an install-config link passes name to onInstallConfig', () async {
    final named = <(String, String?)>[];
    await linkManager.initAppLinksListen(
      received.add,
      onInstallConfig: (url, name) => named.add((url, name)),
    );

    await emit(
      'flclash://install-config?url=https%3A%2F%2Fghosthop.net%2Fsub%2Ftok&name=GhostHop',
    );
    await emit('flclash://install-config?url=https://example.com/b.yaml&name=');

    expect(received, isEmpty);
    expect(named, [
      ('https://ghosthop.net/sub/tok', 'GhostHop'),
      ('https://example.com/b.yaml', null),
    ]);
  });

  test('an install-config link without a url is ignored', () async {
    await listen();

    await emit('flclash://install-config');

    expect(received, isEmpty);
  });

  test('an install-config link with a blank url is ignored', () async {
    await listen();

    await emit('flclash://install-config?url=');
    await emit('flclash://install-config?url=%20');

    expect(received, isEmpty);
  });

  test('a link for another host is ignored', () async {
    await listen();

    await emit('flclash://open-profile?url=https://example.com/a.yaml');

    expect(received, isEmpty);
  });

  test('listening again replaces the previous subscription', () async {
    await listen();
    final first = linkManager.subscription;

    await listen();

    expect(linkManager.subscription, isNot(same(first)));

    await emit('flclash://install-config?url=https://example.com/a.yaml');

    expect(received, ['https://example.com/a.yaml']);
  });

  test('a link with a scheme the app does not claim is ignored', () async {
    await listen();

    await emit('https://install-config?url=https://example.com/a.yaml');

    expect(received, isEmpty);
  });

  group('androidLinks', () {
    const channel = MethodChannel('test/link');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    tearDown(() => messenger.setMockMethodCallHandler(channel, null));

    Future<void> push(String link) async {
      await messenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(MethodCall('link', link)),
        (_) {},
      );
    }

    test('delivers the held links, then pushed ones', () async {
      final calls = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        return ['flclash://install-config?url=https://example.com/a.yaml'];
      });
      final uris = <Uri>[];
      final subscription = androidLinks(channel).listen(uris.add);
      await pumpEventQueue();

      await push('flclash://install-config?url=https://example.com/b.yaml');
      await pumpEventQueue();

      expect(calls, ['takeLinks']);
      expect(uris.map((uri) => uri.queryParameters['url']), [
        'https://example.com/a.yaml',
        'https://example.com/b.yaml',
      ]);
      await subscription.cancel();
    });
  });

  test('destroy stops delivery and is safe to repeat', () async {
    await listen();

    linkManager.destroy();
    linkManager.destroy();
    await emit('flclash://install-config?url=https://example.com/a.yaml');

    expect(linkManager.subscription, isNull);
    expect(received, isEmpty);
  });

  group('profileUrlFromQrCodes', () {
    test('accepts a bare url with surrounding whitespace', () {
      expect(
        profileUrlFromQrCodes([' https://example.com/sub?token=1\n']),
        'https://example.com/sub?token=1',
      );
    });

    test('unwraps the url of an install-config link for every scheme', () {
      for (final scheme in ['clash', 'clashmeta', 'flclash']) {
        expect(
          profileUrlFromQrCodes([
            '$scheme://install-config?url=https%3A%2F%2Fexample.com%2Fa.yaml',
          ]),
          'https://example.com/a.yaml',
        );
      }
    });

    test('rejects codes that carry no profile url', () {
      expect(
        profileUrlFromQrCodes([
          null,
          '',
          'plain text',
          'https://',
          'clash://install-config?url=not-a-url',
          'clash://open-profile?url=https://example.com/a.yaml',
          'other://install-config?url=https://example.com/a.yaml',
        ]),
        isNull,
      );
    });

    test('accepts a proxy share link', () {
      expect(
        profileUrlFromQrCodes([
          'plain text',
          'vmess://eyJhZGQiOiIxLjIuMy40In0=',
        ]),
        'vmess://eyJhZGQiOiIxLjIuMy40In0=',
      );
    });

    test('returns the first code that carries a profile url', () {
      expect(
        profileUrlFromQrCodes([
          'plain text',
          'flclash://install-config?url=https://example.com/first.yaml',
          'https://example.com/second.yaml',
        ]),
        'https://example.com/first.yaml',
      );
    });
  });

  group('isTrustedGhostHopConfigUrl', () {
    test('accepts HTTPS URLs on ghosthop.net and subdomains on port 443', () {
      for (final url in const [
        'https://ghosthop.net/sub/tok',
        'HTTPS://GhostHop.NET/sub/tok?foo=bar',
        'https://sub.ghosthop.net/config.yaml',
        'https://a.b.ghosthop.net:443/sub',
        '  https://api.ghosthop.net/v1/sub  ',
      ]) {
        expect(isTrustedGhostHopConfigUrl(url), isTrue, reason: url);
      }
    });

    test(
      'rejects HTTP, non-443 ports, spoofed suffixes, malformed/encoded hosts, and non-URLs',
      () {
        for (final url in [
          '',
          '   ',
          'http://ghosthop.net/sub/tok',
          'http://sub.ghosthop.net/sub/tok',
          'flclash://ghosthop.net/sub/tok',
          'https://ghosthop.net:8443/sub/tok',
          'https://a.b.ghosthop.net:8443/sub',
          'https://ghosthop.net:80/sub/tok',
          'https://evilghosthop.net/sub/tok',
          'https://ghosthop.net.evil.com/sub/tok',
          'https://ghosthop.net@evil.com/sub/tok',
          'https://attacker:pass@ghosthop.net/sub/tok',
          'https://user@sub.ghosthop.net/sub/tok',
          'https://@ghosthop.net/sub/tok',
          'https://evil.com%2f.ghosthop.net/sub/tok',
          'https://evil.com%23.ghosthop.net/sub/tok',
          r'https://evil.com\.ghosthop.net/sub/tok',
          'https://-bad.ghosthop.net/sub/tok',
          'https://bad-.ghosthop.net/sub/tok',
          'https://bad_label.ghosthop.net/sub/tok',
          'https://ghosthop.net./sub/tok',
          'https://${'a' * 64}.ghosthop.net/sub/tok',
          'https://.ghosthop.net/sub/tok',
          'https://a..ghosthop.net/sub/tok',
          'https://example.com/sub?url=https://ghosthop.net/sub',
          'not a url',
        ]) {
          expect(isTrustedGhostHopConfigUrl(url), isFalse, reason: url);
        }
      },
    );
  });
}

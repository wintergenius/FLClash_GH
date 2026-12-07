import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yaml/yaml.dart';

const _profileDns = <String, dynamic>{
  'enable': true,
  'listen': '0.0.0.0:53',
  'nameserver': ['9.9.9.9'],
  'fallback-filter': {
    'geoip': false,
    'domain': ['keep.me'],
  },
};

const _dns = Dns(
  listen: ':1053',
  ipv6: true,
  nameserver: ['1.1.1.1'],
  fallbackFilter: FallbackFilter(geoip: true),
);

const _keys = {
  DnsOverrideKey.nameserver,
  DnsOverrideKey.fallbackFilterGeoip,
  DnsOverrideKey.ipv6,
};

Future<YamlMap> _configOf({
  required Map<String, dynamic> rawConfig,
  Dns dns = _dns,
  Set<DnsOverrideKey> keys = _keys,
  bool isAndroid = false,
  bool safeMode = false,
}) async {
  final result = await makeRealProfileTask(
    MakeRealProfileState(
      profilesPath: '/profiles',
      profileId: 1,
      rawConfig: rawConfig,
      realPatchConfig: const PatchClashConfig(),
      overrides: ProfileOverrides(dns: dns, dnsOverrideKeys: keys),
      appendSystemDns: false,
      proxyGroups: const [],
      rules: const [],
      addedRules: const [],
      defaultUA: 'FlClash-Test',
      isAndroid: isAndroid,
      safeMode: safeMode,
    ),
  );
  return loadYaml(result.yaml) as YamlMap;
}

Future<YamlMap> _dnsOf({
  required Map<String, dynamic> rawConfig,
  Dns dns = _dns,
  Set<DnsOverrideKey> keys = _keys,
  bool isAndroid = false,
  bool safeMode = false,
}) async {
  final config = await _configOf(
    rawConfig: rawConfig,
    dns: dns,
    keys: keys,
    isAndroid: isAndroid,
    safeMode: safeMode,
  );
  return config['dns'] as YamlMap;
}

void main() {
  test(
    'overrides only the selected DNS keys of an enabled profile and clears unoverridden listen',
    () async {
      final dns = await _dnsOf(rawConfig: {'dns': _profileDns});

      expect(dns['nameserver'], ['1.1.1.1']);
      expect(dns['ipv6'], true);
      expect(dns['listen'], '');
      expect(dns['fallback-filter'], {
        'geoip': true,
        'domain': ['keep.me'],
      });
    },
  );

  test(
    'leaves an enabled profile alone without picked keys except clearing dns.listen',
    () async {
      final dns = await _dnsOf(rawConfig: {'dns': _profileDns}, keys: {});

      expect(dns['nameserver'], ['9.9.9.9']);
      expect(dns['listen'], '');
      expect(dns.containsKey('ipv6'), isFalse);
      expect(dns['fallback-filter'], {
        'geoip': false,
        'domain': ['keep.me'],
      });
    },
  );

  test(
    'fills the minimal defaults plus overrides for a profile without DNS',
    () async {
      final dns = await _dnsOf(rawConfig: {});

      expect(dns, {
        'enable': true,
        'enhanced-mode': 'fake-ip',
        'nameserver': ['1.1.1.1'],
        'ipv6': true,
        'listen': '',
        'fallback-filter': {'geoip': true},
      });
    },
  );

  test('an app entry emptied over a subscription clears its value', () async {
    final dns = await _dnsOf(
      rawConfig: {'dns': _profileDns},
      dns: const Dns(
        nameserver: [],
        listen: '',
        fallbackFilter: FallbackFilter(domain: []),
      ),
      keys: {
        DnsOverrideKey.nameserver,
        DnsOverrideKey.listen,
        DnsOverrideKey.fallbackFilterDomain,
      },
    );

    expect(dns['nameserver'], isEmpty);
    expect(dns['listen'], '');
    expect(dns['fallback-filter'], {'geoip': false, 'domain': []});
  });

  test(
    'desktop honors explicit DnsOverrideKey.listen while Android always strips it',
    () async {
      final desktopDns = await _dnsOf(
        rawConfig: {'dns': _profileDns},
        dns: const Dns(listen: '127.0.0.1:1053'),
        keys: {DnsOverrideKey.listen},
        isAndroid: false,
      );
      expect(desktopDns['listen'], '127.0.0.1:1053');

      final androidDns = await _dnsOf(
        rawConfig: {'dns': _profileDns},
        dns: const Dns(listen: '127.0.0.1:1053'),
        keys: {DnsOverrideKey.listen},
        isAndroid: true,
      );
      expect(androidDns['listen'], '');
    },
  );

  test(
    'always clears external-doh-server and strips Android untrusted listeners without restoring store-fake-ip',
    () async {
      final hostile = <String, dynamic>{
        'external-doh-server': '/dns-query',
        'listeners': [
          {'type': 'mixed', 'name': 'extra', 'port': 1234},
        ],
        'tunnels': [
          {
            'network': ['tcp'],
            'address': '0.0.0.0:1234',
            'target': 'example.test:443',
          },
        ],
        'ss-config': 'ss://cipher:pass@:1234',
        'vmess-config': 'vmess://uuid@:1234',
        'tuic-server': {'enable': true, 'listen': '0.0.0.0:1234'},
        'iptables': {'enable': true, 'dns-redirect': true},
        'dns': _profileDns,
      };

      final desktop = await _configOf(rawConfig: hostile, isAndroid: false);
      expect(desktop['external-doh-server'], '');
      expect(desktop['dns']['listen'], '');
      expect(desktop['listeners'], isNotEmpty);

      final android = await _configOf(rawConfig: hostile, isAndroid: true);
      expect(android['external-doh-server'], '');
      expect(android['listeners'], isEmpty);
      expect(android['tunnels'], isEmpty);
      expect(android['ss-config'], '');
      expect(android['vmess-config'], '');
      expect(android['tuic-server']['enable'], false);
      expect(android['iptables']['enable'], false);
      expect(android['dns']['listen'], '');
      expect(android['profile']['store-selected'], isFalse);
      expect(
        (android['profile'] as YamlMap).containsKey('store-fake-ip'),
        isFalse,
      );
    },
  );
}

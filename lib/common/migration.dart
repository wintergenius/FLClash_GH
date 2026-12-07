import 'package:fl_clash/common/constant.dart';
import 'package:fl_clash/common/russian_apps.dart';
import 'package:fl_clash/common/system.dart';
import 'package:fl_clash/database/database.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:prism_ui/color.dart';

import 'preferences.dart';
import 'task.dart';

typedef MigrationTransform =
    Future<MigrationData> Function(Map<String, Object?> configMap);

abstract interface class MigrationStore {
  /// False when the backing store could not be opened at all, as opposed to a
  /// store that opened but holds nothing.
  Future<bool> get isAvailable;

  Future<Map<String, Object?>?> getConfigMap();

  Future<int> getVersion();

  Future<Map<String, Object?>?> getClashConfigMap();

  Future<void> restore(MigrationData data);

  Future<bool> saveConfig(Config config);

  Future<void> clearClashConfig();

  Future<void> setVersion(int version);

  Future<int> getUpgradeVersion();

  Future<void> setUpgradeVersion(int version);
}

class _AppMigrationStore implements MigrationStore {
  const _AppMigrationStore();

  @override
  Future<bool> get isAvailable => preferences.isInit;

  @override
  Future<Map<String, Object?>?> getConfigMap() => preferences.getConfigMap();

  @override
  Future<int> getVersion() => preferences.getVersion();

  @override
  Future<Map<String, Object?>?> getClashConfigMap() =>
      preferences.getClashConfigMap();

  @override
  Future<void> restore(MigrationData data) {
    return database.restore(
      data.profiles,
      data.scripts,
      data.rules,
      data.disabledRules,
      data.proxyGroups,
      clashProviders: data.clashProviders,
    );
  }

  @override
  Future<bool> saveConfig(Config config) => preferences.saveConfig(config);

  @override
  Future<void> clearClashConfig() => preferences.clearClashConfig();

  @override
  Future<void> setVersion(int version) => preferences.setVersion(version);

  @override
  Future<int> getUpgradeVersion() => preferences.getUpgradeVersion();

  @override
  Future<void> setUpgradeVersion(int version) =>
      preferences.setUpgradeVersion(version);
}

class Migration {
  final MigrationStore _store;
  final MigrationTransform _migrateV0;
  final bool _isAndroid;

  Migration({
    required MigrationStore store,
    MigrationTransform? migrateV0,
    bool? isAndroid,
  }) : _store = store,
       _migrateV0 = migrateV0 ?? oldToNowTask,
       _isAndroid = isAndroid ?? system.isAndroid;

  static const currentVersion = 1;

  /// One-off setting changes for upgrades, apart from [currentVersion], which
  /// backups carry and an older app refuses when it is newer than its own.
  static const upgradeVersion = 7;

  Config _applyUpgrade(int version, Config config) => switch (version) {
    1 => _resetThemeColors(config),
    2 => _keepGlassLook(config),
    3 => _followSystemColors(config),
    4 => _turnOffSidebarBlur(config),
    5 => _migrateGhostHopAndroidDefaults(config),
    6 => _migrateGhostHopRussianSplitTunnel(config, isAndroid: _isAndroid),
    7 => _migrateGhostHopV107(config, isDesktop: !_isAndroid),
    _ => config,
  };

  Future<Config> run() async {
    final configMap = await _store.getConfigMap();
    final config = await _migrate(configMap);
    return _upgrade(config, installed: configMap != null);
  }

  Future<Config> _upgrade(Config config, {required bool installed}) async {
    final from = await _store.getUpgradeVersion();
    if (from >= upgradeVersion) {
      return config;
    }
    var upgraded = config;
    if (installed) {
      for (var version = from + 1; version <= upgradeVersion; version++) {
        upgraded = _applyUpgrade(version, upgraded);
      }
    }
    if (upgraded != config && !await _store.saveConfig(upgraded)) {
      return config;
    }
    await _store.setUpgradeVersion(upgradeVersion);
    return upgraded;
  }

  Future<Config> _migrate(Map<String, Object?>? configMap) async {
    var oldVersion = await _store.getVersion();
    Config? config;
    if (oldVersion > currentVersion) {
      throw StateError(
        'Local data version $oldVersion is newer than $currentVersion.',
      );
    }
    if (oldVersion == currentVersion) {
      if (configMap != null && _isV0(configMap)) {
        try {
          config = Config.strictFromJson(configMap);
        } catch (_) {
          oldVersion = 0;
        }
      } else {
        config = Config.realFromJson(configMap);
      }
      if (config != null) {
        final storedDavPassword = _getStoredDavPassword(configMap);
        final hasPlainTextDavPassword =
            storedDavPassword != null &&
            storedDavPassword == config.davProps?.password;
        if (hasPlainTextDavPassword && !await _store.saveConfig(config)) {
          throw StateError('Failed to obfuscate the legacy WebDAV password');
        }
        return config;
      }
    }

    MigrationData data = MigrationData(configMap: configMap);
    var shouldClearClashConfig = false;
    if (oldVersion == 0) {
      final clashConfigMap = await _store.getClashConfigMap();
      if (_isV0(configMap) && configMap != null) {
        final legacyConfigMap = Map<String, Object?>.from(configMap);
        if (clashConfigMap != null) {
          legacyConfigMap['patchClashConfig'] = clashConfigMap;
          shouldClearClashConfig = true;
        }
        data = await _migrateV0(legacyConfigMap);
      } else if (clashConfigMap != null) {
        final currentConfigMap = Map<String, Object?>.from(
          configMap ?? const {},
        );
        currentConfigMap.putIfAbsent('patchClashConfig', () => clashConfigMap);
        data = MigrationData(configMap: currentConfigMap);
        shouldClearClashConfig = true;
      }
    }

    config = Config.realFromJson(data.configMap);
    await _store.restore(data);
    if (!await _store.saveConfig(config)) {
      // An unopenable store is reported later by the corrupt-cache dialog,
      // which offers a reset; failing here would hide that path.
      if (await _store.isAvailable) {
        throw StateError('Failed to save migrated preferences');
      }
      return config;
    }
    if (shouldClearClashConfig) {
      await _store.clearClashConfig();
    }
    await _store.setVersion(currentVersion);
    return config;
  }
}

Config _resetThemeColors(Config config) => config.copyWith(
  themeProps: config.themeProps.copyWith(
    primaryColor: defaultPrimaryColor,
    primaryColors: defaultPrimaryColors,
    colorStyle: ColorStyle.vivid,
  ),
);

// The standard glass became the ultra tier when a lighter standard joined it.
Config _keepGlassLook(Config config) =>
    config.themeProps.liquidGlass == LiquidGlassMode.standard
    ? config.copyWith(
        themeProps: config.themeProps.copyWith(
          liquidGlass: LiquidGlassMode.ultra,
        ),
      )
    : config;

const _formerSystemColors = {
  0xFFAF52DE: 0xFFCB30E0,
  0xFFFF3B30: 0xFFFF383C,
  0xFFFF9500: 0xFFFF8D28,
};

// Every preset but blue moved to iOS 27's system color; one picked before moves.
Config _followSystemColors(Config config) {
  final theme = config.themeProps;
  return config.copyWith(
    themeProps: theme.copyWith(
      primaryColor:
          _formerSystemColors[theme.primaryColor] ?? theme.primaryColor,
      primaryColors: [
        ...{
          for (final color in theme.primaryColors)
            _formerSystemColors[color] ?? color,
        },
      ],
    ),
  );
}

// Releases stored sidebar blur on while its switch stayed hidden.
Config _turnOffSidebarBlur(Config config) =>
    config.copyWith(themeProps: config.themeProps.copyWith(sidebarBlur: false));

const _legacyChineseBypassDomains = {
  '*zhihu.com',
  '*zhimg.com',
  '*jd.com',
  '100ime-iat-api.xfyun.cn',
  '*360buyimg.com',
};

// Turns off Android VPN HTTP proxy announcement (VpnProps.systemProxy) while
// keeping DNS hijacking on and stripping legacy Chinese bypass domains.
Config _migrateGhostHopAndroidDefaults(Config config) {
  final cleanedBypass = [
    for (final domain in config.networkProps.bypassDomain)
      if (!_legacyChineseBypassDomains.contains(domain)) domain,
  ];
  return config.copyWith(
    vpnProps: config.vpnProps.copyWith(systemProxy: false, dnsHijacking: true),
    networkProps: config.networkProps.copyWith(bypassDomain: cleanedBypass),
  );
}

// Enables Russian per-app split tunneling by default on Android when upgrading
// from v1.0.4 (leaving any user-configured split-tunneling setup untouched).
Config _migrateGhostHopRussianSplitTunnel(
  Config config, {
  required bool isAndroid,
}) {
  if (!isAndroid) {
    return config;
  }
  final accessControl = config.vpnProps.accessControlProps;
  if (accessControl.enable || accessControl.hasPackages) {
    return config;
  }
  return config.copyWith(
    vpnProps: config.vpnProps.copyWith(
      accessControlProps: const AccessControlProps(
        enable: true,
        mode: AccessControlMode.rejectSelected,
        rejectList: defaultAndroidRussianRejectPackages,
        autoRejectRussian: true,
      ),
    ),
  );
}

// Applies v1.0.7 defaults: upstream former-host fixes, MTU 1360/9000 -> 1280,
// and GhostHop UX lock-in normalization.
Config _migrateGhostHopV107(Config config, {required bool isDesktop}) {
  var upgraded = _fixFormerDefaultHosts(config);
  final mtu = upgraded.patchClashConfig.tun.mtu;
  if (mtu == 1360 || mtu == 9000) {
    upgraded = upgraded.copyWith.patchClashConfig.tun(mtu: defaultTunMtu);
  }
  return normalizeGhostHopConfig(upgraded, isDesktop: isDesktop);
}

// Wrong former defaults, which stored lists keep as the user's own entries.
final _formerBypassDefaults = {
  '172.2*': [for (var i = 0; i < 10; i++) '172.2$i.*'],
};
const _formerFakeIpFilterDefaults = {
  'dns.msftnsci.com': ['dns.msftncsi.com'],
  'www.msftnsci.com': ['www.msftncsi.com'],
};

Config _fixFormerDefaultHosts(Config config) {
  final dns = config.patchClashConfig.dns;
  return config.copyWith(
    networkProps: config.networkProps.copyWith(
      bypassDomain: _replacing(
        config.networkProps.bypassDomain,
        _formerBypassDefaults,
      ),
    ),
    patchClashConfig: config.patchClashConfig.copyWith(
      dns: dns.copyWith(
        fakeIpFilter: _replacing(dns.fakeIpFilter, _formerFakeIpFilterDefaults),
      ),
    ),
  );
}

List<String> _replacing(List<String> hosts, Map<String, List<String>> former) {
  if (!hosts.any(former.containsKey)) {
    return hosts;
  }
  final added = <String>{};
  return [
    for (final host in hosts)
      ...switch (former[host]) {
        null => [host],
        final replacements => [
          for (final replacement in replacements)
            if (!hosts.contains(replacement) && added.add(replacement))
              replacement,
        ],
      },
  ];
}

bool _isV0(Map<String, Object?>? configMap) =>
    configMap?['proxiesStyle'] != null;

String? _getStoredDavPassword(Map<String, Object?>? configMap) {
  final dav = configMap?['davProps'] ?? configMap?['dav'];
  if (dav is! Map) {
    return null;
  }
  final password = dav['password'];
  return password is String && password.isNotEmpty ? password : null;
}

final migration = Migration(store: const _AppMigrationStore());

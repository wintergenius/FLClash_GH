import 'dart:async';
import 'dart:ui' show Brightness, Color;

import 'package:fl_clash/common/app_ports.dart';
import 'package:fl_clash/common/preferences.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/config.dart';
import 'package:fl_clash/models/core.dart';
import 'package:fl_clash/providers/action.dart';
import 'package:fl_clash/providers/actions/system_exit.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:riverpod/riverpod.dart';

import '../helpers/preferences.dart';

class TestSystemAction extends SystemAction {
  final List<String> calls = [];
  final List<bool> cleanupNeedSave = [];
  Completer<void>? closeCoreGate;
  Object? cleanupError;
  Duration watchdog = const Duration(hours: 1);

  @override
  Duration get exitWatchdogDuration => watchdog;

  @override
  Future<void> cleanupExitResources(bool needSave) async {
    calls.add('cleanup');
    cleanupNeedSave.add(needSave);
    final error = cleanupError;
    if (error != null) {
      Error.throwWithStackTrace(error, StackTrace.current);
    }
  }

  @override
  Future<void> closeWindow() async => calls.add('window');

  @override
  Future<void> closeCore() async {
    calls.add('core');
    final gate = closeCoreGate;
    if (gate != null) {
      await gate.future;
    }
  }

  @override
  Future<void> exitApplication() async => calls.add('exit');
}

class _PersistenceSystemAction extends SystemAction {
  Future<void> persist() => savePreferences();
}

class _RussianSyncSystemAction extends SystemAction {
  List<String> detected = const [];
  int saveCalls = 0;

  @override
  Future<List<String>> getRussianPackageNames() async => detected;

  @override
  Future<void> savePreferences() async {
    saveCalls++;
  }
}

class _GeometryWindowPort implements WindowPort {
  final WindowProps geometry;
  final Error? error;

  _GeometryWindowPort(this.geometry, {this.error});

  @override
  Future<WindowProps?> captureNormalGeometry(WindowProps current) async {
    final failure = error;
    if (failure != null) {
      throw failure;
    }
    return geometry;
  }

  @override
  Future<double?> setBlur({
    required bool enabled,
    required Brightness brightness,
    required Color tint,
  }) async => null;

  @override
  Future<void> close() async {}

  @override
  void forceExit() {}

  @override
  Future<void> hide() async {}

  @override
  Future<void> toggle() async {}

  @override
  Future<void> show() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('coalesces repeated exit requests and runs cleanup once', () async {
    final closeCoreCompleter = Completer<void>();
    final calls = <String>[];
    final coordinator = SystemExitCoordinator(
      watchdogDuration: const Duration(hours: 1),
      closeWindow: () async => calls.add('window'),
      closeCore: () async {
        calls.add('core');
        await closeCoreCompleter.future;
      },
      exitApplication: () async => calls.add('exit'),
    );

    final first = coordinator.exit(cleanup: () async => calls.add('cleanup'));
    final second = coordinator.exit(
      cleanup: () async => calls.add('unexpected cleanup'),
    );
    await Future<void>.delayed(Duration.zero);

    expect(identical(first, second), isTrue);
    expect(calls, ['cleanup', 'window', 'core']);

    closeCoreCompleter.complete();
    await Future.wait([first, second]);

    expect(calls, ['cleanup', 'window', 'core', 'exit']);
  });

  test('watchdog and normal completion share one application exit', () async {
    final closeCoreCompleter = Completer<void>();
    var exitCount = 0;
    final coordinator = SystemExitCoordinator(
      watchdogDuration: const Duration(milliseconds: 1),
      closeWindow: () async {},
      closeCore: () => closeCoreCompleter.future,
      exitApplication: () async => exitCount++,
    );

    final operation = coordinator.exit(cleanup: () async {});
    await Future<void>.delayed(const Duration(milliseconds: 10));

    expect(exitCount, 1);
    closeCoreCompleter.complete();
    await operation;
    expect(exitCount, 1);
  });

  test('cleanup failure does not skip window or Core shutdown', () async {
    final calls = <String>[];
    final coordinator = SystemExitCoordinator(
      watchdogDuration: const Duration(hours: 1),
      closeWindow: () async => calls.add('window'),
      closeCore: () async => calls.add('core'),
      exitApplication: () async => calls.add('exit'),
    );

    await expectLater(
      coordinator.exit(
        cleanup: () async {
          calls.add('cleanup');
          throw StateError('cleanup failed');
        },
      ),
      throwsStateError,
    );

    expect(calls, ['cleanup', 'window', 'core', 'exit']);
  });

  group('SystemAction exit orchestration', () {
    late TestSystemAction action;
    late ProviderContainer container;

    setUp(() {
      action = TestSystemAction();
      container = ProviderContainer(
        overrides: [systemActionProvider.overrideWith(() => action)],
      );
      globalState.container = container;
      container.read(systemActionProvider.notifier);
    });

    tearDown(() {
      final gate = action.closeCoreGate;
      if (gate != null && !gate.isCompleted) {
        gate.complete();
      }
      container.dispose();
    });

    SystemAction notifier() => container.read(systemActionProvider.notifier);

    test('runs cleanup, window, Core and application exit in order', () async {
      await notifier().handleExit();

      expect(action.calls, ['cleanup', 'window', 'core', 'exit']);
      expect(action.cleanupNeedSave, [true]);
    });

    test('forwards an explicit save opt-out to resource cleanup', () async {
      await notifier().handleExit(false);

      expect(action.cleanupNeedSave, [false]);
    });

    test('concurrent exit requests share one shutdown', () async {
      action.closeCoreGate = Completer<void>();

      final first = notifier().handleExit();
      final second = notifier().handleExit(true);
      await Future<void>.delayed(Duration.zero);

      expect(action.calls, ['cleanup', 'window', 'core']);

      action.closeCoreGate!.complete();
      await Future.wait([first, second]);

      expect(action.calls, ['cleanup', 'window', 'core', 'exit']);
      expect(action.cleanupNeedSave, [true]);
    });

    test('a later exit request never restarts a finished shutdown', () async {
      await notifier().handleExit();
      await notifier().handleExit();

      expect(action.calls, ['cleanup', 'window', 'core', 'exit']);
    });

    test(
      'the watchdog exits the application when Core shutdown hangs',
      () async {
        action.watchdog = const Duration(milliseconds: 1);
        action.closeCoreGate = Completer<void>();

        final operation = notifier().handleExit();
        await Future<void>.delayed(const Duration(milliseconds: 20));

        expect(action.calls, ['cleanup', 'window', 'core', 'exit']);

        action.closeCoreGate!.complete();
        await operation;

        expect(
          action.calls.where((call) => call == 'exit').length,
          1,
          reason: 'the watchdog and normal completion share one exit',
        );
      },
    );

    test('a cleanup failure still closes the window, Core and app', () async {
      action.cleanupError = StateError('cleanup failed');

      await expectLater(notifier().handleExit(), throwsStateError);

      expect(action.calls, ['cleanup', 'window', 'core', 'exit']);
    });
  });

  test(
    'saving preferences captures the latest normal window geometry',
    () async {
      await mockPreferences();
      const geometry = WindowProps(width: 1180, height: 760, left: 72, top: 48);
      windowPort = _GeometryWindowPort(geometry);
      final action = _PersistenceSystemAction();
      final container = ProviderContainer(
        overrides: [systemActionProvider.overrideWith(() => action)],
      );
      globalState.container = container;
      addTearDown(() {
        windowPort = null;
        container.dispose();
      });

      container.read(systemActionProvider.notifier);
      await action.persist();

      expect(container.read(windowSettingProvider), geometry);
      expect((await preferences.getConfig())?.windowProps, geometry);
    },
  );

  test(
    'a geometry failure does not prevent saving the current config',
    () async {
      await mockPreferences();
      const current = WindowProps(width: 900, height: 640, left: 24, top: 16);
      windowPort = _GeometryWindowPort(
        const WindowProps(),
        error: StateError('window unavailable'),
      );
      final action = _PersistenceSystemAction();
      final container = ProviderContainer(
        overrides: [
          windowSettingProvider.overrideWithBuild((_, _) => current),
          systemActionProvider.overrideWith(() => action),
        ],
      );
      globalState.container = container;
      addTearDown(() {
        windowPort = null;
        container.dispose();
      });

      container.read(systemActionProvider.notifier);
      await action.persist();

      expect((await preferences.getConfig())?.windowProps, current);
    },
  );

  group('SystemAction setting toggles', () {
    late ProviderContainer container;

    setUp(() {
      container = ProviderContainer();
      globalState.container = container;
    });

    tearDown(() => container.dispose());

    test('updateTun is a no-op', () {
      final before = container.read(patchClashConfigProvider).tun.enable;

      container.read(systemActionProvider.notifier).updateTun();

      expect(container.read(patchClashConfigProvider).tun.enable, before);
    });

    test('updateSystemProxy is a no-op', () {
      final before = container.read(networkSettingProvider).systemProxy;

      container.read(systemActionProvider.notifier).updateSystemProxy();

      expect(container.read(networkSettingProvider).systemProxy, before);
    });

    test('updateAutoLaunch flips the auto launch flag', () {
      final before = container.read(appSettingProvider).autoLaunch;

      container.read(systemActionProvider.notifier).updateAutoLaunch();

      expect(container.read(appSettingProvider).autoLaunch, !before);
    });
  });

  group('SystemAction.syncAutoRejectedRussianPackages', () {
    VpnOptions runningOptionsWith(AccessControlProps access) => VpnOptions(
      enable: true,
      port: 0,
      ipv6: false,
      dnsHijacking: true,
      accessControlProps: access,
      allowBypass: false,
      systemProxy: false,
      bypassDomain: const [],
      stack: 'gvisor',
    );

    test(
      'reconcileRunning: false (default) updates vpnSettingProvider ONLY and leaves runningVpnOptionsProvider untouched (RT3 P1-1)',
      () async {
        final action = _RussianSyncSystemAction()
          ..detected = const ['ru.newbank.app', 'ru.excluded.app'];
        final container = ProviderContainer(
          overrides: [
            androidPlatformProvider.overrideWithValue(true),
            systemActionProvider.overrideWith(() => action),
          ],
        );
        addTearDown(container.dispose);
        globalState.container = container;

        const runningAccess = AccessControlProps(
          enable: true,
          mode: AccessControlMode.rejectSelected,
          rejectList: ['ru.sberbankmobile'],
          autoRejectRussian: true,
          autoRejectExcludedList: ['ru.excluded.app'],
        );
        container.read(runningVpnOptionsProvider.notifier).value =
            runningOptionsWith(runningAccess);
        container.read(vpnSettingProvider.notifier).value = const VpnProps(
          accessControlProps: runningAccess,
        );

        await container
            .read(systemActionProvider.notifier)
            .syncAutoRejectedRussianPackages();

        expect(
          container.read(vpnSettingProvider).accessControlProps.rejectList,
          const ['ru.newbank.app', 'ru.sberbankmobile'],
        );
        // Must NOT advance runningVpnOptionsProvider when VpnService.refresh() has not run
        // (e.g. MIUI GET_INSTALLED_APPS Authorize or ACTION_PACKAGE_REPLACED).
        expect(
          container
              .read(runningVpnOptionsProvider)
              ?.accessControlProps
              .rejectList,
          const ['ru.sberbankmobile'],
        );
        expect(action.saveCalls, 1);
      },
    );

    test(
      'reconcileRunning: true advances runningVpnOptionsProvider even after vpnSettingProvider already absorbed the package (cooldown catch-up, RT3 P1-1)',
      () async {
        final action = _RussianSyncSystemAction()
          ..detected = const ['ru.sberbankmobile', 'ru.bank2.app', 'ru.excl'];
        final container = ProviderContainer(
          overrides: [
            androidPlatformProvider.overrideWithValue(true),
            systemActionProvider.overrideWith(() => action),
          ],
        );
        addTearDown(container.dispose);
        globalState.container = container;

        const runningAccess = AccessControlProps(
          enable: true,
          mode: AccessControlMode.rejectSelected,
          rejectList: ['ru.sberbankmobile'],
          autoRejectRussian: true,
          autoRejectExcludedList: ['ru.excl'],
        );
        container.read(runningVpnOptionsProvider.notifier).value =
            runningOptionsWith(runningAccess);
        container.read(vpnSettingProvider.notifier).value = const VpnProps(
          accessControlProps: runningAccess,
        );

        // Step 1: _reloadPackages() (2s) runs before PackageWatchModule cooldown expires (8s).
        await container
            .read(systemActionProvider.notifier)
            .syncAutoRejectedRussianPackages();
        expect(
          container.read(vpnSettingProvider).accessControlProps.rejectList,
          const ['ru.bank2.app', 'ru.sberbankmobile'],
        );
        expect(
          container
              .read(runningVpnOptionsProvider)
              ?.accessControlProps
              .rejectList,
          const ['ru.sberbankmobile'],
        );
        expect(action.saveCalls, 1);

        // Step 2: onVpnRefreshed() fires at t=9.5s with reconcileRunning: true.
        // additions for vpnSettingProvider is empty, yet runningVpnOptionsProvider
        // MUST still reconcile `ru.bank2.app` (respecting running autoRejectExcludedList)
        // without redundantly saving preferences.
        await container
            .read(systemActionProvider.notifier)
            .syncAutoRejectedRussianPackages(reconcileRunning: true);
        expect(
          container
              .read(runningVpnOptionsProvider)
              ?.accessControlProps
              .rejectList,
          const ['ru.bank2.app', 'ru.sberbankmobile'],
        );
        expect(action.saveCalls, 1);
      },
    );

    test(
      'reconcileRunning: true merges detected RU apps without masking manual additions, manual removals, or running exclusions (RT3 P1-1)',
      () async {
        final action = _RussianSyncSystemAction()
          ..detected = const [
            'ru.sberbankmobile',
            'ru.newbank.app',
            'ru.excluded.app',
            'ru.manually_removed.app',
          ];
        final container = ProviderContainer(
          overrides: [
            androidPlatformProvider.overrideWithValue(true),
            systemActionProvider.overrideWith(() => action),
          ],
        );
        addTearDown(container.dispose);
        globalState.container = container;

        // Running VPN has `ru.sberbankmobile` and `ru.manually_removed.app`, plus
        // `ru.excluded.app` in autoRejectExcludedList.
        // User manually staged `com.custom.bank` AND unchecked `ru.manually_removed.app`
        // (adding it to latest.autoRejectExcludedList) without restarting VPN.
        const runningAccess = AccessControlProps(
          enable: true,
          mode: AccessControlMode.rejectSelected,
          rejectList: ['ru.manually_removed.app', 'ru.sberbankmobile'],
          autoRejectRussian: true,
          autoRejectExcludedList: ['ru.excluded.app'],
        );
        container.read(runningVpnOptionsProvider.notifier).value =
            runningOptionsWith(runningAccess);
        container.read(vpnSettingProvider.notifier).value = VpnProps(
          accessControlProps: runningAccess.copyWith(
            rejectList: const ['com.custom.bank', 'ru.sberbankmobile'],
            autoRejectExcludedList: const [
              'ru.excluded.app',
              'ru.manually_removed.app',
            ],
          ),
        );

        await container
            .read(systemActionProvider.notifier)
            .syncAutoRejectedRussianPackages(reconcileRunning: true);

        expect(
          container.read(vpnSettingProvider).accessControlProps.rejectList,
          const ['com.custom.bank', 'ru.newbank.app', 'ru.sberbankmobile'],
        );
        // Running options gained `ru.newbank.app` (already disallowed by Kotlin),
        // kept `ru.manually_removed.app` (still disallowed in live tun0),
        // respected `ru.excluded.app`, and did NOT absorb `com.custom.bank`.
        expect(
          container
              .read(runningVpnOptionsProvider)
              ?.accessControlProps
              .rejectList,
          const [
            'ru.manually_removed.app',
            'ru.newbank.app',
            'ru.sberbankmobile',
          ],
        );
        expect(action.saveCalls, 1);
      },
    );

    test('is a no-op off Android', () async {
      final action = _RussianSyncSystemAction()
        ..detected = const ['ru.newbank.app'];
      final container = ProviderContainer(
        overrides: [
          androidPlatformProvider.overrideWithValue(false),
          systemActionProvider.overrideWith(() => action),
        ],
      );
      addTearDown(container.dispose);
      globalState.container = container;
      container.read(vpnSettingProvider.notifier).value = const VpnProps(
        accessControlProps: AccessControlProps(
          enable: true,
          mode: AccessControlMode.rejectSelected,
          rejectList: ['ru.sberbankmobile'],
          autoRejectRussian: true,
        ),
      );

      await container
          .read(systemActionProvider.notifier)
          .syncAutoRejectedRussianPackages();

      expect(
        container.read(vpnSettingProvider).accessControlProps.rejectList,
        const ['ru.sberbankmobile'],
      );
      expect(action.saveCalls, 0);
    });
  });
}

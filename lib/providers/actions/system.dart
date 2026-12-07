part of '../action.dart';

@Riverpod(keepAlive: true)
class SystemAction extends _$SystemAction {
  CoreController get _core => ref.read(coreHandlerProvider);

  SystemExitCoordinator? _exitCoordinator;

  @override
  void build() {}

  Future<List<Package>> getPackages() async {
    final packages = await app?.getPackages() ?? [];
    if (!listEquals(packages, ref.read(packagesProvider))) {
      ref.read(packagesProvider.notifier).value = packages;
    }
    return ref.read(packagesProvider);
  }

  Future<List<String>> getChinaPackageNames() async {
    return await app?.getChinaPackageNames() ?? [];
  }

  Future<List<String>> getRussianPackageNames() async {
    return await app?.getRussianPackageNames() ?? [];
  }

  Future<void> syncAutoRejectedRussianPackages({
    bool reconcileRunning = false,
  }) async {
    if (!ref.read(androidPlatformProvider)) {
      return;
    }
    final accessControl = ref.read(vpnSettingProvider).accessControlProps;
    final initialRunning = reconcileRunning
        ? ref.read(runningVpnOptionsProvider)
        : null;
    final wantSettingsSync =
        accessControl.enable &&
        accessControl.mode == AccessControlMode.rejectSelected &&
        accessControl.autoRejectRussian;
    final wantRunningSync =
        initialRunning != null &&
        initialRunning.enable &&
        initialRunning.accessControlProps.enable &&
        initialRunning.accessControlProps.mode ==
            AccessControlMode.rejectSelected &&
        initialRunning.accessControlProps.autoRejectRussian;
    if (!wantSettingsSync && !wantRunningSync) {
      return;
    }
    final detected = await getRussianPackageNames();
    if (!ref.mounted || detected.isEmpty) {
      return;
    }
    final latest = ref.read(vpnSettingProvider).accessControlProps;
    final canUpdateSettings =
        latest.enable &&
        latest.mode == AccessControlMode.rejectSelected &&
        latest.autoRejectRussian;
    final additions = canUpdateSettings
        ? () {
            final existing = latest.rejectList.toSet();
            final excluded = latest.autoRejectExcludedList.toSet();
            return [
              for (final pkg in detected)
                if (!existing.contains(pkg) && !excluded.contains(pkg)) pkg,
            ];
          }()
        : const <String>[];

    final running = reconcileRunning
        ? ref.read(runningVpnOptionsProvider)
        : null;
    final canUpdateRunning =
        running != null &&
        running.enable &&
        running.accessControlProps.enable &&
        running.accessControlProps.mode == AccessControlMode.rejectSelected &&
        running.accessControlProps.autoRejectRussian;
    final runningAdditions = canUpdateRunning
        ? () {
            final runningReject = running.accessControlProps.rejectList.toSet();
            final runningExcluded = running
                .accessControlProps
                .autoRejectExcludedList
                .toSet();
            return [
              for (final pkg in detected)
                if (!runningReject.contains(pkg) &&
                    !runningExcluded.contains(pkg))
                  pkg,
            ];
          }()
        : const <String>[];

    if (additions.isEmpty && runningAdditions.isEmpty) {
      return;
    }
    if (runningAdditions.isNotEmpty) {
      final runningMerged = {
        ...running!.accessControlProps.rejectList,
        ...runningAdditions,
      }.toList()..sort();
      ref.read(runningVpnOptionsProvider.notifier).value = running.copyWith(
        accessControlProps: running.accessControlProps.copyWith(
          rejectList: runningMerged,
        ),
      );
    }
    if (additions.isNotEmpty) {
      final merged = {...latest.rejectList, ...additions}.toList()..sort();
      ref
          .read(vpnSettingProvider.notifier)
          .update(
            (state) => state.copyWith(
              accessControlProps: latest.copyWith(rejectList: merged),
            ),
          );
      await _savePreferencesSafely();
    }
  }

  Future<bool> isInstalledAppsPermissionGranted() async {
    return await app?.isInstalledAppsPermissionGranted() ?? true;
  }

  Future<bool> requestInstalledAppsPermission() async {
    return await app?.requestInstalledAppsPermission() ?? false;
  }

  Future<void> handleExit([bool needSave = true]) {
    final coordinator = _exitCoordinator ??= SystemExitCoordinator(
      watchdogDuration: exitWatchdogDuration,
      closeWindow: closeWindow,
      closeCore: closeCore,
      exitApplication: exitApplication,
    );
    return coordinator.exit(cleanup: () => cleanupExitResources(needSave));
  }

  @protected
  Duration get exitWatchdogDuration => const Duration(seconds: 3);

  @protected
  Future<void> cleanupExitResources(bool needSave) async {
    final saveOperation = needSave ? _savePreferencesSafely() : null;
    final tray = trayPort;
    if (tray != null) {
      await tray.shutdown().onError<Object>((error, stackTrace) {
        commonPrint.log(
          'Tray shutdown failed: ${compactError(error)}',
          logLevel: LogLevel.error,
        );
      });
    }
    await Future.wait([
      ?saveOperation,
      bootGuard.markClosed(),
      ?systemProxyQueue?.close(),
    ]);
  }

  Future<void> _savePreferencesSafely() async {
    try {
      await savePreferences();
    } catch (error) {
      commonPrint.log(
        'Preferences save failed: ${compactError(error)}',
        logLevel: LogLevel.error,
      );
    }
  }

  @protected
  Future<void> savePreferences() async {
    final port = windowPort;
    if (port != null) {
      try {
        final current = ref.read(windowSettingProvider);
        final geometry = await port.captureNormalGeometry(current);
        if (geometry != null) {
          ref.read(windowSettingProvider.notifier).value = geometry;
        }
      } catch (error) {
        commonPrint.log(
          'Window geometry capture failed: ${compactError(error)}',
          logLevel: LogLevel.warning,
        );
      }
    }
    await preferences.saveConfig(ref.read(configProvider));
  }

  @protected
  Future<void> closeWindow() async {
    await windowPort?.close();
  }

  @protected
  Future<void> closeCore() async {
    await _core.close();
    commonPrint.log('exit');
  }

  @protected
  Future<void> exitApplication() async {
    await system.exit();
    windowPort?.forceExit();
  }

  Future<void> handleClose([bool exit = true]) async {
    if (ref.read(appSettingProvider).minimizeOnExit || !exit) {
      if (system.isDesktop) {
        await _savePreferencesSafely();
      }
      await system.back();
      await windowPort?.hide();
    } else {
      await handleExit();
    }
  }

  Future<void> updateVisible() async {
    await windowPort?.toggle();
  }

  void updateTun() {
    // TUN is always enabled on desktop and managed via VpnService on Android.
  }

  void updateSystemProxy() {
    // System proxy is always disabled in FlClash GH.
  }

  Future<void> copyProxyEnv() async {
    final port = ref.read(
      patchClashConfigProvider.select((state) => state.mixedPort),
    );
    await Clipboard.setData(
      ClipboardData(text: proxyEnvCommand(port, isWindows: system.isWindows)),
    );
  }

  void updateAutoLaunch() {
    ref
        .read(appSettingProvider.notifier)
        .update((state) => state.copyWith(autoLaunch: !state.autoLaunch));
  }

  /// Logs a tray the platform refuses rather than throwing, as the first
  /// show at startup has no caller to report to.
  Future<void> updateTray() async {
    try {
      await trayPort?.update(
        trayState: ref.read(trayStateProvider),
        traffic: ref.read(
          trafficsProvider.select(
            (state) => state.list.safeLast(const Traffic()),
          ),
        ),
        read: globalState.container.read,
      );
    } catch (error) {
      commonPrint.log(
        'Tray operation failed: ${compactError(error)}',
        logLevel: LogLevel.error,
      );
    }
  }

  Future<void> updateLocalIp() async {
    ref.read(localIpProvider.notifier).value = null;
    await Future.delayed(commonDuration);
    ref.read(localIpProvider.notifier).value = await getLocalIpAddress();
  }
}

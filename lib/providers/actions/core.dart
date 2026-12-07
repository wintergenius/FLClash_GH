part of '../action.dart';

@Riverpod(keepAlive: true)
class CoreAction extends _$CoreAction {
  CoreController get _core => ref.read(coreHandlerProvider);

  int _requestedRestartRevision = 0;
  int _requestedRelaunchRevision = 0;
  Future<bool>? _restartOperation;

  @override
  void build() {}

  Future<void> initCore() async {
    final isInit = await _core.isInit;

    final version = ref.read(versionProvider);
    if (!isInit) {
      await _core.init(version);
    } else {
      await ref.read(proxiesActionProvider.notifier).updateGroups();
      await ref.read(providersProvider.notifier).syncProviders();
    }
  }

  Future<void> startCore() async {
    ref.read(coreStatusProvider.notifier).value = CoreStatus.connecting;
    try {
      final result = await startLifecycle();
      await _applyLifecycleResult(result);
    } catch (error) {
      _markStopped(error);
      dialogs.showBanner(
        ref.read(coreStopReasonProvider) ?? '',
        level: BannerLevel.error,
      );
    }
  }

  void _markStopped(Object error) {
    ref.read(coreProcessOwnerProvider.notifier).value = null;
    ref.read(coreStatusProvider.notifier).value = CoreStatus.disconnected;
    final reason = userFacingErrorMessage(error, currentAppLocalizations);
    ref.read(coreStopReasonProvider.notifier).value = reason.isEmpty
        ? null
        : reason;
  }

  @protected
  Future<CoreLifecycleResult> startLifecycle() {
    return _core.start();
  }

  @protected
  Future<CoreLifecycleResult> restartLifecycle() {
    return _core.restart();
  }

  // Nothing in lib/ calls CoreController.stop(); only close() (app exit)
  // supersedes a start/restart. statusFirst lets onCrash catch a crash
  // during initCore itself (it early-returns unless status is connected).
  Future<bool> _applyLifecycleResult(
    CoreLifecycleResult result, {
    bool statusFirst = false,
  }) async {
    if (result.outcome == CoreLifecycleOutcome.superseded) {
      return false;
    }
    final owner = result.session?.owner;
    ref.read(coreProcessOwnerProvider.notifier).value = owner;
    if (owner == CoreProcessOwner.direct) {
      ref
          .read(setupActionProvider.notifier)
          ._forgetUnelevatedDirectAuthorization();
    }
    if (statusFirst) {
      ref.read(coreStatusProvider.notifier).value = CoreStatus.connected;
      await initCore();
    } else {
      await initCore();
      ref.read(coreStatusProvider.notifier).value = CoreStatus.connected;
    }
    if (rsFeature && ref.read(patchClashConfigProvider).mitm.enable) {
      unawaited(ref.read(mitmTrustStateProvider.notifier).refresh());
    }
    return true;
  }

  Future<void> closeConnection(String id) async {
    await _core.closeConnection(id);
  }

  Future<void> closeConnections() async {
    await _core.closeConnections();
  }

  Future<void> reportNetworkChange() async {
    if (ref.read(coreStatusProvider) != CoreStatus.connected) {
      return;
    }
    try {
      await _core.reportNetworkChange();
    } catch (error) {
      commonPrint.log(
        'reportNetworkChange error: $error',
        logLevel: coreFailureLogLevel(error),
      );
    }
  }

  Future<void> forceGc() async {
    await _core.forceGc();
  }

  Future<void> crash() async {
    await _core.crash();
  }

  Future<bool> restartCore({bool forceRelaunch = false}) {
    _requestedRestartRevision++;
    if (forceRelaunch) {
      _requestedRelaunchRevision = _requestedRestartRevision;
    }
    final activeOperation = _restartOperation;
    if (activeOperation != null) {
      return activeOperation;
    }

    final operation = _runRestartWorker();
    _restartOperation = operation;
    return operation;
  }

  Future<bool> _runRestartWorker() async {
    final setup = ref.read(setupActionProvider.notifier);
    var authorizedNow = false;
    try {
      var appliedRevision = 0;
      var launchedRelaunchRevision = 0;
      var launchCount = 0;
      var crashRelaunches = 0;
      var promotionRelaunches = 0;
      const maxLaunches = 3;
      const maxCrashRelaunches = 1;
      const maxPromotionRelaunches = 1;
      var applied = true;

      while (true) {
        final relaunchRequested =
            _requestedRelaunchRevision > launchedRelaunchRevision;
        final canPromotionRelaunch =
            relaunchRequested &&
            promotionRelaunches < maxPromotionRelaunches &&
            launchCount < maxLaunches;
        final crashedDuringRestart =
            launchCount > 0 &&
            (ref.read(coreStatusProvider) != CoreStatus.connected ||
                (setup.requiresHelperForTun &&
                    ref.read(coreProcessOwnerProvider) == null));
        final canCrashRelaunch =
            crashedDuringRestart &&
            crashRelaunches < maxCrashRelaunches &&
            launchCount < maxLaunches;
        final needsLaunch =
            launchCount == 0 || canPromotionRelaunch || canCrashRelaunch;

        if (needsLaunch) {
          if (launchCount > 0) {
            if (canPromotionRelaunch) {
              promotionRelaunches++;
            } else {
              crashRelaunches++;
            }
          }
          launchCount++;
          ref.read(coreStatusProvider.notifier).value = CoreStatus.connecting;
          authorizedNow = await setup._authorizeTunBeforeRestart();
          launchedRelaunchRevision = _requestedRelaunchRevision;
          final result = await restartLifecycle();
          if (!await _applyLifecycleResult(result, statusFirst: true)) {
            return false;
          }
        }

        // Honor any forceRelaunch queued during restartLifecycle/initCore on
        // ALL platforms (including macOS/non-systemd Linux where
        // requiresHelperForTun == false and isRunningUnderHelper == true).
        if (_requestedRelaunchRevision > launchedRelaunchRevision &&
            promotionRelaunches < maxPromotionRelaunches &&
            launchCount < maxLaunches) {
          continue;
        }

        // Mid-initCore crash: CoreStatus left connected or Helper owner was
        // cleared by onCoreLost. Retry within crashRelaunches budget; if
        // exhausted, return false WITHOUT calling _abortResumeIfUnelevatedDirect
        // so _resumeOnRestart is preserved and no spurious tunAuthorizationFailed
        // banner or dead-Core applyProfile is triggered.
        final crashedAfterApply =
            ref.read(coreStatusProvider) != CoreStatus.connected ||
            (setup.requiresHelperForTun &&
                ref.read(coreProcessOwnerProvider) == null);
        if (crashedAfterApply) {
          if (crashRelaunches < maxCrashRelaunches &&
              launchCount < maxLaunches) {
            continue;
          }
          return false;
        }

        if (!setup.isRunningUnderHelper &&
            await setup._abortResumeIfUnelevatedDirect()) {
          return false;
        }

        final revision = _requestedRestartRevision;
        if (setup.wantsRunning) {
          if (!setup.isRunningUnderHelper &&
              await setup._abortResumeIfUnelevatedDirect()) {
            return false;
          }
          applied = await setup.setRunning(
            true,
            initialize: true,
            allowCoreRestart: false,
          );
        } else {
          applied = await setup.applyProfile(force: true);
        }
        appliedRevision = revision;

        final hasPendingPromotion =
            _requestedRelaunchRevision > launchedRelaunchRevision &&
            promotionRelaunches < maxPromotionRelaunches &&
            launchCount < maxLaunches;
        if (appliedRevision < _requestedRestartRevision ||
            hasPendingPromotion) {
          continue;
        }
        break;
      }
      return applied;
    } catch (error) {
      if (authorizedNow) {
        setup._forgetTunAuthorization();
      }
      _markStopped(error);
      rethrow;
    } finally {
      _restartOperation = null;
    }
  }
}

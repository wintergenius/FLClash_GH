import 'dart:async';

import 'package:fl_clash/common/app_localizations.dart';
import 'package:fl_clash/core/controller.dart';
import 'package:fl_clash/core/desktop/model.dart';
import 'package:fl_clash/core/interface.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/action.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/core.dart';
import 'package:fl_clash/providers/database.dart';
import 'package:fl_clash/providers/state.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:riverpod/riverpod.dart';

import '../helpers/test_profiles.dart';

class _MockCoreHandlerInterface extends Mock implements CoreHandlerInterface {}

void main() {
  setUpAll(() {
    registerFallbackValue(
      const UpdateParams(
        tun: Tun(),
        mixedPort: 7890,
        allowLan: false,
        findProcessMode: FindProcessMode.strict,
        mode: Mode.rule,
        logLevel: LogLevel.info,
        ipv6: false,
        tcpConcurrent: false,
        externalController: ExternalControllerStatus.close,
        unifiedDelay: false,
        options: CoreOptions(testUrl: ''),
      ),
    );
  });

  group('ProfilesAction', () {
    test('keeps edited profile data when remote update fails', () async {
      final original = Profile.normal(label: 'old label', url: 'bad-url');
      final edited = original.copyWith(
        label: 'new label',
        url: 'still-bad-url',
      );
      final container = ProviderContainer(
        overrides: [
          currentProfileIdProvider.overrideWithBuild((_, _) => null),
          profilesProvider.overrideWith(() => TestProfiles([original])),
        ],
      );
      addTearDown(container.dispose);

      expect(
        container.read(profilesProvider).getProfile(original.id),
        original,
      );

      await expectLater(
        container.read(profilesActionProvider.notifier).updateProfile(edited),
        throwsA(anything),
      );

      final profile = container.read(profilesProvider).getProfile(original.id);
      expect(profile?.label, edited.label);
      expect(profile?.url, edited.url);
    });

    test('updates selection and inserts the first profile', () {
      final first = Profile.normal(label: 'First');
      final second = Profile.normal(label: 'Second');
      final container = ProviderContainer(
        overrides: [
          currentProfileIdProvider.overrideWithBuild((_, _) => first.id),
          profilesProvider.overrideWith(() => TestProfiles([first])),
        ],
      );
      addTearDown(container.dispose);
      final action = container.read(profilesActionProvider.notifier);

      action.updateCurrentSelectedMap('Group', 'Proxy');
      final updatedFirst = container.read(profilesProvider).single;
      expect(updatedFirst.selectedMap['Group'], 'Proxy');

      action.updateCurrentSelectedMap('Group', 'Proxy');
      expect(container.read(profilesProvider), hasLength(1));

      container.read(currentProfileIdProvider.notifier).value = null;
      action.putProfile(second);
      expect(container.read(currentProfileIdProvider), second.id);
      expect(container.read(profilesProvider), [updatedFirst, second]);
    });

    test(
      'skips profile updates that are disabled, fresh, or file-based',
      () async {
        final profiles = [
          Profile.normal(label: 'Disabled').copyWith(autoUpdate: false),
          Profile.normal(label: 'Fresh').copyWith(
            autoUpdate: true,
            lastUpdateDate: DateTime.now().add(const Duration(days: 1)),
          ),
          Profile.normal(label: 'File').copyWith(
            autoUpdate: true,
            lastUpdateDate: DateTime.now().subtract(const Duration(days: 1)),
          ),
        ];
        final container = ProviderContainer(
          overrides: [
            currentProfileIdProvider.overrideWithBuild((_, _) => null),
            profilesProvider.overrideWith(() => TestProfiles(profiles)),
          ],
        );
        addTearDown(container.dispose);
        final action = container.read(profilesActionProvider.notifier);

        await action.autoUpdateProfiles();
        await action.updateProfiles();

        expect(container.read(profilesProvider), profiles);
      },
    );
  });

  group('ScriptsAction', () {
    ProviderContainer scriptsContainer(
      Profile profile,
      _ApplyRecordingSetupAction setupAction,
    ) {
      final container = ProviderContainer(
        overrides: [
          currentProfileIdProvider.overrideWithBuild((_, _) => profile.id),
          profilesProvider.overrideWith(() => TestProfiles([profile])),
          scriptsProvider.overrideWith(_MemoryScripts.new),
          setupActionProvider.overrideWith(() => setupAction),
        ],
      );
      addTearDown(container.dispose);
      container.listen(scriptsProvider, (_, _) {});
      return container;
    }

    Script script(int id, {String? url}) => Script(
      id: id,
      label: 'Script $id',
      lastUpdateTime: DateTime(2026),
      url: url,
    );

    test('putScript re-applies only a current profile running that script', () {
      final profile = Profile.normal().copyWith(scriptId: 1);
      final setupAction = _ApplyRecordingSetupAction();
      final container = scriptsContainer(profile, setupAction);
      final action = container.read(scriptsActionProvider.notifier);

      action.putScript(script(2));
      expect(setupAction.applyCount, 0);

      action.putScript(script(1));
      expect(setupAction.applyCount, 1);
      expect(container.read(scriptsProvider).value?.map((item) => item.id), [
        2,
        1,
      ]);

      container
          .read(profilesProvider.notifier)
          .put(profile.copyWith(scriptId: null));
      action.putScript(script(1));
      expect(setupAction.applyCount, 1);
    });

    test('deleteScript takes the script off every profile running it', () {
      final current = Profile.normal(label: 'current').copyWith(scriptId: 1);
      final other = Profile.normal(label: 'other').copyWith(scriptId: 1);
      final unrelated = Profile.normal(
        label: 'unrelated',
      ).copyWith(scriptId: 2);
      final setupAction = _ApplyRecordingSetupAction();
      final container = scriptsContainer(current, setupAction);
      container.read(profilesProvider.notifier).put(other);
      container.read(profilesProvider.notifier).put(unrelated);
      final action = container.read(scriptsActionProvider.notifier);
      action.putScript(script(1));
      action.putScript(script(2));
      final appliesBefore = setupAction.applyCount;

      action.deleteScript(1);

      expect(container.read(scriptsProvider).value?.map((item) => item.id), [
        2,
      ]);
      expect(
        {
          for (final profile in container.read(profilesProvider))
            profile.label: profile.scriptId,
        },
        {'current': null, 'other': null, 'unrelated': 2},
      );
      expect(setupAction.applyCount, appliesBefore + 1);

      action.deleteScript(2);
      expect(setupAction.applyCount, appliesBefore + 1);
    });

    test(
      'updateScript releases the updating key when the download fails',
      () async {
        final profile = Profile.normal().copyWith(scriptId: 1);
        final setupAction = _ApplyRecordingSetupAction();
        final container = scriptsContainer(profile, setupAction);
        final remote = script(1, url: 'bad-url');

        await expectLater(
          container.read(scriptsActionProvider.notifier).updateScript(remote),
          throwsA(anything),
        );

        expect(container.read(isUpdatingProvider(remote.updatingKey)), isFalse);
        expect(container.read(scriptsProvider).value, isEmpty);
        expect(setupAction.applyCount, 0);
      },
    );
  });

  group('GeoResourceAction', () {
    test('GeoResource has correct updatingKey', () {
      expect(GeoResource.MMDB.updatingKey, 'geo_resource_MMDB');
      expect(GeoResource.ASN.updatingKey, 'geo_resource_ASN');
      expect(GeoResource.GEOIP.updatingKey, 'geo_resource_GEOIP');
      expect(GeoResource.GEOSITE.updatingKey, 'geo_resource_GEOSITE');
    });

    test('IsUpdating provider works with geo resource key', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      final key = GeoResource.MMDB.updatingKey;
      expect(container.read(isUpdatingProvider(key)), false);

      final operation = container
          .read(updatingKeysProvider.notifier)
          .start(key);
      expect(container.read(isUpdatingProvider(key)), true);

      container.read(updatingKeysProvider.notifier).stop(key, operation);
      expect(container.read(isUpdatingProvider(key)), false);
    });

    test('forwards a manual resource update to Core', () async {
      final core = _MockCoreHandlerInterface();
      when(() => core.updateGeoData('MMDB')).thenAnswer((_) async {});
      final container = ProviderContainer(
        overrides: [
          coreHandlerProvider.overrideWithValue(CoreController.scoped(core)),
        ],
      );
      addTearDown(container.dispose);
      final action = container.read(geoResourceActionProvider.notifier);

      await action.updateGeoResource(GeoResource.MMDB);

      verify(() => core.updateGeoData('MMDB')).called(1);
    });

    test('propagates a failed manual Core request', () async {
      final core = _MockCoreHandlerInterface();
      when(
        () => core.updateGeoData('MMDB'),
      ).thenThrow(StateError('disconnected'));
      final container = ProviderContainer(
        overrides: [
          coreHandlerProvider.overrideWithValue(CoreController.scoped(core)),
        ],
      );
      addTearDown(container.dispose);
      final action = container.read(geoResourceActionProvider.notifier);

      await expectLater(
        action.updateGeoResource(GeoResource.MMDB),
        throwsStateError,
      );
      verify(() => core.updateGeoData('MMDB')).called(1);
    });

    test('updates valid resource URLs and rejects malformed URLs', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final action = container.read(geoResourceActionProvider.notifier);

      expect(
        () => action.updateGeoResourceUrl(GeoResource.MMDB, 'not-a-url'),
        throwsA(isA<ArgumentError>()),
      );

      const url = 'https://example.com/Country.mmdb';
      action.updateGeoResourceUrl(GeoResource.MMDB, url);
      expect(
        container.read(patchClashConfigProvider).geoXUrl[GeoResource.MMDB],
        url,
      );
    });
  });

  group('CoreAction', () {
    test('reports a network change to the Core only while connected', () async {
      final core = _MockCoreHandlerInterface();
      when(core.reportNetworkChange).thenAnswer((_) async => true);
      final container = ProviderContainer(
        overrides: [
          coreHandlerProvider.overrideWithValue(CoreController.scoped(core)),
        ],
      );
      addTearDown(container.dispose);
      final action = container.read(coreActionProvider.notifier);

      await action.reportNetworkChange();
      verifyNever(core.reportNetworkChange);

      container.read(coreStatusProvider.notifier).value = CoreStatus.connected;
      await action.reportNetworkChange();
      verify(core.reportNetworkChange).called(1);

      when(core.reportNetworkChange).thenThrow(StateError('disconnected'));
      await expectLater(action.reportNetworkChange(), completes);
    });

    test('a core that fails to start keeps why for the stopped card', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      loadAppLocalizations(const Locale('en'));
      final container = ProviderContainer(
        overrides: [coreActionProvider.overrideWith(_TestCoreAction.new)],
      );
      addTearDown(container.dispose);
      final coreAction =
          container.read(coreActionProvider.notifier) as _TestCoreAction;
      coreAction.startCompleter = Completer()
        ..completeError(StateError('launch refused'));

      await coreAction.startCore();

      expect(container.read(coreStatusProvider), CoreStatus.disconnected);
      expect(
        container.read(coreStopReasonProvider),
        'Bad state: launch refused',
      );
    });

    test('applies the profile after restarting a stopped core', () async {
      final container = ProviderContainer(
        overrides: [
          coreActionProvider.overrideWith(_TestCoreAction.new),
          setupActionProvider.overrideWith(_TestSetupAction.new),
        ],
      );
      addTearDown(container.dispose);
      final coreAction =
          container.read(coreActionProvider.notifier) as _TestCoreAction;
      final setupAction =
          container.read(setupActionProvider.notifier) as _TestSetupAction;

      await coreAction.restartCore();

      expect(coreAction.lifecycleRestartCount, 1);
      expect(setupAction.setRunningCount, 0);
      expect(setupAction.applyProfileCount, 1);
    });

    test(
      'restores the started state after restarting a running core',
      () async {
        final container = ProviderContainer(
          overrides: [
            coreActionProvider.overrideWith(_TestCoreAction.new),
            setupActionProvider.overrideWith(_TestSetupAction.new),
          ],
        );
        addTearDown(container.dispose);
        container.read(runTimeProvider.notifier).value = 0;
        final coreAction =
            container.read(coreActionProvider.notifier) as _TestCoreAction;
        final setupAction =
            container.read(setupActionProvider.notifier) as _TestSetupAction;

        await coreAction.restartCore();

        expect(coreAction.lifecycleRestartCount, 1);
        expect(setupAction.setRunningCount, 1);
        expect(setupAction.applyProfileCount, 0);
      },
    );

    test(
      'a rejected setup while running reports restartCore as unsuccessful',
      () async {
        final container = ProviderContainer(
          overrides: [
            coreActionProvider.overrideWith(_TestCoreAction.new),
            setupActionProvider.overrideWith(_TestSetupAction.new),
          ],
        );
        addTearDown(container.dispose);
        container.read(runTimeProvider.notifier).value = 0;
        final coreAction =
            container.read(coreActionProvider.notifier) as _TestCoreAction;
        final setupAction =
            container.read(setupActionProvider.notifier) as _TestSetupAction;
        setupAction.setRunningResult = false;

        final applied = await coreAction.restartCore();

        expect(applied, isFalse);
        expect(setupAction.setRunningCount, 1);
      },
    );

    test('a restart resumes a run a lost Core session ended', () async {
      final container = ProviderContainer(
        overrides: [
          coreActionProvider.overrideWith(_TestCoreAction.new),
          setupActionProvider.overrideWith(_TestSetupAction.new),
        ],
      );
      addTearDown(container.dispose);
      final coreAction =
          container.read(coreActionProvider.notifier) as _TestCoreAction;
      final setupAction =
          container.read(setupActionProvider.notifier) as _TestSetupAction;
      setupAction.resumeOnRestart();

      await coreAction.restartCore();

      expect(setupAction.setRunningCount, 1);
      expect(setupAction.applyProfileCount, 0);
    });

    test(
      'starting on a stopped Core restarts it and resumes the run',
      () async {
        final container = ProviderContainer(
          overrides: [
            coreActionProvider.overrideWith(_TestCoreAction.new),
            setupActionProvider.overrideWith(_TestSetupAction.new),
            commonActionProvider.overrideWith(_RaceCommonAction.new),
          ],
        );
        addTearDown(container.dispose);
        final coreAction =
            container.read(coreActionProvider.notifier) as _TestCoreAction;
        final setupAction =
            container.read(setupActionProvider.notifier) as _TestSetupAction;
        container.read(coreStatusProvider.notifier).value =
            CoreStatus.disconnected;

        container.read(commonActionProvider.notifier).toggleRunning();
        await pumpEventQueue();

        expect(coreAction.lifecycleRestartCount, 1);
        expect(setupAction.setRunningCount, 1);
        expect(container.read(coreStatusProvider), CoreStatus.connected);
      },
    );

    test(
      'coalesces concurrent restart requests into one lifecycle restart',
      () async {
        final container = ProviderContainer(
          overrides: [
            coreActionProvider.overrideWith(_TestCoreAction.new),
            setupActionProvider.overrideWith(_TestSetupAction.new),
          ],
        );
        addTearDown(container.dispose);
        final coreAction =
            container.read(coreActionProvider.notifier) as _TestCoreAction;
        final setupAction =
            container.read(setupActionProvider.notifier) as _TestSetupAction;
        final restartCompleter = Completer<CoreLifecycleResult>();
        coreAction.restartCompleter = restartCompleter;

        final first = coreAction.restartCore();
        final second = coreAction.restartCore();
        await Future<void>.delayed(Duration.zero);

        expect(coreAction.lifecycleRestartCount, 1);
        restartCompleter.complete(_restartResult);
        await Future.wait([first, second]);

        expect(setupAction.applyProfileCount, 1);
      },
    );

    test('reapplies the latest request without restarting twice', () async {
      final container = ProviderContainer(
        overrides: [
          coreActionProvider.overrideWith(_TestCoreAction.new),
          setupActionProvider.overrideWith(_TestSetupAction.new),
        ],
      );
      addTearDown(container.dispose);
      final coreAction =
          container.read(coreActionProvider.notifier) as _TestCoreAction;
      final setupAction =
          container.read(setupActionProvider.notifier) as _TestSetupAction;
      final restartCompleter = Completer<CoreLifecycleResult>();
      final firstApplyStarted = Completer<void>();
      final firstApplyCompleter = Completer<void>();
      coreAction.restartCompleter = restartCompleter;
      setupAction.firstApplyStarted = firstApplyStarted;
      setupAction.firstApplyCompleter = firstApplyCompleter;

      final first = coreAction.restartCore();
      await Future<void>.delayed(Duration.zero);
      restartCompleter.complete(_restartResult);
      await firstApplyStarted.future;

      final second = coreAction.restartCore();
      firstApplyCompleter.complete();
      await Future.wait([first, second]);

      expect(coreAction.lifecycleRestartCount, 1);
      expect(setupAction.applyProfileCount, 2);
    });

    test('surfaces a failed restart to its caller as a rejection', () async {
      final container = ProviderContainer(
        overrides: [
          coreActionProvider.overrideWith(_TestCoreAction.new),
          setupActionProvider.overrideWith(_TestSetupAction.new),
        ],
      );
      addTearDown(container.dispose);
      final coreAction =
          container.read(coreActionProvider.notifier) as _TestCoreAction;
      final restartCompleter = Completer<CoreLifecycleResult>();
      coreAction.restartCompleter = restartCompleter;

      final restart = coreAction.restartCore();
      restartCompleter.completeError(StateError('core is gone'));

      await expectLater(restart, throwsA(isA<StateError>()));
      expect(container.read(coreStatusProvider), CoreStatus.disconnected);

      // The failed operation must not latch: a later restart still runs.
      coreAction.restartCompleter = null;
      await coreAction.restartCore();
      expect(coreAction.lifecycleRestartCount, 2);
      expect(container.read(coreStatusProvider), CoreStatus.connected);
    });

    test(
      'startCore leaves status and initCore to the superseding operation',
      () async {
        final container = ProviderContainer(
          overrides: [coreActionProvider.overrideWith(_TestCoreAction.new)],
        );
        addTearDown(container.dispose);
        final coreAction =
            container.read(coreActionProvider.notifier) as _TestCoreAction;
        coreAction.startResult = const CoreLifecycleResult(
          revision: 1,
          outcome: CoreLifecycleOutcome.superseded,
        );

        await coreAction.startCore();

        expect(coreAction.initCoreCount, 0);
        expect(container.read(coreStatusProvider), CoreStatus.connecting);
      },
    );

    test('startCore treats a coalesced outcome as applied', () async {
      final container = ProviderContainer(
        overrides: [coreActionProvider.overrideWith(_TestCoreAction.new)],
      );
      addTearDown(container.dispose);
      final coreAction =
          container.read(coreActionProvider.notifier) as _TestCoreAction;
      coreAction.startResult = const CoreLifecycleResult(
        revision: 1,
        outcome: CoreLifecycleOutcome.coalesced,
      );

      await coreAction.startCore();

      expect(coreAction.initCoreCount, 1);
      expect(container.read(coreStatusProvider), CoreStatus.connected);
    });

    test(
      'restartCore leaves status and initCore to the superseding operation',
      () async {
        final container = ProviderContainer(
          overrides: [
            coreActionProvider.overrideWith(_TestCoreAction.new),
            setupActionProvider.overrideWith(_TestSetupAction.new),
          ],
        );
        addTearDown(container.dispose);
        final coreAction =
            container.read(coreActionProvider.notifier) as _TestCoreAction;
        final setupAction =
            container.read(setupActionProvider.notifier) as _TestSetupAction;
        coreAction.restartCompleter = Completer<CoreLifecycleResult>()
          ..complete(
            const CoreLifecycleResult(
              revision: 1,
              outcome: CoreLifecycleOutcome.superseded,
            ),
          );

        final applied = await coreAction.restartCore();

        expect(applied, isFalse);
        expect(coreAction.initCoreCount, 0);
        expect(container.read(coreStatusProvider), CoreStatus.connecting);
        expect(setupAction.setRunningCount, 0);
        expect(setupAction.applyProfileCount, 0);
      },
    );

    test('restartCore treats a coalesced outcome as applied', () async {
      final container = ProviderContainer(
        overrides: [
          coreActionProvider.overrideWith(_TestCoreAction.new),
          setupActionProvider.overrideWith(_TestSetupAction.new),
        ],
      );
      addTearDown(container.dispose);
      final coreAction =
          container.read(coreActionProvider.notifier) as _TestCoreAction;
      coreAction.restartCompleter = Completer<CoreLifecycleResult>()
        ..complete(
          const CoreLifecycleResult(
            revision: 1,
            outcome: CoreLifecycleOutcome.coalesced,
          ),
        );

      await coreAction.restartCore();

      expect(coreAction.initCoreCount, 1);
      expect(container.read(coreStatusProvider), CoreStatus.connected);
    });
  });

  group('SetupAction', () {
    group('rapid status changes', () {
      test('updates runtime and traffic while core start is pending', () async {
        final startCompleter = Completer<bool>();
        final container = ProviderContainer(
          overrides: [
            initProvider.overrideWithBuild((_, _) => true),
            commonActionProvider.overrideWith(_RaceCommonAction.new),
            setupActionProvider.overrideWith(_RaceSetupAction.new),
          ],
        );
        addTearDown(container.dispose);
        final action =
            container.read(setupActionProvider.notifier) as _RaceSetupAction;
        final commonAction =
            container.read(commonActionProvider.notifier) as _RaceCommonAction;
        action.startCompleter = startCompleter;

        final startFuture = action.setRunning(true);
        final initialRunTime = container.read(runTimeProvider)!;
        await Future<void>.delayed(const Duration(milliseconds: 1100));

        expect(container.read(runTimeProvider), greaterThan(initialRunTime));
        expect(commonAction.updateTrafficCount, greaterThanOrEqualTo(2));

        startCompleter.complete(true);
        await startFuture;

        expect(action.transitions, [true]);
        await action.setRunning(false);
      });

      test('serializes listener changes while latest start owns UI', () async {
        final stopCompleter = Completer<bool>();
        final container = ProviderContainer(
          overrides: [
            initProvider.overrideWithBuild((_, _) => true),
            commonActionProvider.overrideWith(_RaceCommonAction.new),
            setupActionProvider.overrideWith(_RaceSetupAction.new),
          ],
        );
        addTearDown(container.dispose);
        final action =
            container.read(setupActionProvider.notifier) as _RaceSetupAction;
        await action.setRunning(true);
        action.transitions.clear();
        action.applyProfileDebounceCount = 0;
        action.stopCompleter = stopCompleter;

        final stopFuture = action.setRunning(false);
        await Future<void>.delayed(Duration.zero);
        expect(action.transitions, [false]);

        final startFuture = action.setRunning(true);

        expect(container.read(runTimeProvider), isNotNull);

        stopCompleter.complete(true);
        await Future.wait([stopFuture, startFuture]);

        expect(action.transitions, [false, true]);
        expect(container.read(runTimeProvider), isNotNull);
        expect(container.read(isStartProvider), isTrue);
        expect(action.applyProfileDebounceCount, 1);
        expect(action.resetCoreTrafficCount, 0);

        await action.setRunning(false);
      });

      test('newer stop prevents stale start continuation', () async {
        final startCompleter = Completer<bool>();
        final container = ProviderContainer(
          overrides: [
            initProvider.overrideWithBuild((_, _) => true),
            commonActionProvider.overrideWith(_RaceCommonAction.new),
            setupActionProvider.overrideWith(_RaceSetupAction.new),
            // Bypassing private addresses computes the routes in an isolate,
            // which outlasts the zero delay below.
            networkSettingProvider.overrideWithBuild(
              (_, _) => const NetworkProps(bypassPrivateRoute: false),
            ),
          ],
        );
        addTearDown(container.dispose);
        final action =
            container.read(setupActionProvider.notifier) as _RaceSetupAction;
        action.startCompleter = startCompleter;

        final startFuture = action.setRunning(true);
        await Future<void>.delayed(Duration.zero);
        expect(action.transitions, [true]);

        final stopFuture = action.setRunning(false);
        expect(container.read(runTimeProvider), isNull);

        startCompleter.complete(true);
        await Future.wait([startFuture, stopFuture]);

        expect(action.transitions, [true, false]);
        expect(container.read(runTimeProvider), isNull);
        expect(container.read(isStartProvider), isFalse);
        expect(action.applyProfileDebounceCount, 0);
        expect(action.resetCoreTrafficCount, 1);
      });

      test('skips an intermediate stop when a newer start is queued', () async {
        final startCompleter = Completer<bool>();
        final container = ProviderContainer(
          overrides: [
            initProvider.overrideWithBuild((_, _) => true),
            commonActionProvider.overrideWith(_RaceCommonAction.new),
            setupActionProvider.overrideWith(_RaceSetupAction.new),
          ],
        );
        addTearDown(container.dispose);
        final action =
            container.read(setupActionProvider.notifier) as _RaceSetupAction;
        action.startCompleter = startCompleter;

        final firstStart = action.setRunning(true);
        await Future<void>.delayed(Duration.zero);
        final stop = action.setRunning(false);
        final latestStart = action.setRunning(true);

        startCompleter.complete(true);
        await Future.wait([firstStart, stop, latestStart]);

        expect(action.transitions, [true, true]);
        expect(container.read(isStartProvider), isTrue);
        expect(action.applyProfileDebounceCount, 1);
        expect(action.resetCoreTrafficCount, 0);

        await action.setRunning(false);
      });

      test('stale initialization cannot start after a newer stop', () async {
        final container = ProviderContainer(
          overrides: [
            initProvider.overrideWithBuild((_, _) => true),
            commonActionProvider.overrideWith(_RaceCommonAction.new),
            setupActionProvider.overrideWith(_InitializingSetupAction.new),
          ],
        );
        addTearDown(container.dispose);
        final action =
            container.read(setupActionProvider.notifier)
                as _InitializingSetupAction;

        final start = action.setRunning(true, initialize: true);
        final stop = action.setRunning(false);
        await stop;

        expect(action.transitions, [false]);
        expect(container.read(isStartProvider), isFalse);

        action.continueInitialization();
        await start;

        expect(action.transitions, [false]);
        expect(container.read(isStartProvider), isFalse);
      });

      test(
        'keeps suspended startup local until the listener resumes',
        () async {
          final container = ProviderContainer(
            overrides: [
              initProvider.overrideWithBuild((_, _) => true),
              suspendProvider.overrideWithValue(true),
              commonActionProvider.overrideWith(_RaceCommonAction.new),
              setupActionProvider.overrideWith(_RaceSetupAction.new),
            ],
          );
          addTearDown(container.dispose);
          final action =
              container.read(setupActionProvider.notifier) as _RaceSetupAction;

          await action.setRunning(true);

          expect(action.transitions, isEmpty);
          expect(container.read(isStartProvider), isTrue);
          expect(action.applyProfileDebounceCount, 1);

          await action.setRunning(false);
          expect(action.transitions, [false]);
        },
      );
    });

    test(
      'updateConfig probes silently without UAC, while setRunning(true) elevates and restarts Core',
      () async {
        final core = _MockCoreHandlerInterface();
        when(() => core.updateConfig(any())).thenAnswer((_) async {});
        late _AuthorizationSetupAction setupAction;
        late _RestartRecordingCoreAction coreAction;
        final container = ProviderContainer(
          overrides: [
            initProvider.overrideWithBuild((_, _) => true),
            commonActionProvider.overrideWith(_RaceCommonAction.new),
            coreHandlerProvider.overrideWithValue(CoreController.scoped(core)),
            setupActionProvider.overrideWith(() {
              setupAction = _AuthorizationSetupAction([AuthorizeCode.success]);
              return setupAction;
            }),
            coreActionProvider.overrideWith(() {
              coreAction = _RestartRecordingCoreAction();
              return coreAction;
            }),
          ],
        );
        addTearDown(container.dispose);
        container
            .read(patchClashConfigProvider.notifier)
            .update((state) => state.copyWith.tun(enable: true));
        container.read(setupActionProvider);
        container.read(coreActionProvider);

        await setupAction.updateConfig();
        expect(setupAction.probeRequestCount, 1);
        expect(setupAction.authorizationRequestCount, 0);
        expect(coreAction.restartCount, 0);
        expect(
          container.read(authorizedTunEnableProvider),
          TunAuthorizationState.none,
        );

        final started = await setupAction.setRunning(true);
        expect(started, isTrue);
        expect(setupAction.authorizationRequestCount, 1);
        expect(
          container.read(authorizedTunEnableProvider),
          TunAuthorizationState.authorized,
        );
        expect(coreAction.restartCount, 1);
      },
    );

    test(
      'a rejected restartCore on the Start elevation handoff rolls back running',
      () async {
        late _AuthorizationSetupAction setupAction;
        late _RestartRecordingCoreAction coreAction;
        final container = ProviderContainer(
          overrides: [
            initProvider.overrideWithBuild((_, _) => true),
            commonActionProvider.overrideWith(_RaceCommonAction.new),
            currentProfileProvider.overrideWithValue(null),
            setupActionProvider.overrideWith(() {
              setupAction = _AuthorizationSetupAction([AuthorizeCode.success]);
              return setupAction;
            }),
            coreActionProvider.overrideWith(() {
              coreAction = _RestartRecordingCoreAction()..restartResult = false;
              return coreAction;
            }),
          ],
        );
        addTearDown(container.dispose);
        container
            .read(patchClashConfigProvider.notifier)
            .update((state) => state.copyWith.tun(enable: true));
        container.read(setupActionProvider);
        container.read(coreActionProvider);

        final succeeded = await setupAction.setRunning(true);

        expect(coreAction.restartCount, 1);
        expect(succeeded, isFalse);
        expect(container.read(isStartProvider), isFalse);
        expect(setupAction.wantsRunning, isFalse);
      },
    );

    test('a restart that will resume a run asks TUN authorization before it '
        'restarts the Core, so it never waits on itself', () async {
      late _HandoffSetupAction setupAction;
      final container = ProviderContainer(
        overrides: [
          coreActionProvider.overrideWith(_TestCoreAction.new),
          setupActionProvider.overrideWith(() {
            setupAction = _HandoffSetupAction([AuthorizeCode.success]);
            return setupAction;
          }),
        ],
      );
      addTearDown(container.dispose);
      container
          .read(patchClashConfigProvider.notifier)
          .update((state) => state.copyWith.tun(enable: true));
      container.read(setupActionProvider);
      setupAction.resumeOnRestart();
      final coreAction =
          container.read(coreActionProvider.notifier) as _TestCoreAction;

      final applied = await coreAction.restartCore().timeout(
        const Duration(seconds: 5),
      );

      expect(applied, isTrue);
      expect(setupAction.authorizationRequestCount, 1);
      expect(coreAction.lifecycleRestartCount, 1);
      expect(
        container.read(authorizedTunEnableProvider),
        TunAuthorizationState.authorized,
      );
    });

    test(
      'reopens authorization, rolls back running, and propagates a failed restart',
      () async {
        late _AuthorizationSetupAction setupAction;
        final container = ProviderContainer(
          overrides: [
            initProvider.overrideWithBuild((_, _) => true),
            commonActionProvider.overrideWith(_RaceCommonAction.new),
            currentProfileProvider.overrideWithValue(null),
            setupActionProvider.overrideWith(() {
              setupAction = _AuthorizationSetupAction([AuthorizeCode.success]);
              return setupAction;
            }),
            coreActionProvider.overrideWith(_FailingRestartCoreAction.new),
          ],
        );
        addTearDown(container.dispose);
        container
            .read(patchClashConfigProvider.notifier)
            .update((state) => state.copyWith.tun(enable: true));
        container.read(setupActionProvider);
        container.read(coreActionProvider);

        await expectLater(
          setupAction.setRunning(true),
          throwsA(same(_restartFailure)),
        );

        expect(
          container.read(authorizedTunEnableProvider),
          TunAuthorizationState.none,
        );
        expect(container.read(isStartProvider), isFalse);
        expect(setupAction.wantsRunning, isFalse);
      },
    );

    test('asks once while an authorization request is pending', () async {
      final pending = Completer<AuthorizeCode>();
      late _AuthorizationSetupAction setupAction;
      final container = ProviderContainer(
        overrides: [
          setupActionProvider.overrideWith(() {
            setupAction = _AuthorizationSetupAction([], pending: pending);
            return setupAction;
          }),
        ],
      );
      addTearDown(container.dispose);
      container.read(setupActionProvider);

      final first = setupAction.requestAdmin(true);
      expect(
        container.read(authorizedTunEnableProvider),
        TunAuthorizationState.unauthorized,
      );

      expect(
        await setupAction.requestAdmin(true),
        TunAuthorizationResult.failed,
      );
      expect(setupAction.authorizationRequestCount, 1);

      pending.complete(AuthorizeCode.success);
      expect(await first, TunAuthorizationResult.needsCoreRestart);
    });

    test(
      'a failed authorization preserves tun.enable and stays retryable',
      () async {
        TestWidgetsFlutterBinding.ensureInitialized();
        loadAppLocalizations(const Locale('en'));
        late _AuthorizationSetupAction setupAction;
        final container = ProviderContainer(
          overrides: [
            setupActionProvider.overrideWith(() {
              setupAction = _AuthorizationSetupAction([
                AuthorizeCode.error,
                AuthorizeCode.success,
              ]);
              return setupAction;
            }),
          ],
        );
        addTearDown(container.dispose);
        container
            .read(patchClashConfigProvider.notifier)
            .update((state) => state.copyWith.tun(enable: true));
        container.read(setupActionProvider);

        expect(
          await setupAction.requestAdmin(true),
          TunAuthorizationResult.failed,
        );

        expect(container.read(patchClashConfigProvider).tun.enable, isTrue);
        expect(
          container.read(authorizedTunEnableProvider),
          TunAuthorizationState.none,
        );
        expect(
          await setupAction.requestAdmin(
            container.read(patchClashConfigProvider).tun.enable,
          ),
          TunAuthorizationResult.needsCoreRestart,
        );
        expect(setupAction.authorizationRequestCount, 2);
      },
    );

    test(
      'restartCore re-verifies stale TUN authorization and re-prompts when Helper stopped',
      () async {
        late _HandoffSetupAction setupAction;
        final container = ProviderContainer(
          overrides: [
            coreActionProvider.overrideWith(_TestCoreAction.new),
            setupActionProvider.overrideWith(() {
              setupAction = _HandoffSetupAction([AuthorizeCode.success])
                ..probeAuthorized = false;
              return setupAction;
            }),
          ],
        );
        addTearDown(container.dispose);
        container
            .read(patchClashConfigProvider.notifier)
            .update((state) => state.copyWith.tun(enable: true));
        container.read(authorizedTunEnableProvider.notifier).value =
            TunAuthorizationState.authorized;
        container.read(setupActionProvider);
        container.read(coreActionProvider);
        setupAction.resumeOnRestart();
        final coreAction =
            container.read(coreActionProvider.notifier) as _TestCoreAction;

        final applied = await coreAction.restartCore();

        expect(applied, isTrue);
        expect(setupAction.probeRequestCount, 1);
        expect(setupAction.authorizationRequestCount, 1);
        expect(coreAction.lifecycleRestartCount, 1);
        expect(
          container.read(authorizedTunEnableProvider),
          TunAuthorizationState.authorized,
        );
      },
    );

    test(
      'restartCore falling back to unelevated Direct Core clears auth and aborts resume without looping',
      () async {
        TestWidgetsFlutterBinding.ensureInitialized();
        loadAppLocalizations(const Locale('en'));
        const directResult = CoreLifecycleResult(
          revision: 1,
          outcome: CoreLifecycleOutcome.applied,
          session: DesktopCoreSession(
            sessionId: 'direct-1',
            lease: _FakeLease(CoreProcessOwner.direct),
            connectionGeneration: 1,
          ),
        );
        late _TestSetupAction setupAction;
        late _TestCoreAction coreAction;
        final container = ProviderContainer(
          overrides: [
            coreActionProvider.overrideWith(() {
              coreAction = _TestCoreAction()
                ..restartResult = directResult
                ..startResult = directResult;
              return coreAction;
            }),
            setupActionProvider.overrideWith(() {
              setupAction = _TestSetupAction()..helperRequired = true;
              return setupAction;
            }),
          ],
        );
        addTearDown(container.dispose);
        container
            .read(patchClashConfigProvider.notifier)
            .update((state) => state.copyWith.tun(enable: true));
        container.read(authorizedTunEnableProvider.notifier).value =
            TunAuthorizationState.authorized;
        container.read(setupActionProvider);
        container.read(coreActionProvider);
        setupAction.resumeOnRestart();

        final applied = await coreAction.restartCore();

        expect(applied, isFalse);
        expect(coreAction.lifecycleRestartCount, 1);
        expect(setupAction.setRunningCount, 0);
        expect(setupAction.applyProfileCount, 1);
        expect(setupAction.wantsRunning, isFalse);
        expect(
          container.read(authorizedTunEnableProvider),
          TunAuthorizationState.none,
        );

        // startCore landing on unelevated Direct also clears stale auth.
        container.read(authorizedTunEnableProvider.notifier).value =
            TunAuthorizationState.authorized;
        await coreAction.startCore();
        expect(
          container.read(coreProcessOwnerProvider),
          CoreProcessOwner.direct,
        );
        expect(
          container.read(authorizedTunEnableProvider),
          TunAuthorizationState.none,
        );
      },
    );

    test(
      'aborting resume on unelevated Direct Core does not re-authorize during applyProfile even when Helper reports ready',
      () async {
        TestWidgetsFlutterBinding.ensureInitialized();
        loadAppLocalizations(const Locale('en'));
        const directResult = CoreLifecycleResult(
          revision: 1,
          outcome: CoreLifecycleOutcome.applied,
          session: DesktopCoreSession(
            sessionId: 'direct-2',
            lease: _FakeLease(CoreProcessOwner.direct),
            connectionGeneration: 1,
          ),
        );
        late _DirectAbortProbeSetupAction setupAction;
        late _TestCoreAction coreAction;
        final container = ProviderContainer(
          overrides: [
            coreActionProvider.overrideWith(() {
              coreAction = _TestCoreAction()..restartResult = directResult;
              return coreAction;
            }),
            setupActionProvider.overrideWith(() {
              setupAction = _DirectAbortProbeSetupAction();
              return setupAction;
            }),
          ],
        );
        addTearDown(container.dispose);
        container
            .read(patchClashConfigProvider.notifier)
            .update((state) => state.copyWith.tun(enable: true));
        container.read(authorizedTunEnableProvider.notifier).value =
            TunAuthorizationState.authorized;
        container.read(setupActionProvider);
        container.read(coreActionProvider);
        setupAction.resumeOnRestart();

        final applied = await coreAction.restartCore();

        expect(applied, isFalse);
        expect(setupAction.applyProfileCount, 1);
        expect(setupAction.probedResultDuringApply, isFalse);
        expect(
          container.read(coreProcessOwnerProvider),
          CoreProcessOwner.direct,
        );
        expect(
          container.read(authorizedTunEnableProvider),
          TunAuthorizationState.none,
        );
      },
    );

    test(
      'starting on Direct Core when Helper became ready promotes Core under Helper instead of starting inline',
      () async {
        const helperResult = CoreLifecycleResult(
          revision: 2,
          outcome: CoreLifecycleOutcome.applied,
          session: DesktopCoreSession(
            sessionId: 'helper-1',
            lease: _FakeLease(CoreProcessOwner.helper),
            connectionGeneration: 2,
          ),
        );
        late _DirectToHelperSetupAction setupAction;
        late _TestCoreAction coreAction;
        final container = ProviderContainer(
          overrides: [
            initProvider.overrideWithBuild((_, _) => true),
            commonActionProvider.overrideWith(_RaceCommonAction.new),
            coreActionProvider.overrideWith(() {
              coreAction = _TestCoreAction()..restartResult = helperResult;
              return coreAction;
            }),
            setupActionProvider.overrideWith(() {
              setupAction = _DirectToHelperSetupAction();
              return setupAction;
            }),
          ],
        );
        addTearDown(container.dispose);
        container
            .read(patchClashConfigProvider.notifier)
            .update((state) => state.copyWith.tun(enable: true));
        container.read(coreProcessOwnerProvider.notifier).value =
            CoreProcessOwner.direct;
        container.read(setupActionProvider);
        container.read(coreActionProvider);

        final started = await setupAction.setRunning(true);

        expect(started, isTrue);
        expect(setupAction.authorizationRequestCount, 1);
        expect(coreAction.lifecycleRestartCount, 1);
        expect(setupAction.coreStartOwners, [CoreProcessOwner.helper]);
        expect(
          container.read(coreProcessOwnerProvider),
          CoreProcessOwner.helper,
        );
        expect(
          container.read(authorizedTunEnableProvider),
          TunAuthorizationState.authorized,
        );
      },
    );

    test(
      'Start VPN with accepted UAC during an in-flight Direct restart promotes Core under Helper without deadlocking',
      () async {
        const directResult = CoreLifecycleResult(
          revision: 1,
          outcome: CoreLifecycleOutcome.applied,
          session: DesktopCoreSession(
            sessionId: 'direct-1',
            lease: _FakeLease(CoreProcessOwner.direct),
            connectionGeneration: 1,
          ),
        );
        const helperResult = CoreLifecycleResult(
          revision: 2,
          outcome: CoreLifecycleOutcome.applied,
          session: DesktopCoreSession(
            sessionId: 'helper-2',
            lease: _FakeLease(CoreProcessOwner.helper),
            connectionGeneration: 2,
          ),
        );
        final firstApplyStarted = Completer<void>();
        final firstApplyRelease = Completer<void>();
        late _DirectToHelperSetupAction setupAction;
        late _ScriptedCoreAction coreAction;
        final container = ProviderContainer(
          overrides: [
            initProvider.overrideWithBuild((_, _) => true),
            commonActionProvider.overrideWith(_RaceCommonAction.new),
            coreActionProvider.overrideWith(() {
              coreAction = _ScriptedCoreAction([directResult, helperResult]);
              return coreAction;
            }),
            setupActionProvider.overrideWith(() {
              setupAction =
                  _DirectToHelperSetupAction(
                      results: const [AuthorizeCode.success],
                    )
                    ..firstApplyStarted = firstApplyStarted
                    ..firstApplyRelease = firstApplyRelease;
              return setupAction;
            }),
          ],
        );
        addTearDown(container.dispose);
        container
            .read(patchClashConfigProvider.notifier)
            .update((state) => state.copyWith.tun(enable: true));
        container.read(setupActionProvider);
        container.read(coreActionProvider);

        // Start a Direct restart while stopped; pause inside applyProfile.
        final initialRestart = coreAction.restartCore();
        await firstApplyStarted.future.timeout(const Duration(seconds: 5));
        expect(
          container.read(coreProcessOwnerProvider),
          CoreProcessOwner.direct,
        );

        // User clicks Start VPN while applyProfile is pending; UAC succeeds.
        final startFuture = setupAction.setRunning(true);
        await pumpEventQueue();
        firstApplyRelease.complete();

        final results = await Future.wait([
          initialRestart,
          startFuture,
        ]).timeout(const Duration(seconds: 5));

        expect(results, [true, true]);
        expect(coreAction.lifecycleRestartCount, 2);
        expect(setupAction.coreStartOwners, [CoreProcessOwner.helper]);
        expect(
          container.read(coreProcessOwnerProvider),
          CoreProcessOwner.helper,
        );
        expect(
          container.read(authorizedTunEnableProvider),
          TunAuthorizationState.authorized,
        );
      },
    );

    test(
      'promotion relaunch that still lands on Direct Core aborts cleanly without infinite-looping',
      () async {
        TestWidgetsFlutterBinding.ensureInitialized();
        loadAppLocalizations(const Locale('en'));
        const directResult = CoreLifecycleResult(
          revision: 1,
          outcome: CoreLifecycleOutcome.applied,
          session: DesktopCoreSession(
            sessionId: 'direct-stuck',
            lease: _FakeLease(CoreProcessOwner.direct),
            connectionGeneration: 1,
          ),
        );
        final firstApplyStarted = Completer<void>();
        final firstApplyRelease = Completer<void>();
        late _DirectToHelperSetupAction setupAction;
        late _ScriptedCoreAction coreAction;
        final container = ProviderContainer(
          overrides: [
            initProvider.overrideWithBuild((_, _) => true),
            commonActionProvider.overrideWith(_RaceCommonAction.new),
            coreActionProvider.overrideWith(() {
              coreAction = _ScriptedCoreAction([directResult, directResult]);
              return coreAction;
            }),
            setupActionProvider.overrideWith(() {
              setupAction =
                  _DirectToHelperSetupAction(
                      results: const [AuthorizeCode.success],
                    )
                    ..firstApplyStarted = firstApplyStarted
                    ..firstApplyRelease = firstApplyRelease;
              return setupAction;
            }),
          ],
        );
        addTearDown(container.dispose);
        container
            .read(patchClashConfigProvider.notifier)
            .update((state) => state.copyWith.tun(enable: true));
        container.read(setupActionProvider);
        container.read(coreActionProvider);

        final initialRestart = coreAction.restartCore();
        await firstApplyStarted.future.timeout(const Duration(seconds: 5));

        final startFuture = setupAction.setRunning(true);
        await pumpEventQueue();
        firstApplyRelease.complete();

        final results = await Future.wait([
          initialRestart,
          startFuture,
        ]).timeout(const Duration(seconds: 5));

        expect(results, [false, false]);
        expect(coreAction.lifecycleRestartCount, 2);
        expect(setupAction.coreStartOwners, isEmpty);
        expect(container.read(isStartProvider), isFalse);
        expect(
          container.read(authorizedTunEnableProvider),
          TunAuthorizationState.none,
        );
      },
    );

    test(
      'mid-initCore crash retries once, preserves resume intent on persistent crash, and avoids spurious tunAuthorizationFailed',
      () async {
        TestWidgetsFlutterBinding.ensureInitialized();
        loadAppLocalizations(const Locale('en'));
        final banners = <String>[];
        final originalPrint = debugPrint;
        debugPrint = (message, {wrapWidth}) {
          if (message != null && message.startsWith('[APP] banner: ')) {
            banners.add(message.substring('[APP] banner: '.length));
          }
        };
        addTearDown(() => debugPrint = originalPrint);

        const helperResult = CoreLifecycleResult(
          revision: 1,
          outcome: CoreLifecycleOutcome.applied,
          session: DesktopCoreSession(
            sessionId: 'helper-crash',
            lease: _FakeLease(CoreProcessOwner.helper),
            connectionGeneration: 1,
          ),
        );
        late _DirectToHelperSetupAction setupAction;
        late _MidInitCrashCoreAction coreAction;
        final container = ProviderContainer(
          overrides: [
            initProvider.overrideWithBuild((_, _) => true),
            commonActionProvider.overrideWith(_RaceCommonAction.new),
            coreActionProvider.overrideWith(() {
              coreAction = _MidInitCrashCoreAction(helperResult);
              return coreAction;
            }),
            setupActionProvider.overrideWith(() {
              setupAction = _DirectToHelperSetupAction(
                results: const [AuthorizeCode.none, AuthorizeCode.none],
              );
              return setupAction;
            }),
          ],
        );
        addTearDown(container.dispose);
        container
            .read(patchClashConfigProvider.notifier)
            .update((state) => state.copyWith.tun(enable: true));
        container.read(authorizedTunEnableProvider.notifier).value =
            TunAuthorizationState.authorized;
        container.read(coreProcessOwnerProvider.notifier).value =
            CoreProcessOwner.helper;
        container.read(setupActionProvider);
        container.read(coreActionProvider);
        setupAction.resumeOnRestart();

        final applied = await coreAction.restartCore().timeout(
          const Duration(seconds: 5),
        );

        expect(applied, isFalse);
        expect(coreAction.lifecycleRestartCount, 2);
        expect(setupAction.coreStartOwners, isEmpty);
        expect(setupAction.applyProfileCount, 0);
        expect(setupAction.wantsRunning, isTrue);
        expect(banners, isEmpty);
        expect(container.read(coreProcessOwnerProvider), isNull);
        expect(
          container.read(authorizedTunEnableProvider),
          TunAuthorizationState.none,
        );
      },
    );

    test(
      'authorizeTun during an in-flight Direct restart promotes Core under Helper and returns true',
      () async {
        const directResult = CoreLifecycleResult(
          revision: 1,
          outcome: CoreLifecycleOutcome.applied,
          session: DesktopCoreSession(
            sessionId: 'direct-1',
            lease: _FakeLease(CoreProcessOwner.direct),
            connectionGeneration: 1,
          ),
        );
        const helperResult = CoreLifecycleResult(
          revision: 2,
          outcome: CoreLifecycleOutcome.applied,
          session: DesktopCoreSession(
            sessionId: 'helper-2',
            lease: _FakeLease(CoreProcessOwner.helper),
            connectionGeneration: 2,
          ),
        );
        final firstApplyStarted = Completer<void>();
        final firstApplyRelease = Completer<void>();
        late _DirectToHelperSetupAction setupAction;
        late _ScriptedCoreAction coreAction;
        final container = ProviderContainer(
          overrides: [
            coreActionProvider.overrideWith(() {
              coreAction = _ScriptedCoreAction([directResult, helperResult]);
              return coreAction;
            }),
            setupActionProvider.overrideWith(() {
              setupAction =
                  _DirectToHelperSetupAction(
                      results: const [AuthorizeCode.success],
                    )
                    ..firstApplyStarted = firstApplyStarted
                    ..firstApplyRelease = firstApplyRelease;
              return setupAction;
            }),
          ],
        );
        addTearDown(container.dispose);
        container
            .read(patchClashConfigProvider.notifier)
            .update((state) => state.copyWith.tun(enable: true));
        container.read(setupActionProvider);
        container.read(coreActionProvider);

        final initialRestart = coreAction.restartCore();
        await firstApplyStarted.future.timeout(const Duration(seconds: 5));

        final authFuture = setupAction.authorizeTun();
        await pumpEventQueue();
        firstApplyRelease.complete();

        final results = await Future.wait([
          initialRestart,
          authFuture,
        ]).timeout(const Duration(seconds: 5));

        expect(results, [true, true]);
        expect(coreAction.lifecycleRestartCount, 2);
        expect(
          container.read(coreProcessOwnerProvider),
          CoreProcessOwner.helper,
        );
        expect(
          container.read(authorizedTunEnableProvider),
          TunAuthorizationState.authorized,
        );
      },
    );

    test(
      'forceRelaunch during in-flight restartLifecycle relaunches even on non-Helper platforms (macOS/Linux setuid)',
      () async {
        final firstLaunchStarted = Completer<void>();
        final firstLaunchRelease = Completer<CoreLifecycleResult>();
        late _TestSetupAction setupAction;
        late _GatedFirstLaunchCoreAction coreAction;
        final container = ProviderContainer(
          overrides: [
            coreActionProvider.overrideWith(() {
              coreAction = _GatedFirstLaunchCoreAction(
                firstLaunchStarted: firstLaunchStarted,
                firstLaunchRelease: firstLaunchRelease,
              );
              return coreAction;
            }),
            setupActionProvider.overrideWith(() {
              setupAction = _TestSetupAction()..helperRequired = false;
              return setupAction;
            }),
          ],
        );
        addTearDown(container.dispose);
        container.read(setupActionProvider);
        container.read(coreActionProvider);

        final first = coreAction.restartCore();
        await firstLaunchStarted.future.timeout(const Duration(seconds: 5));

        // Elevation (chmod 4750) completes while launch #1 is still in flight.
        final promoted = coreAction.restartCore(forceRelaunch: true);
        firstLaunchRelease.complete(_restartResult);

        final results = await Future.wait([
          first,
          promoted,
        ]).timeout(const Duration(seconds: 5));

        expect(results, [true, true]);
        expect(coreAction.lifecycleRestartCount, 2);
      },
    );

    test(
      '3-launch sequence (crash -> Direct recovery -> UAC accepted -> Helper launch) succeeds cleanly',
      () async {
        const directResult = CoreLifecycleResult(
          revision: 2,
          outcome: CoreLifecycleOutcome.applied,
          session: DesktopCoreSession(
            sessionId: 'direct-2',
            lease: _FakeLease(CoreProcessOwner.direct),
            connectionGeneration: 2,
          ),
        );
        const helperResult = CoreLifecycleResult(
          revision: 3,
          outcome: CoreLifecycleOutcome.applied,
          session: DesktopCoreSession(
            sessionId: 'helper-3',
            lease: _FakeLease(CoreProcessOwner.helper),
            connectionGeneration: 3,
          ),
        );
        final firstApplyStarted = Completer<void>();
        final firstApplyRelease = Completer<void>();
        late _DirectToHelperSetupAction setupAction;
        late _CrashOnceThenScriptedCoreAction coreAction;
        final container = ProviderContainer(
          overrides: [
            initProvider.overrideWithBuild((_, _) => true),
            commonActionProvider.overrideWith(_RaceCommonAction.new),
            coreActionProvider.overrideWith(() {
              coreAction = _CrashOnceThenScriptedCoreAction([
                helperResult,
                directResult,
                helperResult,
              ]);
              return coreAction;
            }),
            setupActionProvider.overrideWith(() {
              setupAction =
                  _DirectToHelperSetupAction(
                      results: const [AuthorizeCode.success],
                    )
                    ..firstApplyStarted = firstApplyStarted
                    ..firstApplyRelease = firstApplyRelease;
              return setupAction;
            }),
          ],
        );
        addTearDown(container.dispose);
        container
            .read(patchClashConfigProvider.notifier)
            .update((state) => state.copyWith.tun(enable: true));
        container.read(setupActionProvider);
        container.read(coreActionProvider);

        // Launch #1 crashes in initCore -> Launch #2 recovers on Direct and
        // pauses in applyProfile(force: true).
        final initialRestart = coreAction.restartCore();
        await firstApplyStarted.future.timeout(const Duration(seconds: 5));
        expect(coreAction.lifecycleRestartCount, 2);
        expect(
          container.read(coreProcessOwnerProvider),
          CoreProcessOwner.direct,
        );

        // User clicks Start VPN and accepts UAC -> Launch #3 promotes to Helper.
        final startFuture = setupAction.setRunning(true);
        await pumpEventQueue();
        firstApplyRelease.complete();

        final results = await Future.wait([
          initialRestart,
          startFuture,
        ]).timeout(const Duration(seconds: 5));

        expect(results, [true, true]);
        expect(coreAction.lifecycleRestartCount, 3);
        expect(setupAction.coreStartOwners, [CoreProcessOwner.helper]);
        expect(
          container.read(coreProcessOwnerProvider),
          CoreProcessOwner.helper,
        );
        expect(
          container.read(authorizedTunEnableProvider),
          TunAuthorizationState.authorized,
        );
      },
    );

    test(
      'restartCore in safeMode with Direct Core resumes cleanly without aborting',
      () async {
        const directResult = CoreLifecycleResult(
          revision: 1,
          outcome: CoreLifecycleOutcome.applied,
          session: DesktopCoreSession(
            sessionId: 'direct-safe',
            lease: _FakeLease(CoreProcessOwner.direct),
            connectionGeneration: 1,
          ),
        );
        late _TestSetupAction setupAction;
        late _TestCoreAction coreAction;
        final container = ProviderContainer(
          overrides: [
            safeModeProvider.overrideWithValue(true),
            coreActionProvider.overrideWith(() {
              coreAction = _TestCoreAction()..restartResult = directResult;
              return coreAction;
            }),
            setupActionProvider.overrideWith(() {
              setupAction = _TestSetupAction()..helperRequired = true;
              return setupAction;
            }),
          ],
        );
        addTearDown(container.dispose);
        container
            .read(patchClashConfigProvider.notifier)
            .update((state) => state.copyWith.tun(enable: true));
        container.read(setupActionProvider);
        container.read(coreActionProvider);
        setupAction.resumeOnRestart();

        final applied = await coreAction.restartCore().timeout(
          const Duration(seconds: 5),
        );

        expect(applied, isTrue);
        expect(coreAction.lifecycleRestartCount, 1);
        expect(setupAction.setRunningCount, 1);
        expect(
          container.read(coreProcessOwnerProvider),
          CoreProcessOwner.direct,
        );
      },
    );
  });
}

class _FakeLease implements CoreProcessLease {
  @override
  final CoreProcessOwner owner;

  const _FakeLease(this.owner);

  @override
  String get sessionId => 'fake';

  @override
  int get pid => 1234;

  @override
  Future<CoreProcessStopResult> stop(Duration timeout) async =>
      const CoreProcessStopResult(stopped: true, exitConfirmed: true);
}

class _TestCoreAction extends CoreAction {
  int lifecycleRestartCount = 0;
  int initCoreCount = 0;
  Completer<CoreLifecycleResult>? restartCompleter;
  Completer<CoreLifecycleResult>? startCompleter;
  CoreLifecycleResult startResult = _restartResult;
  CoreLifecycleResult restartResult = _restartResult;

  @override
  Future<void> initCore() async {
    initCoreCount++;
  }

  @override
  Future<CoreLifecycleResult> startLifecycle() {
    return startCompleter?.future ?? Future.value(startResult);
  }

  @override
  Future<CoreLifecycleResult> restartLifecycle() {
    lifecycleRestartCount++;
    return restartCompleter?.future ?? Future.value(restartResult);
  }
}

class _ApplyRecordingSetupAction extends SetupAction {
  int applyCount = 0;

  @override
  void applyProfileDebounce({bool silence = false, bool force = false}) {
    applyCount++;
  }
}

class _MemoryScripts extends Scripts {
  @override
  Stream<List<Script>> build() => Stream.value(const []);

  @override
  void put(Script script) {
    state = AsyncData([...value.where((item) => item.id != script.id), script]);
  }

  @override
  void del(int id) {
    state = AsyncData([...value.where((item) => item.id != id)]);
  }
}

class _TestSetupAction extends SetupAction {
  int setRunningCount = 0;
  int applyProfileCount = 0;
  bool setRunningResult = true;
  bool helperRequired = false;
  Completer<void>? firstApplyStarted;
  Completer<void>? firstApplyCompleter;

  @override
  bool get isDesktopPlatform => true;

  @override
  bool get requiresHelperForTun => helperRequired;

  @override
  Future<bool> probeCoreAuthorization() async => true;

  @override
  Future<AuthorizeCode> authorizeCore() async => AuthorizeCode.none;

  @override
  Future<bool> setRunning(
    bool running, {
    bool initialize = false,
    bool allowCoreRestart = true,
  }) async {
    setRunningCount++;
    return setRunningResult;
  }

  @override
  Future<bool> applyProfile({
    bool silence = false,
    bool force = false,
    Future<void> Function()? preloadInvoke,
  }) async {
    applyProfileCount++;
    if (applyProfileCount == 1) {
      firstApplyStarted?.complete();
      await firstApplyCompleter?.future;
    }
    return true;
  }
}

const _restartResult = CoreLifecycleResult(
  revision: 1,
  outcome: CoreLifecycleOutcome.applied,
);

class _RestartRecordingCoreAction extends CoreAction {
  int restartCount = 0;
  bool restartResult = true;

  @override
  Future<bool> restartCore({bool forceRelaunch = false}) async {
    restartCount++;
    return restartResult;
  }
}

class _FailingRestartCoreAction extends CoreAction {
  @override
  Future<bool> restartCore({bool forceRelaunch = false}) async {
    throw _restartFailure;
  }
}

class _ScriptedCoreAction extends _TestCoreAction {
  final List<CoreLifecycleResult> _results;

  _ScriptedCoreAction(this._results);

  @override
  Future<CoreLifecycleResult> restartLifecycle() {
    final index = lifecycleRestartCount++;
    return Future.value(
      index < _results.length ? _results[index] : _results.last,
    );
  }
}

class _MidInitCrashCoreAction extends _TestCoreAction {
  _MidInitCrashCoreAction(CoreLifecycleResult result) {
    restartResult = result;
  }

  @override
  Future<void> initCore() async {
    initCoreCount++;
    // Simulate CoreManager.onCrash() firing during initCore.
    ref.read(coreStatusProvider.notifier).value = CoreStatus.disconnected;
    ref.read(setupActionProvider.notifier).onCoreLost();
  }
}

class _GatedFirstLaunchCoreAction extends _TestCoreAction {
  _GatedFirstLaunchCoreAction({
    required this.firstLaunchStarted,
    required this.firstLaunchRelease,
  });

  final Completer<void> firstLaunchStarted;
  final Completer<CoreLifecycleResult> firstLaunchRelease;

  @override
  Future<CoreLifecycleResult> restartLifecycle() {
    final call = ++lifecycleRestartCount;
    if (call == 1) {
      firstLaunchStarted.complete();
      return firstLaunchRelease.future;
    }
    return Future.value(_restartResult);
  }
}

class _CrashOnceThenScriptedCoreAction extends _ScriptedCoreAction {
  _CrashOnceThenScriptedCoreAction(super.results);

  @override
  Future<void> initCore() async {
    initCoreCount++;
    if (initCoreCount == 1) {
      ref.read(coreStatusProvider.notifier).value = CoreStatus.disconnected;
      ref.read(setupActionProvider.notifier).onCoreLost();
    }
  }
}

final _restartFailure = Exception('restart failed');

class _AuthorizationSetupAction extends SetupAction {
  final List<AuthorizeCode> authorizationResults;
  final Completer<AuthorizeCode>? pending;
  int authorizationRequestCount = 0;
  int probeRequestCount = 0;
  bool probeAuthorized = false;
  bool helperRequired = false;

  _AuthorizationSetupAction(this.authorizationResults, {this.pending});

  @override
  bool get isDesktopPlatform => true;

  @override
  bool get requiresHelperForTun => helperRequired;

  @override
  Future<bool> probeCoreAuthorization() async {
    probeRequestCount++;
    return probeAuthorized;
  }

  @override
  Future<AuthorizeCode> authorizeCore() async {
    final index = authorizationRequestCount++;
    final pending = this.pending;
    if (pending != null) {
      return pending.future;
    }
    return authorizationResults[index];
  }
}

class _DirectAbortProbeSetupAction extends SetupAction {
  int applyProfileCount = 0;
  bool? probedResultDuringApply;

  @override
  bool get isDesktopPlatform => true;

  @override
  bool get requiresHelperForTun => true;

  @override
  Future<bool> probeCoreAuthorization() async => true;

  @override
  Future<AuthorizeCode> authorizeCore() async => AuthorizeCode.none;

  @override
  Future<bool> applyProfile({
    bool silence = false,
    bool force = false,
    Future<void> Function()? preloadInvoke,
  }) async {
    applyProfileCount++;
    probedResultDuringApply = await probeTunAuthorization();
    return true;
  }
}

class _DirectToHelperSetupAction extends _AuthorizationSetupAction {
  final List<CoreProcessOwner?> coreStartOwners = [];
  int applyProfileCount = 0;
  Completer<void>? firstApplyStarted;
  Completer<void>? firstApplyRelease;

  _DirectToHelperSetupAction({
    List<AuthorizeCode> results = const [AuthorizeCode.none],
  }) : super(results) {
    helperRequired = true;
    probeAuthorized = true;
  }

  @override
  Future<void> setCoreRunning(bool running) async {
    if (running) {
      coreStartOwners.add(ref.read(coreProcessOwnerProvider));
    }
  }

  @override
  Future<bool> applyProfile({
    bool silence = false,
    bool force = false,
    Future<void> Function()? preloadInvoke,
  }) async {
    applyProfileCount++;
    if (applyProfileCount == 1) {
      firstApplyStarted?.complete();
      await firstApplyRelease?.future;
    }
    await probeTunAuthorization();
    await preloadInvoke?.call();
    return true;
  }
}

/// Hands off to a Core restart as `_start` does once TUN was just granted.
class _HandoffSetupAction extends _AuthorizationSetupAction {
  _HandoffSetupAction(super.authorizationResults);

  @override
  Future<bool> setRunning(
    bool running, {
    bool initialize = false,
    bool allowCoreRestart = true,
  }) async {
    if (running &&
        allowCoreRestart &&
        await ensureTunAuthorizedForStart() ==
            TunAuthorizationResult.needsCoreRestart) {
      return ref.read(coreActionProvider.notifier).restartCore();
    }
    return true;
  }
}

class _RaceSetupAction extends SetupAction {
  int applyProfileDebounceCount = 0;
  int resetCoreTrafficCount = 0;
  final transitions = <bool>[];
  Completer<bool>? startCompleter;
  Completer<bool>? stopCompleter;

  @override
  bool get requiresHelperForTun => false;

  @override
  Future<bool> probeCoreAuthorization() async => true;

  @override
  Future<AuthorizeCode> authorizeCore() async => AuthorizeCode.none;

  @override
  void applyProfileDebounce({bool silence = false, bool force = false}) {
    applyProfileDebounceCount++;
  }

  @override
  Future<bool> setCoreRunning(bool running) async {
    transitions.add(running);
    return running
        ? await startCompleter?.future ?? true
        : await stopCompleter?.future ?? true;
  }

  @override
  void resetCoreTraffic() {
    resetCoreTrafficCount++;
  }
}

class _InitializingSetupAction extends _RaceSetupAction {
  final _initializationCompleter = Completer<void>();

  void continueInitialization() {
    _initializationCompleter.complete();
  }

  @override
  Future<bool> applyProfile({
    bool silence = false,
    bool force = false,
    Future<void> Function()? preloadInvoke,
  }) async {
    await _initializationCompleter.future;
    await preloadInvoke?.call();
    return true;
  }
}

class _RaceCommonAction extends CommonAction {
  int updateTrafficCount = 0;

  @override
  Future<void> updateTraffic() async {
    updateTrafficCount++;
  }
}

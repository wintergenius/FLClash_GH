import 'dart:convert';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/manager/android_manager.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/plugins/service.dart';
import 'package:fl_clash/providers/action.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/database.dart';
import 'package:fl_clash/providers/state.dart';
import 'package:fl_clash/state.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/preferences.dart';
import '../helpers/test_app.dart';
import '../helpers/test_profiles.dart';

class _RecordingSetupAction extends SetupAction {
  static final requests = <bool>[];

  @override
  Future<bool> setRunning(
    bool running, {
    bool initialize = false,
    bool allowCoreRestart = true,
  }) async {
    requests.add(running);
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ProviderContainer container;
  late SharedPreferences store;

  setUp(() async {
    await mockPreferences();
    store = await SharedPreferences.getInstance();
    _RecordingSetupAction.requests.clear();
    container = ProviderContainer(
      overrides: [
        profilesProvider.overrideWith(TestProfiles.new),
        setupActionProvider.overrideWith(_RecordingSetupAction.new),
        // Bypassing private addresses computes the routes in Isolate.run, which
        // the fake clock never lets finish.
        networkSettingProvider.overrideWithBuild(
          (_, _) => const NetworkProps(bypassPrivateRoute: false),
        ),
      ],
    );
    globalState.container = container;
  });

  tearDown(() => container.dispose());

  Future<void> pumpAndroidManager(WidgetTester tester) async {
    await container.read(vpnOptionsProvider.future);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const TestApp(
          child: AndroidManager(child: SizedBox(key: Key('child'))),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('renders its child unchanged', (tester) async {
    await pumpAndroidManager(tester);

    expect(find.byKey(const Key('child')), findsOneWidget);
    expect(tester.takeException(), null);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a stop the service reports turns the running state off', (
    tester,
  ) async {
    await pumpAndroidManager(tester);
    final listener =
        tester.state(find.byType(AndroidManager)) as ServiceListener;

    listener.onServiceStopped();
    await tester.pump();

    expect(_RecordingSetupAction.requests, [false]);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a start the service gave up says why it turned off', (
    tester,
  ) async {
    loadAppLocalizations(const Locale('en'));
    await pumpAndroidManager(tester);
    final listener =
        tester.state(find.byType(AndroidManager)) as ServiceListener;

    listener.onServiceStopped(ServiceStartFailure.vpnPermission);
    await tester.pump();
    await tester.pump();

    expect(_RecordingSetupAction.requests, [false]);
    expect(
      find.text(currentAppLocalizations.vpnPermissionNotGranted),
      findsOneWidget,
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 10));
  });

  testWidgets('persists shared state after the debounce window', (
    tester,
  ) async {
    await pumpAndroidManager(tester);
    expect(store.getString('sharedState'), isNull);

    container.read(patchClashConfigProvider.notifier).value =
        const PatchClashConfig(testUrl: 'http://shared.test');
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();

    final raw = store.getString('sharedState');
    expect(raw, isNotNull);
    final restored = SharedState.fromJson(
      json.decode(raw!) as Map<String, Object?>,
    );
    expect(restored.onlyStatisticsProxy, isFalse);
    expect(tester.takeException(), null);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('does not persist when shared state is unchanged', (
    tester,
  ) async {
    await pumpAndroidManager(tester);

    container.read(appSettingProvider.notifier).value = const AppSettingProps();
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();

    expect(store.getString('sharedState'), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'onVpnRefreshed syncs newly auto-detected RU apps without promoting unconfirmed manual rejectList or VPN edits (RT2 P1-1)',
    (tester) async {
      final syncAction = _FakeRussianSyncSystemAction();
      final androidContainer = ProviderContainer(
        overrides: [
          androidPlatformProvider.overrideWithValue(true),
          profilesProvider.overrideWith(TestProfiles.new),
          setupActionProvider.overrideWith(_RecordingSetupAction.new),
          systemActionProvider.overrideWith(() => syncAction),
          networkSettingProvider.overrideWithBuild(
            (_, _) => const NetworkProps(bypassPrivateRoute: false),
          ),
        ],
      );
      addTearDown(androidContainer.dispose);
      globalState.container = androidContainer;

      androidContainer.read(vpnSettingProvider.notifier).value = const VpnProps(
        accessControlProps: AccessControlProps(
          enable: true,
          mode: AccessControlMode.rejectSelected,
          rejectList: ['ru.sberbankmobile'],
          autoRejectRussian: true,
        ),
      );
      final initial = await androidContainer.read(vpnOptionsProvider.future);
      androidContainer.read(runningVpnOptionsProvider.notifier).value = initial;

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: androidContainer,
          child: const TestApp(
            child: AndroidManager(child: SizedBox(key: Key('child'))),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final listener =
          tester.state(find.byType(AndroidManager)) as ServiceListener;

      // (a) Newly installed RU app triggers native refresh -> onVpnRefreshed runs
      // syncAutoRejectedRussianPackages(), updating BOTH runningVpnOptionsProvider
      // and vpnSettingProvider so no false restart banner appears.
      syncAction.detected = const ['ru.sberbankmobile', 'ru.newbank.app'];
      listener.onVpnRefreshed();
      await tester.pumpAndSettle();

      final afterAutoRu = await androidContainer.read(
        vpnOptionsProvider.future,
      );
      expect(
        androidContainer.read(vpnSettingProvider).accessControlProps.rejectList,
        const ['ru.newbank.app', 'ru.sberbankmobile'],
      );
      expect(
        androidContainer.read(runningVpnOptionsProvider)?.effective,
        afterAutoRu.effective,
      );

      // (b) User manually adds `com.custom.bank` without restarting VPN (not yet
      // active in ServiceConfig.vpnOptions). Even when a native refresh fires
      // (first with no new RU apps, then with a new RU app `ru.another.app`),
      // `com.custom.bank` MUST NOT be falsely promoted into runningVpnOptionsProvider!
      androidContainer
          .read(vpnSettingProvider.notifier)
          .update(
            (state) => state.copyWith(
              accessControlProps: state.accessControlProps.copyWith(
                rejectList: const [
                  'com.custom.bank',
                  'ru.newbank.app',
                  'ru.sberbankmobile',
                ],
              ),
            ),
          );
      final withManualEdit = await androidContainer.read(
        vpnOptionsProvider.future,
      );
      listener.onVpnRefreshed();
      await tester.pumpAndSettle();
      expect(
        androidContainer
            .read(runningVpnOptionsProvider)
            ?.accessControlProps
            .rejectList,
        const ['ru.newbank.app', 'ru.sberbankmobile'],
      );
      expect(
        androidContainer.read(runningVpnOptionsProvider)?.effective,
        isNot(withManualEdit.effective),
      );

      // Installing another RU app promotes ONLY `ru.another.app`, never `com.custom.bank`.
      syncAction.detected = const [
        'ru.sberbankmobile',
        'ru.newbank.app',
        'ru.another.app',
      ];
      listener.onVpnRefreshed();
      await tester.pumpAndSettle();
      final afterSecondRu = await androidContainer.read(
        vpnOptionsProvider.future,
      );
      expect(
        androidContainer.read(vpnSettingProvider).accessControlProps.rejectList,
        const [
          'com.custom.bank',
          'ru.another.app',
          'ru.newbank.app',
          'ru.sberbankmobile',
        ],
      );
      expect(
        androidContainer
            .read(runningVpnOptionsProvider)
            ?.accessControlProps
            .rejectList,
        const ['ru.another.app', 'ru.newbank.app', 'ru.sberbankmobile'],
      );
      expect(
        androidContainer.read(runningVpnOptionsProvider)?.effective,
        isNot(afterSecondRu.effective),
      );

      // (c) Cooldown catch-up (RT3 P1-1): _reloadPackages / AccessView default sync
      // (reconcileRunning: false) updates vpnSettingProvider ONLY, leaving
      // runningVpnOptionsProvider behind until native onVpnRefreshed() fires.
      syncAction.detected = const [
        'ru.sberbankmobile',
        'ru.newbank.app',
        'ru.another.app',
        'ru.cooldown.app',
      ];
      await androidContainer
          .read(systemActionProvider.notifier)
          .syncAutoRejectedRussianPackages();
      expect(
        androidContainer.read(vpnSettingProvider).accessControlProps.rejectList,
        const [
          'com.custom.bank',
          'ru.another.app',
          'ru.cooldown.app',
          'ru.newbank.app',
          'ru.sberbankmobile',
        ],
      );
      expect(
        androidContainer
            .read(runningVpnOptionsProvider)
            ?.accessControlProps
            .rejectList,
        const ['ru.another.app', 'ru.newbank.app', 'ru.sberbankmobile'],
      );
      listener.onVpnRefreshed();
      await tester.pumpAndSettle();
      expect(
        androidContainer
            .read(runningVpnOptionsProvider)
            ?.accessControlProps
            .rejectList,
        const [
          'ru.another.app',
          'ru.cooldown.app',
          'ru.newbank.app',
          'ru.sberbankmobile',
        ],
      );

      // (d) Unrelated pending VPN edit (ipv6: true) and manual removal are also never masked.
      androidContainer
          .read(vpnSettingProvider.notifier)
          .update(
            (state) => state.copyWith(
              ipv6: true,
              accessControlProps: state.accessControlProps.copyWith(
                rejectList: const [
                  'com.custom.bank',
                  'ru.another.app',
                  'ru.cooldown.app',
                  'ru.newbank.app',
                ],
                autoRejectExcludedList: const ['ru.sberbankmobile'],
              ),
            ),
          );
      syncAction.detected = const [
        'ru.sberbankmobile',
        'ru.newbank.app',
        'ru.another.app',
        'ru.cooldown.app',
        'ru.third.app',
      ];
      listener.onVpnRefreshed();
      await tester.pumpAndSettle();
      expect(androidContainer.read(runningVpnOptionsProvider)?.ipv6, isFalse);
      expect(
        androidContainer
            .read(runningVpnOptionsProvider)
            ?.accessControlProps
            .rejectList,
        contains('ru.sberbankmobile'),
      );
      expect(
        androidContainer
            .read(runningVpnOptionsProvider)
            ?.accessControlProps
            .rejectList,
        isNot(contains('com.custom.bank')),
      );

      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'initState syncs vpnSettingProvider ONLY while VPN is running so unrefreshed cold-reopen discoveries still prompt restart until onVpnRefreshed fires (RT4 P2-1)',
    (tester) async {
      final syncAction = _FakeRussianSyncSystemAction()
        ..detected = const ['ru.sberbankmobile', 'ru.rustore.updated'];
      final androidContainer = ProviderContainer(
        overrides: [
          androidPlatformProvider.overrideWithValue(true),
          profilesProvider.overrideWith(TestProfiles.new),
          setupActionProvider.overrideWith(_RecordingSetupAction.new),
          systemActionProvider.overrideWith(() => syncAction),
          networkSettingProvider.overrideWithBuild(
            (_, _) => const NetworkProps(bypassPrivateRoute: false),
          ),
        ],
      );
      addTearDown(androidContainer.dispose);
      globalState.container = androidContainer;

      androidContainer.read(vpnSettingProvider.notifier).value = const VpnProps(
        accessControlProps: AccessControlProps(
          enable: true,
          mode: AccessControlMode.rejectSelected,
          rejectList: ['ru.sberbankmobile'],
          autoRejectRussian: true,
        ),
      );
      final initial = await androidContainer.read(vpnOptionsProvider.future);
      androidContainer.read(runningVpnOptionsProvider.notifier).value = initial;

      // Mounting AndroidManager triggers initState() post-frame sync (reconcileRunning: false).
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: androidContainer,
          child: const TestApp(
            child: AndroidManager(child: SizedBox(key: Key('child'))),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final afterInitSync = await androidContainer.read(
        vpnOptionsProvider.future,
      );
      expect(
        androidContainer.read(vpnSettingProvider).accessControlProps.rejectList,
        const ['ru.rustore.updated', 'ru.sberbankmobile'],
      );
      // runningVpnOptionsProvider MUST remain at `ru.sberbankmobile` so VpnManager keeps
      // prompting a restart for packages discovered without VpnService.refresh().
      expect(
        androidContainer
            .read(runningVpnOptionsProvider)
            ?.accessControlProps
            .rejectList,
        const ['ru.sberbankmobile'],
      );
      expect(
        androidContainer.read(runningVpnOptionsProvider)?.effective,
        isNot(afterInitSync.effective),
      );

      // Once native onVpnRefreshed() fires (reconcileRunning: true), running catches up.
      final listener =
          tester.state(find.byType(AndroidManager)) as ServiceListener;
      listener.onVpnRefreshed();
      await tester.pumpAndSettle();
      expect(
        androidContainer
            .read(runningVpnOptionsProvider)
            ?.accessControlProps
            .rejectList,
        const ['ru.rustore.updated', 'ru.sberbankmobile'],
      );
      expect(
        androidContainer.read(runningVpnOptionsProvider)?.effective,
        afterInitSync.effective,
      );

      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  test(
    'Service dispatches vpnRefreshed method channel calls to listeners',
    () async {
      final svc = Service();
      var refreshedCount = 0;
      final listener = _RecordingServiceListener(() => refreshedCount++);
      svc.addListener(listener);
      addTearDown(() => svc.removeListener(listener));

      final encoded = const StandardMethodCodec().encodeMethodCall(
        const MethodCall('vpnRefreshed'),
      );
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage('$packageName/service', encoded, (_) {});

      expect(refreshedCount, 1);
    },
  );
}

class _RecordingServiceListener with ServiceListener {
  _RecordingServiceListener(this._onRefreshed);

  final VoidCallback _onRefreshed;

  @override
  void onVpnRefreshed() => _onRefreshed();
}

class _FakeRussianSyncSystemAction extends SystemAction {
  List<String> detected = const [];

  @override
  Future<List<String>> getRussianPackageNames() async => detected;

  @override
  Future<void> savePreferences() async {}
}

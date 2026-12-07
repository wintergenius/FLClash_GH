import 'package:fl_clash/common/system.dart';
import 'package:fl_clash/core/desktop/model.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/action.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/database.dart';
import 'package:fl_clash/state.dart';
import 'package:fl_clash/views/access_desktop.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/test_app.dart';
import '../helpers/test_profiles.dart';

class _ApplyingSetupAction extends SetupAction {
  int applyCount = 0;
  bool applyResult = true;

  @override
  Future<bool> applyProfile({
    bool silence = false,
    bool force = false,
    Future<void> Function()? preloadInvoke,
  }) async {
    applyCount++;
    return applyResult;
  }
}

class _ThrowingAuthorizeSetupAction extends SetupAction {
  int authorizeCalls = 0;

  @override
  Future<bool> authorizeTun() async {
    authorizeCalls++;
    throw StateError('helper restart failed');
  }
}

class _ThrowingCloseCoreAction extends CoreAction {
  int closeCount = 0;

  @override
  Future<void> closeConnections() async {
    closeCount++;
    throw StateError('core restarting');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'shows pending TUN permission copy instead of claiming TUN is off (EN & RU)',
    (tester) async {
      for (final (locale, expectedSubstring) in const [
        (Locale('en'), 'TUN permission is pending'),
        (Locale('ru'), 'Ожидается разрешение для TUN'),
      ]) {
        final container = ProviderContainer(
          overrides: [profilesProvider.overrideWith(TestProfiles.new)],
        );
        addTearDown(container.dispose);
        globalState.container = container;
        container.read(vpnSettingProvider.notifier).value = const VpnProps(
          accessControlProps: AccessControlProps(
            enable: true,
            rejectList: ['discord.exe'],
          ),
        );
        container
            .read(patchClashConfigProvider.notifier)
            .update((state) => state.copyWith.tun(enable: true));
        container.read(authorizedTunEnableProvider.notifier).value =
            TunAuthorizationState.none;

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: TestApp(locale: locale, child: const AccessDesktopView()),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.textContaining(expectedSubstring), findsOneWidget);
        expect(find.textContaining('TUN is off'), findsNothing);
        expect(find.textContaining('TUN выключен'), findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
      }
    },
  );

  testWidgets(
    'watches coreProcessOwnerProvider so an unelevated Direct Core still reports pending TUN permission',
    (tester) async {
      final container = ProviderContainer(
        overrides: [profilesProvider.overrideWith(TestProfiles.new)],
      );
      addTearDown(container.dispose);
      globalState.container = container;
      container.read(vpnSettingProvider.notifier).value = const VpnProps(
        accessControlProps: AccessControlProps(
          enable: true,
          rejectList: ['discord.exe'],
        ),
      );
      container
          .read(patchClashConfigProvider.notifier)
          .update((state) => state.copyWith.tun(enable: true));
      container.read(authorizedTunEnableProvider.notifier).value =
          TunAuthorizationState.authorized;
      container.read(coreProcessOwnerProvider.notifier).value =
          CoreProcessOwner.direct;

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const TestApp(
            locale: Locale('en'),
            child: AccessDesktopView(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      if (system.hasHelperService) {
        expect(
          find.textContaining('TUN permission is pending'),
          findsOneWidget,
        );

        container.read(coreProcessOwnerProvider.notifier).value =
            CoreProcessOwner.helper;
        await tester.pumpAndSettle();
      }

      expect(find.textContaining('TUN permission is pending'), findsNothing);
      expect(
        find.textContaining('non-tunneled applications go direct'),
        findsOneWidget,
      );

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'saving desktop per-app split clears dirty state even when closeConnections throws',
    (tester) async {
      final setupAction = _ApplyingSetupAction();
      final coreAction = _ThrowingCloseCoreAction();
      final container = ProviderContainer(
        overrides: [
          profilesProvider.overrideWith(TestProfiles.new),
          setupActionProvider.overrideWith(() => setupAction),
          coreActionProvider.overrideWith(() => coreAction),
        ],
      );
      addTearDown(container.dispose);
      globalState.container = container;
      container.read(vpnSettingProvider.notifier).value = const VpnProps(
        accessControlProps: AccessControlProps(
          enable: true,
          rejectList: ['discord.exe'],
        ),
      );
      container
          .read(patchClashConfigProvider.notifier)
          .update((state) => state.copyWith.tun(enable: true));
      container.read(authorizedTunEnableProvider.notifier).value =
          TunAuthorizationState.authorized;
      container.read(coreProcessOwnerProvider.notifier).value =
          CoreProcessOwner.helper;

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const TestApp(child: AccessDesktopView()),
        ),
      );
      await tester.pumpAndSettle();

      // Remove existing entry to mark the view dirty.
      await tester.tap(find.byTooltip('Remove'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('Save'), findsOneWidget);

      // Save: applyProfile succeeds, closeConnections throws -> caught, logged,
      // and _dirty is cleared cleanly with no unhandled exception.
      await tester.tap(find.byTooltip('Save'));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(setupAction.applyCount, 1);
      expect(coreAction.closeCount, 1);
      expect(find.byTooltip('Save'), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'toggling enable catches authorizeTun errors cleanly without leaving split enabled',
    (tester) async {
      final setupAction = _ThrowingAuthorizeSetupAction();
      final container = ProviderContainer(
        overrides: [
          profilesProvider.overrideWith(TestProfiles.new),
          setupActionProvider.overrideWith(() => setupAction),
        ],
      );
      addTearDown(container.dispose);
      globalState.container = container;
      container.read(vpnSettingProvider.notifier).value = const VpnProps(
        accessControlProps: AccessControlProps(enable: false),
      );

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const TestApp(
            locale: Locale('en'),
            child: AccessDesktopView(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Enable per-app tunneling'));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(setupAction.authorizeCalls, 1);
      expect(
        container.read(vpnSettingProvider).accessControlProps.enable,
        isFalse,
      );

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}

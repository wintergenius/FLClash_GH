import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yaml/yaml.dart';

void main() {
  group('Linux packaging teardown', () {
    for (final format in ['deb', 'rpm']) {
      test('$format removes the Helper unit only on a real uninstall', () {
        final config =
            loadYaml(
                  File(
                    'linux/packaging/$format/make_config.yaml',
                  ).readAsStringSync(),
                )
                as YamlMap;
        final scripts = (config['postuninstall_scripts'] as YamlList)
            .cast<String>();

        expect(scripts.first, contains('exit 0'));
        expect(
          scripts,
          contains('rm -f /etc/systemd/system/flclash-helper.service'),
        );
        expect(
          scripts.any((script) => script.contains('systemctl daemon-reload')),
          isTrue,
        );
      });
    }
  });

  test('rpm keeps the Core bytes the Helper was built against', () {
    final config =
        loadYaml(
              File('linux/packaging/rpm/make_config.yaml').readAsStringSync(),
            )
            as YamlMap;
    final macros = (config['spec_macros'] as YamlList).cast<String>();

    expect(macros, contains('%global debug_package %{nil}'));
    expect(macros, contains('%global __os_install_post %{nil}'));
  });

  group('Desktop URL scheme registration parity (RT P2-6)', () {
    for (final format in ['appimage', 'deb', 'rpm']) {
      test(
        'Linux $format registers only x-scheme-handler/flclash and drops clash/clashmeta keywords',
        () {
          final config =
              loadYaml(
                    File(
                      'linux/packaging/$format/make_config.yaml',
                    ).readAsStringSync(),
                  )
                  as YamlMap;
          final mimes = (config['supported_mime_type'] as YamlList)
              .cast<String>();
          final keywords = (config['keywords'] as YamlList)
              .cast<String>()
              .map((k) => k.toLowerCase())
              .toList();

          expect(mimes, ['x-scheme-handler/flclash']);
          expect(keywords, isNot(contains('clash')));
          expect(keywords, isNot(contains('clashmeta')));
        },
      );
    }

    test('macOS Info.plist registers only flclash URL scheme', () {
      final plist = File('macos/Runner/Info.plist').readAsStringSync();
      final match = RegExp(
        r'<key>CFBundleURLSchemes</key>\s*<array>([\s\S]*?)</array>',
      ).firstMatch(plist);
      expect(match, isNotNull);
      final schemes = RegExp(
        r'<string>([^<]+)</string>',
      ).allMatches(match!.group(1)!).map((m) => m.group(1)!).toList();

      expect(schemes, ['flclash']);
    });

    test(
      'Windows Inno Setup registers only flclash and cleans legacy clash/clashmeta HKCU schemes on install',
      () {
        final iss = File(
          'windows/packaging/exe/inno_setup.iss',
        ).readAsStringSync();
        final registrySection = RegExp(
          r'\[Registry\]([\s\S]*?)(?:\r?\n\[|\z)',
        ).firstMatch(iss);
        expect(registrySection, isNotNull);
        final registryText = registrySection!.group(1)!;
        expect(registryText, contains(r'Software\Classes\flclash'));
        expect(registryText, isNot(contains(r'Software\Classes\clash"')));
        expect(registryText, isNot(contains(r'Software\Classes\clash\')));
        expect(registryText, isNot(contains(r'Software\Classes\clashmeta')));

        final postInstallSection = RegExp(
          r'if CurStep = ssPostInstall then\s*begin([\s\S]*?)end;',
        ).firstMatch(iss);
        expect(postInstallSection, isNotNull);
        final postInstallBody = postInstallSection!.group(1)!;
        expect(postInstallBody, contains("RemoveUserUrlScheme('clash');"));
        expect(postInstallBody, contains("RemoveUserUrlScheme('clashmeta');"));
      },
    );
  });
}

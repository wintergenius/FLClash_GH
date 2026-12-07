import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';
import 'package:fl_clash/common/preferences.dart';
import 'package:fl_clash/common/print.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/plugins/app.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:rust_api/rust_api.dart' as rust_api;

const _fallbackPrefKey = 'ghosthop_hwid_fallback_v1';
const _brokenAndroidEmulatorId = '9774d56d682e549c';
final _asciiAlphaNumPattern = RegExp(r'[A-Za-z0-9]');

// Win32 HKEY_LOCAL_MACHINE = (HKEY)(ULONG_PTR)((LONG)0x80000002).
final int _hkeyLocalMachine = 0x80000002.toSigned(32);
const _rrfRtRegSz = 0x00000002;
const _errorSuccess = 0;

typedef _RegGetValueWNative =
    Int32 Function(
      IntPtr hkey,
      Pointer<Utf16> lpSubKey,
      Pointer<Utf16> lpValue,
      Uint32 dwFlags,
      Pointer<Uint32> pdwType,
      Pointer<Void> pvData,
      Pointer<Uint32> pcbData,
    );

typedef _RegGetValueWDart =
    int Function(
      int hkey,
      Pointer<Utf16> lpSubKey,
      Pointer<Utf16> lpValue,
      int dwFlags,
      Pointer<Uint32> pdwType,
      Pointer<Void> pvData,
      Pointer<Uint32> pcbData,
    );

_RegGetValueWDart? _regGetValueWFn;

_RegGetValueWDart _loadRegGetValueW() {
  return _regGetValueWFn ??= DynamicLibrary.open(
    'advapi32.dll',
  ).lookupFunction<_RegGetValueWNative, _RegGetValueWDart>('RegGetValueW');
}

String? _readWindowsRegistryString(String subKey, String valueName) {
  if (!Platform.isWindows) {
    return null;
  }
  final regGetValueW = _loadRegGetValueW();
  final subKeyPtr = subKey.toNativeUtf16();
  final valuePtr = valueName.toNativeUtf16();
  final cbData = calloc<Uint32>();
  try {
    final queryStatus = regGetValueW(
      _hkeyLocalMachine,
      subKeyPtr,
      valuePtr,
      _rrfRtRegSz,
      nullptr,
      nullptr,
      cbData,
    );
    final byteLen = cbData.value;
    if (queryStatus != _errorSuccess || byteLen <= 0) {
      return null;
    }
    final dataPtr = calloc<Uint8>(byteLen);
    try {
      final readStatus = regGetValueW(
        _hkeyLocalMachine,
        subKeyPtr,
        valuePtr,
        _rrfRtRegSz,
        nullptr,
        dataPtr.cast<Void>(),
        cbData,
      );
      if (readStatus != _errorSuccess || cbData.value <= 0) {
        return null;
      }
      final units = dataPtr.cast<Uint16>().asTypedList(cbData.value ~/ 2);
      var end = units.length;
      while (end > 0 && units[end - 1] == 0) {
        end--;
      }
      final nulIndex = units.indexOf(0);
      if (nulIndex >= 0 && nulIndex < end) {
        end = nulIndex;
      }
      final value = String.fromCharCodes(units, 0, end).trim();
      return value.isEmpty ? null : value;
    } finally {
      calloc.free(dataPtr);
    }
  } finally {
    calloc.free(cbData);
    calloc.free(valuePtr);
    calloc.free(subKeyPtr);
  }
}

int? _tryReadLocalMachineDword(String key, String value) {
  try {
    return rust_api.readLocalMachineDword(key: key, value: value);
  } catch (_) {
    return null;
  }
}

Future<int> _tryOsMajorVersion() async {
  try {
    return await rust_api.osMajorVersion();
  } catch (_) {
    return 0;
  }
}

Map<String, String> _readLinuxOsRelease() {
  final file = File('/etc/os-release');
  if (!file.existsSync()) {
    return const {};
  }
  final values = <String, String>{};
  for (final rawLine in file.readAsLinesSync()) {
    final line = rawLine.trim();
    if (line.isEmpty || line.startsWith('#')) {
      continue;
    }
    final eq = line.indexOf('=');
    if (eq <= 0) {
      continue;
    }
    final key = line.substring(0, eq).trim();
    var value = line.substring(eq + 1).trim();
    if (value.length >= 2 &&
        ((value.startsWith('"') && value.endsWith('"')) ||
            (value.startsWith("'") && value.endsWith("'")))) {
      value = value.substring(1, value.length - 1);
    }
    values[key] = value;
  }
  return values;
}

typedef DeviceMeta = ({String os, String verOs, String model});

/// Sanitizes arbitrary OS/model strings to printable ASCII `0x20..0x7E` (`<= 64`
/// chars). Falls back to [fallback] when empty or devoid of alphanumeric chars
/// (for example, a Cyrillic-only Windows computer name).
String sanitizeDeviceHeaderValue(
  String? raw, {
  required String fallback,
  int maxLength = 64,
}) {
  if (raw == null || raw.isEmpty) {
    return fallback;
  }
  final buffer = StringBuffer();
  var previousWasSpace = false;
  for (final unit in raw.codeUnits) {
    if (unit <= 0x20 || unit == 0x7F) {
      if (buffer.isNotEmpty && !previousWasSpace) {
        buffer.write(' ');
        previousWasSpace = true;
      }
      continue;
    }
    if (unit >= 0x21 && unit <= 0x7E) {
      buffer.writeCharCode(unit);
      previousWasSpace = false;
    }
  }
  var cleaned = buffer.toString().trim();
  if (cleaned.length > maxLength) {
    cleaned = cleaned.substring(0, maxLength).trimRight();
  }
  if (cleaned.isEmpty || !_asciiAlphaNumPattern.hasMatch(cleaned)) {
    return fallback;
  }
  return cleaned;
}

String computeGhostHopHwid({
  required String platformTag,
  required String rawId,
}) {
  final normalized = rawId.trim().toLowerCase();
  return sha256
      .convert(utf8.encode('ghosthop-hwid-v1:$platformTag:$normalized'))
      .toString();
}

String? readWindowsMachineGuidFromRegistry() {
  if (!Platform.isWindows) {
    return null;
  }
  try {
    return _readWindowsRegistryString(
      r'SOFTWARE\Microsoft\Cryptography',
      'MachineGuid',
    );
  } catch (error) {
    commonPrint.log(
      'readWindowsMachineGuid error: $error',
      logLevel: LogLevel.warning,
    );
  }
  return null;
}

class HwidManager {
  static HwidManager? _instance;

  HwidManager._internal();

  factory HwidManager() {
    _instance ??= HwidManager._internal();
    return _instance!;
  }

  Map<String, String>? _cachedHeaders;
  Future<Map<String, String>>? _pendingTask;

  @visibleForTesting
  String? Function() windowsMachineGuidReader =
      readWindowsMachineGuidFromRegistry;

  @visibleForTesting
  Future<String?> Function() androidIdReader = () async => app?.getAndroidId();

  @visibleForTesting
  Future<DeviceMeta> Function()? deviceMetaReaderOverride;

  @visibleForTesting
  void resetForTesting() {
    _cachedHeaders = null;
    _pendingTask = null;
    windowsMachineGuidReader = readWindowsMachineGuidFromRegistry;
    androidIdReader = () async => app?.getAndroidId();
    deviceMetaReaderOverride = null;
  }

  Future<Map<String, String>> getHeaders() {
    final cached = _cachedHeaders;
    if (cached != null) {
      return Future.value(cached);
    }
    return _pendingTask ??= _resolveHeaders().whenComplete(() {
      _pendingTask = null;
    });
  }

  Future<Map<String, String>> _resolveHeaders() async {
    final hwidResult = await _resolveHwid();
    final meta = await _resolveDeviceMeta();
    final headers = <String, String>{
      'x-hwid': hwidResult.hwid,
      'x-device-os': meta.os,
      'x-ver-os': meta.verOs,
      'x-device-model': meta.model,
    };
    if (hwidResult.cacheable) {
      _cachedHeaders = Map.unmodifiable(headers);
    }
    return headers;
  }

  Future<({String hwid, bool cacheable})> _resolveHwid() async {
    if (Platform.isWindows) {
      final guid = windowsMachineGuidReader()?.trim();
      if (guid != null && guid.isNotEmpty) {
        return (
          hwid: computeGhostHopHwid(platformTag: 'win', rawId: guid),
          cacheable: true,
        );
      }
    } else if (Platform.isAndroid) {
      final androidId = (await androidIdReader())?.trim().toLowerCase();
      if (androidId != null &&
          androidId.isNotEmpty &&
          androidId != _brokenAndroidEmulatorId) {
        return (
          hwid: computeGhostHopHwid(platformTag: 'and', rawId: androidId),
          cacheable: true,
        );
      }
    } else if (Platform.isLinux) {
      for (final path in const [
        '/etc/machine-id',
        '/var/lib/dbus/machine-id',
      ]) {
        try {
          final file = File(path);
          if (file.existsSync()) {
            final machineId = file.readAsStringSync().trim();
            if (machineId.isNotEmpty) {
              return (
                hwid: computeGhostHopHwid(platformTag: 'lin', rawId: machineId),
                cacheable: true,
              );
            }
          }
        } catch (_) {}
      }
    }

    final fallbackId = await _getOrCreateFallbackSeed();
    return (
      hwid: computeGhostHopHwid(
        platformTag: 'fallback',
        rawId: fallbackId.seed,
      ),
      cacheable: fallbackId.persisted,
    );
  }

  Future<({String seed, bool persisted})> _getOrCreateFallbackSeed() async {
    try {
      final isInit = await preferences.isInit.timeout(
        const Duration(seconds: 1),
        onTimeout: () => false,
      );
      if (isInit) {
        final existing = (await preferences.getString(
          _fallbackPrefKey,
        ))?.trim();
        if (existing != null && existing.isNotEmpty) {
          return (seed: existing, persisted: true);
        }
        final generated = _generateRandomHex(16);
        final saved = await preferences.setString(_fallbackPrefKey, generated);
        return (seed: generated, persisted: saved);
      }
    } catch (_) {}
    return (seed: _generateRandomHex(16), persisted: false);
  }

  String _generateRandomHex(int byteLength) {
    final rng = Random.secure();
    return List.generate(
      byteLength,
      (_) => rng.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  Future<DeviceMeta> _resolveDeviceMeta() async {
    final fallbackOs = switch (Platform.operatingSystem) {
      'windows' => 'Windows',
      'android' => 'Android',
      'macos' => 'macOS',
      'linux' => 'Linux',
      final other => sanitizeDeviceHeaderValue(other, fallback: 'Desktop'),
    };
    final fallbackModel = switch (Platform.operatingSystem) {
      'windows' => 'Windows PC',
      'android' => 'Android Device',
      'macos' => 'Mac',
      'linux' => 'Linux PC',
      _ => 'Device',
    };
    try {
      if (deviceMetaReaderOverride case final reader?) {
        final raw = await reader();
        return (
          os: sanitizeDeviceHeaderValue(raw.os, fallback: fallbackOs),
          verOs: sanitizeDeviceHeaderValue(raw.verOs, fallback: '1.0'),
          model: sanitizeDeviceHeaderValue(raw.model, fallback: fallbackModel),
        );
      }
      if (Platform.isWindows) {
        const currentVersionKey =
            r'SOFTWARE\Microsoft\Windows NT\CurrentVersion';
        final major = _tryReadLocalMachineDword(
          currentVersionKey,
          'CurrentMajorVersionNumber',
        );
        final minor = _tryReadLocalMachineDword(
          currentVersionKey,
          'CurrentMinorVersionNumber',
        );
        final build = _readWindowsRegistryString(
          currentVersionKey,
          'CurrentBuildNumber',
        );
        String ver;
        if (major != null &&
            minor != null &&
            build != null &&
            build.isNotEmpty) {
          ver = '$major.$minor.$build';
        } else {
          final majorFallback = await _tryOsMajorVersion();
          ver = majorFallback > 0
              ? '$majorFallback.0'
              : Platform.operatingSystemVersion;
        }
        return (
          os: 'Windows',
          verOs: sanitizeDeviceHeaderValue(ver, fallback: '10.0'),
          model: sanitizeDeviceHeaderValue(
            Platform.localHostname,
            fallback: 'Windows PC',
          ),
        );
      }
      if (Platform.isAndroid) {
        final info = await app?.getDeviceInfo();
        if (info != null) {
          final brand = info.manufacturer.trim();
          final modelRaw = info.model.trim();
          final combinedModel =
              brand.isNotEmpty &&
                  modelRaw.toLowerCase().startsWith(brand.toLowerCase())
              ? modelRaw
              : '$brand $modelRaw'.trim();
          return (
            os: 'Android',
            verOs: sanitizeDeviceHeaderValue(
              info.release,
              fallback: '${info.sdkInt}',
            ),
            model: sanitizeDeviceHeaderValue(
              combinedModel,
              fallback: 'Android Device',
            ),
          );
        }
      }
      if (Platform.isMacOS) {
        final major = await _tryOsMajorVersion();
        final ver = major > 0 ? '$major.0' : Platform.operatingSystemVersion;
        return (
          os: 'macOS',
          verOs: sanitizeDeviceHeaderValue(ver, fallback: '14.0'),
          model: sanitizeDeviceHeaderValue(
            Platform.localHostname,
            fallback: 'Mac',
          ),
        );
      }
      if (Platform.isLinux) {
        final osRelease = _readLinuxOsRelease();
        return (
          os: 'Linux',
          verOs: sanitizeDeviceHeaderValue(
            osRelease['VERSION_ID'],
            fallback: 'Linux',
          ),
          model: sanitizeDeviceHeaderValue(
            osRelease['PRETTY_NAME'],
            fallback: 'Linux PC',
          ),
        );
      }
    } catch (_) {}

    return (
      os: fallbackOs,
      verOs: sanitizeDeviceHeaderValue(
        Platform.operatingSystemVersion,
        fallback: '1.0',
      ),
      model: fallbackModel,
    );
  }
}

final hwidManager = HwidManager();

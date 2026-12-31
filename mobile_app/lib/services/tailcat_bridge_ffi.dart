import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';

import 'package:ffi/ffi.dart';

import 'tailcat_forwarder.dart';

typedef _StartNative = ffi.Int32 Function(ffi.Pointer<Utf8>, ffi.Int32);
typedef _StartDart = int Function(ffi.Pointer<Utf8>, int);
typedef _StopNative = ffi.Int32 Function();
typedef _StopDart = int Function();
typedef _ReconnectNative = ffi.Int32 Function();
typedef _ReconnectDart = int Function();
typedef _StatusNative = ffi.Int32 Function();
typedef _StatusDart = int Function();
typedef _PathInfoNative = ffi.Int32 Function(ffi.Pointer<Utf8>, ffi.Int32);
typedef _PathInfoDart = int Function(ffi.Pointer<Utf8>, int);

TailcatForwarder createTailcatForwarder() => AndroidTailcatBridge();

class AndroidTailcatBridge implements TailcatForwarder {
  ffi.DynamicLibrary? _library;
  _StartDart? _start;
  _StopDart? _stop;
  _ReconnectDart? _reconnect;
  _StatusDart? _status;
  _PathInfoDart? _pathInfo;
  int _localPort = 0;

  AndroidTailcatBridge() {
    if (!Platform.isAndroid) return;
    try {
      _library = ffi.DynamicLibrary.open('libtailcat_bridge.so');
      _start = _library!.lookupFunction<_StartNative, _StartDart>(
        'tc_bridge_start',
      );
      _stop = _library!.lookupFunction<_StopNative, _StopDart>(
        'tc_bridge_stop',
      );
      try {
        _reconnect = _library!.lookupFunction<_ReconnectNative, _ReconnectDart>(
          'tc_bridge_reconnect',
        );
      } catch (_) {
        _reconnect = null;
      }
      _status = _library!.lookupFunction<_StatusNative, _StatusDart>(
        'tc_bridge_status',
      );
      try {
        _pathInfo = _library!.lookupFunction<_PathInfoNative, _PathInfoDart>(
          'tc_bridge_path_info',
        );
      } catch (_) {
        _pathInfo = null;
      }
    } catch (_) {
      _library = null;
    }
  }

  @override
  bool get available => _library != null;

  @override
  int get status => _status?.call() ?? 0;

  @override
  Future<int?> start(String address, int remotePort) async {
    if (!available || !address.startsWith('tc')) return null;
    final nativeAddress = address.toNativeUtf8();
    try {
      final result = _start!(nativeAddress, remotePort);
      _localPort = result > 0 ? result : 0;
      return _localPort == 0 ? null : _localPort;
    } finally {
      calloc.free(nativeAddress);
    }
  }

  @override
  Future<void> stop() async {
    if (available) _stop!.call();
    _localPort = 0;
  }

  @override
  Future<bool> reconnect() async {
    if (!available || _localPort <= 0 || _reconnect == null) {
      return false;
    }
    return _reconnect!.call() == 0;
  }

  @override
  Future<TailcatPathInfo> getPathInfo() async {
    if (!available) {
      return const TailcatPathInfo(running: false, path: 'offline');
    }
    if (_pathInfo != null) {
      const bufSize = 512;
      final buf = calloc<ffi.Uint8>(bufSize);
      try {
        final written = _pathInfo!(buf.cast<Utf8>(), bufSize);
        if (written > 0) {
          final jsonStr = buf.cast<Utf8>().toDartString(length: written);
          final parsed = jsonDecode(jsonStr);
          if (parsed is Map) {
            return TailcatPathInfo(
              running: parsed['running'] == true,
              path: (parsed['path'] ?? 'offline').toString(),
              regionId: (parsed['region_id'] as num?)?.toInt() ?? 0,
              regionCode: (parsed['region_code'] ?? '').toString(),
            );
          }
        }
      } catch (_) {
      } finally {
        calloc.free(buf);
      }
    }
    final st = status;
    if (st == 2) return const TailcatPathInfo(running: true, path: 'direct');
    if (st == 1) return const TailcatPathInfo(running: true, path: 'relay');
    return const TailcatPathInfo(running: false, path: 'offline');
  }
}

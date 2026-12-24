import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:universal_ble/universal_ble.dart';

/// A `universal_ble` platform with one provisioning device that accepts writes
/// and never answers a read.
class SilentBlePlatform extends UniversalBlePlatform {
  final Completer<Uint8List> _read = Completer<Uint8List>();
  bool _connected = false;

  /// The `timeout` passed to the characteristic read.
  Duration? readTimeout;

  /// Whether the link was closed.
  bool disconnected = false;

  /// Fails the hung read, so universal_ble's queue moves on.
  void release() {
    if (readTimeout != null) _read.completeError(Exception('GATT: released'));
  }

  @override
  Future<void> connect(
    String deviceId, {
    Duration? connectionTimeout,
    bool autoConnect = false,
    ConnectionPlatformConfig? platformConfig,
  }) async {
    _connected = true;
    updateConnection(deviceId, true);
  }

  @override
  Future<void> disconnect(String deviceId) async {
    _connected = false;
    disconnected = true;
    updateConnection(deviceId, false);
  }

  @override
  Future<BleConnectionState> getConnectionState(String deviceId) async =>
      _connected
      ? BleConnectionState.connected
      : BleConnectionState.disconnected;

  @override
  Future<List<BleService>> discoverServices(
    String deviceId,
    bool withDescriptors, {
    DiscoverServicesPlatformConfig? platformConfig,
  }) async => [
    BleService('1775244d-6b43-439b-877c-060f2d9bed07', [
      BleCharacteristic('1775ff53-6b43-439b-877c-060f2d9bed07', const [], [
        BleDescriptor('2901'),
      ]),
    ]),
  ];

  @override
  Future<Uint8List> readDescriptorValue(
    String deviceId,
    String service,
    String characteristic,
    String descriptor, {
    Duration? timeout,
  }) async => utf8.encode('proto-ver');

  @override
  Future<void> writeValue(
    String deviceId,
    String service,
    String characteristic,
    Uint8List value,
    BleOutputProperty bleOutputProperty,
  ) async {}

  @override
  Future<Uint8List> readValue(
    String deviceId,
    String service,
    String characteristic, {
    Duration? timeout,
  }) {
    readTimeout = timeout;
    return _read.future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('SilentBlePlatform: ${invocation.memberName}');
}

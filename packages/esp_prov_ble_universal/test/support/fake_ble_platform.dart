import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:universal_ble/universal_ble.dart';

/// Computes a characteristic's read value from the bytes last written to it.
typedef Responder = FutureOr<List<int>> Function(Uint8List written);

/// In-memory `universal_ble` platform for contract tests.
///
/// Install with `UniversalBle.setInstance(FakeBlePlatform(...))`. Methods the
/// adapter never calls fall through to [noSuchMethod], so the fake keeps
/// compiling if a universal_ble 3.x release adds platform methods.
class FakeBlePlatform extends UniversalBlePlatform {
  /// Creates a fake with one connectable device exposing [services].
  new({
    this.services = const [],
    this.userDescriptions = const {},
    this.failingDescriptorReads = const {},
    this.responders = const {},
    this.adverts = const [],
    this.transactionDelay = Duration.zero,
    this.failDiscoverServices = false,
  });

  /// Services returned by `discoverServices`.
  final List<BleService> services;

  /// 0x2901 values keyed by characteristic UUID.
  final Map<String, String> userDescriptions;

  /// Characteristic UUIDs whose 0x2901 read throws.
  final Set<String> failingDescriptorReads;

  /// Read handlers keyed by characteristic UUID.
  final Map<String, Responder> responders;

  /// Advertisements emitted when scanning starts.
  final List<BleDevice> adverts;

  /// Makes `discoverServices` throw.
  final bool failDiscoverServices;

  /// Delay applied to each write, to expose interleaving.
  final Duration transactionDelay;

  /// Makes writes never complete until [releaseHung].
  bool hangWrites = false;

  /// Makes reads never complete until [releaseHung].
  bool hangReads = false;

  /// Runs inside `discoverServices`, before it returns. It may throw.
  Future<void> Function(String deviceId)? onDiscoverServices;

  /// The `connectionTimeout` passed to each connect.
  final List<Duration?> connectTimeouts = [];

  /// The `timeout` passed to each characteristic read.
  final List<Duration?> readTimeouts = [];

  final List<Completer<Never>> _hung = [];

  Future<Never> _hang() {
    final completer = Completer<Never>();
    _hung.add(completer);
    return completer.future;
  }

  /// Fails every hung write and read, so universal_ble's queue moves on.
  void releaseHung() {
    hangWrites = false;
    hangReads = false;
    for (final completer in _hung) {
      completer.completeError(Exception('GATT: released'));
    }
    _hung.clear();
  }

  /// Operation log: `connect`, `mtu 512`, `write <uuid> <hex>`, `read <uuid>`,
  /// `disconnect`, `startScan`, `stopScan`.
  final List<String> log = [];

  /// Platform options passed to the last `startScan`.
  PlatformConfig? lastScanConfig;

  /// Fails only the oldest hung write or read.
  void releaseFirstHung() =>
      _hung.removeAt(0).completeError(Exception('GATT: released'));

  /// Makes `disconnect` return without closing the link or reporting it, like
  /// a native stack that has not dropped it yet.
  bool slowDisconnect = false;

  final Map<String, Uint8List> _lastWritten = {};

  /// Lower-case ids: callers may spell one device in either case.
  final Set<String> _connected = {};

  bool _isConnected(String deviceId) =>
      _connected.contains(deviceId.toLowerCase());

  /// Simulates the peripheral dropping the link.
  void dropLink(String deviceId) {
    _connected.remove(deviceId.toLowerCase());
    updateConnection(deviceId, false);
  }

  @override
  Future<void> connect(
    String deviceId, {
    Duration? connectionTimeout,
    bool autoConnect = false,
    ConnectionPlatformConfig? platformConfig,
  }) async {
    log.add('connect');
    connectTimeouts.add(connectionTimeout);
    _connected.add(deviceId.toLowerCase());
    updateConnection(deviceId, true);
  }

  @override
  Future<void> disconnect(String deviceId) async {
    log.add('disconnect');
    if (slowDisconnect) return;
    _connected.remove(deviceId.toLowerCase());
    updateConnection(deviceId, false);
  }

  @override
  Future<BleConnectionState> getConnectionState(String deviceId) async =>
      _isConnected(deviceId)
      ? BleConnectionState.connected
      : BleConnectionState.disconnected;

  @override
  Future<int> requestMtu(String deviceId, int expectedMtu) async {
    log.add('mtu $expectedMtu');
    return expectedMtu;
  }

  @override
  Future<List<BleService>> discoverServices(
    String deviceId,
    bool withDescriptors, {
    DiscoverServicesPlatformConfig? platformConfig,
  }) async {
    await onDiscoverServices?.call(deviceId);
    if (failDiscoverServices) throw Exception('GATT: discovery failed');
    return services;
  }

  @override
  Future<Uint8List> readDescriptorValue(
    String deviceId,
    String service,
    String characteristic,
    String descriptor, {
    Duration? timeout,
  }) async {
    if (failingDescriptorReads.contains(characteristic)) {
      throw Exception('0x2901 read not supported');
    }
    return Uint8List.fromList(
      utf8.encode(userDescriptions[characteristic] ?? ''),
    );
  }

  @override
  Future<void> writeValue(
    String deviceId,
    String service,
    String characteristic,
    Uint8List value,
    BleOutputProperty bleOutputProperty,
  ) async {
    if (!_isConnected(deviceId)) throw Exception('GATT: not connected');
    log.add('write $characteristic ${utf8.decode(value)}');
    _lastWritten[characteristic] = value;
    if (hangWrites) await _hang();
    await Future<void>.delayed(transactionDelay);
  }

  @override
  Future<Uint8List> readValue(
    String deviceId,
    String service,
    String characteristic, {
    Duration? timeout,
  }) async {
    log.add('read $characteristic');
    if (!_isConnected(deviceId)) throw Exception('GATT: not connected');
    readTimeouts.add(timeout);
    if (hangReads) await _hang();
    final responder = responders[characteristic] ?? (w) => w;
    return Uint8List.fromList(
      await responder(_lastWritten[characteristic] ?? Uint8List(0)),
    );
  }

  @override
  Future<void> startScan({
    ScanFilter? scanFilter,
    PlatformConfig? platformConfig,
  }) async {
    log.add('startScan');
    lastScanConfig = platformConfig;
    adverts.forEach(updateScanResult);
  }

  @override
  Future<void> stopScan() async => log.add('stopScan');

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('FakeBlePlatform: ${invocation.memberName}');
}

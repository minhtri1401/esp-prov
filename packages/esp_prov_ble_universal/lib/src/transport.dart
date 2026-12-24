import 'dart:async';

import 'package:esp_prov_ble_universal/src/endpoint_discovery.dart';
import 'package:esp_prov_core/esp_prov_core.dart';
import 'package:flutter/foundation.dart';
import 'package:universal_ble/universal_ble.dart';

/// Service UUID ESP-IDF protocomm_ble uses when the application sets none.
const defaultServiceUuid = '1775244d-6b43-439b-877c-060f2d9bed07';

/// Service UUID the ESP-IDF provisioning examples set (esp_prov's fallback).
const exampleServiceUuid = '021a9004-0382-4aea-bff4-6b3f1c5adfb4';

const _bluetoothBaseSuffix = '-0000-1000-8000-00805f9b34fb';

/// Added to `requestTimeout` for the BLE commands, so that the timer of
/// `EspSession`, started a little earlier with the same value, fires first and
/// the caller gets `ProvTimeout` rather than [TransportException].
const _timeoutGrace = Duration(seconds: 1);

/// Picks the provisioning service: the advertised UUID, then
/// [defaultServiceUuid], then [exampleServiceUuid], then the only
/// non-standard service if exactly one exists. Returns null otherwise.
BleService? pickProvisioningService(
  List<BleService> services,
  String? advertisedServiceUuid,
) {
  BleService? byUuid(String? uuid) {
    if (uuid == null || uuid.isEmpty) return null;
    final wanted = BleUuidParser.stringOrNull(uuid);
    for (final s in services) {
      if (BleUuidParser.string(s.uuid) == wanted) return s;
    }
    return null;
  }

  final custom = [
    for (final s in services)
      if (!BleUuidParser.string(s.uuid).endsWith(_bluetoothBaseSuffix)) s,
  ];
  return byUuid(advertisedServiceUuid) ??
      byUuid(defaultServiceUuid) ??
      byUuid(exampleServiceUuid) ??
      (custom.length == 1 ? custom.single : null);
}

/// A [ProvTransport] over a `universal_ble` connection.
///
/// Each [send] is a write-with-response followed by a read of the same
/// characteristic. Calls are serialised so transactions never interleave.
final class UniversalBleTransport implements ProvTransport {
  new _(this.deviceId, this.serviceUuid, EndpointMap map, this._sendLimit)
    : _characteristics = map.characteristics,
      warnings = List.unmodifiable(map.warnings) {
    _connectionSubscription = UniversalBle.connectionStream(deviceId)
        .listen((connected) {
          if (!connected) _markDisconnected();
        });
  }

  /// Connects to [deviceId], requests a 512-byte MTU on Android, discovers
  /// services and maps endpoint names to characteristics.
  ///
  /// [timeout] limits the connection attempt. An earlier write or read for
  /// [deviceId] that has not finished is waited for first, within the same
  /// limit, so that it cannot run on the new link.
  ///
  /// [requestTimeout] limits each [send]; the write and the read share it, plus
  /// 1 second of grace. Give `EspSession.open` the same value, so that a silent
  /// device fails with `ProvTimeout`. A longer `session.request(timeout:)` is
  /// still capped by this value.
  ///
  /// Throws [TransportException] when an earlier command does not finish in
  /// time, the connection fails or no provisioning service is found.
  static Future<UniversalBleTransport> connect(
    String deviceId, {
    String? advertisedServiceUuid,
    Duration timeout = const Duration(seconds: 20),
    Duration requestTimeout = const Duration(seconds: 30),
  }) async {
    final left = await _waitForEarlierSends(deviceId, timeout);
    try {
      await UniversalBle.connect(deviceId, timeout: left);
    } on Object catch (e) {
      throw TransportException('Could not connect to $deviceId.', cause: e);
    }
    try {
      if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
        try {
          await UniversalBle.requestMtu(deviceId, 512);
        } on Object catch (_) {
          // Best effort: the firmware also supports long writes.
        }
      }
      final services = await UniversalBle.discoverServices(
        deviceId,
        withDescriptors: true,
      );
      final service = pickProvisioningService(services, advertisedServiceUuid);
      if (service == null) {
        throw TransportException(
          'No provisioning service found on $deviceId '
          '(services: ${services.map((s) => s.uuid).join(', ')}).',
        );
      }
      final serviceUuid = BleUuidParser.string(service.uuid);
      final map = await discoverEndpoints(
        service,
        (characteristic) => UniversalBle.readDescriptor(
          deviceId,
          serviceUuid,
          characteristic,
          userDescriptionUuid,
        ),
      );
      return UniversalBleTransport._(
        deviceId,
        serviceUuid,
        map,
        requestTimeout + _timeoutGrace,
      );
    } on Object catch (e) {
      try {
        await UniversalBle.disconnect(deviceId);
      } on Object {
        // Best effort: the original error must win.
      }
      if (e is ProvException) rethrow;
      throw TransportException('Connecting to $deviceId failed: $e', cause: e);
    }
  }

  /// Writes and reads handed to universal_ble and not yet finished, by
  /// canonical device id. A running command is not interrupted by a disconnect.
  static final Map<String, Set<Future<void>>> _unfinished = {};

  static Future<T> _track<T>(String deviceId, Future<T> command) {
    final id = UniversalBle.canonicalDeviceId(deviceId);
    late final Future<void> settled;
    void forget() {
      final pending = _unfinished[id]?..remove(settled);
      if (pending != null && pending.isEmpty) _unfinished.remove(id);
    }

    settled = command.then<void>(
      (_) => forget(),
      onError: (Object _) => forget(),
    );
    (_unfinished[id] ??= {}).add(settled);
    return command;
  }

  /// Waits until [deviceId] has no unfinished command and returns what is left
  /// of [timeout].
  static Future<Duration> _waitForEarlierSends(
    String deviceId,
    Duration timeout,
  ) async {
    final id = UniversalBle.canonicalDeviceId(deviceId);
    if (!_unfinished.containsKey(id)) return timeout;
    TransportException gaveUp() => TransportException(
      'Could not connect to $deviceId: an earlier command for this device '
      'has not finished.',
    );
    final elapsed = Stopwatch()..start();
    Duration left() {
      final rest = timeout - elapsed.elapsed;
      if (rest <= Duration.zero) throw gaveUp();
      return rest;
    }

    // Another transport of this device may hand over more while we wait.
    while (_unfinished.containsKey(id)) {
      await Future.wait<void>([...?_unfinished[id]])
          .timeout(left(), onTimeout: () => throw gaveUp());
    }
    return left();
  }

  /// Platform device id.
  final String deviceId;

  /// UUID of the provisioning service in use.
  final String serviceUuid;

  /// Problems found during endpoint discovery, e.g. unnamed characteristics.
  final List<String> warnings;

  /// Time limit of one [send], shared by its write and its read.
  final Duration _sendLimit;

  final Map<String, String> _characteristics;
  final SerialQueue _queue = SerialQueue();
  final StreamController<void> _disconnects =
      StreamController<void>.broadcast();
  late final StreamSubscription<bool> _connectionSubscription;
  bool _connected = true;

  @override
  Set<String> get endpoints => _characteristics.keys.toSet();

  /// The characteristic UUID mapped to [endpoint], if any.
  String? characteristicFor(String endpoint) => _characteristics[endpoint];

  @override
  Stream<void> get onDisconnected => _disconnects.stream;

  @override
  Future<Uint8List> send(String endpoint, Uint8List request) =>
      _queue.run(() async {
        if (!_connected) throw const DeviceDisconnected();
        final characteristic = _characteristics[endpoint];
        if (characteristic == null) throw UnknownEndpoint(endpoint);
        try {
          final elapsed = Stopwatch()..start();
          await _track(
            deviceId,
            UniversalBle.write(
              deviceId,
              serviceUuid,
              characteristic,
              request,
              timeout: _sendLimit,
            ),
          );
          if (!_connected) throw const DeviceDisconnected();
          final left = _sendLimit - elapsed.elapsed;
          return await _track(
            deviceId,
            UniversalBle.read(
              deviceId,
              serviceUuid,
              characteristic,
              timeout: left > Duration.zero
                  ? left
                  : const Duration(milliseconds: 1),
            ),
          );
        } on Object catch (e) {
          // A disconnect of this device cancels the commands still waiting in
          // universal_ble's queue, before the link is reported down. Give the
          // report a moment; `clearQueue` cancels too and leaves the link up.
          if (_connected &&
              e is UniversalBleException &&
              e.code == UniversalBleErrorCode.operationCancelled) {
            await onDisconnected.first.timeout(
              const Duration(seconds: 1),
              onTimeout: () {},
            );
          }
          // The GATT error can arrive before the disconnect event; ask the
          // platform so a dropped link is always reported as a disconnect.
          if (_connected && !await _stillConnected()) _markDisconnected();
          if (!_connected) throw const DeviceDisconnected();
          throw TransportException(
            'BLE transaction on $endpoint failed.',
            cause: e,
          );
        }
      });

  /// Asks in a queue of its own, so a hung read or write does not hold the
  /// question back. The id must differ from `global` and from the device id,
  /// which universal_ble uses for its own queues.
  Future<bool> _stillConnected() async {
    try {
      return await UniversalBle.getConnectionState(
            deviceId,
            queueId: 'esp_prov.state.$deviceId',
          ) ==
          BleConnectionState.connected;
    } on Object catch (_) {
      return false;
    }
  }

  @override
  Future<void> disconnect() async {
    if (!_connected) return;
    _markDisconnected();
    await UniversalBle.disconnect(deviceId);
  }

  void _markDisconnected() {
    if (!_connected) return;
    _connected = false;
    _disconnects.add(null);
    unawaited(_connectionSubscription.cancel());
  }
}

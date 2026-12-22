import 'dart:async';

import 'package:esp_prov_ble_universal/esp_prov_ble_universal.dart';
import 'package:esp_prov_core/esp_prov_core.dart';

/// Scans for provisioning devices and opens sessions with them.
final class EspProvisioning {
  /// Creates the entry point. Uses `universal_ble` unless a [scanner] is
  /// given (tests, or another BLE stack).
  new({ProvScanner? scanner})
    : _scanner = scanner ?? const UniversalBleScanner();

  final ProvScanner _scanner;

  /// Emits each device whose name starts with [namePrefix]
  /// (case-insensitive) once. Cancel the subscription to stop scanning.
  Stream<EspDevice> scan({String namePrefix = 'PROV_'}) =>
      _scanner.scan(namePrefix: namePrefix).map(EspDevice.new);

  /// Scans until a device named exactly [name] (case-insensitive) appears,
  /// e.g. the `name` from a [ProvQrPayload]. The scan stops either way.
  ///
  /// Throws [TransportException] if none is seen within [timeout].
  Future<EspDevice> findDevice(
    String name, {
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final wanted = name.toLowerCase();
    final found = Completer<EspDevice>();
    void fail(Object error) {
      if (!found.isCompleted) found.completeError(error);
    }

    final subscription = scan(namePrefix: name).listen(
      (device) {
        if (device.name.toLowerCase() == wanted && !found.isCompleted) {
          found.complete(device);
        }
      },
      onError: fail,
      onDone: () =>
          fail(TransportException('Scan ended before "$name" was found.')),
    );
    final timer = Timer(
      timeout,
      () => fail(TransportException('Device "$name" not found in $timeout.')),
    );
    try {
      return await found.future;
    } finally {
      timer.cancel();
      await subscription.cancel();
    }
  }
}

/// A provisioning device found by [EspProvisioning.scan].
final class EspDevice {
  /// Wraps a transport-level [DiscoveredDevice].
  new(this.discovered);

  /// The underlying transport-level device.
  final DiscoveredDevice discovered;

  /// Platform device id.
  String get id => discovered.id;

  /// Advertised name, e.g. `PROV_1A2B3C`.
  String get name => discovered.name;

  /// Signal strength of the last advertisement.
  int? get rssi => discovered.rssi;

  /// Connects, reads `proto-ver`, runs the handshake for the scheme the
  /// firmware declares and returns the session. The link is closed again if
  /// any step fails.
  ///
  /// [requestTimeout] bounds each message of the handshake, and is the
  /// session's default request limit. It does not cover the BLE connection
  /// attempt, which has its own limit. If `connect` fails, closing the link can
  /// take up to one more [requestTimeout].
  ///
  /// With the default BLE scanner, this one setting also limits the BLE writes
  /// and reads of each message, so a longer `session.request(timeout:)` is
  /// still capped by it. A custom scanner's transport keeps its own limits.
  ///
  /// Reconnecting to a device whose last request is still hanging waits for
  /// that request, and throws [TransportException] if it has not finished
  /// within the connection limit. Trying again later works.
  ///
  /// [onLog] receives a [ProvLogEvent] for each message and milestone of the
  /// session. Events never contain payloads or credentials.
  ///
  /// See [EspSession.open] for the errors thrown.
  Future<EspSession> connect({
    ProvCredentials? credentials,
    Duration requestTimeout = const Duration(seconds: 30),
    void Function(ProvLogEvent event)? onLog,
  }) async {
    final device = discovered;
    final transport = device is UniversalBleDevice
        ? await device.connect(requestTimeout: requestTimeout)
        : await device.connect();
    try {
      return await EspSession.open(
        transport,
        credentials: credentials,
        requestTimeout: requestTimeout,
        onLog: onLog,
      );
    } on Object {
      try {
        await transport.disconnect().timeout(requestTimeout);
      } on Object {
        // Best effort: the original error wins.
      }
      rethrow;
    }
  }
}

import 'dart:async';
import 'dart:typed_data';

import 'package:esp_prov_core/esp_prov_core.dart';

import '../support/fake_device.dart';

/// Wraps a [FakeDevice] so a test can make single sends hang or fail.
final class HangingTransport implements ProvTransport {
  new(this.device);

  final FakeDevice device;

  /// Returns a future to use instead of the device, or null to pass through.
  /// `nth` counts the sends to that endpoint, starting at 1.
  Future<Uint8List>? Function(String endpoint, int nth)? intercept;

  /// Replaces [disconnect] when set.
  Future<void> Function()? onDisconnect;

  final Map<String, int> sends = {};

  /// The bytes of the latest send, readable from [intercept].
  late Uint8List lastRequest;

  @override
  Set<String> get endpoints => device.endpoints;

  @override
  Stream<void> get onDisconnected => device.onDisconnected;

  @override
  Future<void> disconnect() => onDisconnect?.call() ?? device.disconnect();

  @override
  Future<Uint8List> send(String endpoint, Uint8List request) {
    final nth = sends[endpoint] = (sends[endpoint] ?? 0) + 1;
    lastRequest = request;
    return intercept?.call(endpoint, nth) ?? device.send(endpoint, request);
  }
}

/// A future that never completes.
Future<Uint8List> never() => Completer<Uint8List>().future;

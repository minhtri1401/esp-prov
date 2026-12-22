import 'dart:async';
import 'dart:typed_data';

import 'package:esp_prov_core/src/errors/prov_exception.dart';
import 'package:esp_prov_core/src/flows/thread_models.dart';
import 'package:esp_prov_core/src/testing/fake_access_point.dart';
import 'package:esp_prov_core/src/testing/fake_device.dart';
import 'package:esp_prov_core/src/testing/fake_network.dart';
import 'package:esp_prov_core/src/transport/prov_transport.dart';

/// A provisioning device simulated in memory, with Security 0, 1 and 2,
/// Wi-Fi, Thread, `prov-ctrl` and custom endpoints.
///
/// **Experimental:** may change in any release. Use it in tests and demos,
/// never in production. Its randomness is fixed, so it offers no security.
///
/// The link starts up and, once down, stays down: create a new device to
/// connect again. As with real firmware, a wrong proof of possession or
/// password drops the link.
///
/// Differences from firmware:
/// * It stays connected after joining a network; call [dropLink] to imitate
///   the firmware's auto-stop.
/// * It accepts new credentials after a failed attempt without a reset.
/// * It ignores the BSSID and channel sent with the credentials.
final class FakeProvDevice implements ProvTransport {
  /// Creates a device.
  ///
  /// [securityVersion] is 0, 1 or 2. [pop] is used by Security 1 (empty means
  /// the device reports `no_pop`), [username] and [password] by Security 2.
  ///
  /// The device reports the `thread_prov` capability only when
  /// [threadNetworks] or [threadDataset] is given. It attaches with
  /// [threadDataset] and rejects every other dataset.
  ///
  /// [customEndpoints] maps endpoint names to handlers that receive the
  /// decrypted request and return the plaintext response.
  ///
  /// [statusPolls] is how many connection status polls are answered "still
  /// connecting" before the result.
  ///
  /// Throws [ArgumentError] for another [securityVersion] or a custom
  /// endpoint that uses a built-in name.
  new({
    int securityVersion = 2,
    int securityPatchVersion = 1,
    String pop = 'abcd1234',
    String username = 'wifiprov',
    String password = 'abcd1234',
    List<FakeAccessPoint> accessPoints = const [
      FakeAccessPoint(
        ssid: 'HomeNetwork',
        passphrase: 'password123',
        rssi: -42,
      ),
      FakeAccessPoint(
        ssid: 'Office',
        passphrase: 'officepass',
        rssi: -61,
        channel: 11,
      ),
      FakeAccessPoint(
        ssid: 'CafeGuest',
        rssi: -73,
        channel: 1,
        authMode: .open,
      ),
    ],
    List<ThreadNetwork> threadNetworks = const [],
    Uint8List? threadDataset,
    Map<String, FutureOr<List<int>> Function(Uint8List request)>
        customEndpoints =
        const {},
    int statusPolls = 1,
  }) {
    if (securityVersion < 0 || securityVersion > 2) {
      throw ArgumentError.value(
        securityVersion,
        'securityVersion',
        'must be 0, 1 or 2',
      );
    }
    const builtIn = {
      ProvEndpoints.protoVer,
      ProvEndpoints.session,
      ProvEndpoints.config,
      ProvEndpoints.scan,
      ProvEndpoints.ctrl,
    };
    for (final name in customEndpoints.keys) {
      if (builtIn.contains(name)) {
        throw ArgumentError.value(name, 'customEndpoints', 'is built in');
      }
    }
    final network = FakeNetwork(
      accessPoints: List.of(accessPoints),
      threadNetworks: List.of(threadNetworks),
      threadDataset: threadDataset == null
          ? null
          : Uint8List.fromList(threadDataset),
      statusPolls: statusPolls,
    );
    final thread = threadNetworks.isNotEmpty || threadDataset != null;
    _device = FakeDevice(
      protoVer: protoVerJson(
        secVer: securityVersion,
        secPatchVer: securityPatchVersion,
        caps: [
          if (securityVersion == 0) 'no_sec',
          if (securityVersion == 1 && pop.isEmpty) 'no_pop',
          'wifi_scan',
          'wifi_prov',
          if (thread) ...['thread_scan', 'thread_prov'],
        ],
      ),
      pop: pop,
      username: username,
      password: password,
      extraEndpoints: customEndpoints.keys.toSet(),
      handlers: {
        ProvEndpoints.scan: network.scan,
        ProvEndpoints.config: network.config,
        ProvEndpoints.ctrl: network.ctrl,
        ...customEndpoints,
      },
    );
  }

  late final FakeDevice _device;

  /// Endpoints that never answer, to test timeouts and cancelling. A request
  /// sent to one of them waits until the link drops and then fails with
  /// [DeviceDisconnected]. Changes apply to requests sent afterwards.
  final Set<String> unresponsiveEndpoints = {};

  /// Whether the link is up.
  bool get isConnected => _device.isConnected;

  /// Simulates the link dropping, e.g. the device going out of range.
  void dropLink() => _device.dropLink();

  @override
  Set<String> get endpoints => _device.endpoints;

  @override
  Stream<void> get onDisconnected => _device.onDisconnected;

  @override
  Future<Uint8List> send(String endpoint, Uint8List request) async {
    if (isConnected && unresponsiveEndpoints.contains(endpoint)) {
      await onDisconnected.first;
      throw const DeviceDisconnected();
    }
    return await _device.send(endpoint, request);
  }

  @override
  Future<void> disconnect() => _device.disconnect();
}

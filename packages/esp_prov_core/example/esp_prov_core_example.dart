// Provisions a fake device from a QR code, no hardware needed:
//
//   dart run example/esp_prov_core_example.dart
//
// With a real device, pass a connected transport (for example from
// esp_prov_ble_universal) to `provision` in place of the FakeProvDevice.
// ignore_for_file: avoid_print
import 'dart:convert';

import 'package:esp_prov_core/esp_prov_core.dart';
import 'package:esp_prov_core/testing.dart';

Future<void> provision(
  ProvTransport transport,
  ProvCredentials credentials,
) async {
  final session = await EspSession.open(
    transport,
    credentials: credentials,
    // Step names and byte counts, never payloads. Debug events are one per
    // message, too many for a demo.
    onLog: (event) {
      if (event.level != ProvLogLevel.debug) print(event);
    },
  );
  print('Session open with Security ${session.securityVersion}.');
  try {
    // An endpoint your firmware registers next to the standard ones. Use it
    // before provisioning: real firmware disconnects soon after joining.
    final reply = await session
        .custom('custom-data')
        .send(utf8.encode('hello'));
    print('custom-data answered: ${utf8.decode(reply)}');

    print('Networks the device can see:');
    for (final network in await session.wifi.scan()) {
      print('  ${network.ssid} (${network.rssi} dBm)');
    }

    final states = session.wifi.provision(
      ssid: 'HomeNetwork',
      passphrase: 'password123',
      pollInterval: const Duration(milliseconds: 100),
    );
    await for (final state in states) {
      print(switch (state) {
        WifiApplying() => 'Sending the Wi-Fi credentials...',
        WifiConnecting() => 'The device is connecting...',
        WifiAttemptFailed(:final attemptsRemaining) =>
          'Attempt failed, $attemptsRemaining left.',
        WifiConnected(:final ssid, :final ip4) =>
          'Connected to $ssid with address $ip4.',
        WifiFailed(:final reason, :final error) =>
          'Provisioning failed: ${reason.name}.'
              '${error == null ? '' : ' $error'}',
      });
    }
  } finally {
    await session.close();
  }
}

Future<void> main() async {
  final qr = ProvQrPayload.parse(
    '{"ver":"v1","name":"PROV_1A2B3C","username":"wifiprov",'
    '"pop":"abcd1234","transport":"ble"}',
  );
  print('Device ${qr.name} needs ${qr.credentials.kind} credentials.');

  // Stands in for scanning for qr.name over BLE and connecting to it.
  final device = FakeProvDevice(
    customEndpoints: {
      'custom-data': (request) =>
          utf8.encode('you said "${utf8.decode(request)}"'),
    },
  );
  await provision(device, qr.credentials);
}

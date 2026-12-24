// Finds a provisioning device over BLE, connects to it and sends Wi-Fi
// credentials. Needs a real device nearby, and it does not run on its own:
// copy it into a Flutter app that already holds the Bluetooth permissions
// (this package does not request them). For a full example app, see the
// esp_prov package.
// ignore_for_file: avoid_print
import 'package:esp_prov_ble_universal/esp_prov_ble_universal.dart';
import 'package:esp_prov_core/esp_prov_core.dart';
import 'package:flutter/widgets.dart';

// Proof of possession from the device's QR code. Replace it with your own.
const _pop = 'abcd1234';

// Limits the scan, each BLE request and the handshake.
const _requestTimeout = Duration(seconds: 20);

Future<void> main() async {
  // The BLE plugin needs the Flutter binding before it is used.
  WidgetsFlutterBinding.ensureInitialized();

  // scan() finds names starting with PROV_. The timeout goes on the stream,
  // so a timed-out scan stops scanning.
  final device = await const UniversalBleScanner()
      .scan()
      .timeout(_requestTimeout)
      .first;
  print('Found ${device.name}.');

  final transport = await device.connect(requestTimeout: _requestTimeout);
  final EspSession session;
  try {
    session = await EspSession.open(
      transport,
      credentials: const ProvCredentials.pop(_pop),
      requestTimeout: _requestTimeout,
    );
  } on Object {
    // EspSession.open leaves the link open when it fails, so close it here.
    await transport.disconnect();
    rethrow;
  }

  try {
    final states = session.wifi.provision(
      ssid: 'HomeNetwork',
      passphrase: 'password123',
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

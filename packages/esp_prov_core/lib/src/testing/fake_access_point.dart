import 'package:esp_prov_core/src/flows/wifi_models.dart';

/// A Wi-Fi network a `FakeProvDevice` can see and join.
final class FakeAccessPoint {
  /// Creates an access point. The device joins it when it is given exactly
  /// [ssid] and [passphrase].
  const new({
    required this.ssid,
    this.passphrase = '',
    this.rssi = -50,
    this.channel = 6,
    this.authMode = WifiAuthMode.wpa2Psk,
  });

  /// Network name.
  final String ssid;

  /// Passphrase the network accepts. Empty for an open network.
  final String passphrase;

  /// Signal strength in dBm, reported by scans.
  final int rssi;

  /// Wi-Fi channel.
  final int channel;

  /// Authentication mode reported by scans and after connecting.
  final WifiAuthMode authMode;
}

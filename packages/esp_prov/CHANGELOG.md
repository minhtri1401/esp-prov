## 0.3.0

Breaking changes:

- Requires `esp_prov_ble_universal` ^0.3.0, which requires `universal_ble`
  ^3.4.0. An app that depends on `universal_ble` itself must move to 3.x too.
- Device ids (`EspDevice.id`) are now lower-case on Android, iOS, macOS and
  Linux. Compare stored ids case-insensitively or with
  `UniversalBle.canonicalDeviceId`.

## 0.2.0

Breaking changes:

- Requires `esp_prov_core` and `esp_prov_ble_universal` ^0.2.0. This package
  re-exports `esp_prov_core`, so its changes reach your app too. See the
  [esp_prov_core changelog](https://pub.dev/packages/esp_prov_core/changelog).
- `provision()` reports every runtime failure as a final `WifiFailed` or
  `ThreadFailed` with `error` set. It no longer emits stream errors, so handle
  failures in the state switch.
- New `ProvTimeout` exception. `requestTimeout` is 30 seconds by default. With
  the default BLE scanner it also limits the BLE writes and reads, in place of
  the 10 second limit of `universal_ble`.
- New failure reasons: `requestTimeout`, `transportError` and `protocolError`
  for `WifiFailureReason` and `ThreadFailureReason`.
- Closing a session or device can now throw `ProvTimeout` if the transport does
  not finish disconnecting within `requestTimeout`. Catch it around close calls,
  especially in a `finally` block, so it does not replace the error already in
  flight.
- `UniversalBleScanner.scan`, re-exported from `esp_prov_ble_universal`, now
  returns `Stream<UniversalBleDevice>` instead of `Stream<DiscoveredDevice>`.
  Code that relied on the element type being `DiscoveredDevice`, such as
  `firstWhere(orElse:)` returning another device type or a typed
  `StreamTransformer<DiscoveredDevice, …>`, needs updating.

Added:

- `EspDevice.connect` accepts `requestTimeout` and `onLog`.

Fixed:

- When `EspDevice.connect` fails, closing the link is limited to
  `requestTimeout`. Before, a disconnect that never finished kept the error
  from reaching the app.
- A wrong passphrase is reported as `authError` rather than `timeout` when the
  firmware's retries take longer than 30 seconds.

## 0.1.1

- Expanded README: install, platform setup, package overview, firmware
  requirements, FAQ and absolute links.

## 0.1.0

- Initial release.
- `EspProvisioning.scan` / `findDevice` and `EspDevice.connect` on top of
  `esp_prov_core` and `esp_prov_ble_universal`.
- Example app: scan, QR payload, Wi-Fi scan and provisioning, custom data.

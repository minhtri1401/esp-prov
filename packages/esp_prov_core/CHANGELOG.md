## 0.2.1

- Fixes two analyzer hints reported by newer Dart SDKs. No behaviour change.

## 0.2.0

Breaking changes:

- Every request now times out after 30 seconds by default, including custom
  endpoints and each handshake message. A slow request fails with
  `ProvTimeout`. Pass `requestTimeout` to `EspSession.open`, or `timeout` to
  `EspSession.request`, for slower endpoints. `CustomEndpoint.send` takes no
  timeout, so slow custom endpoints use `session.request(name, data, timeout:
  duration)` instead. A transport can have a limit of its own. With
  `esp_prov_ble_universal`, pass the same `requestTimeout` to `connect`. Slow
  custom endpoints over BLE also need the higher value there.
- `ProvTimeout` is a new subtype of the sealed `ProvException`, so exhaustive
  switches over it need a case for it.
- `WifiFailureReason` and `ThreadFailureReason` have new values:
  `requestTimeout`, `transportError` and `protocolError`.
- `provision()` no longer emits stream errors. Before, device status and
  protocol failures reached `onError` or a `catch` around `await for`; now they
  arrive as a final `WifiFailed` or `ThreadFailed` state with the exception in
  `error`, so move that handling there.
- Errors thrown by a transport that are not a `ProvException` now arrive as
  `TransportException`, with the original in `cause`.
- `EspSession.close()` can now throw `ProvTimeout` (endpoint `disconnect`) if
  the transport does not finish disconnecting within `requestTimeout`. Code
  that calls `close()` in a `finally` block should catch the timeout there, so
  it does not replace the error already in flight.

Added:

- `EspSession.close()` aborts requests, scans and provisioning with
  `SessionClosed`. It extends `DeviceDisconnected`, so existing handlers still
  match, and closing during `provision()` reports the reason
  `deviceDisconnected`. `close()` cannot abort `EspSession.open`, which has no
  session yet. Disconnect the transport to stop it before `requestTimeout`.
- An `onLog` hook on `EspSession.open`, with `ProvLogEvent` and `ProvLogLevel`.
  Events carry no payloads or credentials.
- `error` on `WifiFailed` and `ThreadFailed`.
- `package:esp_prov_core/testing.dart` (experimental): `FakeProvDevice` and
  `FakeAccessPoint`, to run and test without hardware.
- An example that runs against the fake device, and a guide to writing a
  transport.

Fixed:

- The Wi-Fi status timeout now restarts on each failed attempt, so a wrong
  passphrase is reported as `authError` rather than `timeout` when the
  firmware's retries take longer than 30 seconds.
- Cancelling a `provision()` subscription now stops it promptly. Before, the
  cancel was only noticed at the next state, so polling, or even applying the
  credentials, went on. A request still waiting behind another one is no longer
  sent.

## 0.1.0

- Initial release.
- `EspSession`: `proto-ver` parsing, security scheme selection from the
  firmware, serialised encrypted requests.
- Security 0, Security 1 (X25519 + AES-256-CTR + PoP) and Security 2
  (SRP-6a 3072-bit SHA-512 + AES-256-GCM, `sec_patch_ver` 0 and 1).
- Wi-Fi and Thread scan and provisioning, `prov-ctrl` commands, custom
  endpoints, QR payload parsing.
- Typed errors (`ProvException` hierarchy).
- Test fixtures generated from Espressif's `esp_prov` tool.

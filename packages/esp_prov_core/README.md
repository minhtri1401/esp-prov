# esp_prov_core

esp_prov_core is a pure-Dart client for Espressif Unified Provisioning
(protocomm), with no Flutter dependency. It runs the security handshake with an
ESP32, sends Wi-Fi or Thread credentials and talks to custom endpoints. It does
not include a Bluetooth stack. You give it a `ProvTransport`, which moves bytes
to and from the device. If you are building a Flutter app that provisions over Bluetooth LE, use
[`esp_prov`](https://pub.dev/packages/esp_prov), which adds scanning and
connecting. Use this package directly for a command-line tool or other plain
Dart program, a different BLE stack or link, or your own transport. The BLE
transport used by `esp_prov` is also published on its own as
[`esp_prov_ble_universal`](https://pub.dev/packages/esp_prov_ble_universal).

## Install

```bash
dart pub add esp_prov_core
```

It needs Dart 3.13 or newer.

## Quick start

This function takes a connected transport, scans for Wi-Fi networks and
provisions one.

```dart
import 'package:esp_prov_core/esp_prov_core.dart';

Future<void> provisionDevice(
  ProvTransport transport, {
  required String ssid,
  required String passphrase,
}) async {
  final EspSession session;
  try {
    session = await EspSession.open(
      transport,
      credentials: const ProvCredentials.security2(
        username: 'wifiprov',
        password: 'abcd1234',
      ),
    );
  } catch (_) {
    await transport.disconnect();
    rethrow;
  }

  try {
    for (final network in await session.wifi.scan()) {
      print('${network.ssid} (${network.rssi} dBm)');
    }

    await for (final state in session.wifi.provision(
      ssid: ssid,
      passphrase: passphrase,
    )) {
      print(switch (state) {
        WifiApplying() => 'Sending the credentials',
        WifiConnecting() => 'The device is connecting',
        WifiAttemptFailed(:final attemptsRemaining) =>
          'Attempt failed, $attemptsRemaining left',
        WifiConnected(:final ip4) => 'Connected, address $ip4',
        WifiFailed(:final reason) => 'Failed: ${reason.name}',
      });
    }
  } finally {
    await session.close();
  }
}
```

## Try it without hardware

`package:esp_prov_core/testing.dart` has `FakeProvDevice`, a device simulated
in memory. It is a `ProvTransport`, so it goes wherever a real transport does.

```dart
import 'package:esp_prov_core/esp_prov_core.dart';
import 'package:esp_prov_core/testing.dart';

Future<void> main() async {
  final session = await EspSession.open(
    FakeProvDevice(),
    credentials: const ProvCredentials.security2(
      username: 'wifiprov',
      password: 'abcd1234',
    ),
  );
  final networks = await session.wifi.scan();
  print(networks.map((n) => n.ssid).join(', '));
  await session.close();
}
```

From a checkout of the repository, run the full flow from
`packages/esp_prov_core`:

```bash
dart run example/esp_prov_core_example.dart
```

You can use the fake in your own tests. `dropLink()` simulates a lost link, and
`unresponsiveEndpoints` makes chosen endpoints stop answering.

The testing library is experimental and may change in any release. Use it only
in tests and demos. Its randomness is fixed, so it offers no security. It also
differs from real firmware; for example, it stays connected after joining a
network.

## Security schemes

The firmware declares its scheme on `proto-ver`. `EspSession.open` reads it and
runs the matching handshake.

| Scheme | What it does | Credentials to pass |
| --- | --- | --- |
| Security 0 | No encryption | `ProvCredentials.none()`, or omit `credentials` |
| Security 1 | X25519, AES-256-CTR, proof of possession | `ProvCredentials.pop(...)`. Firmware with the `no_pop` capability needs none |
| Security 2 | SRP-6a (3072-bit, SHA-512), AES-256-GCM | `ProvCredentials.security2(username: ..., password: ...)` |

`session.securityVersion` tells you which one is in use. `session.info` holds
the protocol version, capabilities and application info from `proto-ver`.

## Endpoints

| Endpoint | Purpose | API |
| --- | --- | --- |
| `proto-ver` | Version and capabilities | `EspSession.open`, then `session.info` |
| `prov-session` | Security handshake | `EspSession.open` |
| `prov-scan` | Wi-Fi and Thread network scan | `session.wifi.scan()`, `session.thread.scan()` |
| `prov-config` | Send credentials and read status | `session.wifi.provision(...)`, `session.thread.provision(...)` |
| `prov-ctrl` | Reset and reprovision | `session.ctrl.resetWifi()`, `reprovisionWifi()`, `resetThread()`, `reprovisionThread()` |
| custom | Endpoints your firmware registers | `session.custom(name).send(bytes)`, or `session.request(name, bytes)` |

Custom endpoints exchange raw bytes, encrypted with the session cipher.

## Credentials

Security 1 uses a proof of possession (PoP), a single shared secret. Security 2
uses a username and a password. The firmware decides which scheme runs. Your
credentials must fit it, because the library does not fall back to another one.

The firmware's QR code holds JSON. `ProvQrPayload.parse` reads it and
`credentials` builds the matching object:

```dart
import 'package:esp_prov_core/esp_prov_core.dart';

Future<EspSession> openFromQr(ProvTransport transport, String qrText) {
  final qr = ProvQrPayload.parse(qrText);
  // qr.name is the advertised device name to connect to.
  return EspSession.open(transport, credentials: qr.credentials);
}
```

The field name `pop` can be misleading. When the payload has a `username` (and no
`security` field saying otherwise), it describes Security 2, and `pop` holds the
Security 2 password. A `password` field, if present, takes precedence.

| Mistake | Result |
| --- | --- |
| Wrong PoP, username or password | `PopMismatch` |
| A PoP for Security 2 firmware, a username and password for Security 1, or any secret for Security 0 | `SchemeMismatch` |
| A required secret is missing or empty | `MissingCredentials` |
| The QR text is not a JSON object, or has no `name` | `FormatException` |

With `no_pop` firmware, the library ignores a PoP you pass.

## Thread

Thread needs `network_provisioning` firmware that reports the `thread_prov`
capability. Without it, `session.thread` throws `UnsupportedCapability`. Pass
the operational dataset as TLV bytes, 1 to 254 of them.

```dart
import 'dart:typed_data';

import 'package:esp_prov_core/esp_prov_core.dart';

Future<void> joinThread(EspSession session, Uint8List datasetTlvs) async {
  await for (final state in session.thread.provision(
    datasetTlvs: datasetTlvs,
  )) {
    print(switch (state) {
      ThreadApplying() => 'Sending the dataset',
      ThreadAttaching() => 'The device is attaching',
      ThreadAttached(:final name) => 'Attached to $name',
      ThreadFailed(:final reason) => 'Failed: ${reason.name}',
    });
  }
}
```

## Errors

`EspSession.open`, `scan`, `request`, custom endpoints and `ctrl` throw.
`provision` does not: it ends with one final state, and every runtime failure
arrives as `WifiFailed` or `ThreadFailed`. Bad arguments, such as an SSID over
32 bytes, make the `provision` call itself throw `ArgumentError`.

The library's exceptions extend the sealed class `ProvException`.

| Exception | Meaning |
| --- | --- |
| `TransportException` | The link failed, a scan did not finish, or the session is unusable after an earlier failure. See `cause` |
| `ProvTimeout` | A request or a disconnect took too long |
| `DeviceDisconnected` | The link dropped |
| `SessionClosed` | `close()` was called. A subtype of `DeviceDisconnected` |
| `UnknownEndpoint` | The transport did not discover the endpoint |
| `UnsupportedCapability` | The firmware lacks a needed capability, or declares an unknown security scheme |
| `SchemeMismatch` | The credentials do not fit the firmware's scheme |
| `MissingCredentials` | The scheme needs credentials you did not pass |
| `HandshakeFailed` | The handshake failed |
| `PopMismatch` | A proof was rejected or did not verify. A subtype of `HandshakeFailed` |
| `CryptoException` | A response could not be decrypted or decoded, or was not the expected one |
| `ProvStatusException` | The device answered with an error status |

`open` can also throw `FormatException` when `proto-ver` returns malformed JSON.

A failed provisioning run has a `reason`, and an `error` holding the underlying
`ProvException` when there is one:

| Reason | Meaning | Wi-Fi | Thread |
| --- | --- | --- | --- |
| `authError` | Wrong passphrase. `error` is null | yes | no |
| `networkNotFound` | The device could not find the network. `error` is null | yes | yes |
| `datasetInvalid` | The device rejected the dataset. `error` is null | no | yes |
| `timeout` | The device answers but makes no progress. `error` is null | yes | yes |
| `deviceDisconnected` | The link dropped, or the session was closed | yes | yes |
| `requestTimeout` | A request got no answer in time (`ProvTimeout`) | yes | yes |
| `transportError` | The link failed (`TransportException`) | yes | yes |
| `protocolError` | Any other `ProvException` | yes | yes |

```dart
import 'package:esp_prov_core/esp_prov_core.dart';

String describe(WifiFailed failed) => switch (failed.reason) {
  WifiFailureReason.authError => 'Wrong Wi-Fi passphrase',
  WifiFailureReason.networkNotFound => 'Network not found',
  WifiFailureReason.timeout => 'The device made no progress',
  WifiFailureReason.deviceDisconnected => 'The device disconnected',
  WifiFailureReason.requestTimeout ||
  WifiFailureReason.transportError ||
  WifiFailureReason.protocolError =>
    failed.error?.message ?? failed.reason.name,
};
```

## Timeouts and cancelling

Three limits apply:

| Limit | Default | Set with | When it expires |
| --- | --- | --- | --- |
| Each request | 30 s | `requestTimeout` on `EspSession.open`, or `timeout` on `session.request` | `ProvTimeout` |
| Provisioning without progress | 30 s | `timeout` on `provision` | Reason `timeout` |
| Scan polling | 60 polls, 500 ms apart | `maxScanPolls` and `scanPollInterval` on `WifiProvisioner(session, ...)` | `TransportException` |

`requestTimeout` covers each handshake message too. Time spent waiting behind an
earlier request does not count. For Wi-Fi, each new `WifiAttemptFailed`
restarts the provisioning `timeout`.

A transport may have a limit of its own. For `esp_prov_ble_universal`, pass the
same `requestTimeout` to `connect`, which defaults to 30 seconds:

```dart
final transport = await device.connect(requestTimeout: limit);
final session = await EspSession.open(transport, requestTimeout: limit);
```

A longer `timeout` on `session.request` is still capped by the value given to
`connect`.

A timeout, a link error or a failed decryption during a request leaves the
session unusable, because the device and the client may no longer agree on
cipher state. Close it, connect a new transport and open a new session.
`UnknownEndpoint` and a device error status leave the session usable.

```dart
import 'dart:typed_data';

import 'package:esp_prov_core/esp_prov_core.dart';

Future<Uint8List?> readInfo(EspSession session) async {
  try {
    return await session.request(
      'custom-data',
      Uint8List.fromList([1]),
      timeout: const Duration(seconds: 60),
    );
  } on ProvException {
    // ProvTimeout, or TransportException when the BLE adapter's limit from
    // connect is shorter than this one. Errors that leave the session usable
    // also land here.
    await session.close();
    return null;
  }
}
```

How to stop each kind of operation:

| Operation | How to stop it |
| --- | --- |
| `provision` | Cancel the stream subscription, or break out of `await for`. No further requests are sent, including one still waiting behind another request. A request that has already started finishes first, and the session stays usable if it succeeds |
| `request`, custom endpoints, `ctrl`, `scan` | `session.close()`. They fail with `SessionClosed` |
| `provision`, ending the session too | `session.close()`. The stream ends with reason `deviceDisconnected` |
| `EspSession.open` | It cannot be aborted through the session, because there is none yet. Each step is bounded by `requestTimeout`. To give up sooner, call `transport.disconnect()` |

`close()` also disconnects the transport. It throws `ProvTimeout` if the
transport does not finish disconnecting within `requestTimeout`.

## Logging

Pass `onLog` to `EspSession.open` to see what the session does:

```dart
import 'package:esp_prov_core/esp_prov_core.dart';

Future<EspSession> openWithLog(ProvTransport transport) =>
    EspSession.open(transport, onLog: (event) => print(event));
```

A `ProvLogEvent` has a `level` (`debug`, `info`, `error`), a `step` (such as
`handshake` or `GetWifiStatus`), and optionally an `endpoint`, `requestBytes`
and `responseBytes`. It never contains payloads, credentials or exception text.
If `onLog` throws, the session itself carries on, but the error is reported to
the current `Zone` as an uncaught error. In a plain Dart program an uncaught
error in the root zone ends the program, so a logger should not throw.

## Troubleshooting

A wrong PoP or password looks like a disconnect. ESP-IDF firmware closes the
link when it rejects a proof, so BLE logs show a dropped connection. The library
reports `PopMismatch`. A real link loss at that step is reported the same way.

`SchemeMismatch`: the firmware uses a different scheme than your credentials.
The message says which one the device needs.

`UnknownEndpoint` for a custom endpoint: check that the firmware registers it.
BLE transports find endpoint names in the user description descriptor (`0x2901`)
of each characteristic. `esp_prov_ble_universal` can also find the standard
endpoints by UUID, but custom ones need the descriptor. Some browsers cannot
read descriptors.

The Security 2 handshake is slow on the web. It does 3072-bit modular
exponentiation, which runs on a background isolate on native platforms and
inline on the web.

The device disconnects about a second after `WifiConnected`. This is expected:
the firmware stops provisioning. Send anything you need on custom endpoints
before you provision. Calling `close()` afterwards is safe.

A Wi-Fi scan fails with `ProvTimeout`. The firmware's scan call blocks, so it
does not answer until the scan is done. Raise `requestTimeout` on
`EspSession.open`. A transport may have a limit of its own: with
`esp_prov_ble_universal`, pass the same `requestTimeout` to `connect`.

Provisioning ends with `requestTimeout`. The device stopped answering. Close the
session and connect again. If the device is only slow, raise `requestTimeout`,
and for `esp_prov_ble_universal` pass the same value to `connect`.

## Writing a transport

A transport implements `endpoints`, `send`, `onDisconnected` and `disconnect`.
See [Writing a transport](https://github.com/minhtri1401/esp-prov/blob/main/packages/esp_prov_core/doc/writing-a-transport.md).

## Licence and issues

BSD-3-Clause, see
[LICENSE](https://github.com/minhtri1401/esp-prov/blob/main/LICENSE). Report
bugs and feature requests on the
[issue tracker](https://github.com/minhtri1401/esp-prov/issues).

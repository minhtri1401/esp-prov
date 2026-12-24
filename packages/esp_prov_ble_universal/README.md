# esp_prov_ble_universal

Bluetooth LE transport for
[`esp_prov_core`](https://pub.dev/packages/esp_prov_core), built on
[`universal_ble`](https://pub.dev/packages/universal_ble).

- `UniversalBleScanner`: scans by advertised name prefix
  (case-insensitive), one result per device, primary service UUID from the
  advertisement.
- `UniversalBleTransport`: connects, requests MTU 512 on Android, finds the
  provisioning service, maps endpoint names from the 0x2901 user
  description descriptors (falling back to the ESP-IDF UUID table
  `ff4f`-`ff53`), and runs each request as write-with-response then read.
  Requests are serialised; a dropped link surfaces as `DeviceDisconnected`.

```dart
const scanner = UniversalBleScanner();
final device = await scanner.scan(namePrefix: 'PROV_').first;
final transport = await device.connect();
final session = await EspSession.open(
  transport,
  credentials: const ProvCredentials.none(),
);
```

## Timeouts

`connect` takes `requestTimeout`, 30 seconds by default. It limits each request:
the write and the read share it. Pass the same value to
`device.connect` and `EspSession.open`:

```dart
const t = Duration(seconds: 60);
final transport = await device.connect(requestTimeout: t);
final session = await EspSession.open(transport, requestTimeout: t);
```

The adapter adds 1 second to its own limit, so the session timer fires first and
a silent device gives `ProvTimeout`. Without a session, `send` fails with
`TransportException`. A longer `session.request(timeout:)` is still capped by
the value given at connect. `UniversalBle.timeout` does not change the limit of
these writes and reads.

`disconnect` is immediate. It cancels the commands for that device that
`universal_ble` has not started yet; a running read or write is not
interrupted. By default `universal_ble` keeps one queue per device on Android,
Web and Linux, and runs commands in parallel on iOS, macOS and Windows, so a
hung command of one device does not hold up another, unless the app sets
`UniversalBle.queueType = QueueType.global`. For the same device id, in either
case, `connect` waits at most its `timeout` for reads and writes that have not
finished, then throws `TransportException`. Under `QueueType.global`, the MTU
request and service discovery of a new connection can still wait behind another
device's hung command, and `timeout` does not cover that wait.

Most apps should use [`esp_prov`](https://pub.dev/packages/esp_prov)
instead. Permissions and platform setup are described there; this package
does not request runtime permissions.

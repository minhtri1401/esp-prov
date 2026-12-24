## 0.3.0

Breaking changes:

- Requires `universal_ble` ^3.4.0. An app that depends on `universal_ble`
  itself must move to 3.x too.
- Device ids (`UniversalBleDevice.id`) are now lower-case on Android, iOS,
  macOS and Linux. Compare stored ids case-insensitively or with
  `UniversalBle.canonicalDeviceId`.

Changed:

- `universal_ble` now keeps one queue per device on Android, Web and Linux, and
  runs commands in parallel on iOS, macOS and Windows. A hung command of one
  device no longer holds up another, unless the app sets
  `UniversalBle.queueType = QueueType.global`.
- Disconnecting cancels the commands that have not started. `connect` waits for
  the reads and writes of the same device that have not finished.

Added:

- An example.

## 0.2.0

Breaking changes:

- Requires `esp_prov_core` ^0.2.0.
- The write and the read of one `send` share one limit: `requestTimeout`,
  30 seconds by default, plus 1 second. Before, `universal_ble` stopped each
  after 10 seconds. `UniversalBle.timeout` no longer affects provisioning reads
  and writes.
- `UniversalBleScanner.scan` returns `Stream<UniversalBleDevice>`.
- `connect` first waits for writes and reads that an earlier connection to the
  same device left unfinished, so they cannot run on the new link. It waits at
  most its `timeout`, then throws `TransportException`.

Added:

- `requestTimeout` on `UniversalBleTransport.connect` and
  `UniversalBleDevice.connect`. Pass the same value to `EspSession.open`.

Fixed:

- Disconnecting no longer waits behind a hung read or write.

Known limit: `universal_ble` runs all commands in one queue by default, so a new
connection can still wait for a hung command, up to that command's
`requestTimeout` plus one second, for each hung command ahead. Set
`UniversalBle.queueType = QueueType.perDevice` if the app talks to several
devices at once.

## 0.1.0

- Initial release.
- `UniversalBleScanner` and `UniversalBleTransport` on `universal_ble` ^2.2.0:
  name-prefix scanning, MTU 512 on Android, 0x2901 endpoint discovery with
  UUID-table fallback, serialised write-then-read transactions, disconnect
  detection.

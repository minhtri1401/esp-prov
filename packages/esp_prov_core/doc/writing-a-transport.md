# Writing a transport

`esp_prov_core` speaks protocomm but does not know how bytes reach the device.
You give it a `ProvTransport`, and optionally a `ProvScanner` to find devices.
The contract is in
[prov_transport.dart](https://github.com/minhtri1401/esp-prov/blob/main/packages/esp_prov_core/lib/src/transport/prov_transport.dart).

## When you need this

Write your own transport if you use another BLE stack, a serial or other custom
link, or a test double with special behaviour. For BLE on
[universal_ble](https://pub.dev/packages/universal_ble), use
[esp_prov_ble_universal](https://pub.dev/packages/esp_prov_ble_universal)
instead. For tests without hardware, `package:esp_prov_core/testing.dart` has
`FakeProvDevice`, which implements `ProvTransport`.

## The four members

`endpoints` is the set of endpoint names the device exposes. Fill it before
`EspSession.open` and keep it fixed. Include `proto-ver` and `prov-session`.
Without `prov-session`, `open` throws `UnknownEndpoint`. Without `proto-ver`,
`open` assumes Security 1 with no capabilities, so `ProvCredentials.none()`
throws `MissingCredentials`.

`send(endpoint, request)` is one request and response transaction. The device's
answer to that request is the return value. Calls must never interleave on the
link, so run them through `SerialQueue`, which the package exports and the
skeleton below uses. Tasks run one at a time in submission order. A failed task
does not block the ones behind it. A task that never completes does.

`onDisconnected` must be a broadcast stream that emits once when the link drops
for any reason, including your own `disconnect()`. Broadcast streams do not
replay, so a listener that subscribes late sees nothing. That is why `send`
must also throw `DeviceDisconnected` once the link is gone.

`disconnect()` closes the link. It must be safe to call twice, or after the
device has already gone. A `send` that is pending at that moment must fail, and
so must the calls queued behind it.

## Errors

Throw these from `send`:

| Exception | When |
| --- | --- |
| `TransportException` | The link failed but may still be up. Put the platform error in `cause`. |
| `DeviceDisconnected` | The link has dropped. |
| `UnknownEndpoint` | The name is not one you discovered. |

The session turns any other error from `send` into a `TransportException`, but
it cannot know that the link dropped. Say so with `DeviceDisconnected`.

The choice between the first two matters. A failed request leaves the session
unusable, and later requests repeat `DeviceDisconnected` or throw
`TransportException`. The Wi-Fi flow also reports `DeviceDisconnected` as a
lost device. Some platforms report a failed write before the disconnect event,
so check the link state before you choose.

The handshake's proof step is the exception. ESP-IDF firmware closes the
link when it rejects a proof, so either error there becomes `PopMismatch`.

## Timeouts and payloads

The session applies its own request timeout: 30 seconds by default, set with
`requestTimeout` on `EspSession.open`. After a `ProvTimeout` the session is
unusable and must be closed. You do not need a timeout per `send`, but
`disconnect()` must finish promptly even with a `send` pending, and your connect
step needs its own timeout.

Request bodies are already encrypted when they reach you under Security 1 and 2.
`proto-ver` and the handshake are not. Under Security 0 nothing is encrypted,
so requests can carry the Wi-Fi passphrase in plain text. Do not log payloads.

## BLE walk-through

ESP-IDF protocomm over BLE is one GATT service with one characteristic per
endpoint. To map them:

1. Pick the service: the advertised UUID, or a fallback as in
   `pickProvisioningService` in the reference transport.
2. Read each characteristic's user description descriptor (`0x2901`). Its text
   is the endpoint name. Strip NUL bytes, trim and lowercase it.
3. If there is no descriptor or the read fails, use the id in the
   characteristic UUID. This is hex characters 4 to 7 when the rest of the UUID
   matches the service UUID: `ff4f` is `prov-ctrl`, `ff50` `prov-scan`, `ff51`
   `prov-session`, `ff52` `prov-config`, `ff53` `proto-ver`. Custom endpoints
   have no fallback.

A transaction is a write with response, followed by a read of the same
characteristic. Send the whole request in one write. Ask for a larger MTU where
you can; the reference requests 512 on Android and carries on if that fails. See
[endpoint_discovery.dart](https://github.com/minhtri1401/esp-prov/blob/main/packages/esp_prov_ble_universal/lib/src/endpoint_discovery.dart)
and
[transport.dart](https://github.com/minhtri1401/esp-prov/blob/main/packages/esp_prov_ble_universal/lib/src/transport.dart).

## A skeleton transport

`Link` stands for your library:

```dart
import 'dart:async';
import 'dart:typed_data';

import 'package:esp_prov_core/esp_prov_core.dart';

abstract interface class Link {
  Future<void> open();
  Future<Set<String>> discoverEndpoints();
  Future<Uint8List> transact(String endpoint, Uint8List request);
  bool get isOpen;
  Stream<void> get dropped;
  Future<void> close();
}

final class LinkTransport implements ProvTransport {
  LinkTransport._(this._link, this.endpoints) {
    _dropSubscription = _link.dropped.listen((_) => _markClosed());
  }

  static Future<LinkTransport> connect(
    Link link, {
    Duration timeout = const Duration(seconds: 20),
  }) async {
    try {
      await link.open().timeout(timeout);
      final endpoints = await link.discoverEndpoints().timeout(timeout);
      return LinkTransport._(link, Set.unmodifiable(endpoints));
    } on Object catch (e) {
      // Bounded too, so a hung close cannot hold up the original error.
      await link.close().timeout(timeout).catchError((_) {});
      throw TransportException('Could not connect.', cause: e);
    }
  }

  final Link _link;
  final SerialQueue _queue = SerialQueue();
  final StreamController<void> _drops = StreamController<void>.broadcast();
  final Completer<void> _closed = Completer<void>();
  late final StreamSubscription<void> _dropSubscription;

  @override
  final Set<String> endpoints;

  @override
  Stream<void> get onDisconnected => _drops.stream;

  @override
  Future<Uint8List> send(String endpoint, Uint8List request) =>
      _queue.run(() async {
        if (_closed.isCompleted) throw const DeviceDisconnected();
        if (!endpoints.contains(endpoint)) throw UnknownEndpoint(endpoint);
        try {
          // Whichever finishes first: the response, or the link closing.
          return await Future.any([
            _link.transact(endpoint, request),
            _closed.future.then<Uint8List>(
              (_) => throw const DeviceDisconnected(),
            ),
          ]);
        } on Object catch (e) {
          if (!_link.isOpen) _markClosed();
          if (_closed.isCompleted) throw const DeviceDisconnected();
          throw TransportException('$endpoint failed.', cause: e);
        }
      });

  @override
  Future<void> disconnect() async {
    if (_closed.isCompleted) return;
    _markClosed();
    await _link.close();
  }

  void _markClosed() {
    if (_closed.isCompleted) return;
    _closed.complete();
    _drops.add(null);
    unawaited(_dropSubscription.cancel());
  }
}
```

## A skeleton scanner

Emit each device once per id, match the prefix ignoring case, and stop on cancel.

```dart
final class LinkDevice implements DiscoveredDevice {
  LinkDevice(this.id, this.name, this.rssi, this.serviceUuid, this._link);

  @override
  final String id;
  @override
  final String name;
  @override
  final int? rssi;

  @override // Lowercase, 128-bit, from the advertisement.
  final String serviceUuid;

  final Link Function() _link;

  @override
  Future<ProvTransport> connect() => LinkTransport.connect(_link());
}

final class LinkScanner implements ProvScanner {
  LinkScanner(this._found);

  /// Listening starts the radio scan and cancelling stops it.
  final Stream<LinkDevice> Function() _found;

  @override
  Stream<DiscoveredDevice> scan({String namePrefix = 'PROV_'}) {
    final prefix = namePrefix.toLowerCase();
    final seen = <String>{};
    return _found().where(
      (d) => d.name.toLowerCase().startsWith(prefix) && seen.add(d.id),
    );
  }
}
```

## Testing your transport

Start with Security 0 firmware, to rule out crypto and passwords:

```dart
Future<void> smokeTest(ProvTransport transport) async {
  try {
    final session = await EspSession.open(
      transport,
      credentials: const ProvCredentials.none(),
    );
    await session.wifi.scan();
    await session.close();
  } finally {
    await transport.disconnect();
  }
}
```

Then check:

- `endpoints` contains `proto-ver`, `prov-session` and your custom endpoints.
- Concurrent `send` calls do not overlap. A failed one does not block the next.
- Powering off the device during a `send` throws `DeviceDisconnected` and emits
  one `onDisconnected` event. So does the next `send`, without a second event.
- `disconnect()` fails the pending and queued calls. A second one does nothing.
- Connecting to an absent device fails within your timeout.
- Security 1 or 2 works, and a wrong password gives `PopMismatch`.

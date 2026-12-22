import 'dart:async';
import 'dart:convert';

import 'package:esp_prov_ble_universal/esp_prov_ble_universal.dart';
import 'package:esp_prov_core/esp_prov_core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:universal_ble/universal_ble.dart';

import 'support/fake_ble_platform.dart';

const _service = '021a9004-0382-4aea-bff4-6b3f1c5adfb4';
const _device = 'AA:BB:CC:DD:EE:FF';

final String _protoVer = characteristicUuidFor(_service, 0xff53);

FakeBlePlatform _platform({
  Duration transactionDelay = Duration.zero,
  Responder? responder,
}) {
  final platform = FakeBlePlatform(
    services: [
      BleService(_service, [
        BleCharacteristic(_protoVer, const [], [BleDescriptor('2901')]),
      ]),
    ],
    userDescriptions: {_protoVer: 'proto-ver'},
    responders: {_protoVer: ?responder},
    transactionDelay: transactionDelay,
  );
  UniversalBle.setInstance(platform);
  addTearDown(platform.releaseHung);
  return platform;
}

Future<UniversalBleTransport> _connect(
  Duration requestTimeout, {
  String id = _device,
  Duration timeout = const Duration(seconds: 20),
}) => UniversalBleTransport.connect(
  id,
  timeout: timeout,
  requestTimeout: requestTimeout,
);

Uint8List _payload(String text) => Uint8List.fromList(utf8.encode(text));

Future<void> _settle() =>
    Future<void>.delayed(const Duration(milliseconds: 20));

/// Expects [send] to fail because its transport was disconnected.
Future<void> _dropped(Future<Uint8List> send) =>
    expectLater(send, throwsA(isA<DeviceDisconnected>()));

int _connects(FakeBlePlatform platform) =>
    platform.log.where((l) => l == 'connect').length;

final Uint8List _request = Uint8List.fromList(utf8.encode('---'));

void main() {
  tearDown(() => UniversalBle.timeout = const Duration(seconds: 10));

  for (final hung in ['write', 'read']) {
    test(
      'a session over a device with a hung $hung gets ProvTimeout',
      () async {
        final platform = _platform()
          ..hangWrites = hung == 'write'
          ..hangReads = hung == 'read';
        const limit = Duration(milliseconds: 300);
        final transport = await _connect(limit);
        // Shorter than the request limit, so it would win if it still applied.
        UniversalBle.timeout = const Duration(milliseconds: 50);
        await expectLater(
          EspSession.open(transport, requestTimeout: limit),
          throwsA(isA<ProvTimeout>()),
        );
        expect(platform.log.last, startsWith(hung));
      },
    );
  }

  test('without a session a hung command fails after limit plus 1 s', () async {
    _platform().hangReads = true;
    const limit = Duration(milliseconds: 200);
    final transport = await _connect(limit);
    final watch = Stopwatch()..start();
    await expectLater(
      transport.send('proto-ver', _request),
      throwsA(isA<TransportException>()),
    );
    expect(watch.elapsed, greaterThan(const Duration(milliseconds: 1150)));
    expect(watch.elapsed, lessThan(const Duration(milliseconds: 1900)));
  });

  test('the read gets only what the write left', () async {
    final platform = _platform(
      transactionDelay: const Duration(milliseconds: 400),
    );
    final transport = await _connect(const Duration(seconds: 2));
    await transport.send('proto-ver', _request);
    expect(
      platform.readTimeouts.single,
      allOf(
        greaterThan(const Duration(seconds: 2)),
        lessThanOrEqualTo(const Duration(milliseconds: 2610)),
      ),
    );
  });

  test('a slow response may exceed the global universal_ble limit', () async {
    _platform(
      responder: (written) async {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        return written;
      },
    );
    final transport = await _connect(const Duration(seconds: 2));
    UniversalBle.timeout = const Duration(milliseconds: 50);
    expect(await transport.send('proto-ver', _request), _request);
  });

  test('disconnect does not wait behind a hung read', () async {
    final platform = _platform()..hangReads = true;
    final transport = await _connect(const Duration(seconds: 2));
    final send = expectLater(
      transport.send('proto-ver', _request),
      throwsA(isA<DeviceDisconnected>()),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final watch = Stopwatch()..start();
    await transport.disconnect();
    expect(watch.elapsed, lessThan(const Duration(milliseconds: 500)));
    expect(platform.log.last, 'disconnect');
    platform.releaseHung();
    await send;
  });

  test('a link closed during the write is not read', () async {
    final platform = _platform(
      transactionDelay: const Duration(milliseconds: 100),
    );
    final transport = await _connect(const Duration(seconds: 2));
    final send = expectLater(
      transport.send('proto-ver', _request),
      throwsA(isA<DeviceDisconnected>()),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await transport.disconnect();
    await send;
    expect(platform.log.where((l) => l.startsWith('read')), isEmpty);
  });

  test('a waiting write does not land on the next connection', () async {
    const limit = Duration(seconds: 5);
    final platform = _platform()..hangWrites = true;
    final a = await _connect(limit, id: 'old-write-a');
    final b = await _connect(limit, id: 'old-write-b');
    final hung = expectLater(
      a.send('proto-ver', _payload('hung')),
      throwsA(isA<TransportException>()),
    );
    await _settle();
    final waiting = _dropped(b.send('proto-ver', _payload('stale')));
    // Still in the transport's own queue, never handed to universal_ble.
    final queued = _dropped(b.send('proto-ver', _payload('queued')));
    await _settle();
    platform.hangWrites = false;
    await b.disconnect();
    final again = _connect(limit, id: 'old-write-b');
    await _settle();
    expect(_connects(platform), 2);
    platform.releaseHung();
    final next = await again;
    await Future.wait([hung, waiting, queued]);
    expect(await next.send('proto-ver', _payload('fresh')), _payload('fresh'));
    expect(platform.log.where((l) => l.startsWith('write')), [
      endsWith('hung'),
      endsWith('fresh'),
    ]);
  });

  test('connect waits for every transport of the device', () async {
    const limit = Duration(seconds: 5);
    final platform = _platform()..hangWrites = true;
    final a = await _connect(limit, id: 'two-a');
    final first = await _connect(limit, id: 'two-b');
    final second = await _connect(limit, id: 'two-b');
    final hung = expectLater(
      a.send('proto-ver', _request),
      throwsA(isA<TransportException>()),
    );
    await _settle();
    final sends = [
      _dropped(first.send('proto-ver', _payload('stale'))),
      _dropped(second.send('proto-ver', _payload('stale'))),
    ];
    await _settle();
    platform.hangWrites = false;
    await first.disconnect();
    await second.disconnect();
    final again = _connect(limit, id: 'two-b');
    await _settle();
    expect(_connects(platform), 3);
    platform.releaseHung();
    await again;
    await Future.wait([hung, ...sends]);
    expect(platform.log.where((l) => l.endsWith('stale')), isEmpty);
  });

  test('connect gives up when an earlier command does not finish', () async {
    const limit = Duration(seconds: 5);
    final platform = _platform()..hangWrites = true;
    final transport = await _connect(limit, id: 'gives-up');
    final send = _dropped(transport.send('proto-ver', _request));
    await _settle();
    await transport.disconnect();
    final watch = Stopwatch()..start();
    await expectLater(
      _connect(
        limit,
        id: 'gives-up',
        timeout: const Duration(milliseconds: 200),
      ),
      throwsA(
        isA<TransportException>().having(
          (e) => e.toString(),
          'message',
          contains('has not finished'),
        ),
      ),
    );
    expect(watch.elapsed, greaterThan(const Duration(milliseconds: 150)));
    expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
    expect(_connects(platform), 1);
    platform.releaseHung();
    await send;
  });

  test('connect does not wait when nothing is pending', () async {
    const limit = Duration(seconds: 2);
    const timeout = Duration(seconds: 7);
    final platform = _platform();
    final transport = await _connect(limit, id: 'idle', timeout: timeout);
    await transport.send('proto-ver', _request);
    await transport.disconnect();
    await _connect(limit, id: 'idle', timeout: timeout);
    // The same value, so no time was taken off for a wait.
    expect(platform.connectTimeouts, [timeout, timeout]);
  });

  test('the wait counts against the connect timeout', () async {
    const limit = Duration(seconds: 5);
    const timeout = Duration(seconds: 2);
    final platform = _platform()..hangWrites = true;
    final transport = await _connect(limit, id: 'budget', timeout: timeout);
    final send = _dropped(transport.send('proto-ver', _request));
    await _settle();
    await transport.disconnect();
    final again = _connect(limit, id: 'budget', timeout: timeout);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    platform.releaseHung();
    await again;
    await send;
    expect(
      platform.connectTimeouts.last,
      allOf(
        greaterThan(Duration.zero),
        lessThan(const Duration(milliseconds: 1750)),
      ),
    );
  });

  test('a reconnect right after ProvTimeout works', () async {
    const limit = Duration(milliseconds: 300);
    final platform = _platform()..hangReads = true;
    final transport = await _connect(limit, id: 'after-timeout');
    await expectLater(
      EspSession.open(transport, requestTimeout: limit),
      throwsA(isA<ProvTimeout>()),
    );
    platform.hangReads = false;
    await transport.disconnect();
    final next = await _connect(limit, id: 'after-timeout');
    expect(await next.send('proto-ver', _request), _request);
  });

  test('a failed connect disconnects while another command hangs', () async {
    const limit = Duration(seconds: 3);
    final platform = _platform();
    final other = await _connect(limit, id: 'fails-a');
    late Future<void> hung;
    platform.onDiscoverServices = (_) async {
      platform.hangWrites = true;
      hung = expectLater(
        other.send('proto-ver', _request),
        throwsA(isA<TransportException>()),
      );
      await _settle();
      throw Exception('GATT: discovery failed');
    };
    final watch = Stopwatch()..start();
    await expectLater(
      _connect(limit, id: 'fails-b'),
      throwsA(isA<TransportException>()),
    );
    expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
    expect(platform.log.last, 'disconnect');
    platform.releaseHung();
    await hung;
  });

  testWidgets('with the 30 s default, ProvTimeout fires first', (tester) async {
    _platform().hangReads = true;
    // Its own id: a send left over from fake time must not block other tests.
    final transport = await UniversalBleTransport.connect('fake-time');
    Object? error;
    unawaited(
      EspSession.open(transport)
          .then<void>((_) {}, onError: (Object e) => error = e),
    );
    await tester.pump(const Duration(seconds: 29));
    expect(error, isNull);
    await tester.pump(const Duration(seconds: 3));
    expect(error, isA<ProvTimeout>());
  });
}

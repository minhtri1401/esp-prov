import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:esp_prov/esp_prov.dart';
import 'package:esp_prov_core/testing.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:universal_ble/universal_ble.dart';

import 'support/silent_ble_platform.dart';

/// SessionData{sec0: Sec0Payload{msg: S0_Session_Response, sr: {}}}.
const _sec0SessionResponse = [0x52, 0x05, 0x08, 0x01, 0xaa, 0x01, 0x00];

final class _FakeTransport implements ProvTransport {
  new(this.protoVer, {this.disconnectThrows = false});

  final String protoVer;
  final bool disconnectThrows;
  int disconnects = 0;

  @override
  Set<String> get endpoints => {'proto-ver', 'prov-session'};

  @override
  Stream<void> get onDisconnected => const Stream.empty();

  @override
  Future<void> disconnect() async {
    disconnects++;
    if (disconnectThrows) throw const TransportException('link dropped');
  }

  @override
  Future<Uint8List> send(String endpoint, Uint8List request) async =>
      Uint8List.fromList(
        endpoint == 'proto-ver' ? utf8.encode(protoVer) : _sec0SessionResponse,
      );
}

/// A link that never answers and never finishes disconnecting.
final class _HangingTransport implements ProvTransport {
  int disconnects = 0;

  @override
  Set<String> get endpoints => {'proto-ver', 'prov-session'};

  @override
  Stream<void> get onDisconnected => const Stream.empty();

  @override
  Future<void> disconnect() {
    disconnects++;
    return Completer<void>().future;
  }

  @override
  Future<Uint8List> send(String endpoint, Uint8List request) =>
      Completer<Uint8List>().future;
}

final class _FakeDevice implements DiscoveredDevice {
  new(this.name, this.transport);

  @override
  final String name;

  final ProvTransport transport;

  @override
  String get id => name;

  @override
  int? get rssi => -50;

  @override
  String get serviceUuid => '';

  @override
  Future<ProvTransport> connect() async => transport;
}

final class _FakeScanner implements ProvScanner {
  new(this.devices);

  final List<DiscoveredDevice> devices;
  String? lastPrefix;

  @override
  Stream<DiscoveredDevice> scan({String namePrefix = 'PROV_'}) {
    lastPrefix = namePrefix;
    return Stream.fromIterable(devices);
  }
}

final class _StreamScanner implements ProvScanner {
  new(this.stream);

  final Stream<DiscoveredDevice> stream;

  @override
  Stream<DiscoveredDevice> scan({String namePrefix = 'PROV_'}) => stream;
}

void main() {
  const sec0 = '{"prov":{"ver":"v1.1","sec_ver":0,"cap":["no_sec"]}}';
  const sec2 = '{"prov":{"ver":"v1.1","sec_ver":2,"sec_patch_ver":1}}';

  test('scan wraps discovered devices', () async {
    final scanner = _FakeScanner([_FakeDevice('PROV_1', _FakeTransport(sec0))]);
    final devices = await EspProvisioning(scanner: scanner).scan().toList();
    expect(devices.single.name, 'PROV_1');
    expect(scanner.lastPrefix, 'PROV_');
  });

  test('connect opens a session', () async {
    final device = EspDevice(_FakeDevice('PROV_1', _FakeTransport(sec0)));
    final session = await device.connect();
    expect(session.securityVersion, 0);
  });

  test('a failed connect closes the link', () async {
    final transport = _FakeTransport(sec2);
    final device = EspDevice(_FakeDevice('PROV_1', transport));
    await expectLater(device.connect(), throwsA(isA<MissingCredentials>()));
    expect(transport.disconnects, 1);
  });

  test('a failing cleanup disconnect keeps the original error', () async {
    final transport = _FakeTransport(sec2, disconnectThrows: true);
    final device = EspDevice(_FakeDevice('PROV_1', transport));
    await expectLater(device.connect(), throwsA(isA<MissingCredentials>()));
    expect(transport.disconnects, 1);
  });

  test('a disconnect that never completes keeps the original error', () async {
    final transport = _HangingTransport();
    final device = EspDevice(_FakeDevice('PROV_1', transport));
    await expectLater(
      device.connect(requestTimeout: const Duration(milliseconds: 50)),
      throwsA(isA<ProvTimeout>()),
    );
    expect(transport.disconnects, 1);
  }, timeout: const Timeout(Duration(seconds: 5)));

  testWidgets('connect waits 30 seconds by default, like EspSession.open', (
    tester,
  ) async {
    FakeProvDevice silent() =>
        FakeProvDevice(securityVersion: 0)
          ..unresponsiveEndpoints.add(ProvEndpoints.protoVer);
    final errors = <Object>[];
    unawaited(
      EspDevice(_FakeDevice('PROV_1', silent()))
          .connect()
          .then<void>((_) {}, onError: errors.add),
    );
    unawaited(
      EspSession.open(silent()).then<void>((_) {}, onError: errors.add),
    );

    await tester.pump(const Duration(seconds: 29));
    expect(errors, isEmpty);
    await tester.pump(const Duration(seconds: 2));
    expect(errors, hasLength(2));
    expect(
      errors,
      everyElement(
        isA<ProvTimeout>().having(
          (e) => e.timeout,
          'timeout',
          const Duration(seconds: 30),
        ),
      ),
    );
  });

  test('connect bounds the handshake with requestTimeout', () async {
    final fake = FakeProvDevice(securityVersion: 0)
      ..unresponsiveEndpoints.add(ProvEndpoints.protoVer);
    final device = EspDevice(_FakeDevice('PROV_1', fake));
    const limit = Duration(milliseconds: 50);
    await expectLater(
      device.connect(requestTimeout: limit),
      throwsA(isA<ProvTimeout>().having((e) => e.timeout, 'timeout', limit)),
    );
    expect(fake.isConnected, isFalse);
  });

  test('connect sets the default timeout of later requests', () async {
    final fake = FakeProvDevice(securityVersion: 0);
    final device = EspDevice(_FakeDevice('PROV_1', fake));
    const limit = Duration(milliseconds: 50);
    final session = await device.connect(requestTimeout: limit);
    fake.unresponsiveEndpoints.add(ProvEndpoints.scan);
    await expectLater(
      session.wifi.scan(),
      throwsA(isA<ProvTimeout>().having((e) => e.timeout, 'timeout', limit)),
    );
    await session.close();
  });

  test('connect passes onLog to the session', () async {
    final events = <ProvLogEvent>[];
    final device = EspDevice(
      _FakeDevice('PROV_1', FakeProvDevice(securityVersion: 0)),
    );
    final session = await device.connect(onLog: events.add);
    expect(events.map((e) => e.step), contains('handshake'));
    events.clear();
    await session.wifi.scan();
    expect(events.map((e) => e.endpoint), contains(ProvEndpoints.scan));
    await session.close();
  });

  test('connect passes requestTimeout to the BLE adapter', () async {
    final platform = SilentBlePlatform();
    UniversalBle.setInstance(platform);
    addTearDown(() {
      platform.release();
      UniversalBle.timeout = const Duration(seconds: 10);
    });
    final device = EspDevice(
      const UniversalBleDevice(
        id: 'AA:BB',
        name: 'PROV_1',
        rssi: null,
        serviceUuid: defaultServiceUuid,
      ),
    );
    const limit = Duration(milliseconds: 300);
    // Shorter than the request limit, so it would win if it still applied.
    UniversalBle.timeout = const Duration(milliseconds: 50);
    await expectLater(
      device.connect(requestTimeout: limit),
      throwsA(isA<ProvTimeout>().having((e) => e.timeout, 'timeout', limit)),
    );
    // The adapter got the same value: its read limit is that plus 1 second.
    expect(
      platform.readTimeout,
      lessThanOrEqualTo(limit + const Duration(seconds: 1)),
    );
    expect(platform.disconnected, isTrue);
  });

  test('findDevice matches the exact QR name', () async {
    final scanner = _FakeScanner([
      _FakeDevice('PROV_1A', _FakeTransport(sec0)),
      _FakeDevice('prov_1', _FakeTransport(sec0)),
    ]);
    final device = await EspProvisioning(scanner: scanner).findDevice('PROV_1');
    expect(device.name, 'prov_1');
  });

  test('findDevice times out and stops scanning', () async {
    var cancelled = false;
    final controller = StreamController<DiscoveredDevice>(
      onCancel: () => cancelled = true,
    );
    final scanner = _StreamScanner(controller.stream);
    await expectLater(
      EspProvisioning(scanner: scanner)
          .findDevice('PROV_X', timeout: const Duration(milliseconds: 20)),
      throwsA(isA<TransportException>()),
    );
    expect(cancelled, isTrue);
  });

  test('findDevice reports a missing device', () async {
    final scanner = _FakeScanner(const []);
    await expectLater(
      EspProvisioning(scanner: scanner).findDevice('PROV_X'),
      throwsA(isA<TransportException>()),
    );
  });
}

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:esp_prov_core/esp_prov_core.dart';
import 'package:esp_prov_core/src/proto/constants.pb.dart' as pb;
import 'package:esp_prov_core/src/proto/network_config.pb.dart' as pb;
import 'package:esp_prov_core/src/proto/network_constants.pb.dart' as pb;
import 'package:test/test.dart';

import '../support/fake_device.dart';
import '../support/network_handlers.dart';
import 'hanging_transport.dart';

const _pop = 'PoP-Quartz-Heron-8813';
const _username = 'user-Nimbus-Walrus-42';
const _password = 'pw-Falcon-Granite-7731';
const _ssid = 'ssid-Marker-Juniper-93';
const _passphrase = 'pass-Zebra-Cobalt-55';
const _payload = 'payload-Lumen-Orchid-27';
const _wrong = 'wrong-Secret-Tundra-64';

const List<String> _secrets = [
  _pop,
  _username,
  _password,
  _ssid,
  _passphrase,
  _payload,
  _wrong,
];

HangingTransport _transport(
  int secVer, {
  pb.Status setStatus = pb.Status.Success,
  bool rejectPassphrase = false,
}) => HangingTransport(
  FakeDevice(
    protoVer: protoVerJson(secVer: secVer, secPatchVer: 1),
    pop: _pop,
    username: _username,
    password: _password,
    extraEndpoints: {'custom-data'},
    handlers: {
      'custom-data': (request) => [...request.reversed],
      ProvEndpoints.config: configHandler(
        setStatus: setStatus,
        wifiStatuses: [
          if (rejectPassphrase)
            pb.RespGetWifiStatus(
              status: pb.Status.Success,
              wifiStaState: pb.WifiStationState.ConnectionFailed,
              wifiFailReason: pb.WifiConnectFailedReason.AuthError,
            )
          else
            pb.RespGetWifiStatus(
              status: pb.Status.Success,
              wifiStaState: pb.WifiStationState.Connected,
              wifiConnected: pb.WifiConnectedState(
                ip4Addr: '192.168.1.42',
                ssid: utf8.encode(_ssid),
              ),
            ),
        ],
      ),
    },
  ),
);

ProvCredentials? _credentials(int secVer, {bool wrong = false}) => secVer == 0
    ? null
    : secVer == 1
    ? ProvCredentials.pop(wrong ? _wrong : _pop)
    : ProvCredentials.security2(
        username: _username,
        password: wrong ? _wrong : _password,
      );

/// Open, provision Wi-Fi and send a custom request.
Future<WifiProvisionState> _run(
  HangingTransport transport,
  int secVer,
  void Function(ProvLogEvent) onLog, {
  bool wrong = false,
}) async {
  final session = await EspSession.open(
    transport,
    credentials: _credentials(secVer, wrong: wrong),
    onLog: onLog,
  );
  final last = await session.wifi
      .provision(ssid: _ssid, passphrase: _passphrase)
      .last;
  if (last case WifiFailed(:final error?)) throw error;
  await session.custom('custom-data').send(utf8.encode(_payload));
  await session.close();
  return last;
}

void _expectNoSecrets(List<ProvLogEvent> events) {
  expect(events, isNotEmpty);
  final text = [
    for (final e in events) ...[
      '$e',
      e.level.name,
      e.step,
      '${e.endpoint}',
      '${e.requestBytes}',
      '${e.responseBytes}',
    ],
  ].join('\n').toLowerCase();
  for (final secret in _secrets) {
    final bytes = utf8.encode(secret);
    for (final form in [
      secret,
      [...secret.split('').reversed].join(),
      bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join(),
      base64.encode(bytes),
    ]) {
      expect(text, isNot(contains(form.toLowerCase())));
    }
  }
}

List<ProvLogEvent> _errors(List<ProvLogEvent> events) => [
  for (final e in events)
    if (e.level == ProvLogLevel.error) e,
];

void main() {
  for (final secVer in [0, 1, 2]) {
    group('Security $secVer logs carry no secrets', () {
      test('on success', () async {
        final events = <ProvLogEvent>[];
        await _run(_transport(secVer), secVer, events.add);
        _expectNoSecrets(events);
        expect(_errors(events), isEmpty);
      });

      // Security 0 has no secret to get wrong.
      if (secVer != 0) {
        test('with a wrong PoP or password', () async {
          final events = <ProvLogEvent>[];
          await expectLater(
            _run(_transport(secVer), secVer, events.add, wrong: true),
            throwsA(isA<PopMismatch>()),
          );
          _expectNoSecrets(events);
          expect(_errors(events).single.step, 'handshake');
        });
      }

      test('with a wrong Wi-Fi passphrase', () async {
        final events = <ProvLogEvent>[];
        final last = await _run(
          _transport(secVer, rejectPassphrase: true),
          secVer,
          events.add,
        );
        expect(
          last,
          isA<WifiFailed>().having(
            (s) => s.reason,
            'reason',
            WifiFailureReason.authError,
          ),
        );
        _expectNoSecrets(events);
      });

      test('with secrets in the transport error text', () async {
        for (final endpoint in [
          ProvEndpoints.protoVer,
          ProvEndpoints.session,
          ProvEndpoints.config,
          'custom-data',
        ]) {
          for (final error in <Object>[
            StateError(_secrets.join(' ')),
            TransportException(_secrets.join(' ')),
          ]) {
            final events = <ProvLogEvent>[];
            final transport = _transport(secVer)
              ..intercept = (e, n) =>
                  e == endpoint ? Future.error(error) : null;
            await expectLater(
              _run(transport, secVer, events.add),
              throwsA(isA<ProvException>()),
            );
            _expectNoSecrets(events);
            expect(_errors(events), hasLength(1));
          }
        }
      });
    });
  }

  test('events describe each step', () async {
    final events = <ProvLogEvent>[];
    await _run(_transport(1), 1, events.add);
    expect(
      [
        for (final e in events)
          if (e.level == ProvLogLevel.info) e.step,
      ],
      ['scheme', 'handshake', 'close'],
    );
    final debug = [
      for (final e in events)
        if (e.level == ProvLogLevel.debug) e,
    ];
    expect(debug.map((e) => e.step).toSet(), {
      'version',
      'handshake',
      'SetWifiConfig',
      'ApplyWifiConfig',
      'GetWifiStatus',
      'request',
    });
    // Each message: one event before sending, one with the response.
    final custom = debug.where((e) => e.step == 'request').toList();
    expect(custom, hasLength(2));
    expect(custom.first.endpoint, 'custom-data');
    expect(custom.first.requestBytes, _payload.length);
    expect(custom.first.responseBytes, isNull);
    expect(custom.last.requestBytes, _payload.length);
    expect(custom.last.responseBytes, _payload.length);
    expect(
      '${custom.last}',
      'ProvLogEvent(debug, request, endpoint: custom-data, '
          'requestBytes: ${_payload.length}, '
          'responseBytes: ${_payload.length})',
    );
  });

  test('a non-success status logs one error for its command', () async {
    final events = <ProvLogEvent>[];
    await expectLater(
      _run(_transport(1, setStatus: pb.Status.InvalidArgument), 1, events.add),
      throwsA(isA<ProvStatusException>()),
    );
    expect(_errors(events).single.step, 'SetWifiConfig');
    expect(_errors(events).single.endpoint, ProvEndpoints.config);
  });

  for (final (name, response) in [
    ('an undecodable', [0xff, 0xff, 0xff]),
    (
      'an unexpected',
      pb.NetworkConfigPayload(
        msg: pb.NetworkConfigMsgType.TypeRespApplyWifiConfig,
      ).writeToBuffer(),
    ),
  ]) {
    test('$name response logs one error for its command', () async {
      final events = <ProvLogEvent>[];
      final transport = _transport(0);
      transport.device.handlers[ProvEndpoints.config] = (_) => response;
      final session = await EspSession.open(transport, onLog: events.add);
      final last = await session.wifi
          .provision(ssid: _ssid, passphrase: _passphrase)
          .last;
      expect((last as WifiFailed).error, isA<CryptoException>());
      expect(_errors(events).single.step, 'SetWifiConfig');
    });
  }

  test('scan and ctrl commands use their command names', () async {
    final events = <ProvLogEvent>[];
    final transport = _transport(0)
      ..device.handlers[ProvEndpoints.scan] = scanHandler();
    transport.device.handlers[ProvEndpoints.ctrl] = (_) => <int>[0xff, 0xff];
    final session = await EspSession.open(transport, onLog: events.add);
    await session.wifi.scan();
    await expectLater(session.ctrl.resetWifi(), throwsA(isA<ProvException>()));
    expect(events.map((e) => e.step), contains('ScanWifiStart'));
    expect(events.map((e) => e.step), contains('ScanWifiStatus'));
    expect(_errors(events).single.step, 'CtrlWifiReset');
  });

  test('a failed version or scheme step logs one error', () async {
    final events = <ProvLogEvent>[];
    await expectLater(
      EspSession.open(_transport(1), onLog: events.add),
      throwsA(isA<MissingCredentials>()),
    );
    expect(_errors(events).single.step, 'scheme');

    events.clear();
    final transport = _transport(1)
      ..intercept = (e, n) => throw const DeviceDisconnected();
    await expectLater(
      EspSession.open(transport, onLog: events.add),
      throwsA(isA<DeviceDisconnected>()),
    );
    expect(_errors(events).single.step, 'version');
  });

  test('a failed close logs one error', () async {
    final events = <ProvLogEvent>[];
    final transport = _transport(0);
    final session = await EspSession.open(transport, onLog: events.add);
    transport.onDisconnect = () => throw const TransportException('nope');
    await expectLater(session.close(), throwsA(isA<TransportException>()));
    expect(_errors(events).single.step, 'close');
  });

  test('a throwing onLog fails nothing and reaches the zone', () async {
    final uncaught = <Object>[];
    final done = Completer<void>();
    unawaited(
      runZonedGuarded(() async {
        final session = await EspSession.open(
          _transport(1),
          credentials: const ProvCredentials.pop(_pop),
          onLog: (_) => throw StateError('logger'),
        );
        final endpoint = session.custom('custom-data');
        final body = Uint8List.fromList([1, 2]);
        expect(await endpoint.send(body), [2, 1]);
        expect(await endpoint.send(body), [2, 1]);
        await session.close();
        done.complete();
      }, (error, _) => uncaught.add(error)),
    );
    await done.future.timeout(const Duration(seconds: 5));
    expect(uncaught, isNotEmpty);
    expect(uncaught, everyElement(isA<StateError>()));
  });
}

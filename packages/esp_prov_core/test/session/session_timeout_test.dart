import 'dart:async';
import 'dart:typed_data';

import 'package:esp_prov_core/esp_prov_core.dart';
import 'package:test/test.dart';

import '../support/fake_device.dart';
import 'hanging_transport.dart';

const _short = Duration(milliseconds: 50);
const _pop = ProvCredentials.pop('p');

HangingTransport _transport({int secVer = 1}) => HangingTransport(
  FakeDevice(
    protoVer: protoVerJson(secVer: secVer),
    pop: 'p',
    extraEndpoints: {'custom-data'},
    handlers: {'custom-data': (request) => request},
  ),
);

Future<EspSession> _open(
  HangingTransport transport, {
  Duration requestTimeout = const Duration(seconds: 5),
}) => EspSession.open(
  transport,
  credentials: _pop,
  requestTimeout: requestTimeout,
);

Matcher _timesOut(String endpoint, Duration timeout) => throwsA(
  isA<ProvTimeout>()
      .having((e) => e.endpoint, 'endpoint', endpoint)
      .having((e) => e.timeout, 'timeout', timeout),
);

final _body = Uint8List.fromList([1, 2, 3]);

void main() {
  for (final (name, endpoint, nth) in [
    ('proto-ver', ProvEndpoints.protoVer, 1),
    ('the first handshake message', ProvEndpoints.session, 1),
    ('the proof message', ProvEndpoints.session, 2),
  ]) {
    test('open times out when $name hangs', () async {
      final transport = _transport()
        ..intercept = (e, n) => e == endpoint && n == nth ? never() : null;
      await expectLater(
        _open(transport, requestTimeout: const Duration(milliseconds: 500)),
        _timesOut(endpoint, const Duration(milliseconds: 500)),
      );
    });
  }

  test('a hung request times out and poisons the session', () async {
    final transport = _transport();
    final session = await _open(transport);
    transport.intercept = (e, n) => never();
    await expectLater(
      session.request('custom-data', _body, timeout: _short),
      _timesOut('custom-data', _short),
    );
    transport.intercept = null;
    await expectLater(
      session.request('custom-data', _body),
      throwsA(
        isA<TransportException>().having(
          (e) => e.cause,
          'cause',
          isA<ProvTimeout>(),
        ),
      ),
    );
    expect(transport.sends['custom-data'], 1);
  });

  test('requestTimeout applies when no timeout is given', () async {
    final transport = _transport(secVer: 0);
    final session = await EspSession.open(transport, requestTimeout: _short);
    transport.intercept = (e, n) => never();
    await expectLater(
      session.request('custom-data', _body),
      _timesOut('custom-data', _short),
    );
  });

  test('a per-call timeout can exceed requestTimeout', () async {
    final transport = _transport(secVer: 0);
    final session = await EspSession.open(transport, requestTimeout: _short);
    transport.intercept = (e, n) =>
        Future.delayed(const Duration(milliseconds: 150), () => _body);
    expect(
      await session.request(
        'custom-data',
        _body,
        timeout: const Duration(seconds: 5),
      ),
      _body,
    );
  });

  test('time spent waiting in the queue does not count', () async {
    final transport = _transport(secVer: 0);
    final session = await EspSession.open(transport);
    transport.intercept = (e, n) =>
        Future.delayed(Duration(milliseconds: n == 1 ? 300 : 0), () => _body);
    final first = session.request('custom-data', _body);
    final second = session.request(
      'custom-data',
      _body,
      timeout: const Duration(milliseconds: 150),
    );
    expect(await first, _body);
    expect(await second, _body);
  });

  test('a late response or error after a timeout is harmless', () async {
    for (final fail in [false, true]) {
      final transport = _transport();
      final events = <ProvLogEvent>[];
      final session = await EspSession.open(
        transport,
        credentials: _pop,
        onLog: events.add,
      );
      events.clear();
      final late = Completer<Uint8List>();
      transport.intercept = (e, n) => late.future;
      await expectLater(
        session.request('custom-data', _body, timeout: _short),
        throwsA(isA<ProvTimeout>()),
      );
      if (fail) {
        late.completeError(StateError('late'));
      } else {
        late.complete(_body);
      }
      // An unhandled async error would fail the test here.
      await Future<void>.delayed(_short);
      expect(events.map((e) => e.level), [
        ProvLogLevel.debug,
        ProvLogLevel.error,
      ]);
    }
  });

  test('a late error from a hung open is harmless', () async {
    final late = Completer<Uint8List>();
    final transport = _transport()..intercept = (e, n) => late.future;
    await expectLater(
      _open(transport, requestTimeout: _short),
      throwsA(isA<ProvTimeout>()),
    );
    late.completeError(StateError('late'));
    await Future<void>.delayed(_short);
  });

  Matcher wraps(String endpoint) => throwsA(
    isA<TransportException>()
        .having((e) => e.message, 'message', 'Sending to "$endpoint" failed.')
        .having((e) => e.cause, 'cause', isA<StateError>()),
  );

  test('a foreign error from send is wrapped in request', () async {
    final transport = _transport();
    final session = await _open(transport);
    transport.intercept = (e, n) => throw StateError('gatt');
    await expectLater(
      session.request('custom-data', _body),
      wraps('custom-data'),
    );
  });

  test('a foreign error from send is wrapped in open', () async {
    for (final endpoint in [ProvEndpoints.protoVer, ProvEndpoints.session]) {
      final transport = _transport()
        ..intercept = (e, n) => e == endpoint
            ? Future.error(StateError('gatt'), StackTrace.current)
            : null;
      await expectLater(_open(transport), wraps(endpoint));
    }
  });
}

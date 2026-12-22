import 'dart:async';
import 'dart:typed_data';

import 'package:esp_prov_core/esp_prov_core.dart';
import 'package:test/test.dart';

import '../support/fake_device.dart';
import 'hanging_transport.dart';

const _long = Duration(seconds: 20);
final _body = Uint8List.fromList([1, 2, 3]);

Future<(HangingTransport, EspSession)> _open({
  Duration requestTimeout = _long,
}) async {
  final transport = HangingTransport(
    FakeDevice(
      protoVer: protoVerJson(secVer: 0, caps: ['no_sec']),
      extraEndpoints: {'custom-data'},
      handlers: {'custom-data': (request) => request},
    ),
  );
  final session = await EspSession.open(
    transport,
    requestTimeout: requestTimeout,
  );
  return (transport, session);
}

void main() {
  test('close fails a hung request with SessionClosed', () async {
    final (transport, session) = await _open();
    final late = Completer<Uint8List>();
    transport.intercept = (e, n) => late.future;
    final request = expectLater(
      session.request('custom-data', _body),
      throwsA(isA<SessionClosed>()),
    );
    await Future<void>.delayed(const Duration(milliseconds: 10));
    await session.close();
    await request.timeout(const Duration(seconds: 1));
    late.completeError(StateError('late'));
    await Future<void>.delayed(const Duration(milliseconds: 10));
  });

  test('close fails queued requests with SessionClosed', () async {
    final (transport, session) = await _open();
    transport.intercept = (e, n) => never();
    final requests = [
      for (var i = 0; i < 3; i++)
        expectLater(
          session.request('custom-data', _body),
          throwsA(isA<SessionClosed>()),
        ),
    ];
    await Future<void>.delayed(const Duration(milliseconds: 10));
    await session.close();
    await Future.wait(requests).timeout(const Duration(seconds: 1));
    expect(transport.sends['custom-data'], 1);
    await expectLater(
      session.request('custom-data', _body),
      throwsA(isA<SessionClosed>()),
    );
  });

  test('a request made just before close is never sent', () async {
    final (transport, session) = await _open();
    final request = expectLater(
      session.request('custom-data', _body),
      throwsA(isA<SessionClosed>()),
    );
    await session.close();
    await request;
    expect(transport.sends['custom-data'], isNull);
  });

  test('a hung disconnect times out', () async {
    const limit = Duration(milliseconds: 50);
    final (transport, session) = await _open(requestTimeout: limit);
    transport.onDisconnect = () => Completer<void>().future;
    await expectLater(
      session.close(),
      throwsA(
        isA<ProvTimeout>()
            .having((e) => e.endpoint, 'endpoint', 'disconnect')
            .having((e) => e.timeout, 'timeout', limit),
      ),
    );
    await expectLater(session.close(), throwsA(isA<ProvTimeout>()));
  });

  test('a later close finishes when the first one does', () async {
    final (transport, session) = await _open();
    final disconnect = Completer<void>();
    transport.onDisconnect = () => disconnect.future;
    final first = session.close();
    var finished = false;
    final second = session.close().then((_) => finished = true);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(finished, isFalse);
    disconnect.complete();
    await Future.wait([first, second]);
  });

  test('a failed close raises nothing for callers that do not wait', () async {
    final uncaught = <Object>[];
    final done = Completer<void>();
    unawaited(
      runZonedGuarded(() async {
        final (transport, session) = await _open();
        transport.onDisconnect = () async =>
            throw const TransportException('nope');
        final first = session.close();
        unawaited(session.close());
        await expectLater(first, throwsA(isA<TransportException>()));
        await Future<void>.delayed(const Duration(milliseconds: 10));
        done.complete();
      }, (error, _) => uncaught.add(error)),
    );
    await done.future.timeout(const Duration(seconds: 5));
    expect(uncaught, isEmpty);
  });

  test('a device disconnect does not abort an established request', () async {
    final (transport, session) = await _open();
    final late = Completer<Uint8List>();
    transport.intercept = (e, n) => late.future;
    final request = session.request('custom-data', _body);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    transport.device.dropLink();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    late.complete(_body);
    expect(await request, _body);
  });

  test('whenClosed completes once close starts', () async {
    final (transport, session) = await _open();
    final disconnect = Completer<void>();
    transport.onDisconnect = () => disconnect.future;
    expect(session.isClosed, isFalse);
    final close = session.close();
    expect(session.isClosed, isTrue);
    await session.whenClosed.timeout(const Duration(seconds: 1));
    disconnect.complete();
    await close;
  });
}

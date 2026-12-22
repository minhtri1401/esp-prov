// How provision() and scan() end: failures, cancel and close.
import 'dart:async';
import 'dart:typed_data';

import 'package:esp_prov_core/esp_prov_core.dart';
import 'package:esp_prov_core/src/proto/constants.pb.dart' as pb;
import 'package:esp_prov_core/src/proto/network_config.pb.dart' as pb;
import 'package:esp_prov_core/src/proto/network_constants.pb.dart' as pb;
import 'package:test/test.dart';

import '../session/hanging_transport.dart';
import '../support/fake_device.dart';
import '../support/network_handlers.dart';

/// Sends on `prov-config`, in order.
const _set = 1;
const _apply = 2;
const _status = 3;

/// Bytes on which protobuf.dart throws something other than its own
/// `InvalidProtocolBufferException`.
const _rangeError = [250, 37, 173, 191, 227, 226, 137, 87];
const _argumentError = [
  98, 232, 187, 186, 255, 251, 56, 122, 170, 69, 56, //
  162, 181, 159, 15, 113, 85, 252, 215, 31, 87, 224,
];

typedef _Failure = (String reason, ProvException? error);

/// One of the two provisioning flows, seen the same way.
final class _Flow {
  const new(this.name, this.provision, this.failure);

  final String name;
  final Stream<Object> Function(
    EspSession session, {
    Duration timeout,
    Duration pollInterval,
  })
  provision;
  final _Failure Function(Object state) failure;
}

final _flows = [
  _Flow(
    'Wi-Fi',
    (
      session, {
      timeout = const Duration(seconds: 30),
      pollInterval = const Duration(milliseconds: 1),
    }) => session.wifi.provision(
      ssid: 'Home',
      passphrase: 'password1',
      timeout: timeout,
      pollInterval: pollInterval,
    ),
    (state) {
      final failed = state as WifiFailed;
      return (failed.reason.name, failed.error);
    },
  ),
  _Flow(
    'Thread',
    (
      session, {
      timeout = const Duration(seconds: 30),
      pollInterval = const Duration(milliseconds: 1),
    }) => session.thread.provision(
      datasetTlvs: Uint8List.fromList([1]),
      timeout: timeout,
      pollInterval: pollInterval,
    ),
    (state) {
      final failed = state as ThreadFailed;
      return (failed.reason.name, failed.error);
    },
  ),
];

/// A session with a device that never finishes connecting.
Future<(HangingTransport, EspSession)> _open({
  pb.Status setStatus = pb.Status.Success,
  Duration requestTimeout = const Duration(seconds: 30),
  int secVer = 0,
  void Function(ProvLogEvent)? onLog,
}) async {
  final transport = HangingTransport(
    FakeDevice(
      protoVer: protoVerJson(
        secVer: secVer,
        caps: [
          if (secVer == 0) 'no_sec',
          if (secVer == 1) 'no_pop',
          'wifi_prov',
          'thread_prov',
        ],
      ),
      extraEndpoints: {'custom-data'},
      handlers: {
        'custom-data': (request) => request,
        'prov-config': configHandler(
          setStatus: setStatus,
          wifiStatuses: [
            pb.RespGetWifiStatus(
              status: pb.Status.Success,
              wifiStaState: pb.WifiStationState.Connecting,
            ),
          ],
          threadStatuses: [
            pb.RespGetThreadStatus(
              status: pb.Status.Success,
              threadState: pb.ThreadNetworkState.Attaching,
            ),
          ],
        ),
        'prov-scan': scanHandler(pollsUntilFinished: 999),
      },
    ),
  );
  final session = await EspSession.open(
    transport,
    requestTimeout: requestTimeout,
    onLog: onLog,
  );
  return (transport, session);
}

/// Holds the [nth] `prov-config` send until the returned completer completes.
/// `reached` completes when that send arrives.
({Completer<void> gate, Future<void> reached}) _hold(
  HangingTransport transport,
  int nth, {
  Error? failWith,
}) {
  final gate = Completer<void>();
  final reached = Completer<void>();
  transport.intercept = (endpoint, n) {
    if (endpoint != 'prov-config' || n != nth) return null;
    final request = transport.lastRequest;
    return Future<Uint8List>(() async {
      reached.complete();
      await gate.future;
      if (failWith != null) throw failWith;
      return await transport.device.send(endpoint, request);
    });
  };
  return (gate: gate, reached: reached.future);
}

/// Runs [body] and returns the timers it created that are still pending.
Future<List<Timer>> _pendingTimers(Future<void> Function() body) async {
  final timers = <Timer>[];
  await runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      createTimer: (self, parent, zone, duration, callback) {
        final timer = parent.createTimer(zone, duration, callback);
        timers.add(timer);
        return timer;
      },
    ),
  );
  return [
    for (final timer in timers)
      if (timer.isActive) timer,
  ];
}

Future<void> _settle() =>
    Future<void>.delayed(const Duration(milliseconds: 20));

/// The states of [stream] and whether it has ended.
(List<Object>, Future<void>) _collect(Stream<Object> stream) {
  final states = <Object>[];
  final done = Completer<void>();
  stream.listen(states.add, onDone: done.complete);
  return (states, done.future.timeout(const Duration(seconds: 2)));
}

void main() {
  for (final flow in _flows) {
    group('${flow.name} failures', () {
      Future<void> expectFailure(
        Stream<Object> stream,
        String reason,
        Matcher error,
      ) async {
        final states = await stream.toList().timeout(
          const Duration(seconds: 2),
        );
        final (actualReason, actualError) = flow.failure(states.last);
        expect(actualReason, reason);
        expect(actualError, error);
        expect(states.where((s) => s is WifiFailed || s is ThreadFailed), [
          states.last,
        ]);
      }

      for (final nth in [_set, _apply, _status]) {
        test('a disconnect in request $nth', () async {
          final (transport, session) = await _open();
          transport.intercept = (endpoint, n) =>
              endpoint == 'prov-config' && n == nth
              ? Future.error(const DeviceDisconnected())
              : null;
          await expectFailure(
            flow.provision(session),
            'deviceDisconnected',
            isA<DeviceDisconnected>(),
          );
        });
      }

      test('a request the device never answers', () async {
        final (transport, session) = await _open(
          requestTimeout: const Duration(milliseconds: 30),
        );
        transport.intercept = (endpoint, n) =>
            endpoint == 'prov-config' && n == _status ? never() : null;
        await expectFailure(
          flow.provision(session),
          'requestTimeout',
          isA<ProvTimeout>(),
        );
      });

      test('a transport error', () async {
        final (transport, session) = await _open();
        transport.intercept = (endpoint, n) => endpoint == 'prov-config'
            ? Future.error(StateError('radio'))
            : null;
        await expectFailure(
          flow.provision(session),
          'transportError',
          isA<TransportException>(),
        );
      });

      test('a device status error', () async {
        final (_, session) = await _open(setStatus: pb.Status.InvalidArgument);
        await expectFailure(
          flow.provision(session),
          'protocolError',
          isA<ProvStatusException>().having(
            (e) => e.status,
            'status',
            ProvStatus.invalidArgument,
          ),
        );
      });

      test('a missing endpoint', () async {
        final (transport, session) = await _open();
        transport.device.endpoints.remove('prov-config');
        await expectFailure(
          flow.provision(session),
          'protocolError',
          isA<UnknownEndpoint>(),
        );
      });

      for (final (name, bytes) in [
        ('truncated', [8]),
        ('out of range', _rangeError),
        ('invalid', _argumentError),
      ]) {
        test('a garbled ($name) response', () async {
          final (transport, session) = await _open();
          transport.intercept = (endpoint, n) => endpoint == 'prov-config'
              ? Future.value(Uint8List.fromList(bytes))
              : null;
          await expectFailure(
            flow.provision(session),
            'protocolError',
            isA<CryptoException>(),
          );
        });
      }

      test('no progress has no error', () async {
        final (_, session) = await _open();
        await expectFailure(
          flow.provision(session, timeout: const Duration(milliseconds: 20)),
          'timeout',
          isNull,
        );
      });

      test('a disconnect between polls', () async {
        final (transport, session) = await _open();
        final (states, done) = _collect(
          flow.provision(session, pollInterval: const Duration(minutes: 1)),
        );
        await _settle();
        transport.device.dropLink();
        await done;
        final (reason, error) = flow.failure(states.last);
        expect(reason, 'deviceDisconnected');
        expect(error, isA<DeviceDisconnected>());
        expect(error, isNot(isA<SessionClosed>()));
      });
    });

    group('${flow.name} close', () {
      // The transport never reports the disconnect.
      test('during a request', () async {
        final (transport, session) = await _open();
        transport.onDisconnect = () async {};
        final held = _hold(transport, _status);
        final (states, done) = _collect(flow.provision(session));
        await held.reached;
        await session.close();
        await done;
        final (reason, error) = flow.failure(states.last);
        expect(reason, 'deviceDisconnected');
        expect(error, isA<SessionClosed>());
      });

      test('during the poll delay', () async {
        final (transport, session) = await _open();
        transport.onDisconnect = () async {};
        late List<Object> states;
        final pending = await _pendingTimers(() async {
          final (s, done) = _collect(
            flow.provision(session, pollInterval: const Duration(minutes: 1)),
          );
          states = s;
          await _settle();
          await session.close();
          await done;
        });
        final (reason, error) = flow.failure(states.last);
        expect(reason, 'deviceDisconnected');
        expect(error, isA<SessionClosed>());
        expect(pending, isEmpty);
      });
    });

    group('${flow.name} cancel', () {
      for (final (name, nth) in [
        ('set', _set),
        ('apply', _apply),
        ('status', _status),
      ]) {
        test('during the $name request lets only that one finish', () async {
          final (transport, session) = await _open(secVer: 1);
          final held = _hold(transport, nth);
          final subscription = flow.provision(session).listen((_) {});
          await held.reached;
          var cancelled = false;
          final cancel = subscription.cancel().then((_) => cancelled = true);
          await _settle();
          expect(cancelled, isFalse);
          held.gate.complete();
          await cancel;
          await _settle();
          expect(transport.sends['prov-config'], nth);
          // The cipher state is intact.
          final states = await flow
              .provision(session, timeout: Duration.zero)
              .toList();
          expect(flow.failure(states.last), ('timeout', null));
        });
      }

      for (final (name, sent) in [('set', 0), ('apply', _set)]) {
        test('a queued $name request is never sent', () async {
          final events = <ProvLogEvent>[];
          final (transport, session) = await _open(
            secVer: 1,
            onLog: events.add,
          );
          final setGate = Completer<void>();
          final setReached = Completer<void>();
          final customGate = Completer<void>();
          final customReached = Completer<void>();
          transport.intercept = (endpoint, n) {
            final (gate, reached) = switch ((endpoint, n)) {
              ('prov-config', _set) when sent > 0 => (setGate, setReached),
              ('custom-data', 1) => (customGate, customReached),
              _ => (null, null),
            };
            if (gate == null) return null;
            final request = transport.lastRequest;
            return Future<Uint8List>(() async {
              reached!.complete();
              await gate.future;
              return await transport.device.send(endpoint, request);
            });
          };
          final body = Uint8List.fromList([1, 2, 3]);
          late StreamSubscription<Object> subscription;
          late Future<Uint8List> custom;
          if (sent == 0) {
            custom = session.request('custom-data', body);
            subscription = flow.provision(session).listen((_) {});
          } else {
            subscription = flow.provision(session).listen((_) {});
            await setReached.future;
            // Queued behind Set, so Apply queues behind it.
            custom = session.request('custom-data', body);
            setGate.complete();
          }
          await customReached.future;
          await _settle();
          final cancel = subscription.cancel();
          customGate.complete();
          expect(await custom, body);
          await cancel.timeout(const Duration(seconds: 1));
          await _settle();
          expect(transport.sends['prov-config'] ?? 0, sent);
          expect(events.where((e) => e.level == ProvLogLevel.error), isEmpty);
          // The cipher did not advance for the skipped request.
          expect(await session.request('custom-data', body), body);
        });
      }

      test('during the poll delay completes promptly', () async {
        final (transport, session) = await _open();
        final pending = await _pendingTimers(() async {
          final subscription = flow
              .provision(session, pollInterval: const Duration(minutes: 1))
              .listen((_) {});
          await _settle();
          await subscription.cancel().timeout(const Duration(seconds: 1));
        });
        expect(transport.sends['prov-config'], _status);
        expect(pending, isEmpty);
      });

      test('during a request that then fails raises nothing', () async {
        final (transport, session) = await _open();
        final held = _hold(transport, _set, failWith: StateError('radio'));
        final subscription = flow.provision(session).listen((_) {});
        await held.reached;
        final cancel = subscription.cancel();
        held.gate.complete();
        await cancel;
      });

      test('on a state sends nothing more', () async {
        final (transport, session) = await _open();
        final cancelled = Completer<void>();
        late StreamSubscription<Object> subscription;
        subscription = flow.provision(session).listen((_) {
          cancelled.complete(subscription.cancel());
        });
        await cancelled.future;
        await _settle();
        expect(transport.sends['prov-config'], isNull);
      });

      test('pausing holds the flow until resumed', () async {
        final (transport, session) = await _open();
        final states = <Object>[];
        final subscription = flow.provision(session).listen(states.add)
          ..pause();
        await _settle();
        expect(states, isEmpty);
        expect(transport.sends['prov-config'], isNull);
        subscription.resume();
        await _settle();
        expect(states, hasLength(2));
        await subscription.cancel();
      });
    });
  }

  test('close during the scan poll delay ends the scan', () async {
    final (transport, session) = await _open();
    transport.onDisconnect = () async {};
    final scanner = WifiProvisioner(
      session,
      scanPollInterval: const Duration(minutes: 1),
    );
    final pending = await _pendingTimers(() async {
      final result = expectLater(scanner.scan(), throwsA(isA<SessionClosed>()));
      await _settle();
      await session.close();
      await result.timeout(const Duration(seconds: 1));
    });
    expect(pending, isEmpty);
  });
}

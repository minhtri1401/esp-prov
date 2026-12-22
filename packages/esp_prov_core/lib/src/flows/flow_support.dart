import 'dart:async';
import 'dart:math' as math;

import 'package:esp_prov_core/src/errors/prov_exception.dart';
import 'package:esp_prov_core/src/errors/prov_status.dart';
import 'package:esp_prov_core/src/proto/constants.pb.dart' as pb;
import 'package:esp_prov_core/src/proto/network_config.pb.dart' as pb;
import 'package:esp_prov_core/src/proto/network_ctrl.pb.dart' as pb;
import 'package:esp_prov_core/src/proto/network_scan.pb.dart' as pb;
import 'package:esp_prov_core/src/session/esp_session.dart';
import 'package:esp_prov_core/src/session/request_skipped.dart';
import 'package:esp_prov_core/src/transport/prov_transport.dart';

/// Scan results are fetched at most this many per request: the firmware
/// caps a BLE response at 256 bytes (see esp_prov `scan_wifi_APs`).
const scanPageSize = 4;

/// Checks the status carried by a `prov-config` [response], logging a failure
/// under its command name. Throws [ProvStatusException] unless it is
/// `Success`.
void checkConfigStatus(
  EspSession session,
  pb.NetworkConfigPayload response,
  pb.Status status,
  String operation,
) => _logged(
  session,
  response.msg.name.replaceFirst('TypeResp', ''),
  ProvEndpoints.config,
  () => _checkStatus(status, operation),
);

/// Logs a failed [step] when [check] rejects a response.
T _logged<T>(
  EspSession session,
  String step,
  String endpoint,
  T Function() check,
) {
  try {
    return check();
  } on ProvException {
    session.logFailedStep(step, endpoint);
    rethrow;
  }
}

/// Throws [ProvStatusException] unless [status] is `Success`.
void _checkStatus(pb.Status status, String operation) {
  if (status != pb.Status.Success) {
    throw ProvStatusException(
      ProvStatus.fromValue(status.value),
      operation: operation,
    );
  }
}

T _decode<T extends Object>(String endpoint, T Function() parse) {
  try {
    return parse();
    // On garbled bytes protobuf.dart throws RangeError and ArgumentError as
    // well as InvalidProtocolBufferException.
  } on Object catch (e) {
    throw CryptoException(
      // Only the type: the error text may quote the decrypted bytes.
      'Could not decode the $endpoint response (${e.runtimeType}). The '
      'session keys are probably out of sync; reconnect.',
    );
  }
}

Never _unexpected(String endpoint, Object got, Object expected) =>
    throw CryptoException(
      'Unexpected $endpoint response $got (expected $expected). The session '
      'keys are probably out of sync; reconnect.',
    );

/// Sends a `prov-scan` command and checks the response type and status.
Future<pb.NetworkScanPayload> scanRequest(
  EspSession session,
  pb.NetworkScanPayload command,
  pb.NetworkScanMsgType expected,
) async {
  final step = command.msg.name.replaceFirst('TypeCmd', '');
  final bytes = await session.requestStep(
    step,
    ProvEndpoints.scan,
    command.writeToBuffer(),
  );
  return _logged<pb.NetworkScanPayload>(session, step, ProvEndpoints.scan, () {
    final response = _decode(
      ProvEndpoints.scan,
      () => pb.NetworkScanPayload.fromBuffer(bytes),
    );
    if (response.msg != expected) {
      _unexpected(ProvEndpoints.scan, response.msg, expected);
    }
    _checkStatus(response.status, expected.name);
    return response;
  });
}

/// Sends a `prov-config` command for [run] and checks the response type.
///
/// Throws [RequestSkipped] when [run] is cancelled before the request starts.
Future<pb.NetworkConfigPayload> configRequest(
  EspSession session,
  ProvisionRun run,
  pb.NetworkConfigPayload command,
  pb.NetworkConfigMsgType expected,
) async {
  final step = command.msg.name.replaceFirst('TypeCmd', '');
  final bytes = await session.requestStep(
    step,
    ProvEndpoints.config,
    command.writeToBuffer(),
    cancelled: () => run.cancelled,
  );
  return _logged<pb.NetworkConfigPayload>(
    session,
    step,
    ProvEndpoints.config,
    () {
      final response = _decode(
        ProvEndpoints.config,
        () => pb.NetworkConfigPayload.fromBuffer(bytes),
      );
      if (response.msg != expected) {
        _unexpected(ProvEndpoints.config, response.msg, expected);
      }
      return response;
    },
  );
}

/// Sends a `prov-ctrl` command and checks the response type and status.
Future<void> ctrlRequest(
  EspSession session,
  pb.NetworkCtrlPayload command,
  pb.NetworkCtrlMsgType expected,
) async {
  final step = command.msg.name.replaceFirst('TypeCmd', '');
  final bytes = await session.requestStep(
    step,
    ProvEndpoints.ctrl,
    command.writeToBuffer(),
  );
  _logged(session, step, ProvEndpoints.ctrl, () {
    final response = _decode(
      ProvEndpoints.ctrl,
      () => pb.NetworkCtrlPayload.fromBuffer(bytes),
    );
    if (response.msg != expected) {
      _unexpected(ProvEndpoints.ctrl, response.msg, expected);
    }
    _checkStatus(response.status, expected.name);
  });
}

/// Runs start -> status polling -> paged results on `prov-scan` and returns
/// every result page. Shared by Wi-Fi ([thread] false) and Thread scans.
Future<List<pb.NetworkScanPayload>> runNetworkScan(
  EspSession session, {
  required pb.NetworkScanPayload start,
  required bool thread,
  required Duration pollInterval,
  required int maxPolls,
}) async {
  final delay = _Delay();
  unawaited(session.whenClosed.then((_) => delay.end()));
  await scanRequest(
    session,
    start,
    thread
        ? pb.NetworkScanMsgType.TypeRespScanThreadStart
        : pb.NetworkScanMsgType.TypeRespScanWifiStart,
  );

  var count = 0;
  for (var poll = 1; ; poll++) {
    final status = await scanRequest(
      session,
      thread
          ? pb.NetworkScanPayload(
              msg: pb.NetworkScanMsgType.TypeCmdScanThreadStatus,
              cmdScanThreadStatus: pb.CmdScanThreadStatus(),
            )
          : pb.NetworkScanPayload(
              msg: pb.NetworkScanMsgType.TypeCmdScanWifiStatus,
              cmdScanWifiStatus: pb.CmdScanWifiStatus(),
            ),
      thread
          ? pb.NetworkScanMsgType.TypeRespScanThreadStatus
          : pb.NetworkScanMsgType.TypeRespScanWifiStatus,
    );
    final finished = thread
        ? status.respScanThreadStatus.scanFinished
        : status.respScanWifiStatus.scanFinished;
    if (finished) {
      count = thread
          ? status.respScanThreadStatus.resultCount
          : status.respScanWifiStatus.resultCount;
      break;
    }
    if (poll >= maxPolls) {
      throw const TransportException(
        'The device did not finish the network scan in time.',
      );
    }
    await delay.wait(pollInterval);
    if (session.isClosed) throw const SessionClosed();
  }

  final pages = <pb.NetworkScanPayload>[];
  var index = 0;
  while (index < count) {
    final size = math.min(scanPageSize, count - index);
    final page = await scanRequest(
      session,
      thread
          ? pb.NetworkScanPayload(
              msg: pb.NetworkScanMsgType.TypeCmdScanThreadResult,
              cmdScanThreadResult: pb.CmdScanThreadResult(
                startIndex: index,
                count: size,
              ),
            )
          : pb.NetworkScanPayload(
              msg: pb.NetworkScanMsgType.TypeCmdScanWifiResult,
              cmdScanWifiResult: pb.CmdScanWifiResult(
                startIndex: index,
                count: size,
              ),
            ),
      thread
          ? pb.NetworkScanMsgType.TypeRespScanThreadResult
          : pb.NetworkScanMsgType.TypeRespScanWifiResult,
    );
    final received = thread
        ? page.respScanThreadResult.entries.length
        : page.respScanWifiResult.entries.length;
    if (received == 0) break;
    pages.add(page);
    index += received;
  }
  return pages;
}

/// Poll delays that can be cut short for good, leaving no timer behind.
final class _Delay {
  final Completer<void> _ended = Completer<void>();
  Timer? _timer;
  Completer<void>? _waiting;

  /// Completes after [duration], or at once when [end] has been called.
  Future<void> wait(Duration duration) {
    if (_ended.isCompleted) return Future<void>.value();
    final waiting = _waiting = Completer<void>();
    _timer = Timer(duration, _wake);
    return waiting.future;
  }

  /// Wakes the current [wait] and makes later ones return at once.
  void end() {
    if (!_ended.isCompleted) _ended.complete();
    _wake();
  }

  void _wake() {
    _timer?.cancel();
    _timer = null;
    _waiting?.complete();
    _waiting = null;
  }
}

/// What the steps of one `provision()` run see of the outside world.
final class ProvisionRun {
  new _(this._session);

  final EspSession _session;
  final _Delay _delay = _Delay();
  bool _disconnected = false;
  bool _cancelled = false;

  /// Whether the caller cancelled. Check it after every await, and send
  /// nothing further when it is set.
  bool get cancelled => _cancelled;

  /// Waits [interval] before the next poll; returns early on cancel.
  ///
  /// Throws [SessionClosed] or [DeviceDisconnected] when the session is closed
  /// or the link drops, during the wait or before it.
  Future<void> pause(Duration interval) async {
    await _delay.wait(interval);
    if (_cancelled) return;
    if (_session.isClosed) throw const SessionClosed();
    if (_disconnected) throw const DeviceDisconnected();
  }
}

/// Picks the failure reason that stands for [error].
R failureReason<R>(
  ProvException error, {
  required R deviceDisconnected,
  required R requestTimeout,
  required R transportError,
  required R protocolError,
}) => switch (error) {
  DeviceDisconnected() => deviceDisconnected,
  ProvTimeout() => requestTimeout,
  TransportException() => transportError,
  _ => protocolError,
};

/// The stream of a `provision()` call: runs [steps] when listened to, and ends
/// a [ProvException] they throw in the state built by [failed].
///
/// An `async*` generator only notices a cancel at its next `yield`, so the
/// subscription is forwarded by hand: cancelling marks the run cancelled and
/// wakes its poll delay at once. A request still queued is skipped. The cancel
/// future completes when [steps] return, which lets a request that has already
/// started finish; cutting it would break the cipher state.
Stream<S> provisionStream<S>(
  EspSession session, {
  required Stream<S> Function(ProvisionRun run) steps,
  required S Function(ProvException error) failed,
}) {
  final run = ProvisionRun._(session);
  late final StreamController<S> controller;
  late final StreamSubscription<S> states;
  StreamSubscription<void>? link;

  void release() {
    run._delay.end();
    unawaited(link?.cancel());
    link = null;
  }

  controller = StreamController<S>(
    sync: true,
    onListen: () {
      link = session.onDisconnected.listen((_) {
        run._disconnected = true;
        run._delay.end();
      });
      unawaited(session.whenClosed.then((_) => run._delay.end()));
      states = steps(run).listen(
        controller.add,
        onError: (Object error, StackTrace stackTrace) {
          if (error is ProvException) {
            controller.add(failed(error));
          } else {
            controller.addError(error, stackTrace);
          }
        },
        onDone: () {
          release();
          unawaited(controller.close());
        },
      );
    },
    onPause: () => states.pause(),
    onResume: () => states.resume(),
    onCancel: () async {
      run._cancelled = true;
      release();
      try {
        await states.cancel();
      } on ProvException {
        // The request on the link failed after the cancel: nobody is left to
        // tell.
      } on RequestSkipped {
        // The cancel reached the request before it started.
      }
    },
  );
  return controller.stream;
}

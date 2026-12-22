import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:esp_prov_core/src/errors/prov_exception.dart';
import 'package:esp_prov_core/src/flows/custom_endpoint.dart';
import 'package:esp_prov_core/src/flows/prov_ctrl.dart';
import 'package:esp_prov_core/src/flows/thread_provisioner.dart';
import 'package:esp_prov_core/src/flows/wifi_provisioner.dart';
import 'package:esp_prov_core/src/security/security_scheme.dart';
import 'package:esp_prov_core/src/session/device_info.dart';
import 'package:esp_prov_core/src/session/prov_credentials.dart';
import 'package:esp_prov_core/src/session/prov_log.dart';
import 'package:esp_prov_core/src/session/request_skipped.dart';
import 'package:esp_prov_core/src/session/scheme_selector.dart';
import 'package:esp_prov_core/src/transport/prov_transport.dart';
import 'package:esp_prov_core/src/transport/serial_queue.dart';
import 'package:meta/meta.dart';

/// An authenticated provisioning session with one device.
final class EspSession {
  new _(
    this._transport,
    this.info,
    this._scheme,
    this._requestTimeout,
    this._onLog,
  ) : onDisconnected = _transport.onDisconnected.asBroadcastStream();

  /// Reads `proto-ver`, picks the security scheme the firmware declares,
  /// runs the handshake and returns the session.
  ///
  /// [requestTimeout] bounds each message of the handshake, and is the default
  /// limit of [request] and [close]. An `open` in progress cannot be aborted
  /// through this class: to give up before the timeout, disconnect
  /// [transport].
  ///
  /// [onLog] receives a [ProvLogEvent] for each message and milestone. An
  /// exception it throws does not affect the session, which carries on, but it
  /// is reported to the current [Zone] as an uncaught error. In a plain Dart
  /// program an uncaught error in the root zone ends the program, so a logger
  /// should not throw.
  ///
  /// Throws [SchemeMismatch] or [MissingCredentials] when [credentials] do
  /// not fit the firmware, [PopMismatch] when the device rejects them,
  /// [ProvTimeout] when the device does not answer, [HandshakeFailed] for
  /// other handshake errors and [FormatException] when `proto-ver` is
  /// malformed.
  static Future<EspSession> open(
    ProvTransport transport, {
    ProvCredentials? credentials,
    Duration requestTimeout = const Duration(seconds: 30),
    void Function(ProvLogEvent event)? onLog,
  }) async {
    var step = 'version';
    String? endpoint = ProvEndpoints.protoVer;
    try {
      final link = _BoundedTransport(transport, requestTimeout, () => step, (
        event,
      ) {
        _emit(onLog, event);
      });
      final info = transport.endpoints.contains(ProvEndpoints.protoVer)
          ? DeviceInfo.parse(
              utf8.decode(
                await link.send(
                  ProvEndpoints.protoVer,
                  Uint8List.fromList(utf8.encode('---')),
                ),
                allowMalformed: true,
              ),
            )
          : DeviceInfo.parse('');
      step = 'scheme';
      endpoint = null;
      final scheme = selectScheme(info, credentials);
      _emit(onLog, ProvLogEvent(level: ProvLogLevel.info, step: step));
      step = 'handshake';
      endpoint = ProvEndpoints.session;
      if (!transport.endpoints.contains(ProvEndpoints.session)) {
        throw UnknownEndpoint(ProvEndpoints.session);
      }
      await scheme.handshake(link);
      _emit(
        onLog,
        ProvLogEvent(level: ProvLogLevel.info, step: step, endpoint: endpoint),
      );
      return EspSession._(transport, info, scheme, requestTimeout, onLog);
    } on Object {
      _emit(
        onLog,
        ProvLogEvent(level: ProvLogLevel.error, step: step, endpoint: endpoint),
      );
      rethrow;
    }
  }

  final ProvTransport _transport;
  final SecurityScheme _scheme;
  final Duration _requestTimeout;
  final void Function(ProvLogEvent event)? _onLog;
  final SerialQueue _queue = SerialQueue();
  final Completer<void> _closing = Completer<void>();

  /// The outcome of the first [close] call.
  Completer<void>? _closed;

  /// Fails the request that is on the link, if any.
  void Function()? _abort;
  Object? _failure;
  WifiProvisioner? _wifi;
  ThreadProvisioner? _thread;
  ProvCtrl? _ctrl;

  /// Version and capabilities reported by the device.
  final DeviceInfo info;

  /// Security version in use (0, 1 or 2).
  int get securityVersion => _scheme.version;

  /// Endpoint names the transport discovered.
  Set<String> get endpoints => _transport.endpoints;

  /// Encrypts [body], sends it to [endpoint] and returns the decrypted
  /// response. Requests run one at a time, in call order.
  ///
  /// [timeout] defaults to the `requestTimeout` given to [open]. It starts
  /// when the request reaches the link, so time spent waiting behind earlier
  /// requests does not count. When it expires this throws [ProvTimeout]: close
  /// the session and open a new one.
  ///
  /// Throws [SessionClosed] if [close] is called before the response arrives.
  ///
  /// Security 1 and 2 ciphers are stateful, so after any failed request the
  /// device and this session disagree on cipher state. Later requests then
  /// rethrow a poisoning [DeviceDisconnected] as [DeviceDisconnected] and any
  /// other failure as [TransportException], asking the caller to reconnect.
  Future<Uint8List> request(
    String endpoint,
    Uint8List body, {
    Duration? timeout,
  }) => requestStep('request', endpoint, body, timeout: timeout);

  /// [request], logged under the name [step].
  ///
  /// [cancelled] is asked when the request reaches the front of the queue.
  /// When it returns true, nothing is encrypted or sent, nothing is logged,
  /// the session stays usable and this throws [RequestSkipped]. A request that
  /// has already started finishes.
  @internal
  Future<Uint8List> requestStep(
    String step,
    String endpoint,
    Uint8List body, {
    Duration? timeout,
    bool Function()? cancelled,
  }) => _queue.run(() async {
    if (cancelled?.call() ?? false) throw const RequestSkipped();
    try {
      return await _roundTrip(step, endpoint, body, timeout ?? _requestTimeout);
    } on Object {
      logFailedStep(step, endpoint);
      rethrow;
    }
  });

  /// Logs that [step] failed after its response arrived.
  @internal
  void logFailedStep(String step, String endpoint) => _emit(
    _onLog,
    ProvLogEvent(level: ProvLogLevel.error, step: step, endpoint: endpoint),
  );

  Future<Uint8List> _roundTrip(
    String step,
    String endpoint,
    Uint8List body,
    Duration timeout,
  ) async {
    if (isClosed) throw const SessionClosed();
    final failure = _failure;
    if (failure != null) {
      if (failure is DeviceDisconnected) throw failure;
      throw TransportException(
        'The session cannot be used after a failed request. '
        'Reconnect and open a new session.',
        cause: failure,
      );
    }
    if (!_transport.endpoints.contains(endpoint)) {
      throw UnknownEndpoint(endpoint);
    }
    final result = Completer<Uint8List>();
    _abort = () {
      if (!result.isCompleted) {
        result.completeError(const SessionClosed(), StackTrace.current);
      }
    };
    try {
      return await _bounded(result, endpoint, timeout, () async {
        final encrypted = await _scheme.encrypt(body);
        // Timed out or closed while encrypting: send nothing. The caller
        // already has its error, so this one is dropped.
        if (result.isCompleted) throw const SessionClosed();
        final response = await _send(
          _transport,
          step,
          endpoint,
          encrypted,
          // A response that arrives after the caller got its error is not
          // part of the log, and is not decrypted.
          (event) {
            if (!result.isCompleted) _emit(_onLog, event);
          },
        );
        if (result.isCompleted) throw const SessionClosed();
        return await _scheme.decrypt(response);
      });
    } on Object catch (e) {
      _failure = e;
      rethrow;
    } finally {
      _abort = null;
    }
  }

  /// Wi-Fi scan and provisioning.
  ///
  /// Throws [UnsupportedCapability] only when the firmware lists
  /// `thread_prov` without `wifi_prov` (a Thread-only device).
  WifiProvisioner get wifi {
    if (info.hasCapability('thread_prov') && !info.hasCapability('wifi_prov')) {
      throw UnsupportedCapability('wifi_prov');
    }
    return _wifi ??= WifiProvisioner(this);
  }

  /// Thread scan and provisioning. Requires the `thread_prov` capability.
  ThreadProvisioner get thread {
    if (!info.hasCapability('thread_prov')) {
      throw UnsupportedCapability('thread_prov');
    }
    return _thread ??= ThreadProvisioner(this);
  }

  /// Reset and re-provision commands on `prov-ctrl`.
  ProvCtrl get ctrl => _ctrl ??= ProvCtrl(this);

  /// An application endpoint registered by the firmware, e.g. `custom-data`.
  CustomEndpoint custom(String name) => CustomEndpoint(this, name);

  /// Emits once when the link drops.
  final Stream<void> onDisconnected;

  /// Whether [close] has been called.
  @internal
  bool get isClosed => _closing.isCompleted;

  /// Completes as soon as [close] is called.
  @internal
  Future<void> get whenClosed => _closing.future;

  /// Closes the session and the link. Safe to call more than once and after
  /// the device has already disconnected. Later calls return the first call's
  /// future, so they finish when it finishes and fail as it fails.
  ///
  /// The request on the link and the ones waiting for it fail with
  /// [SessionClosed] without waiting for the device.
  ///
  /// Throws [ProvTimeout] with endpoint `disconnect` if the transport does not
  /// finish disconnecting within the `requestTimeout` given to [open].
  Future<void> close() {
    final earlier = _closed;
    if (earlier != null) return earlier.future;
    // Stored before closing starts, in case disconnect calls back into close.
    final closed = Completer<void>();
    _closed = closed;
    closed.complete(_close());
    return closed.future;
  }

  Future<void> _close() async {
    _closing.complete();
    _abort?.call();
    try {
      await _bounded(
        Completer<void>(),
        'disconnect',
        _requestTimeout,
        _transport.disconnect,
      );
    } on Object {
      _emit(
        _onLog,
        const ProvLogEvent(level: ProvLogLevel.error, step: 'close'),
      );
      rethrow;
    }
    _emit(_onLog, const ProvLogEvent(level: ProvLogLevel.info, step: 'close'));
  }
}

/// Hands [event] to [onLog]. A throwing logger must not break the protocol, so
/// its error goes to the zone.
void _emit(void Function(ProvLogEvent event)? onLog, ProvLogEvent event) {
  try {
    onLog?.call(event);
  } on Object catch (error, stackTrace) {
    Zone.current.handleUncaughtError(error, stackTrace);
  }
}

/// Sends one message, logs its sizes and turns foreign errors into
/// [TransportException].
Future<Uint8List> _send(
  ProvTransport transport,
  String step,
  String endpoint,
  Uint8List request,
  void Function(ProvLogEvent event) log,
) async {
  log(
    ProvLogEvent(
      level: ProvLogLevel.debug,
      step: step,
      endpoint: endpoint,
      requestBytes: request.length,
    ),
  );
  final Uint8List response;
  try {
    response = await transport.send(endpoint, request);
  } on ProvException {
    rethrow;
  } on Object catch (e, stackTrace) {
    Error.throwWithStackTrace(
      TransportException('Sending to "$endpoint" failed.', cause: e),
      stackTrace,
    );
  }
  log(
    ProvLogEvent(
      level: ProvLogLevel.debug,
      step: step,
      endpoint: endpoint,
      requestBytes: request.length,
      responseBytes: response.length,
    ),
  );
  return response;
}

/// Completes [result] with the outcome of [work], or with [ProvTimeout] after
/// [limit]. Whatever [work] produces once [result] is complete is dropped.
Future<T> _bounded<T>(
  Completer<T> result,
  String endpoint,
  Duration limit,
  Future<T> Function() work,
) {
  final timer = Timer(limit, () {
    if (!result.isCompleted) {
      result.completeError(ProvTimeout(endpoint, limit), StackTrace.current);
    }
  });
  unawaited(
    Future<T>.sync(work).then(
      (value) {
        if (!result.isCompleted) result.complete(value);
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!result.isCompleted) result.completeError(error, stackTrace);
      },
    ),
  );
  return result.future.whenComplete(timer.cancel);
}

/// The transport seen by the handshake: every send is bounded and logged.
final class _BoundedTransport implements ProvTransport {
  new(this._inner, this._limit, this._step, this._log);

  final ProvTransport _inner;
  final Duration _limit;
  final String Function() _step;
  final void Function(ProvLogEvent event) _log;

  @override
  Set<String> get endpoints => _inner.endpoints;

  @override
  Stream<void> get onDisconnected => _inner.onDisconnected;

  @override
  Future<void> disconnect() => _inner.disconnect();

  @override
  Future<Uint8List> send(String endpoint, Uint8List request) {
    final result = Completer<Uint8List>();
    return _bounded(
      result,
      endpoint,
      _limit,
      () => _send(_inner, _step(), endpoint, request, (event) {
        if (!result.isCompleted) _log(event);
      }),
    );
  }
}

/// How important a [ProvLogEvent] is.
enum ProvLogLevel {
  /// One message on the link.
  debug,

  /// A milestone: scheme selected, session opened or closed.
  info,

  /// A step failed.
  error,
}

/// One entry of the log hook of `EspSession.open`.
///
/// It only names what happened and how many bytes moved. It never carries
/// payloads, credentials or exception text, so it is safe to write to logs.
final class ProvLogEvent {
  /// Creates a log event.
  const new({
    required this.level,
    required this.step,
    this.endpoint,
    this.requestBytes,
    this.responseBytes,
  });

  /// Importance of the event.
  final ProvLogLevel level;

  /// What was running: `version`, `scheme`, `handshake`, `request`, `close`,
  /// or for the built-in flows the protocol command, e.g. `SetWifiConfig` or
  /// `GetWifiStatus`.
  final String step;

  /// The protocomm endpoint involved, if any.
  final String? endpoint;

  /// Size of the request on the wire.
  final int? requestBytes;

  /// Size of the response on the wire.
  final int? responseBytes;

  @override
  String toString() {
    final fields = [
      level.name,
      step,
      if (endpoint != null) 'endpoint: $endpoint',
      if (requestBytes != null) 'requestBytes: $requestBytes',
      if (responseBytes != null) 'responseBytes: $responseBytes',
    ];
    return 'ProvLogEvent(${fields.join(', ')})';
  }
}

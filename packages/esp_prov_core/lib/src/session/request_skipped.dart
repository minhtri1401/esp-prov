/// Thrown by `requestStep` for a request its caller cancelled before it
/// started. Nothing was encrypted or sent. Not part of the public API.
final class RequestSkipped implements Exception {
  /// Creates the marker.
  const new();
}

import 'package:tinode_dart_client/src/json/json_reader.dart';

sealed class TinodeException implements Exception {
  const TinodeException();
}

/// The server rejected a request; [code] follows HTTP semantics.
final class ServerException extends TinodeException {
  const ServerException(this.code, this.text, {this.params = const {}});

  final int code;
  final String text;
  final Json params;

  @override
  String toString() => 'ServerException($code $text)';
}

/// The server knows the user but wants credentials confirmed first, e.g.
/// the email given at sign-up (code 300): log in again with the codes it
/// sent, as `loginBasic(login, password, codes: {'email': code})`. The
/// session is not logged in meanwhile.
final class CredentialsRequiredException extends TinodeException {
  const CredentialsRequiredException(this.methods, {this.userId});

  /// The credential methods to confirm, e.g. `email`.
  final List<String> methods;

  /// The user, when the server names them.
  final String? userId;

  @override
  String toString() => 'CredentialsRequiredException($methods)';
}

/// The connection ended while a request was waiting for its reply.
final class ConnectionClosedException extends TinodeException {
  const ConnectionClosedException([this.reason = '']);

  final String reason;

  @override
  String toString() => 'ConnectionClosedException($reason)';
}

/// No reply arrived within the configured request timeout.
final class RequestTimeoutException extends TinodeException {
  const RequestTimeoutException(this.request, this.timeout);

  final String request;
  final Duration timeout;

  @override
  String toString() => 'RequestTimeoutException($request after $timeout)';
}

/// A server packet did not match the protocol at [path].
final class MalformedPacketException extends TinodeException {
  const MalformedPacketException(this.path, this.value);

  final String path;
  final Object? value;

  @override
  String toString() => 'MalformedPacketException($path: $value)';
}

/// Opening the socket failed; [error] is the platform's own exception.
final class ServerUnreachableException extends TinodeException {
  const ServerUnreachableException(this.error);

  final Object error;

  @override
  String toString() => 'ServerUnreachableException($error)';
}

/// The connection was cut while a file was going up, after [sent] of its
/// [total] bytes were handed to the network: the network dropped, or the
/// server, or a proxy before it, refused the file and hung up without
/// waiting for the rest. [error] is the HTTP client's own exception.
final class UploadInterruptedException extends TinodeException {
  const UploadInterruptedException(
    this.error, {
    required this.sent,
    required this.total,
  });

  final Object error;
  final int sent;
  final int total;

  @override
  String toString() =>
      'UploadInterruptedException($error after $sent of $total bytes)';
}

/// An upload or download was cancelled through its `abortTrigger`.
final class TransferAbortedException extends TinodeException {
  const TransferAbortedException(this.url);

  final Uri url;

  @override
  String toString() => 'TransferAbortedException($url)';
}

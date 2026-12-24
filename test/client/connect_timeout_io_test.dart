@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:async/async.dart';
import 'package:test/test.dart';
import 'package:tinode_dart_client/tinode_dart_client.dart';

/// Over real sockets: what a network that takes the connection but doesn't
/// answer looks like to `dart:io`.
void main() {
  const limit = Duration(milliseconds: 300);

  late HttpServer server;
  late StreamQueue<HttpRequest> requests;

  TinodeConfig config({Duration requestTimeout = const Duration(seconds: 5)}) =>
      TinodeConfig(
        server: Uri.parse('ws://127.0.0.1:${server.port}'),
        apiKey: 'key',
        userAgent: 'test/1.0',
        connectTimeout: limit,
        requestTimeout: requestTimeout,
        reconnect: const ReconnectPolicy(
          base: Duration(milliseconds: 1),
          cap: Duration(milliseconds: 4),
        ),
      );

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    requests = StreamQueue(server);
  });

  tearDown(() async {
    await requests.cancel(immediate: true);
    await server.close(force: true);
  });

  /// Takes the client's next WebSocket and answers all it sends with `ok`.
  Future<WebSocket> accept() async {
    final socket = await WebSocketTransformer.upgrade(await requests.next);
    socket.listen((frame) {
      final packet = jsonDecode(frame as String);
      if (packet is! Map<String, Object?>) return;
      final request = packet.values.whereType<Map<String, Object?>>().first;
      socket.add(
        jsonEncode({
          'ctrl': {
            'id': request['id'],
            'code': packet.containsKey('hi') ? 201 : 200,
            'text': 'ok',
            'params': {'ver': '0.25', 'user': 'usrA', 'token': 'tok2'},
            'ts': '2026-10-04T11:31:05.654Z',
          },
        }),
      );
    });
    return socket;
  }

  test('a server that takes the connection but never answers fails the '
      'first connect', () async {
    final silent = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(silent.close);
    silent.listen((_) {});
    await expectLater(
      TinodeClient.connect(
        config().copyWith(server: Uri.parse('ws://127.0.0.1:${silent.port}')),
      ).timeout(const Duration(seconds: 5)),
      throwsA(isA<ServerUnreachableException>()),
    );
  });

  test('a restored session gets through once the network answers, and the '
      'unanswered socket is closed when it opens', () async {
    final client = TinodeClient.restore(config(), token: 'tok1');
    addTearDown(client.close);
    final statuses = StreamQueue(client.statusChanges);

    final unanswered = await requests.next;
    expect(
      await statuses.next,
      isA<Reconnecting>().having(
        (s) => s.cause,
        'cause',
        isA<ServerUnreachableException>(),
      ),
    );
    await accept();
    expect(await statuses.next, isA<Connected>());

    final late = await WebSocketTransformer.upgrade(unanswered);
    expect(await late.toList(), isEmpty);
    expect(late.closeCode, 1000);

    expect(client.status, isA<Connected>());
    await client.subscribe('usrB');
  });

  test('a socket that opens but stays silent is given up on too', () async {
    final client = TinodeClient.restore(
      config(requestTimeout: limit),
      token: 'tok1',
    );
    addTearDown(client.close);
    final statuses = StreamQueue(client.statusChanges);

    // Never read, nor closed from this end.
    await WebSocketTransformer.upgrade(await requests.next);
    expect(
      await statuses.next.timeout(const Duration(seconds: 3)),
      isA<Reconnecting>().having(
        (s) => s.cause,
        'cause',
        isA<RequestTimeoutException>(),
      ),
    );
    await accept();
    expect(await statuses.next, isA<Connected>());
  });
}

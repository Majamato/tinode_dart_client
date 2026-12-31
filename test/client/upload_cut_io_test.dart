@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:tinode_dart_client/tinode_dart_client.dart';

import '../support/fake_server.dart';

/// Over real sockets: what a server that refuses a file halfway, or that
/// isn't there, looks like to `dart:io`.
void main() {
  const chunk = 64 * 1024;
  const total = 10 * 1024 * 1024;

  /// A client logged in over a fake socket, that uploads to [port].
  Future<TinodeClient> logIn(int port) async {
    final server = FakeServer();
    final connecting = TinodeClient.connect(
      TinodeConfig(
        server: Uri.parse('ws://127.0.0.1:$port'),
        apiKey: 'key',
        userAgent: 'test/1.0',
      ),
      connector: (_) async => server.client,
    );
    await server.handshake();
    final client = await connecting;
    addTearDown(client.close);
    final login = client.loginToken('old');
    server.ctrl(
      await server.next('login'),
      params: {'user': 'usrA', 'token': 'tok'},
    );
    await login;
    return client;
  }

  Future<UploadResult> upload(TinodeClient client) => client.upload(
    () => Stream.fromIterable(
      Iterable.generate(total ~/ chunk, (_) => Uint8List(chunk)),
    ),
    length: total,
    filename: 'photo.png',
    mimeType: 'image/png',
  );

  test('a server that refuses a large file and hangs up', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((socket) {
      unawaited(socket.done.then((_) {}, onError: (_) {}));
      var answered = false;
      socket.listen((_) {
        if (answered) return;
        answered = true;
        // As Tinode and its proxy do: they don't wait for the whole file.
        socket.write(
          'HTTP/1.1 413 Request Entity Too Large\r\n'
          'Connection: close\r\nContent-Length: 0\r\n\r\n',
        );
        unawaited(socket.flush().then((_) => socket.destroy()));
      }, onError: (_) {});
    });

    await expectLater(
      upload(await logIn(server.port)),
      throwsA(
        isA<UploadInterruptedException>()
            .having((e) => e.sent, 'sent', greaterThan(0))
            .having((e) => e.total, 'total', total),
      ),
    );
  });

  test('a server that is not there', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = server.port;
    await server.close();

    await expectLater(
      upload(await logIn(port)),
      throwsA(isA<ServerUnreachableException>()),
    );
  });
}

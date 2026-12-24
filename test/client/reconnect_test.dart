import 'dart:async';

import 'package:async/async.dart';
import 'package:test/test.dart';
import 'package:tinode_dart_client/tinode_dart_client.dart';
import 'package:web_socket/web_socket.dart';

import '../support/fake_server.dart';

TinodeConfig configWith({
  ReconnectPolicy reconnect = const ReconnectPolicy(
    base: Duration(milliseconds: 1),
    cap: Duration(milliseconds: 4),
  ),
  Duration? probeAfter,
  Duration probeTimeout = const Duration(milliseconds: 50),
  Duration connectTimeout = const Duration(seconds: 10),
}) => TinodeConfig(
  server: Uri.parse('ws://localhost:6060'),
  apiKey: 'key',
  userAgent: 'test/1.0',
  reconnect: reconnect,
  probeAfter: probeAfter,
  probeTimeout: probeTimeout,
  connectTimeout: connectTimeout,
);

Matcher reconnecting(int attempt, {Matcher cause = anything}) =>
    isA<Reconnecting>()
        .having((s) => s.attempt, 'attempt', attempt)
        .having((s) => s.cause, 'cause', cause);

/// What an attempt that never got an answer fails with.
final Matcher isConnectTimeout = isA<ServerUnreachableException>().having(
  (e) => e.error,
  'error',
  isA<TimeoutException>(),
);

void main() {
  late FakeConnector connector;
  late FakeServer server;
  late TinodeClient client;
  late StreamQueue<ConnectionStatus> statuses;

  Future<void> connect([TinodeConfig? config]) async {
    final connecting = TinodeClient.connect(
      config ?? configWith(),
      connector: connector.call,
    );
    server = await connector.next();
    await server.handshake();
    client = await connecting;
    statuses = StreamQueue(client.statusChanges);
  }

  Future<void> login(String token) async {
    final done = client.loginToken('start');
    server.ctrl(
      await server.next('login'),
      params: {'user': 'usrA', 'token': token},
    );
    await done;
  }

  Future<void> attach(String topic) async {
    final done = client.subscribe(topic);
    server.ctrl(await server.next('sub'));
    await done;
  }

  /// Severs the socket and answers the reconnect's `hi`.
  Future<void> drop() async {
    await server.close();
    expect(await statuses.next, isA<Reconnecting>());
    server = await connector.next();
    await server.handshake();
  }

  setUp(() => connector = FakeConnector());

  tearDown(() => client.close());

  test(
    'restores the session: hi, token login, me first, then the rest',
    () async {
      await connect();
      await login('tok1');
      await attach('usrB');
      await attach('me');

      await drop();
      final login2 = await server.next('login');
      expect(login2, {
        'id': isA<String>(),
        'scheme': 'token',
        'secret': 'tok1',
      });
      server.ctrl(login2, params: {'user': 'usrA', 'token': 'tok2'});
      for (final topic in ['me', 'usrB']) {
        final sub = await server.next('sub');
        expect(sub['topic'], topic);
        server.ctrl(sub);
      }
      expect(
        await statuses.next,
        const Connected(
          login: LoginResult(userId: 'usrA', token: 'tok2'),
        ),
      );
      await server.expectNoMorePackets();
    },
  );

  /// Answers [get] with the user's own subscription to the group.
  void membership(Json get, Json sub) => server.send({
    'meta': {
      'id': get['id'],
      'topic': get['topic'],
      'ts': '2026-10-04T09:00:00.000Z',
      'sub': [sub],
    },
  });

  test('a created group is attached again by its real name', () async {
    await connect();
    await login('tok1');
    final created = client.createGroup(public: const Profile(name: 'G'));
    final sub = await server.next('sub');
    server.ctrl(sub, topic: 'grpX');
    await created;

    await drop();
    server.ctrl(
      await server.next('login'),
      params: {'user': 'usrA', 'token': 'tok2'},
    );
    membership(await server.next('get'), {
      'acs': {'mode': 'JRWPASDO'},
    });
    final again = await server.next('sub');
    expect(again, {'id': isA<String>(), 'topic': 'grpX'});
    server.ctrl(again);
    expect(await statuses.next, isA<Connected>());
    await server.expectNoMorePackets();
  });

  test('a created account logs in again with its token', () async {
    await connect();
    final created = client.createAccount(login: 'carol', password: 'pw');
    server.ctrl(
      await server.next('acc'),
      params: {'user': 'usrC', 'token': 'tok1'},
    );
    await created;

    await drop();
    expect((await server.next('login'))['secret'], 'tok1');
  });

  test('a deleted topic is not attached again', () async {
    await connect();
    await login('tok1');
    await attach('grpX');
    final deleted = client.deleteTopic('grpX');
    server.ctrl(await server.next('del'));
    await deleted;

    await drop();
    server.ctrl(
      await server.next('login'),
      params: {'user': 'usrA', 'token': 'tok2'},
    );
    expect(
      await statuses.next,
      const Connected(
        login: LoginResult(userId: 'usrA', token: 'tok2'),
      ),
    );
    await server.expectNoMorePackets();
  });

  test(
    'a topic the server evicted this user from is not attached again',
    () async {
      await connect();
      await login('tok1');
      await attach('grpX');
      final evicted = client.events.firstWhere((m) => m is CtrlMessage);
      server.send({
        'ctrl': {
          'topic': 'grpX',
          'params': {'unsub': true},
          'code': 205,
          'text': 'evicted',
          'ts': ts,
        },
      });
      await evicted;

      await drop();
      server.ctrl(
        await server.next('login'),
        params: {'user': 'usrA', 'token': 'tok2'},
      );
      expect(await statuses.next, isA<Connected>());
      await server.expectNoMorePackets();
    },
  );

  test('logs in with the newest token on the next reconnect', () async {
    await connect();
    await login('tok1');

    await drop();
    final relogin = await server.next('login');
    server.ctrl(relogin, params: {'user': 'usrA', 'token': 'tok2'});
    await statuses.next;

    await drop();
    expect((await server.next('login'))['secret'], 'tok2');
  });

  test('requests fail fast while down, notes are dropped', () async {
    await connect();
    await server.close();
    await statuses.next;
    await expectLater(
      client.subscribe('usrB'),
      throwsA(isA<ConnectionClosedException>()),
    );
    client.sendTyping('usrB');
    await server.expectNoMorePackets();
    expect(client.status, isA<Reconnecting>());
  });

  test('call events fail fast while down, not dropped', () async {
    await connect();
    client.suspend();
    expect(await statuses.next, const Suspended());
    expect(
      () => client.sendCallEvent('usrB', 5, CallEvent.hangUp),
      throwsA(isA<ConnectionClosedException>()),
    );
  });

  test('a drop fails the requests waiting for replies', () async {
    await connect();
    final ack = client.publish('usrB', const PlainText('hi'));
    await server.next('pub');
    await server.close();
    await expectLater(ack, throwsA(isA<ConnectionClosedException>()));
  });

  test('a refused token is final', () async {
    await connect();
    await login('tok1');
    final events = client.events.toList();

    await drop();
    server.ctrl(await server.next('login'), code: 401);
    expect(
      await statuses.next,
      isA<Disconnected>().having(
        (s) => s.cause,
        'cause',
        isA<ServerException>().having((e) => e.code, 'code', 401),
      ),
    );
    expect(await statuses.hasNext, isFalse);
    expect(await events, isEmpty);
    await connector.expectNoConnect();
  });

  test('credentials to confirm end it too', () async {
    await connect();
    await login('tok1');

    await drop();
    server.ctrl(
      await server.next('login'),
      code: 300,
      params: {
        'cred': ['email'],
      },
    );
    expect(
      await statuses.next,
      isA<Disconnected>().having(
        (s) => s.cause,
        'cause',
        isA<CredentialsRequiredException>(),
      ),
    );
    await connector.expectNoConnect();
  });

  test('topics the server refuses are reported lost and forgotten', () async {
    await connect();
    await attach('grpX');

    await drop();
    // It won't say whether the user is in it: attaching tells.
    server
      ..ctrl(await server.next('get'), code: 500)
      ..ctrl(await server.next('sub'), code: 403);
    expect(
      await statuses.next,
      isA<Connected>().having(
        (s) => s.lostTopics['grpX']?.code,
        'grpX refusal',
        403,
      ),
    );

    await drop();
    expect(await statuses.next, const Connected());
    await server.expectNoMorePackets();
  });

  test('a group the user was removed from meanwhile is not joined '
      'again', () async {
    await connect();
    await attach('me');
    await attach('grpX');
    await attach('grpY');
    await attach('grpZ');

    await drop();
    server.ctrl(await server.next('sub'));
    final asked = await server.next('get');
    expect((asked['topic'], asked['what']), ('grpX', 'sub'));
    membership(asked, {'deleted': '2026-10-04T09:00:00.000Z'});
    final unknown = await server.next('get');
    expect(unknown['topic'], 'grpY');
    server.ctrl(unknown, code: 404);
    final kept = await server.next('get');
    expect(kept['topic'], 'grpZ');
    membership(kept, {
      'acs': {'mode': 'JRWPS'},
    });
    final sub = await server.next('sub');
    expect(sub['topic'], 'grpZ');
    server.ctrl(sub);

    expect(
      await statuses.next,
      isA<Connected>().having(
        (s) => {for (final e in s.lostTopics.entries) e.key: e.value.code},
        'lost',
        {'grpX': 404, 'grpY': 404},
      ),
    );
    await server.expectNoMorePackets();
  });

  test('an unreachable server is retried with growing attempts', () async {
    await connect();
    connector.refuse = 2;
    await server.close();
    expect(await statuses.next, reconnecting(1));
    for (final attempt in [2, 3]) {
      expect(
        await statuses.next,
        reconnecting(attempt, cause: isA<ServerUnreachableException>()),
      );
    }
    server = await connector.next();
    await server.handshake();
    expect(await statuses.next, const Connected());
    expect(connector.connects, 4);

    // A recovered link counts its attempts from 1 again.
    await server.close();
    expect(await statuses.next, reconnecting(1));
  });

  test('a failed hi is retried; a 505 one is final', () async {
    await connect();
    await server.close();
    await statuses.next;
    server = await connector.next();
    server.ctrl(await server.next('hi'), code: 503);
    expect(await statuses.next, reconnecting(2, cause: isA<ServerException>()));
    server = await connector.next();
    server.ctrl(await server.next('hi'), code: 505);
    expect(await statuses.next, isA<Disconnected>());
  });

  test('leaving while down forgets the topic; unsubscribing fails', () async {
    await connect();
    await attach('usrB');
    await attach('usrC');
    await server.close();
    await statuses.next;

    await client.leave('usrB');
    await expectLater(
      client.leave('usrC', unsubscribe: true),
      throwsA(isA<ConnectionClosedException>()),
    );
    server = await connector.next();
    await server.handshake();
    expect(await statuses.next, const Connected());
    await server.expectNoMorePackets();
  });

  test('event listeners survive a reconnect', () async {
    await connect();
    final messages = StreamQueue(client.messages);
    await drop();
    await statuses.next;
    server.send({
      'data': {'topic': 'usrB', 'seq': 7, 'ts': ts, 'content': 'back'},
    });
    expect((await messages.next).seq, 7);
  });

  group('suspend and resume', () {
    test('suspend closes the socket and waits for resume', () async {
      await connect();
      await attach('me');

      client.suspend();
      expect(await statuses.next, const Suspended());
      expect(await server.closedByClient, 1000);
      await connector.expectNoConnect();

      client.resume();
      expect(
        await statuses.next,
        isA<Reconnecting>()
            .having((s) => s.attempt, 'attempt', 1)
            .having((s) => s.retryIn, 'retryIn', Duration.zero),
      );
      server = await connector.next();
      await server.handshake();
      server.ctrl(await server.next('sub'));
      expect(await statuses.next, const Connected());
    });

    test('resume during a backoff wait tries at once', () async {
      await connect(
        configWith(
          reconnect: const ReconnectPolicy(
            base: Duration(hours: 1),
            cap: Duration(hours: 1),
          ),
        ),
      );
      await server.close();
      await statuses.next;
      client.resume();
      expect(await statuses.next, reconnecting(2));
      server = await connector.next();
      await server.handshake();
      expect(await statuses.next, const Connected());
    });

    test('suspend overtakes a reconnect in progress', () async {
      await connect();
      await server.close();
      await statuses.next;
      server = await connector.next();
      await server.next('hi');
      client.suspend();
      expect(await statuses.next, const Suspended());
      expect(await server.closedByClient, 1000);
      await connector.expectNoConnect();
    });

    test('a socket that opens after the attempt that replaced it is closed, '
        'and the link works', () async {
      await connect();
      final hold = connector.holdNext = Completer<void>();
      await server.close();
      expect(await statuses.next, reconnecting(1));
      // The retry waits for its socket when the network changes.
      while (connector.connects < 2) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      client.resume();
      expect(await statuses.next, reconnecting(2));
      server = await connector.next();
      final hi = await server.next('hi');

      hold.complete();
      final late = await connector.next();
      expect(await late.closedByClient, 1000);
      await late.expectNoMorePackets();

      server.ctrl(hi, code: 201, params: {'ver': '0.25'});
      expect(await statuses.next, const Connected());
      await attach('usrBob');

      // It notices this link's drop too.
      await server.close();
      expect(await statuses.next, reconnecting(1));
    });

    test('a socket that opens after a suspend is closed', () async {
      await connect();
      final hold = connector.holdNext = Completer<void>();
      await server.close();
      await statuses.next;
      while (connector.connects < 2) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      client.suspend();
      expect(await statuses.next, const Suspended());

      hold.complete();
      final late = await connector.next();
      expect(await late.closedByClient, 1000);
      await late.expectNoMorePackets();
      expect(client.status, const Suspended());
    });
  });

  group('a network that never answers', () {
    const limit = Duration(milliseconds: 40);
    final config = configWith(connectTimeout: limit);

    /// Drops the link; the retry then waits for a socket until the returned
    /// completer lets it open.
    Future<Completer<void>> dropAndHang() async {
      final hold = connector.holdNext = Completer<void>();
      await server.close();
      expect(await statuses.next, reconnecting(1));
      return hold;
    }

    /// Waits until the client has tried to connect [count] times in total.
    Future<void> attempts(int count) async {
      while (connector.connects < count) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    }

    test('is given up on, and the next attempt restores the session', () async {
      await connect(config);
      await login('tok1');
      await attach('me');
      await dropAndHang();

      expect(await statuses.next, reconnecting(2, cause: isConnectTimeout));
      server = await connector.next();
      await server.handshake();
      final relogin = await server.next('login');
      expect(relogin['secret'], 'tok1');
      server.ctrl(relogin, params: {'user': 'usrA', 'token': 'tok2'});
      final sub = await server.next('sub');
      expect(sub['topic'], 'me');
      server.ctrl(sub);
      expect(await statuses.next, isA<Connected>());
      expect(connector.connects, 3);
    });

    test('is tried again as often as it takes', () async {
      await connect(config);
      await dropAndHang();
      for (final attempt in [2, 3, 4]) {
        // The one before it hangs already; the last one gets through.
        await attempts(attempt);
        if (attempt < 4) connector.holdNext = Completer<void>();
        expect(
          await statuses.next,
          reconnecting(attempt, cause: isConnectTimeout),
        );
      }
      server = await connector.next();
      await server.handshake();
      expect(await statuses.next, const Connected());

      // A recovered link counts its attempts from 1 again.
      await server.close();
      expect(await statuses.next, reconnecting(1));
    });

    test('a socket that opens after its limit is closed, and leaves the '
        'newer link alone', () async {
      await connect(config);
      final hold = await dropAndHang();
      expect(await statuses.next, reconnecting(2, cause: isConnectTimeout));
      server = await connector.next();
      await server.handshake();
      expect(await statuses.next, const Connected());

      hold.complete();
      final late = await connector.next();
      expect(await late.closedByClient, 1000);
      await late.expectNoMorePackets();

      // The newer link still carries requests, and its drop is noticed.
      expect(client.status, const Connected());
      await attach('usrB');
      await server.close();
      expect(await statuses.next, reconnecting(1));
    });

    test('a socket that opens while the next attempt waits is closed '
        'too', () async {
      await connect(
        configWith(
          connectTimeout: limit,
          reconnect: const ReconnectPolicy(
            base: Duration(hours: 1),
            cap: Duration(hours: 1),
          ),
        ),
      );
      final hold = connector.holdNext = Completer<void>();
      await server.close();
      expect(await statuses.next, reconnecting(1));
      client.resume();
      expect(await statuses.next, reconnecting(2));
      expect(await statuses.next, reconnecting(3, cause: isConnectTimeout));

      hold.complete();
      final late = await connector.next();
      expect(await late.closedByClient, 1000);
      await late.expectNoMorePackets();
      expect(client.status, isA<Reconnecting>());
    });

    test('one that fails after its limit changes nothing', () async {
      await connect(config);
      final hold = await dropAndHang();
      expect(await statuses.next, reconnecting(2, cause: isConnectTimeout));
      server = await connector.next();
      await server.handshake();
      expect(await statuses.next, const Connected());

      // An error nobody handles would fail this test.
      hold.completeError(WebSocketException('reset'));
      await connector.expectNoConnect();
      expect(client.status, const Connected());
    });

    test('a slow socket within the limit is kept, for good', () async {
      const wide = Duration(milliseconds: 300);
      await connect(configWith(connectTimeout: wide));
      final hold = await dropAndHang();
      await attempts(2);
      await Future<void>.delayed(wide ~/ 6);
      hold.complete();
      server = await connector.next();
      await server.handshake();
      expect(await statuses.next, const Connected());

      // The limit's time passes, and nothing ends the link.
      await connector.expectNoConnect(wait: wide + limit);
      expect(client.status, const Connected());
      await attach('usrB');
    });

    test('the limit is for opening the socket, not for the hi', () async {
      await connect(config);
      await server.close();
      expect(await statuses.next, reconnecting(1));
      server = await connector.next();
      final hi = await server.next('hi');
      await Future<void>.delayed(limit * 3);
      server.ctrl(hi, code: 201, params: {'ver': '0.25'});
      expect(await statuses.next, const Connected());
      expect(connector.connects, 2);
    });

    test('resume replaces a waiting attempt, whose limit then changes '
        'nothing', () async {
      await connect(config);
      await dropAndHang();
      await attempts(2);
      client.resume();
      expect(await statuses.next, reconnecting(2, cause: isNull));
      server = await connector.next();
      await server.handshake();
      expect(await statuses.next, const Connected());

      await connector.expectNoConnect(wait: limit * 3);
      expect(client.status, const Connected());
      await attach('usrB');
    });

    test('a suspend or a close meanwhile stands', () async {
      await connect(config);
      await dropAndHang();
      await attempts(2);
      client.suspend();
      expect(await statuses.next, const Suspended());
      await connector.expectNoConnect(wait: limit * 3);
      expect(client.status, const Suspended());

      connector.holdNext = Completer<void>();
      client.resume();
      expect(await statuses.next, isA<Reconnecting>());
      await attempts(3);
      await client.close();
      expect(await statuses.next, const Disconnected());
      await connector.expectNoConnect(wait: limit * 3);
      expect(await statuses.hasNext, isFalse);
    });

    test('fails the first connect, and closes its socket if it opens '
        'later', () async {
      await connect(); // For tearDown.
      final hold = connector.holdNext = Completer<void>();
      await expectLater(
        TinodeClient.connect(config, connector: connector.call),
        throwsA(isConnectTimeout),
      );
      hold.complete();
      final late = await connector.next();
      expect(await late.closedByClient, 1000);
      await late.expectNoMorePackets();
    });

    test('does not stop a restored session from logging in', () async {
      connector.holdNext = Completer<void>();
      client = TinodeClient.restore(
        config,
        token: 'tok1',
        connector: connector.call,
      );
      statuses = StreamQueue(client.statusChanges);
      expect(await statuses.next, reconnecting(2, cause: isConnectTimeout));
      server = await connector.next();
      await server.handshake();
      final login = await server.next('login');
      expect(login['secret'], 'tok1');
      server.ctrl(login, params: {'user': 'usrA', 'token': 'tok2'});
      expect(await statuses.next, isA<Connected>());
    });
  });

  group('probing', () {
    test('resume can probe with a shorter deadline', () async {
      await connect(configWith(probeTimeout: const Duration(seconds: 5)));
      client.resume(probeTimeout: const Duration(milliseconds: 20));
      await server.probed();
      expect(
        await statuses.next.timeout(const Duration(milliseconds: 500)),
        reconnecting(1),
      );
    });

    test('resume probes a live socket; an answer keeps it', () async {
      await connect();
      client.resume();
      await server.probed();
      server.sendRaw('0');
      await connector.expectNoConnect(wait: const Duration(milliseconds: 100));
      expect(client.status, const Connected());
    });

    test('an unanswered probe drops the socket', () async {
      await connect();
      client.resume();
      await server.probed();
      expect(
        await statuses.next,
        reconnecting(
          1,
          cause: isA<ConnectionClosedException>().having(
            (e) => e.reason,
            'reason',
            'probe unanswered',
          ),
        ),
      );
    });

    test('silence beyond probeAfter sends a probe on its own', () async {
      await connect(configWith(probeAfter: const Duration(milliseconds: 20)));
      await server.probed();
      server.sendRaw('0');
      await server.probed(2);
    });
  });

  test('close is final and never reconnects', () async {
    await connect();
    await client.close();
    expect(await statuses.next, const Disconnected());
    expect(await statuses.hasNext, isFalse);
    await connector.expectNoConnect();
  });

  test('with reconnect disabled a drop is final', () async {
    await connect(configWith(reconnect: const ReconnectPolicy.disabled()));
    await server.close();
    expect(
      await statuses.next,
      isA<Disconnected>().having(
        (s) => s.cause,
        'cause',
        isA<ConnectionClosedException>(),
      ),
    );
    await connector.expectNoConnect();
  });

  group('restore', () {
    void restore(String token) {
      client = TinodeClient.restore(
        configWith(),
        token: token,
        connector: connector.call,
      );
      statuses = StreamQueue(client.statusChanges);
    }

    test('starts offline and fails requests fast', () async {
      connector.refuse = 100;
      restore('tok1');
      expect(client.status, reconnecting(1));
      expect(client.serverInfo, ServerInfo.unknown);
      expect(client.serverInfo.callsEnabled, isFalse);
      expect(client.userId, isNull);
      await expectLater(
        client.getSubscriptions('me'),
        throwsA(isA<ConnectionClosedException>()),
      );
      expect(
        await statuses.next,
        reconnecting(2, cause: isA<ServerUnreachableException>()),
      );
    });

    test('once the server answers it logs in with the token', () async {
      connector.refuse = 2;
      restore('tok1');
      server = await connector.next();
      final hi = await server.next('hi');
      server.ctrl(hi, code: 201, params: {'ver': '0.25', 'build': 'b'});
      final login = await server.next('login');
      expect(login['scheme'], 'token');
      expect(login['secret'], 'tok1');
      server.ctrl(login, params: {'user': 'usrA', 'token': 'tok2'});

      final connected = await statuses.take(3).then((s) => s.last as Connected);
      expect(connected.login?.token, 'tok2');
      expect(client.userId, 'usrA');
      expect(client.serverInfo.build, 'b');
      expect(client.status, isA<Connected>());
    });

    test('a refused token is final', () async {
      restore('expired');
      server = await connector.next();
      await server.handshake();
      server.ctrl(await server.next('login'), code: 401);
      expect(
        await statuses.next,
        isA<Disconnected>().having(
          (s) => s.cause,
          'cause',
          isA<ServerException>().having((e) => e.code, 'code', 401),
        ),
      );
      await connector.expectNoConnect();
    });
  });
}

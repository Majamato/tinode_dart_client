@Tags(['integration'])
library;

import 'package:async/async.dart';
import 'package:test/test.dart';
import 'package:tinode_dart_client/tinode_dart_client.dart';
import 'package:web_socket/web_socket.dart';

import 'account_test.dart' show signUp, uniqueLogin;

// Runs against a Tinode server with the sample data (users alice and bob).
TinodeConfig configWith({Duration? probeAfter}) => TinodeConfig(
  server: Uri.parse('ws://localhost:6060'),
  apiKey: 'AQEAAAABAAD_rAp4DJh05a1HAwFT3A6K',
  userAgent: 'tinode_dart_client-test/0.1',
  reconnect: const ReconnectPolicy(
    base: Duration(milliseconds: 50),
    cap: Duration(milliseconds: 200),
  ),
  probeAfter: probeAfter,
  probeTimeout: const Duration(seconds: 2),
);

/// Real sockets, with a way to cut the current one from the client side.
final class SeverableConnector {
  late WebSocket _current;
  int connects = 0;

  Future<WebSocket> call(Uri uri) async {
    connects++;
    return _current = await WebSocket.connect(uri);
  }

  Future<void> sever() => _current.close();
}

void main() {
  test('a severed session comes back and catches up by seq', () async {
    final connector = SeverableConnector();
    final alice = await TinodeClient.connect(
      configWith(),
      connector: connector.call,
    );
    addTearDown(alice.close);
    final bob = await TinodeClient.connect(configWith());
    addTearDown(bob.close);

    final aliceLogin = await alice.loginBasic('alice', 'alice123');
    final bobLogin = await bob.loginBasic('bob', 'bob123');
    final chat = await alice.subscribe(bobLogin.userId);
    await bob.subscribe(aliceLogin.userId);
    final before = await bob.publish(aliceLogin.userId, const PlainText('a'));

    final statuses = StreamQueue(alice.statusChanges);
    await connector.sever();
    expect(await statuses.next, isA<Reconnecting>());

    // Sent while alice is down: it reaches her only through history.
    final missed = await bob.publish(aliceLogin.userId, const PlainText('b'));

    final back = await statuses.next;
    expect(back, isA<Connected>());
    final relogin = (back as Connected).login!;
    expect(relogin.userId, aliceLogin.userId);
    expect(
      relogin.expires!.isBefore(aliceLogin.expires!),
      isFalse,
      reason: 'a login renews the expiry',
    );
    expect(back.lostTopics, isEmpty);
    expect(connector.connects, 2);

    final gap = await alice.getMessages(chat, since: before.seq + 1);
    expect(gap.map((m) => m.seq), [missed.seq]);

    // Re-attached: live traffic flows again without a new subscribe.
    final live = alice.messages.firstWhere((m) => m.topic == chat);
    final after = await bob.publish(aliceLogin.userId, const PlainText('c'));
    expect((await live).seq, after.seq);
  });

  test('a member removed while away does not rejoin by coming back', () async {
    final connector = SeverableConnector();
    final (owner, _) = await signUp('ro');
    final member = await TinodeClient.connect(
      configWith(),
      connector: connector.call,
    );
    addTearDown(member.close);
    final memberId = (await member.createAccount(
      login: uniqueLogin('rm'),
      password: 'secret1',
      public: const Profile(name: 'Removed'),
    )).userId;
    addTearDown(member.deleteAccount);
    final group = await owner.createGroup(public: const Profile(name: 'Away'));
    await owner.setSubscription(group, userId: memberId);
    await member.subscribe('me');
    await member.subscribe(group);

    final suspended = member.statusChanges.firstWhere((s) => s is Suspended);
    member.suspend();
    await suspended;
    await owner.deleteSubscription(group, userId: memberId);

    final back = member.statusChanges.firstWhere((s) => s is Connected);
    member.resume();
    expect((await back as Connected).lostTopics.keys, [group]);
    expect(await owner.getSubscriptions(group, userId: memberId), isEmpty);
  });

  test('fetching a chat without attaching me never shows the user '
      'online', () async {
    final (watcher, watcherLogin) = await signUp('bw');
    final (sleeper, sleeperLogin) = await signUp('bs');
    final group = await watcher.createGroup(public: const Profile(name: 'G'));
    await watcher.setSubscription(group, userId: sleeperLogin.userId);
    await watcher.subscribe(sleeperLogin.userId);
    await watcher.publish(sleeperLogin.userId, const PlainText('hi'));
    await watcher.subscribe('me');
    final events = <PresenceEvent>[];
    watcher.presence
        .where((p) => p.topic == 'me' && p.source == sleeperLogin.userId)
        .listen((p) => events.add(p.event));

    for (final topic in [watcherLogin.userId, group]) {
      final own = await sleeper.getSubscriptions(topic);
      expect(own.single.userId, sleeperLogin.userId);
      expect(own.single.deleted, isNull);
      expect((await sleeper.getDescription(topic))?.public?.name, isNotNull);
      await sleeper.subscribe(topic);
      await sleeper.getMessages(topic, limit: 1);
      await sleeper.leave(topic);
    }
    await Future<void>.delayed(const Duration(seconds: 6));
    expect(events, isEmpty);

    // Attaching it does.
    await sleeper.subscribe('me');
    await Future<void>.delayed(const Duration(seconds: 1));
    expect(events, contains(PresenceEvent.online));
  });

  test('the server answers probes, so a quiet link stays up', () async {
    final client = await TinodeClient.connect(
      configWith(probeAfter: const Duration(milliseconds: 200)),
    );
    addTearDown(client.close);
    final statuses = <ConnectionStatus>[];
    client.statusChanges.listen(statuses.add);
    await client.loginBasic('alice', 'alice123');

    // Several probe rounds, each well within the probe timeout.
    await Future<void>.delayed(const Duration(seconds: 1));
    client.resume();
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(statuses, isEmpty);
    expect(client.status, const Connected());
  });

  test('an unreachable server throws ServerUnreachableException', () async {
    final config = TinodeConfig(
      server: Uri.parse('ws://localhost:1'),
      apiKey: 'key',
      userAgent: 'test/1.0',
    );
    await expectLater(
      TinodeClient.connect(config),
      throwsA(isA<ServerUnreachableException>()),
    );
  });
}

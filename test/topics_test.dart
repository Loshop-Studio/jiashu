import 'dart:ffi';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqlite3/open.dart';
import 'package:jiashu/api.dart';
import 'package:jiashu/data.dart';
import 'package:jiashu/native_note.dart';
import 'package:jiashu/protocol.dart';
import 'package:jiashu/sync.dart';
import 'package:jiashu/topics.dart';

Map<String, dynamic> node(
  String id,
  String parent,
  String title, {
  bool topic = false,
  bool shared = false,
}) => {
  'fileId': id,
  'parentId': parent,
  'fileName': title,
  'type': topic ? 0 : 12,
  'shared': shared,
  'version': 1,
  'createTime': '2026-11-17T08:00:00Z',
};

class TopicServer extends SchoolApi {
  final records = <Map<String, dynamic>>[node('root', '0', '家书', topic: true)];
  final hashes = <String, String>{}, failures = <String>{};
  final reads = <String>[];
  int folderWrites = 0, noteWrites = 0;
  bool loseFolderResponse = false;
  TopicServer(super.session);
  @override
  Future<List<Map<String, dynamic>>> allNotes() async =>
      records.map((e) => Map<String, dynamic>.from(e)).toList();
  @override
  Future<void> addFolder(String id, String parent, String title) async {
    folderWrites++;
    records.add(node(id, parent, title, topic: true));
    if (loseFolderResponse) {
      loseFolderResponse = false;
      throw const SocketException('response lost');
    }
  }

  @override
  Future<void> addNativeNote(
    Message m,
    String parent, {
    Future<void> Function()? checkpoint,
  }) async {
    await checkpoint?.call();
    noteWrites++;
    records.add(
      node(NativeNote.fileId(m.id), parent, letterTitle(m.role, m.id, m.text)),
    );
  }

  @override
  Future<({List<String> images, String digest})> noteContent(String id) async {
    reads.add(id);
    if (failures.contains(id)) throw const ApiFailure('页面尚未同步');
    return (
      images: ['https://ezy-test.oss-cn-hangzhou.aliyuncs.com/$id.png'],
      digest: hashes[id] ?? 'v1',
    );
  }

  @override
  void close() {} // Reused in-memory server, no network calls.
}

void main() {
  sqfliteFfiInit();
  if (Platform.isWindows) {
    open.overrideFor(
      OperatingSystem.windows,
      () => DynamicLibrary.open('winsqlite3.dll'),
    );
  }
  final session = Session(
    school: 'test',
    username: 'fixture',
    role: 'dad',
    base: 'https://test.zykj.org',
    token: 'fixture',
    client: '',
    userId: '123',
  );
  late Database db;
  late Store store;
  late TopicServer server;
  late SyncEngine engine;
  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await db.execute(
      'CREATE TABLE messages(account TEXT,id TEXT,role TEXT,body TEXT,time INTEGER,status TEXT,source TEXT,version TEXT,unread INTEGER,images TEXT,PRIMARY KEY(account,id))',
    );
    await db.execute(
      'CREATE TABLE settings(account TEXT,k TEXT,v TEXT,PRIMARY KEY(account,k))',
    );
    await Store.upgradeTopics(db);
    store = Store(db, session.account);
    server = TopicServer(session);
    engine = SyncEngine(session, store, apiFactory: (_) => server);
    await store.set('folder', 'root');
  });
  tearDown(() => db.close());
  Future<Message> remote(String id) async => (await store.messages())
      .singleWhere((m) => m.remoteId == id && !m.isUpdate);

  test(
    'Folders open topics; all direct notes are independent sibling messages with their own author',
    () async {
      const parent = '0123456789abcdef0123456789abcdef';
      const mom = '1123456789abcdef0123456789abcdef';
      server.records.addAll([
        node(parent, 'root', letterTitle('dad', parent, '今天怎么样'), topic: true),
        node('child-1', parent, '数学考了95分'),
        node('child-2', parent, '最后一题不会'),
        node(NativeNote.fileId(mom), parent, letterTitle('mom', mom, '晚上一起看')),
        node('branch', parent, '一起看错题', topic: true),
        node('child-3', 'branch', '解题过程'),
      ]);
      expect(
        (await engine.run()).incoming,
        0,
      ); // Upgrade baselines nested history.
      final view = TopicView(await store.messages());
      expect(view.children(parent).where((m) => !m.isTopic).length, 3);
      expect((await remote('child-1')).role, 'child');
      expect((await remote(NativeNote.fileId(mom))).role, 'mom');
      expect((await remote('child-3')).topicId, 'branch');
      expect(view.path('branch'), [parent, 'branch']);
      expect(view.children(''), hasLength(1));
    },
  );

  test(
    'New note alerts once; move is silent; resource edit appends one update event',
    () async {
      server.records.addAll([
        node('a', 'root', 'A', topic: true),
        node('b', 'root', 'B', topic: true),
      ]);
      await engine.run();
      server.records.add(node('reply', 'a', '新回信'));
      expect((await engine.run()).incoming, 1);
      expect((await engine.run()).incoming, 0);
      final original = await remote('reply');
      server.records.last['parentId'] = 'b';
      server.records.last['version'] = 2;
      expect((await engine.run()).incoming, 0);
      expect((await remote('reply')).id, original.id);
      expect((await remote('reply')).topicId, 'b');
      expect((await remote('reply')).edited, false);
      server.hashes['reply'] = 'changed-page-md5';
      await db.update(
        'messages',
        {'resourceCheckedAt': 0},
        where: 'id=?',
        whereArgs: [original.id],
      );
      expect((await engine.run()).incoming, 1);
      expect((await remote('reply')).edited, true);
      expect((await engine.run()).incoming, 0);
      expect(
        (await store.messages()).where((m) => m.remoteId == 'reply'),
        hasLength(2),
      );
    },
  );

  test(
    'Late preview remains the same message and a failed branch does not block others',
    () async {
      await engine.run();
      server.records.addAll([
        node('late', 'root', '页面稍后到达'),
        node('ready', 'root', '完整回信'),
      ]);
      server.failures.add('late');
      expect((await engine.run()).incoming, 2);
      expect((await remote('late')).images, isEmpty);
      expect((await remote('ready')).images, isNotEmpty);
      server.failures.clear();
      expect((await engine.run()).incoming, 0);
      expect((await remote('late')).images, isNotEmpty);
      expect((await remote('late')).edited, false);
    },
  );

  test(
    'Private traversal excludes shared branches, cycles, and children illegally attached to notes',
    () async {
      server.records.addAll([
        node('private', 'root', '我的话题', topic: true),
        node('own', 'private', '我的回信'),
        node('shared', 'root', '共享目录', topic: true, shared: true),
        node('hidden', 'shared', '不应读取'),
        node('outside', '0', '学习资料'),
        node('bad', 'own', '笔记不是容器'),
        node('cycle-a', 'cycle-b', 'A', topic: true),
        node('cycle-b', 'cycle-a', 'B', topic: true),
      ]);
      await engine.run();
      expect(server.reads, ['own']);
      server.records.firstWhere((r) => r['fileId'] == 'private')['parentId'] =
          '0';
      await engine.run();
      expect((await remote('own')).deleted, true);
      expect((await remote('private')).deleted, true);
      expect(
        (await store.messages()).any((m) => m.remoteId == 'hidden'),
        false,
      );
    },
  );

  test(
    'Offline parent, branch and peer messages publish under exactly the intended folders',
    () async {
      final parent = await engine.enqueue('新话题', topic: true);
      final branch = await engine.enqueue('分支', topicId: parent, topic: true);
      final first = await engine.enqueue('第一条', topicId: branch);
      final second = await engine.enqueue('第二条', topicId: branch);
      expect((await engine.run()).status, '同步完成');
      expect(server.folderWrites, 2);
      expect(server.noteWrites, 2);
      expect(
        server.records.singleWhere((n) => n['fileId'] == branch)['parentId'],
        parent,
      );
      for (final id in [first, second]) {
        expect(
          server.records.singleWhere(
            (n) => n['fileId'] == NativeNote.fileId(id),
          )['parentId'],
          branch,
        );
        expect((await store.get(id))!.status, 'synced');
      }
    },
  );

  test(
    'Lost topic-create response is reconciled before sending queued children',
    () async {
      server.loseFolderResponse = true;
      final parent = await engine.enqueue('话题', topic: true);
      await engine.enqueue('话题内的消息', topicId: parent);
      await engine.run();
      expect(server.folderWrites, 1);
      expect(server.noteWrites, 0);
      expect((await engine.run()).status, '同步完成');
      expect(server.folderWrites, 1);
      expect(server.noteWrites, 1);
    },
  );

  test(
    'A disappeared destination blocks a queued message instead of sending it at the root',
    () async {
      server.records.add(node('a', 'root', '话题', topic: true));
      await engine.run();
      final draft = await engine.enqueue('不要发送到别处', topicId: 'a');
      server.records.removeWhere((n) => n['fileId'] == 'a');
      await engine.run();
      expect((await store.get(draft))!.status, 'conflict');
      expect(server.noteWrites, 0);
    },
  );

  test(
    'Parent note continuation appends unread updates without duplicates or false authorship',
    () async {
      await engine.run();
      final id = await engine.enqueue('请在这里续写');
      expect((await engine.run()).incoming, 0);
      final fid = NativeNote.fileId(id);
      final original = await remote(fid);
      server.hashes[fid] = 'reply-v2';
      server.records.last['version'] = 2;
      expect((await engine.run()).incoming, 1);
      var events = (await store.messages()).where((m) => m.isUpdate).toList();
      expect(events, hasLength(1));
      expect(events.single.unread, true);
      expect(events.single.role, 'update');
      expect(events.single.remoteId, fid);
      expect(events.single.topicId, original.topicId);
      expect((await remote(fid)).role, 'dad');
      expect((await remote(fid)).id, original.id);
      expect((await remote(fid)).time, original.time);
      await store.markRead(topicId: '');
      expect((await engine.run()).incoming, 0);
      expect((await store.get(events.single.id))!.unread, false);
      // Rename with unchanged resource content is not a continuation.
      server.records.last['fileName'] = letterTitle('dad', id, '改个标题');
      server.records.last['version'] = 3;
      expect((await engine.run()).incoming, 0);
      // Editing back to an earlier body is still a new observed change.
      server.hashes[fid] = 'v1';
      server.records.last['version'] = 4;
      expect((await engine.run()).incoming, 1);
      events = (await store.messages()).where((m) => m.isUpdate).toList();
      expect(events, hasLength(2));
      expect(events.where((m) => m.unread), hasLength(1));
      expect((await engine.run()).incoming, 0);
    },
  );

  test(
    'Upgrade establishes body baseline silently, then detects a resource-only continuation',
    () async {
      server.records.add(node('legacy', 'root', '旧笔记'));
      await engine.run();
      await db.update(
        'messages',
        {'bodyDigest': '', 'resourceCheckedAt': 0},
        where: 'remoteId=?',
        whereArgs: ['legacy'],
      );
      server.hashes['legacy'] = 'first-seen-after-upgrade';
      expect((await engine.run()).incoming, 0);
      expect((await store.messages()).where((m) => m.isUpdate), isEmpty);
      server.hashes['legacy'] = 'new-writing';
      await db.update(
        'messages',
        {'resourceCheckedAt': DateTime.now().millisecondsSinceEpoch - 61000},
        where: 'remoteId=?',
        whereArgs: ['legacy'],
      );
      expect((await engine.run()).incoming, 1);
      expect((await store.messages()).where((m) => m.isUpdate), hasLength(1));
      expect((await engine.run()).incoming, 0);
    },
  );

  test(
    'Marking one topic read preserves unread messages in another branch',
    () async {
      for (final (id, parent) in [('one', 'a'), ('two', 'b')]) {
        await store.ingest(
          Message(
            id: id,
            role: 'child',
            text: id,
            time: 1,
            topicId: parent,
            remoteId: id,
            contentVersion: 'v1',
          ),
          baseline: false,
        );
      }
      await store.markRead(topicId: 'a');
      expect((await store.get('one'))!.unread, false);
      expect((await store.get('two'))!.unread, true);
    },
  );

  test(
    'Database migration retains old chat text, unread state and pending sends',
    () async {
      final old = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(singleInstance: false),
      );
      try {
        await old.execute(
          'CREATE TABLE messages(account TEXT,id TEXT,role TEXT,body TEXT,time INTEGER,status TEXT,source TEXT,version TEXT,unread INTEGER,images TEXT,PRIMARY KEY(account,id))',
        );
        await old.insert('messages', {
          'account': session.account,
          'id': 'old-id',
          'role': 'dad',
          'body': '旧版待发消息',
          'time': 1,
          'status': 'queued',
          'source': '云笔记',
          'version': '',
          'unread': 1,
          'images': '[]',
        });
        await Store.upgradeTopics(old);
        final m = (await Store(old, session.account).messages()).single;
        expect(m.text, '旧版待发消息');
        expect(m.status, 'queued');
        expect(m.unread, true);
        expect(m.topicId, '');
        expect(m.kind, 'note');
      } finally {
        await old.close();
      }
    },
  );
}

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqlite3/open.dart';
import 'package:jiashu/api.dart';
import 'package:jiashu/data.dart';
import 'package:jiashu/protocol.dart';
import 'package:jiashu/sync.dart';
import 'native_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  if (Platform.isWindows) {
    open.overrideFor(
      OperatingSystem.windows,
      () => DynamicLibrary.open('winsqlite3.dll'),
    );
  }
  late Database db;
  late Store store;
  final session = Session(
    school: 'test',
    username: 'fixture',
    role: 'dad',
    base: 'https://test.zykj.org',
    token: 'fixture-token',
    client: 'fixture',
    userId: '123',
  );
  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await db.execute(
      'CREATE TABLE messages(account TEXT,id TEXT,role TEXT,body TEXT,time INTEGER,status TEXT,source TEXT,version TEXT,unread INTEGER,images TEXT,PRIMARY KEY(account,id))',
    );
    await db.execute(
      'CREATE TABLE settings(account TEXT,k TEXT,v TEXT,PRIMARY KEY(account,k))',
    );
    store = Store(db, session.account);
    await Store.upgradeTopics(db);
  });
  tearDown(() async {
    await db.close();
  });
  Message child(String version) => Message(
    id: 'a',
    role: 'child',
    text: '孩子回信',
    time: 1,
    version: version,
    contentVersion: version,
    bodyDigest: version,
  );
  test('Baseline is silent; changed child messages alert once', () async {
    expect(await store.ingest(child('v1'), baseline: true), false);
    expect(await store.ingest(child('v1'), baseline: false), false);
    expect(await store.ingest(child('v2'), baseline: false), true);
    expect(
      (await store.messages()).singleWhere((m) => m.isUpdate).unread,
      true,
    );
    expect(await store.ingest(child('v2'), baseline: false), false);
    await store.markRead();
    expect((await store.get('a'))!.unread, false);
  });
  test(
    'Own messages never trigger child alert; accounts stay isolated',
    () async {
      expect(
        await store.ingest(
          Message(id: 'a', role: 'mom', text: '你好', time: 1),
          baseline: false,
        ),
        false,
      );
      final other = Store(db, 'another:123');
      expect(await other.messages(), isEmpty);
      await other.put(child('v1'));
      expect((await store.get('a'))!.role, 'mom');
    },
  );
  test('Lease rejects competing foreground/background sync', () async {
    expect(await store.lock('fg'), true);
    expect(await store.lock('bg'), false);
    await store.unlock('wrong');
    expect(await store.lock('bg'), false);
    await store.unlock('fg');
    expect(await store.lock('bg'), true);
  });
  test(
    'Lost send response reconciles by ID without duplicate mutation',
    () async {
      final fixture = NativeFixture()..loseFinalResponse = true;
      await store.set('folder', 'root');
      final engine = SyncEngine(session, store, apiFactory: fixture.api);
      await engine.enqueue('吃饭了吗');
      await engine.run();
      expect((await store.messages()).single.status, 'uncertain');
      await engine.run();
      expect(fixture.registrations, 1);
      expect(fixture.tokens, 1);
      expect(fixture.order, [...List.filled(9, 'put'), 'resources', 'note']);
      expect((await store.messages()).single.status, 'synced');
      expect((await store.messages()).single.unread, false);
      expect((await store.messages()).single.images, hasLength(1));
      // Another parent's installation reads the same native note, not a child message.
      final otherDb = Store(db, 'fresh-install');
      final other = SyncEngine(session, otherDb, apiFactory: fixture.api);
      expect((await other.run()).incoming, 0);
      expect((await otherDb.messages()).single.role, 'dad');
    },
  );
  test(
    'Interrupted asset upload retries one stable note and resource set',
    () async {
      final fixture = NativeFixture()..failOneUpload = true;
      await store.set('folder', 'root');
      final engine = SyncEngine(session, store, apiFactory: fixture.api);
      await engine.enqueue('测试上传中断');
      await engine.run();
      expect(fixture.registrations, 0);
      expect(fixture.resources, isEmpty);
      expect((await store.messages()).single.status, 'uncertain');
      expect((await engine.run()).status, '同步完成');
      expect(fixture.registrations, 1);
      expect(fixture.objects, hasLength(9));
      expect((await store.messages()).single.status, 'synced');
    },
  );
  test('Denied or foreign account cannot cause any writes', () async {
    for (final denied in [true, false]) {
      var posts = 0;
      final engine = SyncEngine(
        session,
        store,
        apiFactory: (s) => SchoolApi(
          s,
          client: MockClient((r) async {
            if (r.method == 'POST') posts++;
            return denied
                ? http.Response('{}', 403)
                : http.Response(
                    jsonEncode({
                      'code': 0,
                      'data': NotesCodec().encode(
                        jsonEncode({'userId': '999', 'noteList': []}),
                      ),
                    }),
                    200,
                  );
          }),
        ),
      );
      await engine.enqueue('你好');
      await engine.run();
      expect(posts, 0);
      expect(await store.setting('lastSync'), null);
    }
  });
  test('Column send is blocked until audience is verified', () async {
    var calls = 0;
    final api = SchoolApi(
      session,
      client: MockClient((r) async {
        calls++;
        return http.Response('{}', 200);
      }),
    );
    await expectLater(
      ColumnsAdapter(api).send(1, '家书', audienceVerified: false),
      throwsA(isA<ApiFailure>()),
    );
    expect(calls, 0);
    api.close();
  });
}

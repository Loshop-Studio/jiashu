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

void main() {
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
  });
  tearDown(() async {
    await db.close();
  });
  Message child(String version) =>
      Message(id: 'a', role: 'child', text: '孩子回信', time: 1, version: version);
  test('Baseline is silent; changed child messages alert once', () async {
    expect(await store.ingest(child('v1'), baseline: true), false);
    expect(await store.ingest(child('v1'), baseline: false), false);
    expect(await store.ingest(child('v2'), baseline: false), true);
    expect((await store.get('a'))!.unread, true);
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
      var posts = 0;
      final notes = <Map<String, dynamic>>[
        {
          'fileId': 'root',
          'parentId': '0',
          'fileName': '家书',
          'type': 0,
          'shared': false,
        },
      ];
      await store.set('folder', 'root');
      SchoolApi factory(Session s) => SchoolApi(
        s,
        client: MockClient((r) async {
          final codec = NotesCodec();
          if (r.method == 'POST') {
            posts++;
            notes.add(
              Map<String, dynamic>.from(codec.decode(r.body))
                ..addAll({'version': 1, 'shared': false}),
            );
            throw http.ClientException('response lost');
          }
          return http.Response(
            jsonEncode({
              'code': 0,
              'data': codec.encode(
                jsonEncode({'userId': '123', 'noteList': notes}),
              ),
            }),
            200,
          );
        }),
      );
      final engine = SyncEngine(session, store, apiFactory: factory);
      await engine.enqueue('吃饭了吗');
      await engine.run();
      expect((await store.messages()).single.status, 'uncertain');
      await engine.run();
      expect(posts, 1);
      expect((await store.messages()).single.status, 'synced');
      expect((await store.messages()).single.unread, false);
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

// Opt-in integration test. The session arrives only via the parent process's
// environment; no account credential or token is stored in this repository.
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/open.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:jiashu/api.dart';
import 'package:jiashu/data.dart';
import 'package:jiashu/sync.dart';

void main() {
  final raw = Platform.environment['JIASHU_LIVE_SESSION'];
  test(
    'Authenticated Dart adapter sends and reconciles one isolated short letter',
    () async {
      final state = jsonDecode(raw!);
      final context = state['context'];
      final s = Session(
        school: 'sxz',
        username: 'live-test',
        role: 'dad',
        base: state['baseUri'],
        token: state['accessToken'],
        client: '${state['clientCode'] ?? ''}',
        userId: '${context['platformUserId']}',
      );
      final folder = context['nativeProbe']['folderId'] as String;
      sqfliteFfiInit();
      if (Platform.isWindows) {
        open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open('winsqlite3.dll'),
        );
      }
      final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      await db.execute(
        'CREATE TABLE messages(account TEXT,id TEXT,role TEXT,body TEXT,time INTEGER,status TEXT,source TEXT,version TEXT,unread INTEGER,images TEXT,PRIMARY KEY(account,id))',
      );
      await db.execute(
        'CREATE TABLE settings(account TEXT,k TEXT,v TEXT,PRIMARY KEY(account,k))',
      );
      final store = Store(db, s.account), api = SchoolApi(s);
      String? created;
      try {
        final before = await api.allNotes();
        expect(
          before.any(
            (n) => n['fileId'] == folder && n['fileName'] == '家书联调d59a',
          ),
          true,
        );
        await store.set('folder', folder);
        await store.set('folderVerified', '1');
        final engine = SyncEngine(s, store);
        await engine.enqueue('家书安卓接口联调，测试结束自动清理。');
        created = (await store.messages()).single.id;
        final result = await engine.run(checkColumns: true);
        expect(result.status, '同步完成');
        final sent = await store.get(created);
        expect(sent!.status, 'synced');
        expect(result.incoming, 0);
        await engine.run();
        final after = await api.allNotes();
        expect(
          after
              .where((n) => n['fileId'] == created && n['parentId'] == folder)
              .length,
          1,
        );
      } finally {
        if (created != null) {
          await api.call(
            '/CloudNotes/api/Notes/Delete',
            body: [created],
            notes: true,
          );
          final cleaned = await api.allNotes();
          expect(
            cleaned.any((n) => n['fileId'] == created),
            false,
            reason: 'Isolated test message must be removed',
          );
        }
        api.close();
        await db.close();
      }
    },
    skip: raw == null
        ? 'Requires explicitly supplied local test session'
        : false,
  );
}

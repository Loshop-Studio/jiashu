import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

class Session {
  final String school, username, role, base, token, client, userId;
  String folder;
  String loginId;
  Session({
    required this.school,
    required this.username,
    required this.role,
    required this.base,
    required this.token,
    required this.client,
    required this.userId,
    this.folder = '',
    this.loginId = '',
  });
  String get account => '$school:$userId';
  String get roleName => role == 'dad' ? '爸爸' : '妈妈';
  Map<String, dynamic> toJson() => {
    'school': school,
    'username': username,
    'role': role,
    'base': base,
    'token': token,
    'client': client,
    'userId': userId,
    'folder': folder,
    'loginId': loginId,
  };
  factory Session.fromJson(Map<String, dynamic> j) => Session(
    school: j['school'],
    username: j['username'],
    role: j['role'],
    base: j['base'],
    token: j['token'],
    client: j['client'],
    userId: j['userId'],
    folder: j['folder'] ?? '',
    loginId: j['loginId'] ?? '',
  );
}

class SavedLogin {
  final Session session;
  final String? password;
  final bool allowHttp;
  SavedLogin(this.session, this.password, this.allowHttp);
}

class Vault {
  static const storage = FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
  );
  static Future<Session?> read() async {
    final raw = await storage.read(key: 'session');
    return raw == null ? null : Session.fromJson(jsonDecode(raw));
  }

  static Future<SavedLogin?> readLogin() async {
    final raw = await storage.read(key: 'session');
    if (raw == null) return null;
    final j = jsonDecode(raw) as Map<String, dynamic>;
    return SavedLogin(
      Session.fromJson(j),
      j['savedPassword'] as String?,
      j['allowHttp'] == true,
    );
  }

  // Serialize secure-storage mutations across foreground/background engines.
  // SQLite contains only an empty lock table, never credentials or tokens.
  static Future<T> _writeLocked<T>(Future<T> Function() action) async {
    final db = await openDatabase(
      p.join(await getDatabasesPath(), 'jiashu_vault_lock.db'),
      version: 1,
      onCreate: (db, _) =>
          db.execute('CREATE TABLE vault_mutex(id INTEGER PRIMARY KEY)'),
    );
    return db.transaction((_) => action(), exclusive: true);
  }

  static Future<void> save(
    Session s, {
    String? password,
    bool allowHttp = false,
  }) => _writeLocked(() async {
    s.loginId = const Uuid().v4();
    await storage.write(
      key: 'session',
      value: jsonEncode({
        ...s.toJson(),
        'savedPassword': password,
        'allowHttp': allowHttp,
      }),
    );
  });

  static Future<bool> replaceSession(String loginId, Session refreshed) =>
      _writeLocked(() async {
        final saved = await readLogin();
        if (saved == null ||
            saved.session.loginId != loginId ||
            saved.session.account != refreshed.account) {
          return false;
        }
        refreshed.loginId = loginId;
        await storage.write(
          key: 'session',
          value: jsonEncode({
            ...refreshed.toJson(),
            'savedPassword': saved.password,
            'allowHttp': saved.allowHttp,
          }),
        );
        return true;
      });
  static Future<void> clear() =>
      _writeLocked(() => storage.delete(key: 'session'));
}

class Message {
  final String id, role, text, status, source, version;
  final int time;
  final bool unread;
  final List<String> images;
  Message({
    required this.id,
    required this.role,
    required this.text,
    required this.time,
    this.status = 'synced',
    this.source = '云笔记',
    this.version = '',
    this.unread = false,
    this.images = const [],
  });
  Map<String, Object?> row(String account) => {
    'account': account,
    'id': id,
    'role': role,
    'body': text,
    'time': time,
    'status': status,
    'source': source,
    'version': version,
    'unread': unread ? 1 : 0,
    'images': jsonEncode(images),
  };
  factory Message.fromRow(Map<String, Object?> r) => Message(
    id: r['id'] as String,
    role: r['role'] as String,
    text: r['body'] as String,
    time: r['time'] as int,
    status: r['status'] as String,
    source: r['source'] as String,
    version: r['version'] as String,
    unread: r['unread'] == 1,
    images: List<String>.from(jsonDecode(r['images'] as String)),
  );
}

class Store {
  final Database db;
  final String account;
  Store(this.db, this.account);
  static Future<Store> open(String account) async {
    final db = await openDatabase(
      p.join(await getDatabasesPath(), 'jiashu.db'),
      version: 1,
      onCreate: (db, v) async {
        await db.execute(
          'CREATE TABLE messages(account TEXT,id TEXT,role TEXT,body TEXT,time INTEGER,status TEXT,source TEXT,version TEXT,unread INTEGER,images TEXT,PRIMARY KEY(account,id))',
        );
        await db.execute(
          'CREATE TABLE settings(account TEXT,k TEXT,v TEXT,PRIMARY KEY(account,k))',
        );
      },
    );
    return Store(db, account);
  }

  Future<List<Message>> messages() async => (await db.query(
    'messages',
    where: 'account=?',
    whereArgs: [account],
    orderBy: 'time ASC,id ASC',
  )).map(Message.fromRow).toList();
  Future<Message?> get(String id) async {
    final rows = await db.query(
      'messages',
      where: 'account=? AND id=?',
      whereArgs: [account, id],
    );
    return rows.isEmpty ? null : Message.fromRow(rows.first);
  }

  Future<void> put(Message m) async {
    await db.insert(
      'messages',
      m.row(account),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<bool> ingest(Message m, {required bool baseline}) async =>
      db.transaction((tx) async {
        final rows = await tx.query(
          'messages',
          where: 'account=? AND id=?',
          whereArgs: [account, m.id],
        );
        final old = rows.isEmpty ? null : Message.fromRow(rows.first);
        final changed = old == null || old.version != m.version;
        final notify = m.role == 'child' && !baseline && changed;
        final row = m.row(account);
        row['unread'] = notify || old?.unread == true ? 1 : 0;
        if (old != null) row['time'] = old.time;
        await tx.insert(
          'messages',
          row,
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
        return notify;
      });
  Future<void> markRead() async {
    await db.update(
      'messages',
      {'unread': 0},
      where: 'account=?',
      whereArgs: [account],
    );
  }

  Future<String?> setting(String key) async {
    final r = await db.query(
      'settings',
      where: 'account=? AND k=?',
      whereArgs: [account, key],
    );
    return r.isEmpty ? null : r.first['v'] as String;
  }

  Future<void> set(String key, String value) async {
    await db.insert('settings', {
      'account': account,
      'k': key,
      'v': value,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  // Cross-isolate lease prevents foreground and background from syncing together.
  Future<bool> lock(String owner) async => db.transaction((tx) async {
    final rows = await tx.query(
      'settings',
      where: 'account=? AND k=?',
      whereArgs: [account, 'lease'],
    );
    final old = rows.isEmpty ? null : jsonDecode(rows.first['v'] as String);
    if (old != null &&
        (old['until'] as int) > DateTime.now().millisecondsSinceEpoch) {
      return false;
    }
    await tx.insert('settings', {
      'account': account,
      'k': 'lease',
      'v': jsonEncode({
        'owner': owner,
        'until': DateTime.now().millisecondsSinceEpoch + 300000,
      }),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    return true;
  });
  Future<bool> renewLock(String owner) async => db.transaction((tx) async {
    final rows = await tx.query(
      'settings',
      where: 'account=? AND k=?',
      whereArgs: [account, 'lease'],
    );
    if (rows.isEmpty) return false;
    final old = jsonDecode(rows.first['v'] as String);
    final now = DateTime.now().millisecondsSinceEpoch;
    if (old['owner'] != owner || (old['until'] as int) <= now) return false;
    await tx.update(
      'settings',
      {
        'v': jsonEncode({'owner': owner, 'until': now + 300000}),
      },
      where: 'account=? AND k=?',
      whereArgs: [account, 'lease'],
    );
    return true;
  });
  Future<void> unlock(String owner) async => db.transaction((tx) async {
    final r = await tx.query(
      'settings',
      where: 'account=? AND k=?',
      whereArgs: [account, 'lease'],
    );
    if (r.isNotEmpty && jsonDecode(r.first['v'] as String)['owner'] == owner) {
      await tx.delete(
        'settings',
        where: 'account=? AND k=?',
        whereArgs: [account, 'lease'],
      );
    }
  });
}

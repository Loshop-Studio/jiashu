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
  final String kind, remoteId, topicId, contentVersion, bodyDigest;
  final int time, resourceCheckedAt;
  final bool unread, deleted, edited;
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
    this.kind = 'note',
    this.remoteId = '',
    this.topicId = '',
    this.contentVersion = '',
    this.bodyDigest = '',
    this.resourceCheckedAt = 0,
    this.deleted = false,
    this.edited = false,
  });
  bool get isTopic => kind == 'topic';
  bool get isUpdate => kind == 'update';
  Message withStatus(String value) => Message(
    id: id,
    role: role,
    text: text,
    time: time,
    status: value,
    source: source,
    version: version,
    unread: unread,
    images: images,
    kind: kind,
    remoteId: remoteId,
    topicId: topicId,
    contentVersion: contentVersion,
    bodyDigest: bodyDigest,
    resourceCheckedAt: resourceCheckedAt,
    deleted: deleted,
    edited: edited,
  );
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
    'kind': kind,
    'remoteId': remoteId,
    'topicId': topicId,
    'contentVersion': contentVersion,
    'bodyDigest': bodyDigest,
    'resourceCheckedAt': resourceCheckedAt,
    'deleted': deleted ? 1 : 0,
    'edited': edited ? 1 : 0,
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
    kind: r['kind'] as String? ?? 'note',
    remoteId: r['remoteId'] as String? ?? '',
    topicId: r['topicId'] as String? ?? '',
    contentVersion: r['contentVersion'] as String? ?? '',
    bodyDigest: r['bodyDigest'] as String? ?? '',
    resourceCheckedAt: r['resourceCheckedAt'] as int? ?? 0,
    deleted: r['deleted'] == 1,
    edited: r['edited'] == 1,
  );
}

class Store {
  final Database db;
  final String account;
  Store(this.db, this.account);
  static Future<Store> open(String account) async {
    final db = await openDatabase(
      p.join(await getDatabasesPath(), 'jiashu.db'),
      version: 3,
      onCreate: (db, v) async {
        await db.execute(
          'CREATE TABLE messages(account TEXT,id TEXT,role TEXT,body TEXT,time INTEGER,status TEXT,source TEXT,version TEXT,unread INTEGER,images TEXT,PRIMARY KEY(account,id))',
        );
        await db.execute(
          'CREATE TABLE settings(account TEXT,k TEXT,v TEXT,PRIMARY KEY(account,k))',
        );
        await upgradeTopics(db);
      },
      onUpgrade: (db, old, version) async {
        if (old < 2) await upgradeTopics(db);
        if (old == 2) await upgradeRevisions(db);
      },
    );
    return Store(db, account);
  }

  static Future<void> upgradeTopics(DatabaseExecutor db) async {
    for (final column in [
      "kind TEXT NOT NULL DEFAULT 'note'",
      "remoteId TEXT NOT NULL DEFAULT ''",
      "topicId TEXT NOT NULL DEFAULT ''",
      "contentVersion TEXT NOT NULL DEFAULT ''",
      'resourceCheckedAt INTEGER NOT NULL DEFAULT 0',
      'deleted INTEGER NOT NULL DEFAULT 0',
      'edited INTEGER NOT NULL DEFAULT 0',
    ]) {
      await db.execute('ALTER TABLE messages ADD COLUMN $column');
    }
    await db.execute(
      'CREATE INDEX messages_topic ON messages(account,topicId)',
    );
    await upgradeRevisions(db);
  }

  static Future<void> upgradeRevisions(DatabaseExecutor db) => db.execute(
    "ALTER TABLE messages ADD COLUMN bodyDigest TEXT NOT NULL DEFAULT ''",
  );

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
        final changed =
            old != null &&
            old.contentVersion.isNotEmpty &&
            m.contentVersion.isNotEmpty &&
            old.contentVersion != m.contentVersion;
        final revision =
            !baseline &&
            !m.deleted &&
            m.kind == 'note' &&
            old?.status == 'synced' &&
            old!.bodyDigest.isNotEmpty &&
            m.bodyDigest.isNotEmpty &&
            old.bodyDigest != m.bodyDigest;
        final notify =
            m.role == 'child' &&
            !baseline &&
            !m.deleted &&
            (old == null || (changed && m.isTopic));
        final row = m.row(account);
        row['unread'] = notify || old?.unread == true ? 1 : 0;
        row['edited'] = changed || old?.edited == true ? 1 : 0;
        if (old != null) row['time'] = old.time;
        await tx.insert(
          'messages',
          row,
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
        if (revision) {
          await tx.insert(
            'messages',
            Message(
              id: 'update:${const Uuid().v4()}',
              role: 'update',
              text: '笔记有更新：${m.text}',
              time: DateTime.now().millisecondsSinceEpoch,
              kind: 'update',
              remoteId: m.remoteId,
              topicId: m.topicId,
              contentVersion: m.contentVersion,
              bodyDigest: m.bodyDigest,
              unread: true,
            ).row(account),
          );
        }
        return notify || revision;
      });
  Future<void> markRead({String? topicId, String? topicNodeId}) async {
    await db.update(
      'messages',
      {'unread': 0},
      where: topicId == null
          ? 'account=?'
          : 'account=? AND (topicId=? OR (kind=? AND remoteId=?))',
      whereArgs: topicId == null
          ? [account]
          : [account, topicId, 'topic', topicNodeId ?? ''],
    );
  }

  Future<void> markUnavailable(Set<String> reachable) async {
    for (final m in await messages()) {
      if (m.status == 'synced' &&
          m.remoteId.isNotEmpty &&
          !reachable.contains(m.remoteId)) {
        await db.update(
          'messages',
          {'deleted': 1, 'unread': 0},
          where: 'account=? AND id=?',
          whereArgs: [account, m.id],
        );
      }
    }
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

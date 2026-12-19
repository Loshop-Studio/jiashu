import 'package:uuid/uuid.dart';
import 'api.dart';
import 'data.dart';
import 'protocol.dart';

String? privateFolder(
  List<Map<String, dynamic>> notes,
  String parent,
  String name,
) {
  final matches = notes.where(
    (n) =>
        '${n['parentId']}' == parent &&
        '${n['type']}' == '0' &&
        n['fileName'] == name &&
        ![true, 1].contains(n['isRecycleBin']),
  );
  if (matches.isEmpty) return null;
  if (matches.length != 1 || ![false, 0].contains(matches.single['shared'])) {
    throw ApiFailure('请确认「$name」是唯一的私有目录');
  }
  final id = matches.single['fileId'];
  if (id is! String ||
      id.isEmpty ||
      id == '0' ||
      notes.where((n) => n['fileId'] == id).length != 1) {
    throw const ApiFailure('目录编号异常');
  }
  return id;
}

String? findRoleFolder(List<Map<String, dynamic>> notes, Session session) {
  final root = privateFolder(notes, '0', '家书');
  return root == null ? null : privateFolder(notes, root, session.roleName);
}

void verifyRoleFolder(
  List<Map<String, dynamic>> notes,
  Session session,
  String id,
) {
  if (findRoleFolder(notes, session) != id) {
    throw const ApiFailure('身份目录已变化，请重新同步');
  }
}

Future<({String id, List<Map<String, dynamic>> notes})> ensureRoleFolder(
  SchoolApi api,
  Store store,
  List<Map<String, dynamic>> notes,
  Future<void> Function() checkpoint,
) async {
  final session = api.session;
  final cached = await store.setting('folder');
  // Resolve the live path on each sync. The cached ID is only a snapshot
  // for readers and editors that must detect a change during an operation.
  final current = findRoleFolder(notes, session);
  if (current != null) {
    if (current != cached) await store.set('folder', current);
    return (id: current, notes: notes);
  }
  if (cached != null && cached.isNotEmpty) {
    throw ApiFailure('找不到「家书 / ${session.roleName}」，请在平板恢复或按原名重建后同步');
  }

  Future<String> ensure(String parent, String name, String seed) async {
    final existing = privateFolder(notes, parent, name);
    if (existing != null) return existing;
    final id = const Uuid().v5(Namespace.url.value, seed).replaceAll('-', '');
    final all = await api.allNotes(includeRecycled: true);
    if (parent != '0' && privateFolder(all, '0', '家书') != parent) {
      throw const ApiFailure('家书目录已变化');
    }
    final concurrent = privateFolder(all, parent, name);
    if (concurrent != null) {
      notes = await api.allNotes();
      return concurrent;
    }
    if (all.any((n) => n['fileId'] == id)) {
      throw ApiFailure('请恢复原有的「$name」目录');
    }
    await checkpoint();
    await api.addFolder(id, parent, name);
    notes = await api.allNotes();
    if (privateFolder(notes, parent, name) != id) {
      throw ApiFailure('未能确认「$name」目录');
    }
    return id;
  }

  final root = await ensure('0', '家书', 'jiashu:v1:${session.studentAccount}');
  final folder = await ensure(
    root,
    session.roleName,
    'jiashu:role:$root:${session.roleName}',
  );
  verifyRoleFolder(notes, session, folder);
  await store.set('folder', folder);
  return (id: folder, notes: notes);
}

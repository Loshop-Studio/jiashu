import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'api.dart';
import 'data.dart';
import 'native_note.dart';
import 'note_edit.dart';
import 'protocol.dart';

/// One outbox entry owns exactly one page path, even after a lost response.
Future<int> appendReply(
  SchoolApi api,
  Store store,
  String root,
  Message note,
  Message reply,
  Future<void> Function() checkpoint,
) async {
  final id = note.remoteId, role = api.session.role;
  if (!note.canEdit ||
      reply.role != role ||
      reply.topicId != id ||
      !RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(id)) {
    throw const ApiFailure('会话已不可用');
  }
  final parent = note.topicId.isEmpty ? root : note.topicId;
  final original = await NotePageEdit.readIndex(api, root, id, parent, null);
  final version = int.tryParse('${original['version']}');
  if (version == null) throw const ApiFailure('无法确认笔记版本');
  final name = 'js-$role-${reply.id}';
  final now = DateTime.now();
  final path = NativeNote(
    api.session.userId,
    id,
    NativeNote.chinaDay(now),
    name,
    {},
  ).pageBase;
  var rows = await api.noteResources(id);
  final existing = rows.where((r) => r['pageName'] == path).toList();
  var expected = reply.contentVersion;
  var start = int.tryParse(reply.version);
  if (existing.isEmpty) {
    if (rows.isEmpty || !rows.any((r) => '${r['resourceType']}' == '2')) {
      throw const ApiFailure('笔记页面尚未同步');
    }
    final before = NotePageEdit.manifest(rows);
    if (reply.status == 'uncertain' &&
        (reply.bodyDigest != before || start != version)) {
      throw const ApiFailure('回复结果尚未确认，请先核对笔记');
    }
    var last = -1;
    final indexes = <int, String>{};
    final names = <String, int>{};
    for (final row in rows) {
      final index = int.tryParse('${row['pageIndex']}');
      final page = row['pageName'];
      if (index == null ||
          index < 0 ||
          page is! String ||
          page.isEmpty ||
          (indexes[index] != null && indexes[index] != page) ||
          (names[page] != null && names[page] != index)) {
        throw const ApiFailure('笔记页码冲突，已暂停追加');
      }
      names[page] = index;
      indexes[index] = page;
      if (index > last) last = index;
    }
    final png = reply.source == '图片'
        ? await store.outgoingImage(reply.id)
        : await api.pageRenderer?.call(reply) ?? await NativeNote.render(reply);
    final plan = NativeNote(
      api.session.userId,
      id,
      NativeNote.chinaDay(now),
      name,
      await NativeNote.pageBlobs(png),
    );
    final host = await api.uploadPage(plan, now, checkpoint: checkpoint);
    final fresh = await NotePageEdit.readIndex(api, root, id, parent, original);
    if (fresh['version'] != original['version'] ||
        NotePageEdit.manifest(await api.noteResources(id)) != before) {
      throw const ApiFailure('对方刚更新笔记，下次同步再追加');
    }
    final added = plan.resources(host, now, pageIndex: last + 1);
    if (rows.any((row) => added.any((r) => r['id'] == row['id']))) {
      throw const ApiFailure('新页与旧页资源编号冲突');
    }
    expected = NotePageEdit.manifest(added);
    start = version;
    await checkpoint();
    await store.put(
      Message.fromRow({
        ...reply.withStatus('uncertain').row(store.account),
        'contentVersion': expected,
        'bodyDigest': before,
        'version': '$start',
      }),
    );
    await api.call(
      '/CloudNotes/api/Resources/AddOrUpdate',
      notes: true,
      body: added,
    );
    rows = await api.noteResources(id);
  }
  void verify(List<Map<String, dynamic>> rows) {
    final mine = rows.where((r) => r['pageName'] == path).toList();
    if (expected.isEmpty ||
        mine.isEmpty ||
        NotePageEdit.manifest(mine) != expected ||
        rows.any(
          (r) =>
              r['pageName'] != path &&
              '${r['pageIndex']}' == '${mine.first['pageIndex']}',
        )) {
      throw const ApiFailure('新页尚未完整确认，请同步后核对');
    }
  }

  verify(rows);
  await checkpoint();
  var latest = await NotePageEdit.readIndex(api, root, id, parent, original);
  if (start != null && '${latest['version']}' == '$start') {
    await api.call(
      '/CloudNotes/api/Notes/AddOrUpdate',
      notes: true,
      body: {
        for (final k in ['fileId', 'fileName', 'parentId', 'fileUrl'])
          k: latest[k],
        'type': '12',
      },
    );
    latest = await NotePageEdit.readIndex(api, root, id, parent, original);
  }
  if (start == null || (int.tryParse('${latest['version']}') ?? -1) <= start) {
    throw const ApiFailure('笔记版本尚未确认');
  }
  rows = await api.noteResources(id);
  verify(rows);
  final content = SchoolApi.pageContent(rows);
  var incoming = 0;
  await store.ingest(
    Message.fromRow({
      ...note.row(store.account),
      'images': jsonEncode(content.images),
      'bodyDigest': content.digest,
      'version': sha256
          .convert(
            utf8.encode(
              "${latest['fileName']}|${latest['version']}|${latest['updateTime']}",
            ),
          )
          .toString(),
      'contentVersion': sha256
          .convert(utf8.encode("${latest['fileName']}|${content.digest}"))
          .toString(),
      'resourceCheckedAt': DateTime.now().millisecondsSinceEpoch,
    }),
    baseline: false,
    readerRole: role,
    pageNames: api.pageNames[id],
    onPages: (n) => incoming = n,
  );
  await store.finishReply(reply.id);
  return incoming;
}

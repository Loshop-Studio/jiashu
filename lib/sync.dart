import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:uuid/uuid.dart';
import 'api.dart';
import 'data.dart';
import 'protocol.dart';
import 'native_note.dart';
import 'auth.dart';

class SyncResult {
  final int incoming;
  final String status;
  final bool requiresLogin;
  const SyncResult(this.incoming, this.status, {this.requiresLogin = false});
}

class SyncEngine {
  final Session session;
  final Store store;
  final SchoolApi Function(Session)? apiFactory;
  final bool Function()? isActive;
  SyncEngine(this.session, this.store, {this.apiFactory, this.isActive});
  static String newId() => const Uuid().v4().replaceAll('-', '');
  Future<void> enqueue(String body) async {
    final id = newId();
    letterTitle(session.role, id, body);
    await store.put(
      Message(
        id: id,
        role: session.role,
        text: body,
        time: DateTime.now().millisecondsSinceEpoch,
        status: 'queued',
      ),
    );
  }

  Future<SyncResult> run({bool checkColumns = false}) async {
    final lease = newId();
    if (!await store.lock(lease)) return const SyncResult(0, '另一个同步任务正在运行');
    Future<void> checkpoint() async {
      if (isActive?.call() == false || !await store.renewLock(lease)) {
        throw const ApiFailure('同步已停止，稍后重新核对发送结果');
      }
    }

    final auth = AuthCoordinator(session, store, checkpoint: checkpoint);
    final api =
        apiFactory?.call(session) ??
        SchoolApi(
          session,
          authorize: auth.authorize,
          onLoginRejected: auth.rejectedAfterLogin,
        );

    var incoming = 0;
    try {
      var notes = await api.allNotes();
      if (isActive?.call() == false) return const SyncResult(0, '同步已停止');
      var folder = await store.setting('folder') ?? '';
      if (folder.isEmpty) {
        // Only adopt an exact dedicated root; never wander through unrelated notebooks.
        final candidates = notes.where(
          (n) =>
              '${n['type']}' == '0' &&
              '${n['parentId']}' == '0' &&
              n['fileName'] == '家书',
        );
        if (candidates.length > 1) {
          throw const ApiFailure('发现多个家书目录，请在官方 App 中整理为一个后重试');
        }
        folder = candidates.isNotEmpty
            ? '${candidates.first['fileId']}'
            : const Uuid()
                  .v5(Namespace.url.value, 'jiashu:v1:${session.account}')
                  .replaceAll('-', '');
        await store.set(
          'folder',
          folder,
        ); // Persist before sending so retries use the same ID.
      }
      if (!notes.any((n) => '${n['fileId']}' == folder)) {
        if (await store.setting('folderVerified') == '1') {
          throw const ApiFailure('家书目录已被移走或删除，请在云笔记恢复后重试');
        }
        await checkpoint();
        await api.addFolder(folder, '0', '家书');
        notes = await api.allNotes();
      }
      final roots = notes.where(
        (n) =>
            '${n['fileId']}' == folder &&
            '${n['type']}' == '0' &&
            (n['shared'] == false || n['shared'] == 0),
      );
      if (roots.length != 1) throw const ApiFailure('未能确认家书私有目录');
      await store.set('folderVerified', '1');
      // Reconcile readback BEFORE retries, including requests that previously timed out.
      final children = notes
          .where((n) => '${n['parentId']}' == folder)
          .toList();
      final baseline = await store.setting('baseline') != '1';
      final remoteIds = <String>{};
      for (final n in children) {
        await checkpoint();
        final type = '${n['type']}';
        if (type != '0' && type != '12') continue;
        final title = '${n['fileName'] ?? ''}';
        final parsed = parseLetter(title);
        final fileId = '${n['fileId']}';
        // A protocol message ID must match its server file ID.
        final expectedId = parsed == null
            ? null
            : type == '12'
            ? NativeNote.fileId(parsed.id)
            : parsed.id;
        final valid = parsed != null && expectedId == fileId ? parsed : null;
        final id = valid?.id ?? 'note:$fileId';
        remoteIds.add(id);
        final version = sha256
            .convert(utf8.encode('$title|${n['version']}|${n['updateTime']}'))
            .toString();
        final old = await store.get(id);
        if (old?.version == version && old?.status == 'synced') continue;
        final images = type == '12' ? await api.previews(fileId) : <String>[];
        if (valid != null && type == '12' && images.isEmpty) {
          throw const ApiFailure('笔记已登记，页面资源待核对');
        }
        final time =
            DateTime.tryParse('${n['createTime']}')?.millisecondsSinceEpoch ??
            DateTime.now().millisecondsSinceEpoch;
        if (await store.ingest(
          Message(
            id: id,
            role: valid?.role ?? 'child',
            text: valid?.body ?? title,
            time: time,
            version: version,
            images: images,
          ),
          baseline: baseline,
        )) {
          incoming++;
        }
      }
      await store.set('baseline', '1');
      for (final m in (await store.messages()).where(
        (m) => m.status == 'queued' || m.status == 'uncertain',
      )) {
        if (isActive?.call() == false) return SyncResult(incoming, '同步已停止');
        if (remoteIds.contains(m.id)) continue;
        if (notes.any(
          (n) =>
              '${n['fileId']}' == m.id ||
              '${n['fileId']}' == NativeNote.fileId(m.id),
        )) {
          await store.put(
            Message(
              id: m.id,
              role: m.role,
              text: m.text,
              time: m.time,
              status: 'conflict',
            ),
          );
          continue; // Never overwrite a remote message that somebody renamed or moved.
        }
        // Keep a stable ID. Network failure must never produce a second message.
        await store.put(
          Message(
            id: m.id,
            role: m.role,
            text: m.text,
            time: m.time,
            status: 'uncertain',
          ),
        );
        await api.addNativeNote(m, folder, checkpoint: checkpoint);
        final verify = await api.allNotes();
        final matches = verify.where(
          (n) =>
              '${n['fileId']}' == NativeNote.fileId(m.id) &&
              '${n['type']}' == '12' &&
              '${n['parentId']}' == folder &&
              n['fileName'] == letterTitle(m.role, m.id, m.text),
        );
        if (matches.length != 1) throw const ApiFailure('发送结果待核对，暂未确认服务器保存');
        final n = matches.first;
        final images = await api.previews(NativeNote.fileId(m.id));
        if (images.isEmpty) throw const ApiFailure('笔记已登记，页面资源待核对');
        await store.ingest(
          Message(
            id: m.id,
            role: m.role,
            text: m.text,
            time: m.time,
            images: images,
            version: sha256
                .convert(
                  utf8.encode(
                    '${n['fileName']}|${n['version']}|${n['updateTime']}',
                  ),
                )
                .toString(),
          ),
          baseline: true,
        );
      }
      await store.set('lastSync', DateTime.now().toIso8601String());
      await store.set('notesStatus', '云笔记已同步 · 原生图片笔记');
      await store.set('failures', '0');
      await store.set('nextSync', '0');
      if (checkColumns) {
        try {
          final count = await api.columnPagesCount();
          await store.set(
            'columnsStatus',
            count == 0 ? '在线专栏：账号暂无可用专用页面' : '在线专栏：发现 $count 个页面，接收范围和回信格式待验证',
          );
        } catch (e) {
          await store.set('columnsStatus', '在线专栏：${safeError(e)}');
        }
      }
      return SyncResult(incoming, '同步完成');
    } catch (e) {
      final failures =
          (int.tryParse(await store.setting('failures') ?? '0') ?? 0) + 1;
      final delay = failures > 4 ? 300 : 20 * (1 << failures);
      await store.set('failures', '$failures');
      await store.set(
        'nextSync',
        '${DateTime.now().millisecondsSinceEpoch + delay * 1000}',
      );
      await store.set('notesStatus', safeError(e));
      return SyncResult(
        incoming,
        safeError(e),
        requiresLogin: e is LoginRequired,
      );
    } finally {
      api.close();
      await store.unlock(lease);
    }
  }
}

import 'dart:convert';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:uuid/uuid.dart';
import 'api.dart';
import 'data.dart';
import 'protocol.dart';
import 'native_note.dart';
import 'note_edit.dart';
import 'note_reply.dart';
import 'auth.dart';
import 'topics.dart';
import 'role_folder.dart';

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
  Future<String> enqueue(
    String body, {
    String topicId = '',
    bool topic = false,
    Uint8List? photo,
  }) async {
    final id = newId();
    if (photo != null) body = photoTitle;
    letterTitle(session.role, body);
    final message = Message(
      id: id,
      role: session.role,
      text: body,
      time: DateTime.now().millisecondsSinceEpoch,
      status: 'queued',
      source: photo == null ? '云笔记' : '图片',
      kind: topic ? 'topic' : 'note',
      topicId: topicId,
      remoteId: topic ? id : NativeNote.fileId(id),
    );
    if (photo == null) {
      await store.put(message);
    } else {
      if (topic || photo.isEmpty) throw const FormatException('请选择一张图片');
      await store.putImage(message, photo);
    }
    return id;
  }

  Future<String> reply(Message note, String text, {Uint8List? photo}) async {
    if (!note.canEdit || note.remoteId.isEmpty) {
      throw const ApiFailure('请先同步会话');
    }
    final id = newId();
    if (photo != null) text = photoTitle;
    letterTitle(session.role, text);
    final outgoing = Message(
      id: id,
      role: session.role,
      text: text,
      time: DateTime.now().millisecondsSinceEpoch,
      kind: 'reply',
      topicId: note.remoteId,
      source: photo == null ? '云笔记' : '图片',
      status: 'queued',
    );
    if (photo == null) {
      await store.put(outgoing);
    } else {
      await store.putImage(outgoing, photo);
    }
    return id;
  }

  Future<({List<String> images, String digest})> _readContent(
    SchoolApi api,
    String fileId,
    Message? local,
  ) async {
    if (local == null || local.source != '图片' || local.status == 'synced') {
      return api.noteContent(fileId);
    }
    final resources = await api.noteResources(fileId);
    final result = SchoolApi.pageContent(resources);
    final body = resources.where((r) => '${r['resourceType']}' == '0');
    if (result.images.length != 1 || body.length != 1) {
      throw const ApiFailure('服务器图片正文与预览待核对');
    }
    final expected = md5
        .convert(await store.outgoingImage(local.id))
        .toString();
    if ('${body.single['md5']}'.toLowerCase() != expected) {
      throw const ApiFailure('服务器图片正文待核对');
    }
    final bytes = await api.client
        .readBytes(
          Uri.parse(result.images.single),
          headers: {'Cache-Control': 'no-cache'},
        )
        .timeout(const Duration(seconds: 30));
    if (md5.convert(bytes).toString() != expected) {
      throw const ApiFailure('服务器图片待核对');
    }
    return result;
  }

  static String digest(String value) =>
      sha256.convert(utf8.encode(value)).toString();
  static String remoteId(Message m) => m.remoteId.isNotEmpty
      ? m.remoteId
      : m.isTopic
      ? m.id
      : NativeNote.fileId(m.id);

  Future<SyncResult> run({
    bool checkColumns = false,
    String? priorityNote,
  }) async {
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
      final scope = await ensureRoleFolder(api, store, notes, checkpoint);
      notes = scope.notes;
      final folder = scope.id;
      final hidden = await store.hiddenMessages();
      final hiddenFolders = hidden
          .where((key) => key.startsWith('hide:topic:'))
          .map((key) => key.substring('hide:topic:'.length))
          .toSet();
      var tree = NoteTree(notes, folder, hiddenFolders: hiddenFolders);
      var warnings = tree.excluded, periodicBudget = 20;
      for (final receipt in await store.pendingPageEdits()) {
        final expected = receipt['index'] as Map<String, dynamic>;
        final id = expected['fileId'] as String, node = tree.nodes[id];
        if (node == null ||
            hidden.contains('hide:remote:$id') ||
            [
              'fileName',
              'parentId',
              'fileUrl',
            ].any((k) => node[k] != expected[k])) {
          await store.finishPageEdit(id);
          continue;
        }
        try {
          await NotePageEdit.confirm(
            api,
            store,
            folder,
            receipt,
            checkpoint,
            recovering: true,
          );
        } on LoginRequired {
          rethrow;
        } catch (_) {
          warnings++;
        }
      }
      final baseline = await store.setting('treeBaseline') != '1';
      final previous = await store.messages();
      // Defer routine checks of unchanged notes while a photo or reply is waiting.
      // Changed notes and outstanding upload confirmations are still checked.
      if (previous.any(
        (m) =>
            (m.isReply || m.source == '图片') &&
            m.status == 'queued' &&
            !Store.isHidden(m, hidden) &&
            !tree.nodes.containsKey(m.remoteId),
      )) {
        periodicBudget = 0;
      }
      final byRemote = {
        for (final m in previous.where(
          (m) => m.remoteId.isNotEmpty && !m.isUpdate,
        ))
          m.remoteId: m,
      };
      final localOwners = {for (final m in byRemote.values) m.id: m.remoteId};
      final now = DateTime.now().millisecondsSinceEpoch;
      // Oldest resource checks first so unchanged notes cannot starve one another.
      final nodes = tree.nodes.values.toList()
        ..sort(
          (a, b) => (byRemote['${a['fileId']}']?.resourceCheckedAt ?? 0)
              .compareTo(byRemote['${b['fileId']}']?.resourceCheckedAt ?? 0),
        );
      for (var n in nodes) {
        await checkpoint();
        final fileId = '${n['fileId']}', title = '${n['fileName'] ?? ''}';
        final topic = '${n['type']}' == '0';
        final pdf = '${n['type']}' == '5';
        final valid = parseLetter(title, fileId, topic: topic);
        var id = byRemote[fileId]?.id ?? valid?.legacyId ?? 'note:$fileId';
        // Distinct server objects may share a JS1 title. Never overwrite one
        // object's history or edits with another object's content.
        if (localOwners[id] != null && localOwners[id] != fileId) {
          id = 'note:$fileId';
        }
        localOwners[id] = fileId;
        final old = byRemote[fileId] ?? await store.get(id);
        if (hidden.contains('hide:id:$id') ||
            hidden.contains('hide:remote:$fileId')) {
          continue;
        }
        if (old?.status == 'conflict') continue;
        if (old != null &&
            (old.status == 'queued' || old.status == 'uncertain') &&
            (valid?.role != old.role ||
                valid?.body != old.text ||
                '${n['parentId']}' !=
                    (old.topicId.isEmpty ? folder : old.topicId) ||
                old.isTopic != topic ||
                old.isPdf != pdf)) {
          await store.put(old.withStatus('conflict'));
          continue;
        }
        var version = digest('$title|${n['version']}|${n['updateTime']}');
        var images = old?.images ?? <String>[];
        var content = topic ? digest(title) : old?.contentVersion ?? '';
        var bodyDigest = old?.bodyDigest ?? '';
        var checked = old?.resourceCheckedAt ?? 0;
        var resourceFailed = false;
        if (pdf) {
          images = [];
          final url = Uri.tryParse('${n['fileUrl'] ?? ''}');
          content = digest('$version|${url?.host}|${url?.path}');
          bodyDigest = '';
        }
        final needsPublication =
            !pdf &&
            !topic &&
            '${n['version']}' == '0' &&
            valid != null &&
            (valid.legacyId == fileId ||
                (old?.id == fileId &&
                    old?.role == valid.role &&
                    old?.text == valid.body));
        var publicationFailed = needsPublication;
        final changed =
            old == null || old.version != version || content.isEmpty;
        if (!topic &&
            !pdf &&
            (needsPublication ||
                (old?.source == '图片' && old?.status != 'synced') ||
                changed ||
                fileId == priorityNote ||
                periodicBudget > 0)) {
          if (!changed) periodicBudget--;
          try {
            final result = await _readContent(api, fileId, old);
            if (result.images.isEmpty) throw const ApiFailure('笔记页面尚未同步');
            images = result.images;
            content = digest('$title|${result.digest}');
            bodyDigest = result.digest;
            checked = now;
            if (needsPublication) {
              n = await api.publishNativeNote(n, checkpoint: checkpoint);
              version = digest('$title|${n['version']}|${n['updateTime']}');
              publicationFailed = false;
            }
          } on LoginRequired {
            rethrow;
          } catch (_) {
            warnings++;
            resourceFailed = true;
          }
        }
        // Title-only arrival is visible immediately; a delayed preview is not
        // another new message. A broken note cannot block other topic branches.
        final pending =
            publicationFailed ||
            (resourceFailed && old != null && old.status != 'synced');
        var newPages = 0;
        if (await store.ingest(
          Message(
            id: id,
            role: valid?.role ?? 'child',
            source: pdf
                ? 'PDF'
                : old?.isPdf == true
                ? '云笔记'
                : old?.source ?? '云笔记',
            text: valid?.body ?? title,
            time:
                DateTime.tryParse(
                  '${n['createTime']}',
                )?.millisecondsSinceEpoch ??
                now,
            kind: topic
                ? 'topic'
                : pdf
                ? 'pdf'
                : 'note',
            remoteId: fileId,
            topicId: '${n['parentId']}' == folder ? '' : '${n['parentId']}',
            version: resourceFailed ? old?.version ?? '' : version,
            contentVersion: content,
            bodyDigest: bodyDigest,
            resourceCheckedAt: checked,
            images: images,
            status: pending ? 'uncertain' : 'synced',
          ),
          baseline: baseline,
          pageNames: resourceFailed ? null : api.pageNames[fileId],
          onPages: (n) => newPages = n,
          readerRole: session.role,
        )) {
          incoming += newPages > 0 ? newPages : 1;
        }
      }
      await store.markUnavailable(tree.nodes.keys.toSet());
      await store.set('treeBaseline', '1');
      await store.set('baseline', '1');
      final topics = TopicView(await store.visibleMessages());
      final pending = topics.messages
          .where(
            (m) =>
                !m.isReply && (m.status == 'queued' || m.status == 'uncertain'),
          )
          .toList();
      while (pending.isNotEmpty) {
        var progressed = false;
        for (final m in List<Message>.of(pending)) {
          await checkpoint();
          // Never transfer an uncertain upload or a page edit to another object.
          final replacement = m.status == 'queued' && m.topicId.isNotEmpty
              ? topics.replacementFor(m.topicId)
              : null;
          final destination = replacement ?? m.topicId;
          final target = destination.isEmpty ? folder : destination;
          var fileId = remoteId(m);
          final targetBlocked = (await store.messages()).any(
            (p) =>
                p.isTopic &&
                remoteId(p) == target &&
                (p.deleted || p.status == 'conflict'),
          );
          if (m.role != session.role || targetBlocked) {
            await store.put(m.withStatus('conflict'));
            pending.remove(m);
            progressed = true;
            continue;
          }
          // A previously registered note with delayed resources is read again,
          // never re-uploaded just because its preview is temporarily missing.
          if (tree.nodes.containsKey(fileId)) {
            pending.remove(m);
            progressed = true;
            continue;
          }
          if (!tree.folders.contains(target)) {
            if (pending.any((p) => p.isTopic && remoteId(p) == target)) {
              continue;
            }
            await store.put(m.withStatus('conflict'));
            pending.remove(m);
            progressed = true;
            continue;
          }
          if (notes.any(
            (n) => '${n['fileId']}' == fileId || '${n['fileId']}' == m.id,
          )) {
            await store.put(m.withStatus('conflict'));
            pending.remove(m);
            progressed = true;
            continue;
          }
          // Upgrade only unregistered pending notes. A registered legacy note
          // is reconciled above, never silently copied or deleted.
          if (!m.isTopic && !RegExp(r'^[a-f0-9]{32}$').hasMatch(m.id)) {
            await store.put(m.withStatus('conflict'));
            pending.remove(m);
            progressed = true;
            continue;
          }
          if (!m.isTopic && fileId == NativeNote.legacyFileId(m.id)) {
            final allStates = await api.allNotes(includeRecycled: true);
            if (allStates.any(
              (n) => '${n['fileId']}' == fileId || '${n['fileId']}' == m.id,
            )) {
              await store.put(m.withStatus('conflict'));
              pending.remove(m);
              progressed = true;
              continue;
            }
            await checkpoint();
            fileId = NativeNote.fileId(m.id);
          }
          if (!m.isTopic && fileId != NativeNote.fileId(m.id)) {
            await store.put(m.withStatus('conflict'));
            pending.remove(m);
            progressed = true;
            continue;
          }
          await store.put(
            Message.fromRow({
              ...m.withStatus('uncertain').row(session.account),
              'topicId': destination,
              'remoteId': fileId,
            }),
          );
          Future<void> validateDestination() async {
            final latest = await api.allNotes(includeRecycled: true);
            verifyRoleFolder(latest, session, folder);
            if (!NoteTree(
                  latest,
                  folder,
                  hiddenFolders: hiddenFolders,
                ).folders.contains(target) ||
                latest.any((n) => n['fileId'] == fileId)) {
              throw const ApiFailure('目标目录或发送结果已变化，请重新同步');
            }
            await checkpoint();
          }

          if (m.isTopic) {
            await validateDestination();
            await api.addFolder(fileId, target, letterTitle(m.role, m.text));
          } else {
            await api.addNativeNote(
              m,
              target,
              validateDestination: validateDestination,
              pageImage: m.source == '图片'
                  ? await store.outgoingImage(m.id)
                  : null,
              checkpoint: checkpoint,
            );
          }
          notes = await api.allNotes();
          verifyRoleFolder(notes, session, folder);
          tree = NoteTree(notes, folder, hiddenFolders: hiddenFolders);
          var n = tree.nodes[fileId];
          if (n == null ||
              '${n['parentId']}' != target ||
              '${n['type']}' != (m.isTopic ? '0' : '12') ||
              n['fileName'] != letterTitle(m.role, m.text)) {
            throw const ApiFailure('发送结果待核对，暂未确认服务器保存');
          }
          final result = m.isTopic ? null : await _readContent(api, fileId, m);
          if (result != null && result.images.isEmpty) {
            throw const ApiFailure('笔记已登记，页面资源待核对');
          }
          if (!m.isTopic && (int.tryParse('${n['version']}') ?? 0) < 1) {
            n = await api.publishNativeNote(n, checkpoint: checkpoint);
          }
          final title = '${n['fileName']}';
          await store.ingest(
            Message(
              id: m.id,
              role: m.role,
              source: m.source,
              text: m.text,
              time: m.time,
              kind: m.kind,
              remoteId: fileId,
              topicId: destination,
              images: result?.images ?? [],
              resourceCheckedAt: now,
              bodyDigest: result?.digest ?? '',
              version: digest('$title|${n['version']}|${n['updateTime']}'),
              contentVersion: digest(
                m.isTopic ? title : '$title|${result!.digest}',
              ),
            ),
            baseline: true,
            pageNames: api.pageNames[fileId],
            readerRole: session.role,
          );
          pending.remove(m);
          progressed = true;
        }
        if (!progressed) {
          for (final m in pending) {
            await store.put(m.withStatus('conflict'));
          }
          break; // Locally corrupt/cyclic parent dependencies cannot loop forever.
        }
      }
      final blockedNotes = <String>{};
      for (final job in await store.queuedPages()) {
        final id = job['remoteId'] as String,
            revision = job['revision'] as String;
        if (blockedNotes.contains(id) ||
            await store.setting('edit-index:$id') != null) {
          continue;
        }
        await checkpoint();
        try {
          final note = await store.get(job['noteId'] as String);
          if (note == null ||
              !note.canEdit ||
              note.remoteId != id ||
              note.topicId != job['topic']) {
            throw const ApiFailure('云端笔记已移动或不可用，本机修改仍保留');
          }
          final edit = NotePageEdit.queued(
            note,
            job['baseUrl'] as String,
            job['baseMd5'] as String,
            revision,
            job['predecessor'] as String?,
          );
          await edit.upload(
            api,
            store,
            await store.pageBytes(store.db, revision),
            checkpoint,
          );
        } on LoginRequired {
          rethrow;
        } catch (e) {
          blockedNotes.add(id);
          warnings++;
          await store.db.update(
            'page_edits',
            {'error': e is ApiFailure ? e.message : '网络不可用，稍后重试'},
            where: 'account=? AND revision=?',
            whereArgs: [store.account, revision],
          );
        }
      }
      final outstanding = (await store.queuedPages())
          .map((e) => e['remoteId'])
          .toSet();
      final notesById = {
        for (final m in await store.visibleMessages())
          if (m.kind == 'note') m.remoteId: m,
      };
      for (final m in topics.messages.where(
        (m) => m.isReply && (m.status == 'queued' || m.status == 'uncertain'),
      )) {
        final note = notesById[m.topicId];
        if (note == null || note.deleted || m.role != session.role) {
          await store.put(m.withStatus('conflict'));
          continue;
        }
        if (!note.canEdit ||
            blockedNotes.contains(m.topicId) ||
            outstanding.contains(m.topicId) ||
            await store.setting('edit-index:${m.topicId}') != null) {
          continue;
        }
        await checkpoint();
        try {
          incoming += await appendReply(
            api,
            store,
            folder,
            (await store.get(note.id))!,
            m,
            checkpoint,
          );
        } on LoginRequired {
          rethrow;
        } catch (_) {
          blockedNotes.add(m.topicId);
          warnings++;
        }
      }
      await store.set('lastSync', DateTime.now().toIso8601String());
      await store.set(
        'notesStatus',
        warnings == 0 ? '云笔记已同步 · 每页一条消息' : '会话已同步 · $warnings 项待核对',
      );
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

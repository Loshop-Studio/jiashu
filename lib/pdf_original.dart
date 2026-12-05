import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'api.dart';
import 'data.dart';
import 'protocol.dart';
import 'topics.dart';
import 'role_folder.dart';

/// Reads only the direct original offered by the selected private type-5 record.
/// No PDF write or resource-list layout is assumed here.
Future<String> downloadPdfOriginal(
  SchoolApi api,
  Message note,
  String root,
  File destination, {
  required Set<String> hidden,
}) async {
  final records = await api.allNotes();
  verifyRoleFolder(records, api.session, root);
  final roots = records.where((n) => n['fileId'] == root).toList();
  if (root.isEmpty ||
      roots.length != 1 ||
      '${roots.single['type']}' != '0' ||
      !(roots.single['shared'] == false || roots.single['shared'] == 0)) {
    throw const ApiFailure('无法确认家书私有目录');
  }
  final tree = NoteTree(
    records,
    root,
    hiddenFolders: {
      for (final key in hidden)
        if (key.startsWith('hide:topic:')) key.substring('hide:topic:'.length),
    },
  );
  final n = tree.nodes[note.remoteId];
  if (!note.isPdf ||
      Store.isHidden(note, hidden) ||
      n == null ||
      '${n['type']}' != '5' ||
      n['parentId'] != (note.topicId.isEmpty ? root : note.topicId)) {
    throw const ApiFailure('这份 PDF 已移走或不可用，请重新同步');
  }
  final uri = Uri.tryParse('${n['fileUrl'] ?? ''}');
  if (uri == null ||
      !['http', 'https'].contains(uri.scheme) ||
      uri.userInfo.isNotEmpty ||
      uri.hasFragment ||
      (uri.hasPort && uri.port != (uri.scheme == 'https' ? 443 : 80)) ||
      uri.path.isEmpty ||
      uri.path.endsWith('/') ||
      !RegExp(
        r'^ezy-[a-z0-9-]+\.oss-cn-[a-z0-9-]+\.aliyuncs\.com$',
      ).hasMatch(uri.host)) {
    throw const ApiFailure('云端 PDF 记录未提供可读取的原件地址');
  }
  final request = http.Request('GET', uri.replace(scheme: 'https', port: 443))
    ..followRedirects = false;
  final response = await api.client
      .send(request)
      .timeout(const Duration(seconds: 25));
  if (response.statusCode != 200) {
    throw ApiFailure('无法下载 PDF 原件（HTTP ${response.statusCode}）');
  }
  final file = await destination.open(mode: FileMode.writeOnly);
  try {
    await for (final chunk in response.stream.timeout(
      const Duration(seconds: 25),
    )) {
      await file.writeFrom(chunk);
    }
  } finally {
    await file.close();
  }
  final input = await destination.open();
  try {
    final header = await input.read(5);
    if (String.fromCharCodes(header) != '%PDF-') {
      throw const ApiFailure('云端地址返回的内容不是 PDF 原件');
    }
  } finally {
    await input.close();
  }
  return (await sha256.bind(destination.openRead()).first).toString();
}

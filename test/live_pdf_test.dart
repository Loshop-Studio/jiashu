import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jiashu/api.dart';
import 'package:jiashu/data.dart';
import 'package:jiashu/pdf_original.dart';

void main() {
  final raw = Platform.environment['JIASHU_LIVE_SESSION'];
  final id = Platform.environment['JIASHU_PDF_TEST_ID'];
  test(
    'Read-only school PDF original matches the two-page fixture',
    () async {
      final state = jsonDecode(raw!);
      final api = SchoolApi(
        Session(
          school: 'test',
          username: 'pdf-test',
          role: 'dad',
          base: state['baseUri'],
          token: state['accessToken'],
          client: '${state['clientCode'] ?? ''}',
          userId: '${state['context']['platformUserId']}',
        ),
      );
      final dir = await Directory.systemTemp.createTemp('jiashu-pdf-test-');
      try {
        final rows = await api.allNotes();
        final family =
            rows.singleWhere(
                  (n) =>
                      n['fileName'] == '家书' &&
                      n['parentId'] == '0' &&
                      '${n['type']}' == '0' &&
                      (n['shared'] == false || n['shared'] == 0),
                )['fileId']
                as String;
        final root =
            rows.singleWhere(
                  (n) =>
                      n['parentId'] == family &&
                      n['fileName'] == api.session.roleName &&
                      '${n['type']}' == '0',
                )['fileId']
                as String;
        final n = rows.singleWhere(
          (r) => r['fileId'] == id && '${r['type']}' == '5',
        );
        final pdf = Message(
          id: 'pdf:$id',
          remoteId: id!,
          kind: 'pdf',
          text: '测试原件',
          role: 'child',
          time: 0,
          topicId: n['parentId'] == root ? '' : n['parentId'],
        );
        final hash = await downloadPdfOriginal(
          api,
          pdf,
          root,
          File('${dir.path}/original.pdf'),
          hidden: {},
        );
        expect(
          hash,
          (await sha256
                  .bind(
                    File('test/fixtures/jiashu-original-check.pdf').openRead(),
                  )
                  .first)
              .toString(),
        );
      } finally {
        api.close();
        await dir.delete(recursive: true);
      }
    },
    skip: raw == null || id == null
        ? 'Requires a test session and a known PDF fixture record'
        : false,
  );
}

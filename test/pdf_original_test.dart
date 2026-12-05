import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:jiashu/api.dart';
import 'package:jiashu/data.dart';
import 'package:jiashu/pdf_original.dart';
import 'package:jiashu/pdf_reader.dart';
import 'package:jiashu/protocol.dart';
import 'package:sqflite/sqflite.dart';

class _PdfStore extends Fake implements Store {
  @override
  Future<String?> setting(String key) async => key == 'folder' ? 'root' : null;
  @override
  Future<Set<String>> hiddenMessages([DatabaseExecutor? executor]) async => {};
}

void main() {
  final session = Session(
    school: 'demo',
    username: 'demo',
    role: 'dad',
    base: 'https://test.zykj.org',
    token: 'fixture',
    client: 'demo',
    userId: '123',
  );
  final pdf = Message(
    id: 'pdf',
    remoteId: 'p',
    topicId: 'topic',
    text: '练习',
    kind: 'pdf',
    role: 'child',
    time: 1,
  );
  final sample = File(
    'test/fixtures/jiashu-original-check.pdf',
  ).readAsBytesSync();
  const host = 'ezy-test.oss-cn-hangzhou.aliyuncs.com';
  Map<String, dynamic> row(String id, String parent, int type) => {
    'fileId': id,
    'parentId': parent,
    'type': type,
    'shared': false,
  };
  late Directory temp;
  late Map<String, dynamic> record;
  late List<int> body;
  late int downloads;
  late int status;
  late SchoolApi api;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('pdf-test-');
    body = sample;
    status = 200;
    downloads = 0;
    record = row('p', 'topic', 5)
      ..['fileUrl'] = 'http://$host/document?key=fixture';
    api = SchoolApi(
      session,
      client: MockClient((r) async {
        expect(r.method, 'GET');
        if (r.url.host == 'test.zykj.org') {
          expect(r.url.path, '/CloudNotes/api/Notes/GetAll');
          return http.Response(
            jsonEncode({
              'code': 0,
              'data': NotesCodec().encode(
                jsonEncode({
                  'userId': '123',
                  'noteList': [
                    row('family', '0', 0)..['fileName'] = '家书',
                    row('root', 'family', 0)..['fileName'] = '爸爸',
                    row('topic', 'root', 0),
                    record,
                  ],
                }),
              ),
            }),
            200,
          );
        }
        downloads++;
        expect(r.url.toString(), 'https://$host/document?key=fixture');
        expect(r.headers.containsKey('Authorization'), false);
        expect(r.followRedirects, false);
        return http.Response.bytes(body, status);
      }),
    );
  });
  tearDown(() async {
    api.close();
    await temp.delete(recursive: true);
  });
  File target() => File('${temp.path}/test.pdf');
  testWidgets(
    'PDF opens, turns pages, compares and exports the same downloaded bytes',
    (tester) async {
      FlutterSecureStorage.setMockInitialValues({
        'session': jsonEncode(session.toJson()),
      });
      const channel = MethodChannel('cn.jiashu/pdf');
      final preview = File('test/fixtures/native-page.png').readAsBytesSync();
      int reads = 0;
      var selectedHash = sha256.convert(sample).toString();
      File? exported;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        switch (call.method) {
          case 'cacheDir':
            return temp.path;
          case 'render':
            expect(File(call.arguments['path']).readAsBytesSync(), sample);
            return {'pages': 2, 'png': preview};
          case 'pickDigest':
            return selectedHash;
          case 'saveOriginal':
            expect(call.arguments['name'], '练习.pdf');
            exported = File(call.arguments['path']);
            return true;
        }
        throw StateError(call.method);
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );
      await http.runWithClient(() async {
        await tester.pumpWidget(
          MaterialApp(
            home: PdfReader(
              note: pdf,
              store: _PdfStore(),
              session: session,
              onRead: () async {
                reads++;
              },
            ),
          ),
        );
      }, () => api.client);
      for (var i = 0; i < 100 && find.text('1/2').evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      expect(find.text('1/2'), findsOneWidget);
      await tester.tap(find.byTooltip('下一页'));
      await tester.pumpAndSettle();
      expect(find.text('2/2'), findsOneWidget);
      expect(reads, 1);
      await tester.tap(find.text('与本机 PDF 核对'));
      await tester.pumpAndSettle();
      expect(find.textContaining('完全一致'), findsOneWidget);
      selectedHash = 'different';
      await tester.tap(find.text('与本机 PDF 核对'));
      await tester.pumpAndSettle();
      expect(find.textContaining('内容不同'), findsOneWidget);
      await tester.tap(find.byTooltip('保存 PDF 原件'));
      await tester.pumpAndSettle();
      expect(exported!.readAsBytesSync(), sample);
      expect(downloads, 1);
      await tester.pumpWidget(const SizedBox());
      for (var i = 0; i < 100 && exported!.existsSync(); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      expect(exported!.existsSync(), false);
    },
  );
  Future<String> read({Set<String> hidden = const {}}) =>
      downloadPdfOriginal(api, pdf, 'root', target(), hidden: hidden);

  test(
    'Original PDF bytes are preserved, including changes after the first page',
    () async {
      expect(await read(), sha256.convert(sample).toString());
      expect(await target().readAsBytes(), sample);
      body = [...sample, 10];
      expect(await read(), isNot(sha256.convert(sample).toString()));
    },
  );
  test(
    'Invalid, shared, moved, hidden and redirected records cannot verify a PDF',
    () async {
      for (final field in [
        {'shared': true},
        {'parentId': 'root'},
        {'type': 12},
        {'fileUrl': 'https://elsewhere.test/p.pdf'},
        {'fileUrl': 'file:///secret.pdf'},
      ]) {
        final copy = Map<String, dynamic>.from(record);
        record.addAll(field);
        await expectLater(read(), throwsA(isA<ApiFailure>()));
        record = copy;
      }
      await expectLater(
        read(hidden: {'hide:topic:topic'}),
        throwsA(isA<ApiFailure>()),
      );
      expect(downloads, 0);
      status = 302;
      await expectLater(read(), throwsA(isA<ApiFailure>()));
      status = 200;
      body = utf8.encode('<html>sign in</html>');
      await expectLater(read(), throwsA(isA<ApiFailure>()));
    },
  );
}

import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:jiashu/alerts.dart';
import 'package:jiashu/data.dart';
import 'package:jiashu/main.dart';
import 'package:jiashu/native_note.dart';
import 'package:jiashu/sync.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'Android vault, chat rendering, notification and service lifecycle',
    (tester) async {
      final s = Session(
        school: 'runtime-fixture',
        username: '测试账号',
        role: 'dad',
        base: 'http://127.0.0.1:1',
        token: 'not-a-real-token',
        client: 'fixture',
        userId: '0',
      );
      await Alerts.init();
      await configureBackground();
      await Vault.save(
        s,
        password: 'runtime-fixture-password',
        allowHttp: true,
      );
      expect((await Vault.read())!.account, s.account);
      expect((await Vault.readLogin())!.password, 'runtime-fixture-password');
      expect((await Vault.readLogin())!.allowHttp, true);
      final prefFiles = Directory('/data/user/0/cn.jiashu.jiashu/shared_prefs')
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.xml'))
          .toList();
      expect(prefFiles, isNotEmpty);
      for (final file in prefFiles) {
        expect(
          (await file.readAsString()).contains('runtime-fixture-password'),
          false,
          reason:
              'Password must not appear as plaintext in Android preferences',
        );
      }
      final updated = Session.fromJson(
        s.toJson()..['token'] = 'updated-fixture-token',
      );
      expect(await Vault.replaceSession(s.loginId, updated), true);
      expect((await Vault.read())!.token, 'updated-fixture-token');
      expect((await Vault.readLogin())!.password, 'runtime-fixture-password');
      final store = await Store.open(s.account);
      await store.put(
        Message(
          id: 'fixture-child',
          role: 'child',
          text: '爸爸，今天的练习做完啦！',
          time: DateTime.now().millisecondsSinceEpoch - 60000,
          unread: true,
        ),
      );
      // Render Chinese using actual Android fonts, not the host test font.
      final nativeImage = await NativeNote.render(
        Message(
          id: '0123456789abcdef0123456789abcdef',
          role: 'dad',
          text: '家书测试123。爸爸想你了，记得吃好睡好。🌷',
          time: DateTime.now().millisecondsSinceEpoch,
        ),
      );
      expect(nativeImage.length, greaterThan(1000));
      await File(
        '/data/user/0/cn.jiashu.jiashu/cache/native-runtime.png',
      ).writeAsBytes(nativeImage);
      await store.put(
        Message(
          id: 'fixture-dad',
          role: 'dad',
          text: '辛苦啦，记得休息，晚上聊。',
          time: DateTime.now().millisecondsSinceEpoch,
        ),
      );
      await tester.pumpWidget(JiashuApp(initial: s));
      await tester.pump(const Duration(seconds: 3));
      expect(find.text('爸爸，今天的练习做完啦！'), findsOneWidget);
      expect(find.text('辛苦啦，记得休息，晚上聊。'), findsOneWidget);
      expect(find.text('1 条未读家书'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await binding.convertFlutterSurfaceToImage();
      await tester.pump();
      final screenshot = await binding.takeScreenshot('chat-runtime');
      await File(
        '/data/user/0/cn.jiashu.jiashu/cache/chat-runtime.png',
      ).writeAsBytes(screenshot);
      await Alerts.permission();
      await Alerts.incoming(1);
      final active = await Alerts.plugin.getActiveNotifications();
      expect(active.any((n) => n.id == 100), true);
      await Alerts.authentication(
        s,
        store,
        const SyncResult(0, '请重新登录', requiresLogin: true),
      );
      expect(
        (await Alerts.plugin.getActiveNotifications()).any((n) => n.id == 101),
        true,
      );
      await store.set('background', '1');
      await FlutterBackgroundService().startService();
      await tester.pump(const Duration(seconds: 4));
      expect(await FlutterBackgroundService().isRunning(), true);
      await store.set('background', '0');
      FlutterBackgroundService().invoke('stop');
      await tester.pump(const Duration(seconds: 3));
      expect(await FlutterBackgroundService().isRunning(), false);
      await Alerts.plugin.cancel(100);
      await Alerts.plugin.cancel(101);
      // Race refresh against logout on the actual Android storage plugins.
      await Future.wait([
        Vault.replaceSession(s.loginId, updated),
        Vault.clear(),
      ]);
      expect(await Vault.read(), null);
      expect(await Vault.readLogin(), null);
      expect(await Vault.replaceSession(s.loginId, updated), false);
      await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    },
  );
}

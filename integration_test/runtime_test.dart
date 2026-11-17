import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:jiashu/alerts.dart';
import 'package:jiashu/data.dart';
import 'package:jiashu/main.dart';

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
      await Vault.save(s);
      expect((await Vault.read())!.account, s.account);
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
      final screenshot=await binding.takeScreenshot('chat-runtime');
      await File('/data/user/0/cn.jiashu.jiashu/cache/chat-runtime.png').writeAsBytes(screenshot);
      await Alerts.permission();
      await Alerts.incoming(1);
      final active = await Alerts.plugin.getActiveNotifications();
      expect(active.any((n) => n.id == 100), true);
      await store.set('background', '1');
      await FlutterBackgroundService().startService();
      await tester.pump(const Duration(seconds: 4));
      expect(await FlutterBackgroundService().isRunning(), true);
      await store.set('background', '0');
      FlutterBackgroundService().invoke('stop');
      await tester.pump(const Duration(seconds: 3));
      expect(await FlutterBackgroundService().isRunning(), false);
      await Alerts.plugin.cancel(100);
      await Vault.clear();
      expect(await Vault.read(), null);
      await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    },
  );
}

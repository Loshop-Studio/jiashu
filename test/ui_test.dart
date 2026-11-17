import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jiashu/main.dart';

void main() {
  testWidgets(
    'Login exposes parent identity, school, account and transport choice',
    (tester) async {
      await tester.pumpWidget(const JiashuApp());
      expect(find.text('爸爸'), findsOneWidget);
      expect(find.text('妈妈'), findsOneWidget);
      expect(find.text('学生密码'), findsOneWidget);
      expect(find.byType(TextField), findsNWidgets(3));
      await tester.tap(find.text('妈妈'));
      await tester.pump();
      final segment = tester.widget<SegmentedButton<String>>(
        find.byType(SegmentedButton<String>),
      );
      expect(segment.selected, {'mom'});
      expect(tester.takeException(), isNull);
    },
  );
}

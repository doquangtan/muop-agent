import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/features/sessions/presentation/conversation_title_dialog.dart';

void main() {
  testWidgets('Đổi tiêu đề, khóa khi lưu và thử lại khi lỗi', (tester) async {
    final pending = Completer<String?>();
    final calls = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showDialog<void>(
              context: context,
              builder: (_) => ConversationTitleDialog(
                title: 'Cũ',
                onSave: (value) async {
                  calls.add(value);
                  if (calls.length == 1) return pending.future;
                  return null;
                },
              ),
            ),
            child: const Text('Mở'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Mở'));
    await tester.pumpAndSettle();
    expect(find.text('Cũ'), findsOneWidget);
    final save = find.byType(FilledButton);
    expect(tester.widget<FilledButton>(save).onPressed, isNull);
    await tester.enterText(find.byType(TextField), '   ');
    await tester.pump();
    expect(tester.widget<FilledButton>(save).onPressed, isNull);
    await tester.enterText(find.byType(TextField), '  Mới  ');
    await tester.pump();
    await tester.tap(save);
    await tester.pump();
    expect(find.text('Đang lưu…'), findsOneWidget);
    expect(tester.widget<FilledButton>(save).onPressed, isNull);
    pending.complete('Lỗi kết nối');
    await tester.pumpAndSettle();
    expect(find.text('Lỗi kết nối'), findsOneWidget);
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(calls, ['Mới', 'Mới']);
    expect(find.byType(ConversationTitleDialog), findsNothing);
  });
}

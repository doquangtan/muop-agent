import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/explore/presentation/editor/code_editor_controller.dart';
import 'package:muop_agent/features/explore/presentation/editor/code_editor_pane.dart';
import 'package:muop_agent/features/explore/presentation/editor/code_language.dart';
import 'package:re_editor/re_editor.dart';

Widget _wrapEditor({
  required CodeEditorController controller,
  String filePath = 'lib/main.dart',
  bool readOnly = false,
  VoidCallback? onSave,
  ValueChanged<bool>? onDirtyChanged,
  Brightness brightness = Brightness.dark,
  bool highContrast = false,
}) {
  return MaterialApp(
    theme: buildAppTheme(seedColor: kDefaultThemeSeed, brightness: brightness),
    home: MediaQuery(
      data: MediaQueryData(highContrast: highContrast),
      child: Scaffold(
        body: SizedBox(
          width: 900,
          height: 600,
          child: CodeEditorPane(
            controller: controller,
            filePath: filePath,
            readOnly: readOnly,
            onSave: onSave,
            onDirtyChanged: onDirtyChanged,
          ),
        ),
      ),
    ),
  );
}

void main() {
  group('detectCodeLanguage', () {
    test('nhận diện đủ các đuôi file bắt buộc và mặc định văn bản thường', () {
      final expected = <String, String>{
        'lib/app.dart': 'dart',
        'cmd/main.go': 'go',
        'src/lib.rs': 'rust',
        'web/index.js': 'javascript',
        'web/app.ts': 'typescript',
        'web/App.tsx': 'tsx',
        'config/settings.json': 'json',
        'pubspec.yaml': 'yaml',
        'Cargo.toml': 'toml',
        'README.md': 'markdown',
        'index.html': 'html',
        'styles.css': 'css',
        'script.py': 'python',
        'deploy.sh': 'bash',
        'schema.sql': 'sql',
        'AndroidManifest.xml': 'xml',
        'MainActivity.kt': 'kotlin',
        'AppDelegate.swift': 'swift',
        'Main.java': 'java',
        'native.c': 'c',
        'engine.cpp': 'cpp',
        'notes.unknownext': 'plaintext',
        'LICENSE': 'plaintext',
      };

      for (final entry in expected.entries) {
        final spec = detectCodeLanguage(entry.key);
        expect(
          spec.id,
          entry.value,
          reason: 'File ${entry.key} phải khớp ngôn ngữ ${entry.value}',
        );
      }
      expect(detectCodeLanguage('notes.txt').displayName, 'Văn bản thường');
      expect(detectCodeLanguage('notes.txt').hasSyntaxHighlight, isFalse);
    });
  });

  group('CodeEditorController (logic & line endings)', () {
    test('giữ nguyên \\r\\n và không tự thêm hay bỏ dòng cuối khi xuất textForSave', () {
      final controller = CodeEditorController();
      addTearDown(controller.dispose);

      // CRLF không có dòng trống cuối.
      controller.setBaseline('line1\r\nline2\r\nline3');
      expect(controller.lineEnding, '\r\n');
      expect(controller.lineEndingLabel, 'CRLF');
      expect(controller.isDirty, isFalse);
      expect(controller.text, 'line1\nline2\nline3');
      expect(controller.textForSave, 'line1\r\nline2\r\nline3');

      // Chỉnh sửa vẫn giữ CRLF.
      controller.rawLineController.replaceSelection('X');
      expect(controller.isDirty, isTrue);
      expect(controller.textForSave, 'Xline1\r\nline2\r\nline3');

      // CRLF có dòng trống cuối.
      controller.setBaseline('a\r\nb\r\n');
      expect(controller.lineEnding, '\r\n');
      expect(controller.textForSave, 'a\r\nb\r\n');
      expect(controller.isDirty, isFalse);

      // LF không có dòng cuối.
      controller.setBaseline('alpha\nbeta');
      expect(controller.lineEnding, '\n');
      expect(controller.lineEndingLabel, 'LF');
      expect(controller.textForSave, 'alpha\nbeta');
    });

    test(
      'dirty so với mốc sau markSaved (kể cả khi sửa tiếp trong lúc lưu)',
      () {
        final controller = CodeEditorController();
        addTearDown(controller.dispose);

        controller.setBaseline('v0');
        expect(controller.isDirty, isFalse);

        controller.text = 'v1';
        expect(controller.isDirty, isTrue);

        // Giả lập người dùng gõ tiếp thành v2 trong lúc bản v1 đang được lưu.
        controller.text = 'v2';
        controller.markSaved('v1');
        expect(controller.isDirty, isTrue);

        // Lưu xong bản v2 -> sạch.
        controller.markSaved('v2');
        expect(controller.isDirty, isFalse);

        // Quay lại v1 -> bẩn lại vì khác mốc v2.
        controller.undo();
        expect(controller.text, 'v1');
        expect(controller.isDirty, isTrue);
      },
    );

    test('goToLine di chuyển con trỏ đúng dòng và kẹp biên', () {
      final controller = CodeEditorController(
        initialText: 'line1\nline2\nline3\nline4',
      );
      addTearDown(controller.dispose);

      expect(controller.cursorLine, 1);
      expect(controller.cursorColumn, 1);

      controller.goToLine(3);
      expect(controller.cursorLine, 3);
      expect(controller.cursorColumn, 1);

      controller.goToLine(999);
      expect(controller.cursorLine, 4);

      controller.goToLine(0);
      expect(controller.cursorLine, 1);
    });

    test(
      'xử lý tệp lớn ~2 MB (~50k dòng) bật cờ isLargeFile và so dirty nhanh',
      () {
        final controller = CodeEditorController();
        addTearDown(controller.dispose);

        final line = 'final value = 1234567890; // sample line ok\n';
        final largeText = List.filled(50000, line).join();
        expect(largeText.length, greaterThan(2 * 1024 * 1024));

        controller.setBaseline(largeText);
        expect(controller.isLargeFile, isTrue);
        expect(controller.isDirty, isFalse);
        expect(controller.lineCount, 50001);

        final sw = Stopwatch()..start();
        controller.rawLineController.replaceSelection('A');
        sw.stop();
        expect(controller.isDirty, isTrue);
        expect(sw.elapsedMilliseconds, lessThan(500));

        controller.undo();
        expect(controller.isDirty, isFalse);
      },
    );
  });

  group('CodeEditorPane widget', () {
    testWidgets('gõ tạo isDirty, gọi onDirtyChanged và undo đưa về sạch', (
      tester,
    ) async {
      final controller = CodeEditorController();
      addTearDown(controller.dispose);
      controller.setBaseline('void main() {}');

      final dirtyEvents = <bool>[];
      await tester.pumpWidget(
        _wrapEditor(
          controller: controller,
          filePath: 'lib/main.dart',
          onDirtyChanged: dirtyEvents.add,
        ),
      );
      await tester.pump();

      expect(controller.isDirty, isFalse);
      expect(dirtyEvents, isEmpty);

      // Tap vào vùng soạn thảo, đưa con trỏ về đầu dòng rồi chèn ký tự.
      await tester.tap(find.byType(CodeEditor));
      await tester.pump(const Duration(milliseconds: 200));
      controller.goToLine(1);
      controller.rawLineController.replaceSelection('// ');
      await tester.pump();

      expect(controller.text, '// void main() {}');
      expect(controller.isDirty, isTrue);
      expect(controller.canUndo, isTrue);
      expect(dirtyEvents, [true]);

      // Undo đưa về mốc sạch và báo onDirtyChanged(false).
      controller.undo();
      await tester.pump();

      expect(controller.text, 'void main() {}');
      expect(controller.isDirty, isFalse);
      expect(controller.canRedo, isTrue);
      expect(dirtyEvents, [true, false]);

      // Redo khôi phục lại trạng thái bẩn.
      controller.redo();
      await tester.pump(const Duration(milliseconds: 200));
      expect(controller.isDirty, isTrue);
      expect(dirtyEvents, [true, false, true]);
    });

    testWidgets('Ctrl+S gọi onSave đúng một lần', (tester) async {
      final controller = CodeEditorController(initialText: 'int x = 1;');
      addTearDown(controller.dispose);

      var saveCalls = 0;
      await tester.pumpWidget(
        _wrapEditor(
          controller: controller,
          filePath: 'lib/a.dart',
          onSave: () => saveCalls++,
        ),
      );
      await tester.pump();

      await tester.tap(find.byType(CodeEditor));
      await tester.pump(const Duration(milliseconds: 200));

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump(const Duration(milliseconds: 200));

      expect(saveCalls, 1);
    });

    testWidgets(
      'tìm kiếm hiển thị đếm khớp và điều hướng Enter / Shift+Enter',
      (tester) async {
        final controller = CodeEditorController(
          initialText: 'foo one\nfoo two\nbar foo three',
        );
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          _wrapEditor(controller: controller, filePath: 'notes.txt'),
        );
        await tester.pump();

        controller.showFind();
        await tester.pump();

        final findField = find.byKey(const Key('code_editor_find_input'));
        expect(findField, findsOneWidget);

        await tester.runAsync(() async {
          controller.findController.findInputController.text = 'foo';
          // Chờ isolate tìm kiếm trả kết quả.
          final deadline = DateTime.now().add(const Duration(seconds: 3));
          while (controller.findController.value?.result == null &&
              DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
        });
        await tester.pump();

        final countFinder = find.byKey(const Key('code_editor_find_count'));
        expect(countFinder, findsOneWidget);
        final initialLabel = tester.widget<Text>(countFinder).data;
        expect(initialLabel, isNotNull);
        expect(initialLabel!.endsWith('/3'), isTrue);

        // Chuyển khớp tiếp theo và lùi lại.
        controller.findController.nextMatch();
        await tester.pump();
        final nextLabel = tester.widget<Text>(countFinder).data;
        expect(nextLabel, isNot(initialLabel));
        expect(nextLabel!.endsWith('/3'), isTrue);

        controller.findController.previousMatch();
        await tester.pump();
        expect(tester.widget<Text>(countFinder).data, initialLabel);
      },
    );

    testWidgets('chế độ chỉ đọc (readOnly) chặn gõ và hiện nhãn Chỉ đọc', (
      tester,
    ) async {
      final controller = CodeEditorController(initialText: 'const a = 1;');
      addTearDown(controller.dispose);

      var saveCalls = 0;
      await tester.pumpWidget(
        _wrapEditor(
          controller: controller,
          filePath: 'lib/ro.dart',
          readOnly: true,
          onSave: () => saveCalls++,
        ),
      );
      await tester.pump();

      expect(find.text('Chỉ đọc'), findsOneWidget);

      await tester.tap(find.byType(CodeEditor));
      await tester.pump(const Duration(milliseconds: 200));

      // Thử gửi phím xóa, enter, tab, comment và Ctrl+S trong chế độ chỉ đọc.
      await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.slash);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump(const Duration(milliseconds: 200));

      expect(controller.text, 'const a = 1;');
      expect(controller.isDirty, isFalse);
      expect(saveCalls, 0);

      // Mở tìm kiếm trong readOnly không hiện ô thay thế.
      controller.showFind(replace: true);
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byKey(const Key('code_editor_find_input')), findsOneWidget);
      expect(find.byKey(const Key('code_editor_replace_input')), findsNothing);
    });

    testWidgets('Ctrl+G mở thanh tới dòng và điều hướng đúng dòng', (
      tester,
    ) async {
      final controller = CodeEditorController(
        initialText: 'l1\nl2\nl3\nl4\nl5',
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        _wrapEditor(controller: controller, filePath: 'lib/a.dart'),
      );
      await tester.pump();

      await tester.tap(find.byType(CodeEditor));
      await tester.pump();

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyG);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();

      final gotoInput = find.byKey(const Key('code_editor_goto_line_input'));
      expect(gotoInput, findsOneWidget);

      await tester.enterText(gotoInput, '4');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();

      expect(controller.cursorLine, 4);
      expect(
        find.byKey(const Key('code_editor_goto_line_input')),
        findsNothing,
      );
    });

    testWidgets('Ctrl+/ bật tắt chú thích dòng cho Dart và HTML', (
      tester,
    ) async {
      final dartController = CodeEditorController(initialText: 'final x = 1;');
      addTearDown(dartController.dispose);

      await tester.pumpWidget(
        _wrapEditor(controller: dartController, filePath: 'lib/a.dart'),
      );
      await tester.pump();
      await tester.tap(find.byType(CodeEditor));
      await tester.pump(const Duration(milliseconds: 200));

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.slash);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump(const Duration(milliseconds: 200));
      expect(dartController.text, '// final x = 1;');

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.slash);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump(const Duration(milliseconds: 200));
      expect(dartController.text, 'final x = 1;');

      final htmlController = CodeEditorController(initialText: '<div>Hi</div>');
      addTearDown(htmlController.dispose);

      await tester.pumpWidget(
        _wrapEditor(controller: htmlController, filePath: 'index.html'),
      );
      await tester.pump();
      await tester.tap(find.byType(CodeEditor));
      await tester.pump(const Duration(milliseconds: 200));

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.slash);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump(const Duration(milliseconds: 200));
      expect(htmlController.text, '<!-- <div>Hi</div> -->');
    });

    testWidgets(
      'phím tắt desktop Linux: Ctrl+S, Ctrl+H, Ctrl+/, Tab/Shift+Tab, zoom chữ',
      (tester) async {
        final controller = CodeEditorController(initialText: 'final a = 1;');
        addTearDown(controller.dispose);

        var saveCount = 0;
        await tester.pumpWidget(
          _wrapEditor(
            controller: controller,
            filePath: 'lib/desktop.dart',
            onSave: () => saveCount++,
          ),
        );
        await tester.pump();
        await tester.tap(find.byType(CodeEditor));
        await tester.pump(const Duration(milliseconds: 200));
        controller.goToLine(1);

        // Tab / Shift+Tab thụt lề.
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        expect(controller.text, '  final a = 1;');

        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.pump();
        expect(controller.text, 'final a = 1;');

        // Phóng to / thu nhỏ cỡ chữ.
        final baseSize = controller.fontSize;
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.equal);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        expect(controller.fontSize, baseSize + 1.0);

        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.minus);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        expect(controller.fontSize, baseSize);

        // Ctrl+H mở thay thế.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyH);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        expect(
          find.byKey(const Key('code_editor_replace_input')),
          findsOneWidget,
        );

        // Ctrl+S gọi onSave đúng 1 lần (kể cả khi đang mở thanh tìm kiếm).
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump(const Duration(milliseconds: 200));
        expect(saveCount, 1);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.linux),
    );

    testWidgets('hỗ trợ Light, Dark và highContrast không lỗi', (tester) async {
      final controller = CodeEditorController(initialText: 'void f() {}');
      addTearDown(controller.dispose);

      for (final brightness in [Brightness.light, Brightness.dark]) {
        for (final hc in [false, true]) {
          await tester.pumpWidget(
            _wrapEditor(
              controller: controller,
              filePath: 'lib/f.dart',
              brightness: brightness,
              highContrast: hc,
            ),
          );
          await tester.pump();
          expect(find.byType(CodeEditorPane), findsOneWidget);
        }
      }
    });
  });
}

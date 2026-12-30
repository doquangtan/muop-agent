import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/presentation/chat_image_thumbs.dart';

/// PNG 1x1 hợp lệ, không cần mạng.
final Uint8List _png = Uint8List.fromList(const [
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, //
  0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52, //
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, //
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, //
  0x89, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x44, 0x41, //
  0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00, //
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, //
  0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, //
  0x42, 0x60, 0x82, //
]);

List<ChatImageAttachment> _images(int count) => List.generate(
  count,
  (i) => ChatImageAttachment(
    name: 'anh-${i + 1}.png',
    mimeType: 'image/png',
    bytes: _png,
  ),
);

Future<void> _pumpThumbs(
  WidgetTester tester, {
  required double width,
  required int count,
  bool disableAnimations = false,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(
        seedColor: const Color(0xFF4C8DFF),
        brightness: Brightness.dark,
      ),
      builder: disableAnimations
          ? (ctx, child) => MediaQuery(
              data: MediaQuery.of(ctx).copyWith(disableAnimations: true),
              child: child!,
            )
          : null,
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: width,
            child: ChatImageThumbs.outgoing(images: _images(count)),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Finder get _badge => find.byKey(const Key('chat-image-overflow-badge'));

String _counterText(WidgetTester tester) =>
    tester.widget<Text>(find.byKey(const Key('gallery-counter'))).data!;

bool _navEnabled(WidgetTester tester, String key) =>
    tester.widget<IconButton>(find.byKey(Key(key))).onPressed != null;

void main() {
  group('ảnh hiển thị 1 hàng với +N', () {
    testWidgets('6 ảnh trong khung 260: chỉ 2 ô cùng hàng, ô cuối có +4', (
      tester,
    ) async {
      await _pumpThumbs(tester, width: 260, count: 6);

      expect(find.byKey(const Key('chat-image-row')), findsOneWidget);
      expect(find.byKey(const Key('chat-image-thumb-0')), findsOneWidget);
      expect(find.byKey(const Key('chat-image-thumb-1')), findsOneWidget);
      expect(find.byKey(const Key('chat-image-thumb-2')), findsNothing);

      final y0 = tester
          .getTopLeft(find.byKey(const Key('chat-image-thumb-0')))
          .dy;
      final y1 = tester
          .getTopLeft(find.byKey(const Key('chat-image-thumb-1')))
          .dy;
      expect(y1, y0, reason: 'hai ô phải nằm trên cùng một hàng');

      expect(_badge, findsOneWidget);
      expect(tester.widget<Text>(_badge).data, '+4');
      expect(
        find.descendant(
          of: find.byKey(const Key('chat-image-thumb-1')),
          matching: _badge,
        ),
        findsOneWidget,
        reason: 'lớp phủ +N phải nằm trong ô cuối',
      );
    });

    testWidgets('8 ảnh trong khung 520: 4 ô cùng hàng, ô thứ 4 có +4', (
      tester,
    ) async {
      await _pumpThumbs(tester, width: 520, count: 8);

      for (var i = 0; i < 4; i++) {
        expect(find.byKey(Key('chat-image-thumb-$i')), findsOneWidget);
      }
      expect(find.byKey(const Key('chat-image-thumb-4')), findsNothing);

      final y0 = tester
          .getTopLeft(find.byKey(const Key('chat-image-thumb-0')))
          .dy;
      for (var i = 1; i < 4; i++) {
        expect(
          tester.getTopLeft(find.byKey(Key('chat-image-thumb-$i'))).dy,
          y0,
        );
      }

      expect(_badge, findsOneWidget);
      expect(tester.widget<Text>(_badge).data, '+4');
      expect(
        find.descendant(
          of: find.byKey(const Key('chat-image-thumb-3')),
          matching: _badge,
        ),
        findsOneWidget,
      );
    });
  });

  testWidgets('ảnh vừa đủ 1 hàng (3 ảnh trong 400) thì không hiện +N', (
    tester,
  ) async {
    await _pumpThumbs(tester, width: 400, count: 3);

    for (var i = 0; i < 3; i++) {
      expect(find.byKey(Key('chat-image-thumb-$i')), findsOneWidget);
    }
    final y0 = tester
        .getTopLeft(find.byKey(const Key('chat-image-thumb-0')))
        .dy;
    expect(
      tester.getTopLeft(find.byKey(const Key('chat-image-thumb-1'))).dy,
      y0,
    );
    expect(
      tester.getTopLeft(find.byKey(const Key('chat-image-thumb-2'))).dy,
      y0,
    );
    expect(_badge, findsNothing);
  });

  group('mở gallery', () {
    testWidgets(
      'bấm ô có +N mở đúng ảnh; nút trái/phải đổi ảnh và khóa ở đầu/cuối',
      (tester) async {
        await _pumpThumbs(tester, width: 260, count: 6);

        await tester.tap(find.byKey(const Key('chat-image-thumb-1')));
        await tester.pumpAndSettle();
        expect(_counterText(tester), '2 / 6');

        await tester.tap(find.byKey(const Key('gallery-prev-btn')));
        await tester.pumpAndSettle();
        expect(_counterText(tester), '1 / 6');
        expect(_navEnabled(tester, 'gallery-prev-btn'), isFalse);
        expect(_navEnabled(tester, 'gallery-next-btn'), isTrue);

        for (var i = 0; i < 5; i++) {
          await tester.tap(find.byKey(const Key('gallery-next-btn')));
          await tester.pumpAndSettle();
        }
        expect(_counterText(tester), '6 / 6');
        expect(_navEnabled(tester, 'gallery-next-btn'), isFalse);
        expect(_navEnabled(tester, 'gallery-prev-btn'), isTrue);
      },
    );

    testWidgets(
      '15 ảnh: dãy thumbnail cuộn ngang được và bấm chọn trực tiếp ảnh',
      (tester) async {
        await _pumpThumbs(tester, width: 260, count: 15);

        await tester.tap(find.byKey(const Key('chat-image-thumb-0')));
        await tester.pumpAndSettle();
        expect(_counterText(tester), '1 / 15');

        final strip = find.byKey(const Key('gallery-thumb-strip'));
        expect(strip, findsOneWidget);
        final scrollable = find
            .descendant(of: strip, matching: find.byType(Scrollable))
            .first;
        final state = tester.state<ScrollableState>(scrollable);
        expect(state.position.maxScrollExtent, greaterThan(0));

        await tester.scrollUntilVisible(
          find.byKey(const Key('gallery-thumb-14')),
          120,
          scrollable: scrollable,
        );
        await tester.pumpAndSettle();
        expect(state.position.pixels, greaterThan(0));

        await tester.tap(find.byKey(const Key('gallery-thumb-14')));
        await tester.pumpAndSettle();
        expect(_counterText(tester), '15 / 15');
        expect(_navEnabled(tester, 'gallery-next-btn'), isFalse);
      },
    );

    testWidgets(
      'phím mũi tên đổi ảnh, nút đóng đóng hộp thoại, không lỗi với disableAnimations',
      (tester) async {
        await _pumpThumbs(
          tester,
          width: 260,
          count: 3,
          disableAnimations: true,
        );

        await tester.tap(find.byKey(const Key('chat-image-thumb-0')));
        await tester.pumpAndSettle();
        expect(_counterText(tester), '1 / 3');

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pumpAndSettle();
        expect(_counterText(tester), '2 / 3');

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pumpAndSettle();
        expect(_counterText(tester), '3 / 3');

        // Đã ở ảnh cuối: mũi tên phải không được vượt quá giới hạn.
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pumpAndSettle();
        expect(_counterText(tester), '3 / 3');

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        await tester.pumpAndSettle();
        expect(_counterText(tester), '2 / 3');

        await tester.tap(find.byKey(const Key('gallery-close-btn')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('gallery-counter')), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  });
}

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/chat/presentation/composer_image_picker.dart';

void main() {
  group('composerImagePickRequest', () {
    test(
      'iOS mở Thư viện Ảnh (FileType.image), không dùng hộp thoại Files',
      () {
        final request = composerImagePickRequest(TargetPlatform.iOS);
        expect(request.type, FileType.image);
        expect(request.allowedExtensions, isNull);
      },
    );

    test('iOS yêu cầu bản JPEG (compatible) thay vì HEIC gốc', () {
      final request = composerImagePickRequest(TargetPlatform.iOS);
      expect(
        request.darwinOptions.assetRepresentationMode,
        DarwinAssetRepresentationMode.compatible,
      );
    });

    test('Android giữ hộp thoại file với bộ đuôi PNG/JPEG/WebP', () {
      final request = composerImagePickRequest(TargetPlatform.android);
      expect(request.type, FileType.custom);
      expect(request.allowedExtensions, ['png', 'jpg', 'jpeg', 'webp']);
    });

    test('Linux và macOS giữ FileType.custom với bộ đuôi ảnh', () {
      for (final platform in [TargetPlatform.linux, TargetPlatform.macOS]) {
        final request = composerImagePickRequest(platform);
        expect(request.type, FileType.custom, reason: platform.name);
        expect(
          request.allowedExtensions,
          kComposerImageExtensions,
          reason: platform.name,
        );
      }
    });
  });
}

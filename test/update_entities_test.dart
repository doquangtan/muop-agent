import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/update/domain/update_entities.dart';

void main() {
  group('UpdateStatus.fromJson', () {
    test('parse đầy đủ tất cả trường theo hợp đồng camelCase', () {
      final status = UpdateStatus.fromJson({
        'ok': true,
        'currentVersion': '1.1.22',
        'platform': 'linux',
        'components': {'server': true, 'ui': true},
        'state': 'downloading',
        'latestVersion': '1.2.0',
        'notes': 'Sửa lỗi và hỗ trợ OTA',
        'publishedAt': '2026-12-25T08:00:00Z',
        'mandatory': true,
        'checkedAt': '2026-12-25T10:00:00Z',
        'progress': {'downloadedBytes': 512000, 'totalBytes': 1024000},
        'error': null,
        'blockedReason': 'Đang có 1 lượt xử lý',
        'apkUrl': 'https://agents.muop.vn/app.apk',
        'installCommand': 'curl -fsSL https://agents.muop.vn/install.sh | sh',
        'config': {
          'url': 'https://agents.muop.vn/manifest.json',
          'autoCheck': true,
        },
      });

      expect(status.ok, isTrue);
      expect(status.currentVersion, '1.1.22');
      expect(status.platform, UpdatePlatform.linux);
      expect(status.components.server, isTrue);
      expect(status.components.ui, isTrue);
      expect(status.state, UpdatePhase.downloading);
      expect(status.latestVersion, '1.2.0');
      expect(status.notes, 'Sửa lỗi và hỗ trợ OTA');
      expect(status.publishedAt, '2026-12-25T08:00:00Z');
      expect(status.mandatory, isTrue);
      expect(status.checkedAt, '2026-12-25T10:00:00Z');
      expect(status.progress, isNotNull);
      expect(status.progress!.downloadedBytes, 512000);
      expect(status.progress!.totalBytes, 1024000);
      expect(status.progress!.percent, 50);
      expect(status.progress!.fraction, closeTo(0.5, 0.001));
      expect(status.error, isNull);
      expect(status.blockedReason, 'Đang có 1 lượt xử lý');
      expect(status.apkUrl, 'https://agents.muop.vn/app.apk');
      expect(
        status.installCommand,
        'curl -fsSL https://agents.muop.vn/install.sh | sh',
      );
      expect(status.config.url, 'https://agents.muop.vn/manifest.json');
      expect(status.config.autoCheck, isTrue);
      expect(status.shouldShowBanner, isTrue);
    });

    test('trường thiếu, kiểu sai và state lạ rơi về idle an toàn', () {
      final status = UpdateStatus.fromJson({
        'state': 'unknown_future_phase',
        'platform': 'bsd',
        'components': 'not-a-map',
        'progress': 123,
        'config': null,
        'latestVersion': '   ',
        'error': '',
      });

      expect(status.state, UpdatePhase.idle);
      expect(status.platform, UpdatePlatform.other);
      expect(status.components.server, isFalse);
      expect(status.components.ui, isFalse);
      expect(status.progress, isNull);
      expect(status.config.url, isEmpty);
      expect(status.config.autoCheck, isFalse);
      expect(status.latestVersion, isNull);
      expect(status.error, isNull);
      expect(status.shouldShowBanner, isFalse);
    });

    test('state=idle và latestVersion==currentVersion là đã mới nhất', () {
      final status = UpdateStatus.fromJson({
        'ok': true,
        'currentVersion': '1.2.0',
        'latestVersion': '1.2.0',
        'state': 'idle',
      });

      expect(status.isUpToDate, isTrue);
      expect(status.shouldShowBanner, isFalse);
    });

    test('UpdateProgress kẹp giá trị âm và vượt tổng dung lượng', () {
      final unknownTotal = UpdateProgress.tryFromJson({
        'downloadedBytes': 1024,
        'totalBytes': 0,
      });
      expect(unknownTotal, isNotNull);
      expect(unknownTotal!.fraction, isNull);
      expect(unknownTotal.percent, isNull);

      final overflow = UpdateProgress.tryFromJson({
        'downloadedBytes': 200,
        'totalBytes': 100,
      });
      expect(overflow!.fraction, 1.0);
      expect(overflow.percent, 100);

      final negative = UpdateProgress.tryFromJson({
        'downloadedBytes': -50,
        'totalBytes': '-10',
      });
      expect(negative!.downloadedBytes, 0);
      expect(negative.totalBytes, 0);
    });
  });

  group('UpdateApplyResult & UpdateConfigResult', () {
    test('parse needsPassword sudo', () {
      final res = UpdateApplyResult.fromJson({
        'ok': false,
        'needsPassword': true,
        'passwordKind': 'sudo',
        'error': 'Cần mật khẩu quản trị',
      });

      expect(res.ok, isFalse);
      expect(res.needsPassword, isTrue);
      expect(res.passwordKind, 'sudo');
      expect(res.error, 'Cần mật khẩu quản trị');
      expect(res.isBlocked, isFalse);
    });

    test('parse HTTP 409 kèm blockedReason và status lồng nhau', () {
      final res = UpdateApplyResult.fromJson({
        'ok': false,
        'error': 'Đang bận',
        'status': {
          'ok': true,
          'currentVersion': '1.1.22',
          'state': 'ready',
          'latestVersion': '1.2.0',
          'blockedReason': 'Đang có 2 lượt AI chạy',
        },
      }, httpStatus: 409);

      expect(res.ok, isFalse);
      expect(res.isBlocked, isTrue);
      expect(res.blockedReason, 'Đang có 2 lượt AI chạy');
      expect(res.status?.state, UpdatePhase.ready);
    });

    test('UpdateConfigResult đọc được cả dạng phẳng và dạng lồng config', () {
      final flat = UpdateConfigResult.fromJson({
        'url': 'https://example.com/m.json',
        'autoCheck': true,
      });
      expect(flat.ok, isTrue);
      expect(flat.config.url, 'https://example.com/m.json');
      expect(flat.config.autoCheck, isTrue);

      final nested = UpdateConfigResult.fromJson({
        'ok': true,
        'config': {'url': 'https://example.com/v2.json', 'autoCheck': false},
      });
      expect(nested.ok, isTrue);
      expect(nested.config.url, 'https://example.com/v2.json');
      expect(nested.config.autoCheck, isFalse);
    });
  });

  group('compareVersions & isAppOlderThanServer', () {
    test('so sánh SemVer và hậu tố build chính xác', () {
      expect(compareVersions('1.1.20', '1.1.22'), lessThan(0));
      expect(compareVersions('1.2.0', '1.10.0'), lessThan(0));
      expect(compareVersions('v1.1.22', '1.1.22'), 0);
      expect(compareVersions('1.1.22', '1.1.22-22'), 0);
      expect(compareVersions('1.1.22-20', '1.1.22-22'), lessThan(0));
      expect(compareVersions('1.2.0', '1.1.22'), greaterThan(0));

      expect(isAppOlderThanServer('1.1.20', '1.1.22'), isTrue);
      expect(isAppOlderThanServer('1.1.22', '1.1.22-22'), isFalse);
      expect(isAppOlderThanServer('1.2.0', '1.1.22'), isFalse);
      expect(isAppOlderThanServer(null, '1.1.22'), isFalse);
      expect(isAppOlderThanServer('invalid', '1.1.22'), isFalse);
    });
  });
}

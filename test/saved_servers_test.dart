import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/core/storage/local_config_store.dart';
import 'package:muop_agent/features/connection/data/connection_repository_impl.dart';
import 'package:muop_agent/features/connection/domain/connection_repository.dart';
import 'package:muop_agent/features/connection/domain/saved_servers.dart';

class _RecordingWolSender implements DirectWolSender {
  List<int>? lastPacket;
  String? lastBroadcast;
  int calls = 0;

  @override
  bool get isSupported => true;

  @override
  Future<void> sendMagicPacket({
    required List<int> packet,
    String? broadcastAddress,
    List<int> ports = const [9, 7],
  }) async {
    calls++;
    lastPacket = List<int>.of(packet);
    lastBroadcast = broadcastAddress;
  }
}

void main() {
  group('SavedServer & migration', () {
    test('migrate danh sách chuỗi cũ sang SavedServer không mất địa chỉ', () {
      final migrated = migrateSavedServers([
        '192.168.1.10:8787',
        ' 192.168.1.20:8787 ',
        '',
        '   ',
        '192.168.1.10:8787',
      ]);
      expect(migrated, [
        const SavedServer(address: '192.168.1.10:8787'),
        const SavedServer(address: '192.168.1.20:8787'),
      ]);
    });

    test('migrate danh sách trộn lẫn chuỗi cũ và map mới, gộp MAC/broadcast và giới hạn 10', () {
      final raw = <dynamic>[
        '192.168.1.10:8787',
        {
          'address': '192.168.1.10:8787',
          'mac': '70:85:C2:3C:F5:1D',
          'broadcast': '192.168.1.255',
          'wolHint': 'disabled',
          'platform': 'linux',
        },
        for (var i = 1; i <= 15; i++) '10.0.0.$i:8787',
      ];
      final migrated = migrateSavedServers(raw);
      expect(migrated.length, kMaxSavedServers);
      expect(migrated.first.address, '192.168.1.10:8787');
      expect(migrated.first.mac, '70:85:c2:3c:f5:1d');
      expect(migrated.first.broadcast, '192.168.1.255');
      expect(migrated.first.wolHint, 'disabled');
      expect(migrated.first.platform, 'linux');
      expect(migrated.any((s) => s.address == '10.0.0.10:8787'), isFalse);
    });

    test('SavedServer bất biến, copyWith và toJson/fromJson đầy đủ', () {
      const original = SavedServer(
        address: '192.168.1.50:8787',
        mac: 'aa:bb:cc:dd:ee:ff',
        broadcast: '192.168.1.255',
        wolHint: 'enabled',
        platform: 'macos',
        nicName: 'en0',
      );
      final updated = original.copyWith(wolHint: 'disabled');
      expect(original.wolHint, 'enabled');
      expect(updated.wolHint, 'disabled');
      expect(updated.mac, 'aa:bb:cc:dd:ee:ff');
      expect(SavedServer.fromJson(updated.toJson()), updated);
    });
  });

  group('rememberServer & forgetServer', () {
    test(
      'địa chỉ mới đứng đầu, bỏ trùng và giữ nguyên MAC/broadcast đã biết',
      () {
        final initial = [
          const SavedServer(address: 'a:1'),
          const SavedServer(
            address: 'b:2',
            mac: 'aa:bb:cc:dd:ee:ff',
            broadcast: '192.168.1.255',
          ),
        ];
        final reordered = rememberServer(initial, 'b:2');
        expect(reordered.map((s) => s.address).toList(), ['b:2', 'a:1']);
        expect(reordered.first.mac, 'aa:bb:cc:dd:ee:ff');
        expect(reordered.first.broadcast, '192.168.1.255');

        final added = rememberServer([
          const SavedServer(address: 'a:1'),
        ], 'c:3');
        expect(added.map((s) => s.address).toList(), ['c:3', 'a:1']);
      },
    );

    test('chuỗi rỗng không được ghi nhận', () {
      final list = [const SavedServer(address: 'a:1')];
      expect(rememberServer(list, '   '), list);
    });

    test('giữ tối đa kMaxSavedServers (10) mục', () {
      final full = [
        for (var i = 0; i < kMaxSavedServers; i++)
          SavedServer(address: 's$i:1'),
      ];
      final out = rememberServer(full, 'new:1');
      expect(out.length, kMaxSavedServers);
      expect(out.first.address, 'new:1');
      expect(
        out.any((s) => s.address == 's${kMaxSavedServers - 1}:1'),
        isFalse,
      );
    });

    test('xóa một địa chỉ khỏi danh sách theo address', () {
      final list = [
        const SavedServer(address: 'a:1', mac: '11:22:33:44:55:66'),
        const SavedServer(address: 'b:2'),
      ];
      expect(forgetServer(list, ' a:1 ').map((s) => s.address).toList(), [
        'b:2',
      ]);
      expect(
        forgetServer([
          const SavedServer(address: 'a:1'),
        ], 'x:9').map((s) => s.address).toList(),
        ['a:1'],
      );
    });
  });

  group('pickBestWakeNic & magic packet', () {
    test('ưu tiên NIC có IP khớp địa chỉ server, sau đó NIC đầu tiên wolHint != disabled', () {
      const info = WakeInfo(
        ok: true,
        platform: 'linux',
        hostname: 'dev-pc',
        nics: [
          WakeNicInfo(
            name: 'enp1s0',
            mac: '11:22:33:44:55:66',
            ip: '192.168.1.50',
            broadcast: '192.168.1.255',
            wolHint: 'disabled',
          ),
          WakeNicInfo(
            name: 'enp2s0',
            mac: 'aa:bb:cc:dd:ee:ff',
            ip: '10.0.0.5',
            broadcast: '10.0.0.255',
            wolHint: 'enabled',
          ),
        ],
      );

      // Khớp đúng IP -> lấy NIC đó kể cả khi wolHint đang disabled (để hiện checklist)
      final matched = pickBestWakeNic(info, '192.168.1.50:8787');
      expect(matched?.name, 'enp1s0');
      expect(matched?.mac, '11:22:33:44:55:66');

      // Không khớp IP -> bỏ qua NIC disabled, chọn NIC đầu tiên có wolHint != disabled
      final fallback = pickBestWakeNic(info, 'localhost:8787');
      expect(fallback?.name, 'enp2s0');
      expect(fallback?.mac, 'aa:bb:cc:dd:ee:ff');
    });

    test('dựng magic packet đúng 102 byte và từ chối MAC không hợp lệ', () {
      final packet = buildWolMagicPacket('70:85:c2:3c:f5:1d');
      expect(packet, isNotNull);
      expect(packet!.length, 102);
      expect(packet.sublist(0, 6), everyElement(0xff));
      for (var i = 0; i < 16; i++) {
        expect(packet.sublist(6 + i * 6, 12 + i * 6), [
          0x70,
          0x85,
          0xc2,
          0x3c,
          0xf5,
          0x1d,
        ]);
      }
      expect(buildWolMagicPacket('00:00:00:00:00:00'), isNull);
      expect(buildWolMagicPacket('ff:ff:ff:ff:ff:ff'), isNull);
      expect(buildWolMagicPacket('khong-hop-le'), isNull);
    });
  });

  group('ConnectionRepositoryImpl migration & WoL routing', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('muop_saved_srv_test_');
      LocalConfigStore.resetForTest();
      LocalConfigStore.testDirectoryOverride = tempDir;
    });

    tearDown(() async {
      LocalConfigStore.resetForTest();
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('Cài đặt gọi các hàm WoL qua ConnectionRepository', () async {
      final sender = _RecordingWolSender();
      final impl = ConnectionRepositoryImpl(SocketGateway(), wolSender: sender);
      addTearDown(impl.dispose);
      // Cùng kiểu tĩnh với ServerConfigSection để đi qua extension.
      final ConnectionRepository repo = impl;
      const target = SavedServer(
        address: 'server.test',
        mac: '70:85:c2:3c:f5:1d',
      );
      await LocalConfigStore.writeJson('muop_agent_remote_config.json', {
        'servers': [target.toJson()],
      });

      expect(await repo.loadSavedServerEntries(), [target]);
      expect(await repo.fetchWakeInfo(''), isNull);
      expect(await repo.syncServerWakeInfo(''), isNull);
      expect((await repo.wakeServer(target)).ok, isTrue);
      expect(sender.calls, 1);
    });

    test(
      'tự động đọc dữ liệu servers dạng chuỗi cũ không mất địa chỉ',
      () async {
        final configFile = File(
          '${tempDir.path}/muop_agent_remote_config.json',
        );
        await configFile.writeAsString(
          jsonEncode({
            'serverAddress': '192.168.1.50:8787',
            'servers': ['192.168.1.50:8787', '10.0.0.5:8787'],
            'serverNames': {'192.168.1.50:8787': 'Workstation'},
          }),
        );

        final repo = ConnectionRepositoryImpl(
          SocketGateway(),
          wolSender: const StubDirectWolSender(),
        );
        addTearDown(repo.dispose);

        final entries = await repo.loadSavedServerEntries();
        expect(entries.map((e) => e.address).toList(), [
          '192.168.1.50:8787',
          '10.0.0.5:8787',
        ]);
        expect(await repo.loadSavedServers(), [
          '192.168.1.50:8787',
          '10.0.0.5:8787',
        ]);
      },
    );

    test('gửi UDP trực tiếp khi native và báo lỗi tiếng Việt khi không hỗ trợ (web)', () async {
      const target = SavedServer(
        address: '192.168.1.50:8787',
        mac: '70:85:c2:3c:f5:1d',
        broadcast: '192.168.1.255',
      );

      final sender = _RecordingWolSender();
      final nativeRepo = ConnectionRepositoryImpl(
        SocketGateway(),
        wolSender: sender,
      );
      addTearDown(nativeRepo.dispose);

      final nativeRes = await nativeRepo.wakeServer(target);
      expect(nativeRes.ok, isTrue);
      expect(nativeRes.path, WakeSendPath.directUdp);
      expect(sender.calls, 1);
      expect(sender.lastBroadcast, '192.168.1.255');
      expect(sender.lastPacket?.length, 102);

      final webRepo = ConnectionRepositoryImpl(
        SocketGateway(),
        wolSender: const StubDirectWolSender(),
      );
      addTearDown(webRepo.dispose);

      final webRes = await webRepo.wakeServer(target);
      expect(webRes.ok, isFalse);
      expect(webRes.path, WakeSendPath.unavailable);
      expect(webRes.errorMessage, kWakeNeedRelayOnWebMessage);
    });
  });
}

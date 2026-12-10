import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/fsmount/domain/fsmount_entities.dart';

MountEntry _mount({
  String mountPoint = '/home/a/.local/share/muop-agent/mounts/abc',
  String originHost = 'Ubuntu-B',
  String projectPath = '/home/john/Documents/muop-ecosystem/proj',
  bool live = true,
  bool connected = true,
}) => MountEntry(
  mountPoint: mountPoint,
  originHost: originHost,
  projectPath: projectPath,
  live: live,
  connected: connected,
);

void main() {
  group('mountStateOf', () {
    test('không có điểm mount hoặc đã gỡ thì là chưa gắn', () {
      expect(mountStateOf(null), MountState.unmounted);
      expect(mountStateOf(_mount(live: false)), MountState.unmounted);
    });

    test('đang gắn và máy gốc trả lời thì là đang mount', () {
      expect(mountStateOf(_mount()), MountState.mounted);
    });

    test('đang gắn nhưng máy gốc mất kết nối thì là mất kết nối', () {
      expect(
        mountStateOf(_mount(connected: false)),
        MountState.disconnected,
      );
    });
  });

  test('bấm icon: chưa gắn thì mount, đang gắn hoặc mất kết nối thì gỡ', () {
    expect(mountActionFor(MountState.unmounted), MountAction.mount);
    expect(mountActionFor(MountState.mounted), MountAction.unmount);
    expect(mountActionFor(MountState.disconnected), MountAction.unmount);
  });

  test('máy phụ: icon project mount trên máy này chỉ gỡ khi đang gắn, không tự mount', () {
    expect(localMountToggleAction(MountState.unmounted), isNull);
    expect(localMountToggleAction(MountState.mounted), MountAction.unmount);
    expect(localMountToggleAction(MountState.disconnected), MountAction.unmount);
  });

  test('máy chính: icon mount lên máy phụ bấm được khi máy phụ đang kết nối', () {
    expect(peerMountToggleEnabled(peerConnected: true), isTrue);
    expect(peerMountToggleEnabled(peerConnected: false), isFalse);
  });

  test('tìm mount theo đường dẫn project, bỏ qua dấu / cuối', () {
    final mounts = [
      _mount(projectPath: '/home/john/Documents/muop-ecosystem/other'),
      _mount(projectPath: '/home/john/Documents/muop-ecosystem/proj/'),
    ];
    final found = findMountForProject(
      mounts,
      '/home/john/Documents/muop-ecosystem/proj',
    );
    expect(found, isNotNull);
    expect(found!.projectPath, '/home/john/Documents/muop-ecosystem/proj/');
    expect(findMountForProject(mounts, '/home/john/khong-co'), isNull);
    expect(findMountForProject(mounts, '  '), isNull);
  });

  test('tìm mount theo điểm mount (project mount trên máy này)', () {
    final mounts = [_mount(mountPoint: '/m/one'), _mount(mountPoint: '/m/two/')];
    expect(findMountAt(mounts, '/m/two')?.mountPoint, '/m/two/');
    expect(findMountAt(mounts, '/m/three'), isNull);
  });

  test('đọc entry từ JSON của máy chủ, thiếu trường thì an toàn', () {
    final e = MountEntry.fromJson({
      'mountPoint': '/m/x',
      'originHost': 'Johns-Mac',
      'projectPath': '/p',
      'live': true,
      'connected': false,
    });
    expect(e.mountPoint, '/m/x');
    expect(e.originHost, 'Johns-Mac');
    expect(e.live, isTrue);
    expect(e.connected, isFalse);
    final empty = MountEntry.fromJson(const {});
    expect(empty.live, isFalse);
    expect(empty.projectPath, '');
  });
}

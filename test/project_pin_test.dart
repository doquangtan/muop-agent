import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';

ProjectWorkspace _project(String name, {bool pinned = false}) {
  return ProjectWorkspace(
    id: name,
    name: name,
    path: '/workspace/$name',
    sessionCount: 3,
    runningCount: 0,
    pinned: pinned,
  );
}

void main() {
  group('Ghim project (trạng thái từ máy chủ)', () {
    test('fromJson đọc pinned từ projects:update/meta, mặc định false khi thiếu', () {
      final base = {
        'id': 'muop-agent',
        'name': 'muop-agent',
        'path': '/workspace/muop-agent',
        'sessionCount': 5,
        'runningCount': 0,
      };
      expect(ProjectWorkspace.fromJson({...base, 'pinned': true}).pinned, isTrue);
      expect(ProjectWorkspace.fromJson({...base, 'pinned': false}).pinned, isFalse);
      expect(ProjectWorkspace.fromJson(base).pinned, isFalse);
    });

    test('copyWith và toJson giữ cờ pinned', () {
      final p = _project('muop-agent');
      expect(p.copyWith(pinned: true).pinned, isTrue);
      expect(p.copyWith().pinned, isFalse);
      expect(_project('muop-erp-server', pinned: true).toJson()['pinned'], isTrue);
    });

    test('pinnedProjectNamesFirst đưa các project đã ghim lên đầu, giữ thứ tự cũ', () {
      final names = ['alpha', 'beta', 'gamma', 'delta'];
      final ordered = pinnedProjectNamesFirst(names, {'gamma', 'alpha'});
      expect(ordered, ['alpha', 'gamma', 'beta', 'delta']);
    });

    test('pinnedProjectNamesFirst giữ nguyên khi chưa ghim project nào', () {
      final names = ['p1', 'p2', 'p3'];
      expect(pinnedProjectNamesFirst(names, const {}), ['p1', 'p2', 'p3']);
      expect(pinnedProjectNamesFirst(const [], {'p1'}), isEmpty);
    });
  });
}

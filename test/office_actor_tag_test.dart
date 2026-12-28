import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/office_map/domain/office_models.dart';
import 'package:muop_agent/features/office_map/presentation/office_actor_layer.dart';

OfficeActor _actor({String model = '', String title = 'Việc A'}) => OfficeActor(
  id: 'task:a',
  rank: OfficeRank.staff,
  taskId: 'a',
  title: title,
  role: 'worker',
  model: model,
  provider: '',
  zone: OfficeZone.codingFloor,
  activity: OfficeActivity.working,
  tone: OfficeTone.on,
);

void main() {
  group('officeActorTag — thẻ tên nhân vật là tên model', () {
    test('bỏ tiền tố provider và mức suy luận ở cuối', () {
      expect(
        officeActorTag(_actor(model: 'claude-cli:claude-sonnet-5-5-high')),
        'claude-sonnet-5-5',
      );
      expect(
        officeActorTag(_actor(model: 'agy:gemini-4-neon-high')),
        'gemini-4-neon',
      );
    });

    test('bỏ hậu tố sandbox của tài khoản agy phụ', () {
      expect(
        officeActorTag(_actor(model: 'agy:gemini-helium-high@sb-736e274708b3')),
        'gemini-helium',
      );
    });

    test('chưa biết model thì dùng tên việc', () {
      expect(officeActorTag(_actor(title: 'Kiểm thử')), 'Kiểm thử');
      expect(officeActorTag(_actor(title: '')), '');
    });

    test('model codex hiển thị tên gọn, không rỗng', () {
      expect(
        officeActorTag(_actor(model: 'codex:gpt-6.2-sol-high')),
        isNotEmpty,
      );
    });
  });
}

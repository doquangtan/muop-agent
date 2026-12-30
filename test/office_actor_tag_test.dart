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
    test('dạng Tên Model (Mức), bỏ tiền tố provider', () {
      expect(
        officeActorTag(_actor(model: 'claude-cli:claude-sonnet-5-5-high')),
        'Claude Sonnet 5.5 (High)',
      );
      expect(
        officeActorTag(_actor(model: 'agy:gemini-4-neon-high')),
        'Gemini 4 Neon (High)',
      );
    });

    test('bỏ hậu tố sandbox của tài khoản agy phụ', () {
      expect(
        officeActorTag(_actor(model: 'agy:gemini-helium-high@sb-736e274708b3')),
        'Gemini Helium (High)',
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

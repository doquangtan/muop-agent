import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';

void main() {
  group('delegationModelsFromMeta', () {
    test('giữ đủ Claude, agy và Codex, bỏ model provider khác', () {
      final models = delegationModelsFromMeta([
        'claude-cli:claude-haiku-5-5-high',
        'agy:gemini-helium-high',
        'codex:gpt-6.3-astra-high',
        'peer:claude-cli:claude-opus-5-5-high',
        'unknown:model',
      ]);
      expect(models, [
        'claude-cli:claude-haiku-5-5-high',
        'agy:gemini-helium-high',
        'codex:gpt-6.3-astra-high',
      ]);
    });

    test('không có availableModels thì trả danh sách rỗng', () {
      expect(delegationModelsFromMeta(null), isEmpty);
      expect(delegationModelsFromMeta('không phải danh sách'), isEmpty);
    });
  });
}

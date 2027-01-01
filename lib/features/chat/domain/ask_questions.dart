import 'dart:convert';

/// Tên tool hỏi người dùng: agy dùng `ask_question`, Claude Code dùng `AskUserQuestion`, opencode dùng `question`.
bool isAskQuestionTool(String name) =>
    name == 'ask_question' || name == 'AskUserQuestion' || name == 'question';

/// Một câu hỏi của tool hỏi người dùng: nội dung, các đáp án có sẵn và có cho chọn nhiều không.
class AskQuestion {
  const AskQuestion({
    required this.question,
    required this.options,
    this.multiSelect = false,
  });

  final String question;
  final List<String> options;
  final bool multiSelect;
}

/// Đọc danh sách câu hỏi từ tham số của tool hỏi người dùng.
///
/// Server lưu tham số của tool dưới dạng chuỗi (JSON), nên chấp nhận cả chuỗi lẫn danh sách.
/// Đáp án là chuỗi (agy) hoặc đối tượng có `label` (Claude). Câu hỏi không có nội dung bị bỏ qua.
/// Không đọc được thì trả về danh sách rỗng.
List<AskQuestion> parseAskQuestions(Map<String, dynamic> args) {
  final raw = args['questions'];
  final decoded = raw is String ? _tryDecode(raw) : raw;
  if (decoded is! List) return const [];
  final out = <AskQuestion>[];
  for (final item in decoded) {
    if (item is! Map) continue;
    final question = (item['question'] ?? '').toString().trim();
    if (question.isEmpty) continue;
    final rawOptions = item['options'];
    final options = rawOptions is List
        ? [
            for (final o in rawOptions)
              if (_optionLabel(o).isNotEmpty) _optionLabel(o),
          ]
        : const <String>[];
    out.add(
      AskQuestion(
        question: question,
        options: options,
        multiSelect:
            item['multiSelect'] == true || item['is_multi_select'] == true,
      ),
    );
  }
  return out;
}

String _optionLabel(Object? option) {
  if (option is Map) return (option['label'] ?? '').toString().trim();
  return option.toString().trim();
}

Object? _tryDecode(String text) {
  try {
    return jsonDecode(text);
  } catch (_) {
    return null;
  }
}

/// Tin nhắn gửi lại model cho các câu hỏi đang chờ. [answers] cùng thứ tự với [questions].
/// Máy chủ tách từng dòng `- <câu hỏi>: <đáp án>` để trả lời đúng từng câu.
String formatAskAnswer(List<AskQuestion> questions, List<String> answers) {
  final lines = [
    for (var i = 0; i < questions.length; i++)
      '- ${questions[i].question}: ${answers[i]}',
  ];
  return 'Trả lời câu hỏi:\n${lines.join('\n')}';
}

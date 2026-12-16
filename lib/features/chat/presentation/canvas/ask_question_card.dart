part of '../chat_canvas_view.dart';

/// Thẻ hỏi người dùng khi agy gọi `ask_question`: chọn đáp án có sẵn (hoặc nhập câu khác) rồi gửi lại model.
///
/// Đáp án đã chọn nằm trong thẻ. Nút gửi khóa khi đang gửi; khi lượt mới xuất hiện (máy chủ xác nhận)
/// thẻ tự biến mất vì lượt không còn là lượt mới nhất. Thẻ được tạo lại (key theo nội dung câu hỏi)
/// khi có câu hỏi mới nên không cần đồng bộ trạng thái thủ công.
class _AskQuestionCard extends StatefulWidget {
  const _AskQuestionCard({
    super.key,
    required this.questions,
    required this.busy,
    required this.onSubmit,
  });

  final List<AskQuestion> questions;
  final bool busy;
  final ValueChanged<String> onSubmit;

  @override
  State<_AskQuestionCard> createState() => _AskQuestionCardState();
}

class _AskQuestionCardState extends State<_AskQuestionCard> {
  /// Đáp án đã chọn theo từng câu (giữ theo thứ tự đáp án trong câu hỏi)
  late final List<Set<String>> _picked = [
    for (final _ in widget.questions) <String>{},
  ];
  late final List<TextEditingController> _custom = [
    for (final _ in widget.questions) TextEditingController(),
  ];

  @override
  void dispose() {
    for (final c in _custom) {
      c.dispose();
    }
    super.dispose();
  }

  /// Đáp án của một câu: các lựa chọn theo thứ tự, rồi câu nhập thêm (nếu có)
  String _answerFor(int i) {
    final q = widget.questions[i];
    final parts = [
      for (final o in q.options)
        if (_picked[i].contains(o)) o,
      if (_custom[i].text.trim().isNotEmpty) _custom[i].text.trim(),
    ];
    return parts.join(', ');
  }

  bool get _allAnswered =>
      [for (var i = 0; i < widget.questions.length; i++) _answerFor(i)]
          .every((a) => a.isNotEmpty);

  void _toggle(int i, String option) {
    setState(() {
      final q = widget.questions[i];
      final set = _picked[i];
      if (set.contains(option)) {
        set.remove(option);
      } else {
        if (!q.multiSelect) set.clear();
        set.add(option);
      }
    });
  }

  void _submit() {
    if (widget.busy || !_allAnswered) return;
    final answers = [
      for (var i = 0; i < widget.questions.length; i++) _answerFor(i),
    ];
    widget.onSubmit(formatAskAnswer(widget.questions, answers));
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final canSubmit = !widget.busy && _allAnswered;

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: colorScheme.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(
                Icons.help_outline_rounded,
                size: 18,
                color: colorScheme.primary,
              ),
              const SizedBox(width: 6),
              Text(
                'Agent cần bạn trả lời',
                style: textTheme.labelLarge?.copyWith(
                  fontWeight: FontWeight.w800,
                  color: colorScheme.primary,
                ),
              ),
            ],
          ),
          for (var i = 0; i < widget.questions.length; i++) ...[
            const SizedBox(height: 12),
            Text(
              widget.questions[i].question,
              style: textTheme.bodyMedium?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final option in widget.questions[i].options)
                  _optionChip(i, option, colorScheme),
              ],
            ),
            const SizedBox(height: 6),
            TextField(
              controller: _custom[i],
              enabled: !widget.busy,
              onChanged: (_) => setState(() {}),
              style: textTheme.bodySmall,
              decoration: InputDecoration(
                isDense: true,
                hintText: 'Hoặc nhập câu trả lời khác',
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
            ),
          ],
          const SizedBox(height: 12),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton.icon(
              onPressed: canSubmit ? _submit : null,
              icon: widget.busy
                  ? const ThrottledSpinner(size: 14, strokeWidth: 2)
                  : const Icon(Icons.send_rounded, size: 16),
              label: Text(widget.busy ? 'Đang gửi…' : 'Gửi trả lời'),
            ),
          ),
        ],
      ),
    );
  }

  Widget _optionChip(int i, String option, ColorScheme colorScheme) {
    final selected = _picked[i].contains(option);
    final enabled = !widget.busy;
    if (widget.questions[i].multiSelect) {
      return FilterChip(
        label: Text(
          option,
          softWrap: true,
          maxLines: 20,
          overflow: TextOverflow.clip,
        ),
        selected: selected,
        onSelected: enabled ? (_) => _toggle(i, option) : null,
      );
    }
    return ChoiceChip(
      label: Text(
        option,
        softWrap: true,
        maxLines: 20,
        overflow: TextOverflow.clip,
      ),
      selected: selected,
      onSelected: enabled ? (_) => _toggle(i, option) : null,
    );
  }
}

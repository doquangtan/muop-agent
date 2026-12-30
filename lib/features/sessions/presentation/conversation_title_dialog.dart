import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';

class ConversationTitleDialog extends StatefulWidget {
  const ConversationTitleDialog({
    super.key,
    required this.title,
    required this.onSave,
  });

  final String title;
  final Future<String?> Function(String title) onSave;

  @override
  State<ConversationTitleDialog> createState() =>
      _ConversationTitleDialogState();
}

class _ConversationTitleDialogState extends State<ConversationTitleDialog> {
  late final _controller = TextEditingController(text: widget.title)
    ..selection = TextSelection(
      baseOffset: 0,
      extentOffset: widget.title.length,
    );
  bool _saving = false;
  String? _error;

  bool get _canSave =>
      !_saving &&
      _controller.text.trim().isNotEmpty &&
      _controller.text.trim() != widget.title.trim();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (!_canSave) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    String? error;
    try {
      error = await widget.onSave(_controller.text.trim());
    } catch (_) {
      error = 'Không lưu được tiêu đề. Vui lòng thử lại.';
    }
    if (!mounted) return;
    if (error == null) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _saving = false;
      _error = error;
    });
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_saving,
    child: AlertDialog(
      scrollable: true,
      title: const Text('Đổi tiêu đề'),
      content: SizedBox(
        width: 360,
        child: TextField(
          controller: _controller,
          autofocus: true,
          enabled: !_saving,
          decoration: InputDecoration(
            labelText: 'Tiêu đề',
            errorText: _error,
            errorMaxLines: 4,
          ),
          onChanged: (_) => setState(() => _error = null),
          onSubmitted: (_) => _save(),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(),
          child: const Text('Hủy'),
        ),
        FilledButton(
          onPressed: _canSave ? _save : null,
          child: AnimatedSwitcher(
            duration: reduceMotionOf(context)
                ? Duration.zero
                : const Duration(milliseconds: 160),
            child: Text(_saving ? 'Đang lưu…' : 'Lưu', key: ValueKey(_saving)),
          ),
        ),
      ],
    ),
  );
}

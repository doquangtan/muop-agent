import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/features/screen/domain/screen_entities.dart';

/// Thanh nhập bàn phím và phím tắt cho điều khiển từ xa (hữu ích trên điện thoại/tablet
/// và khi cần gõ tiếng Việt hoặc gửi tổ hợp phím nhanh như Ctrl+C, Alt+Tab).
class RemoteKeyboardBar extends StatefulWidget {
  const RemoteKeyboardBar({
    super.key,
    required this.onInput,
    this.onClose,
    this.onOpenUnlock,
    this.compact = false,
  });

  final void Function(RemoteInputEvent event) onInput;
  final VoidCallback? onClose;
  final VoidCallback? onOpenUnlock;
  final bool compact;

  @override
  State<RemoteKeyboardBar> createState() => _RemoteKeyboardBarState();
}

class _RemoteKeyboardBarState extends State<RemoteKeyboardBar> {
  final TextEditingController _textController = TextEditingController();
  final FocusNode _inputFocus = FocusNode();

  /// Các phím bổ trợ đang ghim (bấm một phím kế tiếp sẽ tự nhả)
  final Set<String> _stickyModifiers = {};

  @override
  void dispose() {
    _releaseStickyModifiers();
    _textController.dispose();
    _inputFocus.dispose();
    super.dispose();
  }

  void _releaseStickyModifiers() {
    if (_stickyModifiers.isEmpty) return;
    for (final mod in _stickyModifiers.toList()) {
      widget.onInput(RemoteInputEvent.keyUp(mod));
    }
    _stickyModifiers.clear();
  }

  void _toggleModifier(String key) {
    setState(() {
      if (_stickyModifiers.remove(key)) {
        widget.onInput(RemoteInputEvent.keyUp(key));
      } else {
        _stickyModifiers.add(key);
        widget.onInput(RemoteInputEvent.keyDown(key));
      }
    });
  }

  void _tapKey(String key) {
    widget.onInput(RemoteInputEvent.keyDown(key));
    widget.onInput(RemoteInputEvent.keyUp(key));
    if (_stickyModifiers.isNotEmpty) {
      setState(_releaseStickyModifiers);
    }
  }

  void _tapCombo(List<String> keys) {
    for (final k in keys) {
      widget.onInput(RemoteInputEvent.keyDown(k));
    }
    for (final k in keys.reversed) {
      widget.onInput(RemoteInputEvent.keyUp(k));
    }
  }

  void _sendText({bool pressEnter = false}) {
    final text = _textController.text;
    if (text.isNotEmpty) {
      if (_stickyModifiers.isNotEmpty && text.length == 1) {
        final mapped = _singleAsciiKey(text);
        if (mapped != null) {
          _tapKey(mapped);
          _textController.clear();
          return;
        }
      }
      widget.onInput(RemoteInputEvent.text(text));
      _textController.clear();
    }
    if (pressEnter) {
      _tapKey('Enter');
    }
  }

  String? _singleAsciiKey(String s) {
    final ch = s.toUpperCase();
    final code = ch.codeUnitAt(0);
    if (code >= 0x41 && code <= 0x5A) return 'Key$ch';
    if (code >= 0x30 && code <= 0x39) return 'Digit$ch';
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return Container(
      key: const Key('remote-keyboard-bar'),
      padding: EdgeInsets.all(widget.compact ? 8 : 10),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: colorScheme.outlineVariant),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: TextField(
                  key: const Key('remote-keyboard-text-field'),
                  controller: _textController,
                  focusNode: _inputFocus,
                  textInputAction: TextInputAction.send,
                  onSubmitted: (_) => _sendText(pressEnter: true),
                  style: textTheme.bodyMedium,
                  decoration: InputDecoration(
                    isDense: true,
                    hintText: 'Nhập chữ gửi sang máy chủ…',
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              FilledButton.tonal(
                key: const Key('remote-keyboard-send-btn'),
                onPressed: () => _sendText(),
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                ),
                child: const Text('Gửi'),
              ),
              const SizedBox(width: 4),
              IconButton(
                key: const Key('remote-key-backspace'),
                tooltip: 'Backspace',
                visualDensity: VisualDensity.compact,
                onPressed: () => _tapKey('Backspace'),
                icon: const Icon(Icons.backspace_outlined, size: 18),
              ),
              IconButton(
                key: const Key('remote-key-enter'),
                tooltip: 'Enter',
                visualDensity: VisualDensity.compact,
                onPressed: () => _tapKey('Enter'),
                icon: const Icon(Icons.keyboard_return_rounded, size: 18),
              ),
              if (widget.onOpenUnlock != null)
                IconButton(
                  key: const Key('remote-unlock-btn'),
                  tooltip: 'Nhập mã mở khóa',
                  visualDensity: VisualDensity.compact,
                  onPressed: widget.onOpenUnlock,
                  icon: const Icon(Icons.lock_outline_rounded, size: 18),
                ),
              if (widget.onClose != null)
                IconButton(
                  tooltip: 'Ẩn bàn phím',
                  visualDensity: VisualDensity.compact,
                  onPressed: widget.onClose,
                  icon: const Icon(Icons.close_rounded, size: 18),
                ),
            ],
          ),
          const SizedBox(height: 8),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                _modChip('Ctrl', 'ControlLeft'),
                _modChip('Alt', 'AltLeft'),
                _modChip('Shift', 'ShiftLeft'),
                _modChip('Cmd', 'MetaLeft'),
                const SizedBox(width: 6),
                _keyChip('Esc', 'Escape'),
                _keyChip('Tab', 'Tab'),
                _keyChip('Del', 'Delete'),
                _keyChip('←', 'ArrowLeft'),
                _keyChip('↑', 'ArrowUp'),
                _keyChip('↓', 'ArrowDown'),
                _keyChip('→', 'ArrowRight'),
                _keyChip('Home', 'Home'),
                _keyChip('End', 'End'),
                _keyChip('PgUp', 'PageUp'),
                _keyChip('PgDn', 'PageDown'),
                const SizedBox(width: 6),
                _comboChip('Ctrl+C', const ['ControlLeft', 'KeyC']),
                _comboChip('Ctrl+V', const ['ControlLeft', 'KeyV']),
                _comboChip('Ctrl+Z', const ['ControlLeft', 'KeyZ']),
                _comboChip('Ctrl+A', const ['ControlLeft', 'KeyA']),
                _comboChip('Alt+Tab', const ['AltLeft', 'Tab']),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _modChip(String label, String keyName) {
    final active = _stickyModifiers.contains(keyName);
    return Padding(
      padding: const EdgeInsets.only(right: 4),
      child: FilterChip(
        key: Key('remote-mod-$keyName'),
        label: Text(label),
        selected: active,
        showCheckmark: false,
        visualDensity: VisualDensity.compact,
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        onSelected: (_) => _toggleModifier(keyName),
      ),
    );
  }

  Widget _keyChip(String label, String keyName) {
    return Padding(
      padding: const EdgeInsets.only(right: 4),
      child: ActionChip(
        key: Key('remote-key-$keyName'),
        label: Text(label),
        visualDensity: VisualDensity.compact,
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        onPressed: () => _tapKey(keyName),
      ),
    );
  }

  Widget _comboChip(String label, List<String> keys) {
    return Padding(
      padding: const EdgeInsets.only(right: 4),
      child: ActionChip(
        label: Text(label),
        visualDensity: VisualDensity.compact,
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        onPressed: () => _tapCombo(keys),
      ),
    );
  }
}

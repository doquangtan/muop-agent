import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/screen/domain/screen_entities.dart';
import 'package:muop_agent/features/screen/domain/screen_repository.dart';

/// Bảng chọn một cửa sổ app để quay riêng. Chỉ mở khi người dùng chủ động bấm (quy tắc 00.8).
/// Trả về cửa sổ được chọn, hoặc `null` khi đóng.
Future<ScreenWindowInfo?> showScreenWindowPicker(
  BuildContext context, {
  required ScreenRepository repository,
  int? activeWindowId,
}) {
  return showModalBottomSheet<ScreenWindowInfo>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => ScreenWindowPickerSheet(
      repository: repository,
      activeWindowId: activeWindowId,
    ),
  );
}

class ScreenWindowPickerSheet extends StatefulWidget {
  const ScreenWindowPickerSheet({
    super.key,
    required this.repository,
    this.activeWindowId,
  });

  final ScreenRepository repository;
  final int? activeWindowId;

  @override
  State<ScreenWindowPickerSheet> createState() =>
      _ScreenWindowPickerSheetState();
}

class _ScreenWindowPickerSheetState extends State<ScreenWindowPickerSheet> {
  bool _loading = true;
  String _error = '';
  ScreenWindowList? _result;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = '';
    });
    try {
      final result = await widget.repository.fetchWindows();
      if (!mounted) return;
      setState(() {
        _result = result;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e'.replaceFirst('Bad state: ', '');
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final maxHeight = MediaQuery.sizeOf(context).height * 0.8;
    return SafeArea(
      child: ConstrainedBox(
        key: const Key('screen-window-sheet'),
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 8, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      'Chọn cửa sổ để quay',
                      style: text.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  IconButton(
                    key: const Key('screen-window-refresh'),
                    tooltip: 'Tải lại danh sách',
                    onPressed: _loading ? null : _load,
                    icon: const Icon(Icons.refresh_rounded),
                  ),
                ],
              ),
            ),
            Flexible(child: _body(scheme, text)),
          ],
        ),
      ),
    );
  }

  Widget _body(ColorScheme scheme, TextTheme text) {
    if (_loading) {
      return Padding(
        key: const Key('screen-window-loading'),
        padding: const EdgeInsets.symmetric(vertical: 32, horizontal: 20),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const ThrottledSpinner(size: 16, strokeWidth: 2),
            const SizedBox(width: 10),
            Text(
              'Đang lấy danh sách cửa sổ…',
              style: text.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      );
    }
    final result = _result;
    if (_error.isNotEmpty || result == null || !result.ok) {
      final message = _error.isNotEmpty
          ? _error
          : (result?.error.isNotEmpty ?? false)
          ? result!.error
          : 'Không lấy được danh sách cửa sổ.';
      return _Notice(
        key: const Key('screen-window-error'),
        icon: result?.needsExtension == true
            ? Icons.extension_off_rounded
            : Icons.error_outline_rounded,
        message: message,
        color: scheme.error,
        selectable: result?.needsExtension == true,
      );
    }
    if (result.windows.isEmpty) {
      return _Notice(
        key: const Key('screen-window-empty'),
        icon: Icons.web_asset_off_rounded,
        message: 'Máy chủ không có cửa sổ nào để quay. Hãy mở một ứng dụng rồi tải lại.',
        color: scheme.onSurfaceVariant,
      );
    }
    return ListView.builder(
      shrinkWrap: true,
      padding: const EdgeInsets.only(bottom: 12),
      itemCount: result.windows.length,
      itemBuilder: (context, i) {
        final w = result.windows[i];
        final active = w.id == widget.activeWindowId;
        final size = w.width > 0 && w.height > 0
            ? ' · ${w.width}×${w.height}'
            : '';
        return ListTile(
          key: Key('screen-window-${w.id}'),
          leading: Icon(
            active ? Icons.check_circle_rounded : Icons.web_asset_rounded,
            color: active ? scheme.primary : scheme.onSurfaceVariant,
          ),
          title: Text(w.label, maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: Text(
            '${w.app}$size${w.minimized ? ' · đang thu nhỏ' : ''}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: w.focused
              ? Text(
                  'Đang dùng',
                  style: text.labelSmall?.copyWith(color: scheme.primary),
                )
              : null,
          onTap: () => Navigator.of(context).pop(w),
        );
      },
    );
  }
}

class _Notice extends StatelessWidget {
  const _Notice({
    super.key,
    required this.icon,
    required this.message,
    required this.color,
    this.selectable = false,
  });

  final IconData icon;
  final String message;
  final Color color;
  final bool selectable;

  @override
  Widget build(BuildContext context) {
    final style = Theme.of(context).textTheme.bodyMedium
        ?.copyWith(color: color);
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 28),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, color: color, size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: selectable
                ? SelectableText(message, style: style)
                : Text(message, style: style),
          ),
        ],
      ),
    );
  }
}

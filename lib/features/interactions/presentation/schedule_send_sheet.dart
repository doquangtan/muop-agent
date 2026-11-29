import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';

/// Giới hạn hẹn giờ, khớp với server (`chat/schedule.rs::MAX_DELAY_SECS`): 7 ngày
const int kScheduleMaxSeconds = 7 * 24 * 3600;

/// Mở bảng chọn thời gian hẹn gửi (giờ, phút, giây).
/// Trả về số giây cần chờ; `0` nghĩa là gửi ngay; `null` nếu đóng bảng.
Future<int?> showScheduleSendSheet({
  required BuildContext context,
  int initialSeconds = 300,
}) {
  return showModalBottomSheet<int>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (_) => ScheduleSendSheet(initialSeconds: initialSeconds),
  );
}

/// Định dạng giờ gửi: `HH:mm:ss`, thêm ngày `dd/MM` nếu không phải hôm nay
String formatScheduleTime(DateTime t, {DateTime? now}) {
  String two(int v) => v.toString().padLeft(2, '0');
  final clock = '${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
  final today = now ?? DateTime.now();
  final isToday =
      t.year == today.year && t.month == today.month && t.day == today.day;
  return isToday ? clock : '${two(t.day)}/${two(t.month)} $clock';
}

/// Chuyển số giây thành (giờ, phút, giây)
(int, int, int) splitScheduleSeconds(int total) {
  return (total ~/ 3600, (total % 3600) ~/ 60, total % 60);
}

/// Kiểm tra ba ô nhập. Trả về tổng số giây, hoặc `null` kèm [error] nếu không hợp lệ.
int? scheduleTotalSeconds({
  required String hours,
  required String minutes,
  required String seconds,
  required void Function(String? error) reportError,
}) {
  final h = int.tryParse(hours.trim().isEmpty ? '0' : hours.trim());
  final m = int.tryParse(minutes.trim().isEmpty ? '0' : minutes.trim());
  final s = int.tryParse(seconds.trim().isEmpty ? '0' : seconds.trim());
  if (h == null || m == null || s == null) {
    reportError('Nhập số nguyên');
    return null;
  }
  if (m > 59 || s > 59) {
    reportError('Phút và giây phải từ 0 đến 59');
    return null;
  }
  final total = h * 3600 + m * 60 + s;
  if (total > kScheduleMaxSeconds) {
    reportError('Hẹn tối đa 7 ngày');
    return null;
  }
  reportError(null);
  return total;
}

/// Bảng chọn thời gian hẹn gửi. Không tự gửi: trả số giây về cho người gọi.
class ScheduleSendSheet extends StatefulWidget {
  const ScheduleSendSheet({super.key, this.initialSeconds = 300});

  final int initialSeconds;

  @override
  State<ScheduleSendSheet> createState() => _ScheduleSendSheetState();
}

class _ScheduleSendSheetState extends State<ScheduleSendSheet> {
  static const List<(String, int)> _presets = [
    ('1 phút', 60),
    ('5 phút', 300),
    ('15 phút', 900),
    ('30 phút', 1800),
    ('1 giờ', 3600),
  ];

  late final TextEditingController _hours;
  late final TextEditingController _minutes;
  late final TextEditingController _seconds;
  String? _error;

  @override
  void initState() {
    super.initState();
    final (h, m, s) = splitScheduleSeconds(widget.initialSeconds);
    _hours = TextEditingController(text: '$h');
    _minutes = TextEditingController(text: '$m');
    _seconds = TextEditingController(text: '$s');
  }

  @override
  void dispose() {
    _hours.dispose();
    _minutes.dispose();
    _seconds.dispose();
    super.dispose();
  }

  /// Tổng số giây hiện tại, `null` nếu ô nhập không hợp lệ (đã gán [_error])
  int? _total() => scheduleTotalSeconds(
    hours: _hours.text,
    minutes: _minutes.text,
    seconds: _seconds.text,
    reportError: (e) => _error = e,
  );

  void _setTotal(int total) {
    final (h, m, s) = splitScheduleSeconds(total);
    setState(() {
      _hours.text = '$h';
      _minutes.text = '$m';
      _seconds.text = '$s';
      _error = null;
    });
  }

  void _confirm() {
    final total = _total();
    if (total == null) {
      setState(() {});
      return;
    }
    Navigator.of(context).pop(total);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    final total = _total();
    final isNow = total == 0;

    final String preview;
    if (total == null) {
      preview = 'Kiểm tra lại thời gian';
    } else if (isNow) {
      preview = 'Không hẹn giờ: gửi ngay';
    } else {
      final at = DateTime.now().add(Duration(seconds: total));
      preview = 'Gửi lúc ${formatScheduleTime(at)}';
    }

    InputDecoration fieldDecoration(String label) => InputDecoration(
      labelText: label,
      border: const OutlineInputBorder(),
      isDense: true,
    );

    Widget numberField(TextEditingController c, String label) => Expanded(
      child: TextField(
        controller: c,
        keyboardType: TextInputType.number,
        inputFormatters: [FilteringTextInputFormatter.digitsOnly],
        decoration: fieldDecoration(label),
        onChanged: (_) => setState(() {
          _error = null;
        }),
      ),
    );

    return Padding(
      padding: EdgeInsets.fromLTRB(16, 8, 16, 16 + bottomInset),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Hẹn giờ gửi',
              style: textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              'Tin nhắn sẽ gửi vào conversation này sau khoảng thời gian bạn chọn. Để 0 để gửi ngay.',
              style: textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                numberField(_hours, 'Giờ'),
                const SizedBox(width: 8),
                numberField(_minutes, 'Phút'),
                const SizedBox(width: 8),
                numberField(_seconds, 'Giây'),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final (label, secs) in _presets)
                  ActionChip(
                    label: Text(label),
                    visualDensity: VisualDensity.compact,
                    onPressed: () => _setTotal(secs),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            Container(
              key: const Key('schedule-preview'),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: scheme.onSurface.withAlpha(14),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                _error ?? preview,
                style: textTheme.labelLarge?.copyWith(
                  color: _error != null ? scheme.error : scheme.onSurface,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            const SizedBox(height: 14),
            Row(
              children: [
                const Spacer(),
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('Đóng'),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: total == null ? null : _confirm,
                  child: Text(isNow ? 'Gửi ngay' : 'Hẹn giờ gửi'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

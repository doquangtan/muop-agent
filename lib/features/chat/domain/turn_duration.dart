/// Thời gian phản hồi của một lượt: từ lúc người dùng gửi tin tới bước trả lời muộn nhất của lượt.
///
/// Trả về null khi chưa đủ dữ liệu (không có thời điểm bắt đầu, không có bước nào) hoặc thời điểm
/// bước muộn nhất nằm trước lúc bắt đầu (lệch đồng hồ giữa các nguồn).
Duration? turnResponseDuration({
  required DateTime? start,
  required Iterable<DateTime> stepTimes,
}) {
  if (start == null) return null;
  final end = turnResponseEnd(stepTimes);
  if (end == null) return null;
  final duration = end.difference(start);
  return duration.isNegative ? null : duration;
}

/// Thời điểm kết thúc phản hồi (lúc tạo bước muộn nhất của lượt); null khi không có bước nào.
DateTime? turnResponseEnd(Iterable<DateTime> stepTimes) {
  DateTime? end;
  for (final t in stepTimes) {
    if (end == null || t.isAfter(end)) end = t;
  }
  return end;
}

/// Thời điểm tạo phản hồi theo giờ địa phương, dạng `YY/MM/dd HH:mm:ss` (ví dụ `26/12/19 14:31:05`).
String formatResponseTimestamp(DateTime at) {
  final l = at.toLocal();
  String two(int v) => v.toString().padLeft(2, '0');
  return '${two(l.year % 100)}/${two(l.month)}/${two(l.day)} '
      '${two(l.hour)}:${two(l.minute)}:${two(l.second)}';
}

/// Nhãn tiếng Việt ngắn cho thời gian phản hồi: `dưới 1 giây`, `12 giây`, `2 phút 5 giây`, `1 giờ 3 phút`.
String formatTurnDuration(Duration duration) {
  final totalSeconds = duration.inSeconds;
  if (totalSeconds < 1) return 'dưới 1 giây';
  if (totalSeconds < 60) return '$totalSeconds giây';
  final minutes = duration.inMinutes;
  if (minutes < 60) {
    final seconds = totalSeconds - minutes * 60;
    return seconds == 0 ? '$minutes phút' : '$minutes phút $seconds giây';
  }
  final hours = duration.inHours;
  final remainMinutes = minutes - hours * 60;
  return remainMinutes == 0 ? '$hours giờ' : '$hours giờ $remainMinutes phút';
}

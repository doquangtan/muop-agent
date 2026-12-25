import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/update/domain/update_entities.dart';
import 'package:muop_agent/features/update/domain/update_repository.dart';

/// Dải thông báo cập nhật gọn ngay trên footer tên máy chủ ở đáy sidebar dashboard.
/// Dùng chung nguồn trạng thái [UpdateRepository] với `UpdateSection` trong Cài đặt -> Máy chủ.
/// Không dùng hộp thoại tự bật; thu gọn mượt khi không có bản cập nhật.
class UpdateBanner extends StatefulWidget {
  const UpdateBanner({
    super.key,
    required this.serverAddress,
    required this.onTap,
    this.repository,
  });

  final String serverAddress;
  final VoidCallback onTap;

  /// Mặc định dùng [AppDependencies.update]; test truyền bản giả.
  final UpdateRepository? repository;

  @override
  State<UpdateBanner> createState() => _UpdateBannerState();
}

class _UpdateBannerState extends State<UpdateBanner> {
  UpdateRepository get _repo => widget.repository ?? AppDependencies.update;

  StreamSubscription<UpdateStatus>? _statusSub;
  StreamSubscription<bool>? _socketSub;
  UpdateStatus? _status;
  int _epoch = 0;

  @override
  void initState() {
    super.initState();
    _status = _repo.statusFor(widget.serverAddress);
    _subscribe();
    if (_status == null) {
      unawaited(_sync());
    }
  }

  @override
  void didUpdateWidget(covariant UpdateBanner oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.repository != widget.repository) {
      _statusSub?.cancel();
      _socketSub?.cancel();
      _subscribe();
    }
    if (oldWidget.serverAddress != widget.serverAddress ||
        oldWidget.repository != widget.repository) {
      _epoch++;
      setState(() => _status = _repo.statusFor(widget.serverAddress));
      unawaited(_sync());
    }
  }

  @override
  void dispose() {
    _statusSub?.cancel();
    _socketSub?.cancel();
    super.dispose();
  }

  void _subscribe() {
    _statusSub = _repo.statusStream.listen((incoming) {
      if (!mounted) return;
      setState(() => _status = incoming);
    });
    _socketSub = _repo.socketConnectedStream.listen((connected) {
      if (!mounted || !connected) return;
      unawaited(_sync());
    });
  }

  Future<void> _sync() async {
    final epoch = _epoch;
    if (widget.serverAddress.trim().isEmpty) return;
    try {
      final fetched = await _repo.fetchStatus(widget.serverAddress);
      if (!mounted || epoch != _epoch) return;
      if (fetched.ok || fetched.currentVersion.isNotEmpty) {
        setState(() => _status = fetched);
      }
    } catch (_) {
      // Không hiện lỗi ở sidebar banner để tránh nhiễu khi đang ngoại tuyến.
    }
  }

  String _labelFor(UpdateStatus status) {
    final version = status.latestVersion ?? '';
    return switch (status.state) {
      UpdatePhase.available || UpdatePhase.ready =>
        version.isNotEmpty ? 'Có bản mới $version' : 'Có bản cập nhật mới',
      UpdatePhase.downloading =>
        status.progress?.percent != null
            ? 'Đang tải bản mới ${status.progress!.percent}%'
            : 'Đang tải bản cập nhật…',
      UpdatePhase.installing => 'Đang cài bản cập nhật…',
      UpdatePhase.restarting => 'Đang khởi động lại…',
      UpdatePhase.idle || UpdatePhase.checking || UpdatePhase.failed => '',
    };
  }

  @override
  Widget build(BuildContext context) {
    final status = _status;
    final visible = status != null && status.shouldShowBanner;
    final reduceMotion = reduceMotionOf(context);
    final duration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 200);
    final scheme = context.scheme;
    final statusColors = context.status;
    final textTheme = Theme.of(context).textTheme;

    final accent = status?.mandatory == true
        ? statusColors.warning
        : scheme.primary;

    final Widget content = !visible
        ? const SizedBox.shrink()
        : Padding(
            padding: const EdgeInsets.fromLTRB(10, 4, 10, 4),
            child: Material(
              color: accent.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(8),
              child: InkWell(
                key: const ValueKey('sidebar-update-banner'),
                borderRadius: BorderRadius.circular(8),
                onTap: widget.onTap,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 7,
                  ),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: accent.withValues(alpha: 0.4)),
                  ),
                  child: Row(
                    children: [
                      Container(
                        width: 7,
                        height: 7,
                        decoration: BoxDecoration(
                          color: accent,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          _labelFor(status),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.labelSmall?.copyWith(
                            color: accent,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      const SizedBox(width: 4),
                      Icon(
                        Icons.chevron_right_rounded,
                        size: 15,
                        color: accent,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );

    if (reduceMotion) return content;
    return AnimatedSize(
      duration: duration,
      alignment: Alignment.bottomCenter,
      child: content,
    );
  }
}

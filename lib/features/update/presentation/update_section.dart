import 'dart:async';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_linear_progress.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/ssh/presentation/ssh_password_dialog.dart';
import 'package:muop_agent/features/update/domain/update_entities.dart';
import 'package:muop_agent/features/update/domain/update_repository.dart';

Future<String?> _defaultAppVersionLoader() async {
  try {
    final info = await PackageInfo.fromPlatform();
    final version = info.version.trim();
    return version.isEmpty ? null : version;
  } catch (_) {
    return null;
  }
}

Future<bool> _defaultUrlLauncher(Uri uri) =>
    launchUrl(uri, mode: LaunchMode.externalApplication);

enum _UpdateBusyAction { checking, downloading, cancelling, applying }

/// Mục Cập nhật OTA trong Cài đặt -> tab Máy chủ (đặt sau cấu hình máy chủ).
///
/// Tuân thủ nguyên tắc UI/UX:
/// - Phản hồi bận ngay khi bấm trước khi máy chủ trả lời; không cập nhật dữ liệu lạc quan.
/// - Mọi chuyển trạng thái đổi tại chỗ bằng `AnimatedSize` + `AnimatedSwitcher`, tôn trọng `reduceMotionOf`.
/// - Sau mỗi thao tác đều đối soát trạng thái thật bằng `GET /api/update/status`.
/// - Khi `restarting` hoặc mất socket trong lúc `installing`, giữ trạng thái đang cập nhật (không báo mất kết nối)
///   và tự gọi `GET /api/update/status` khi kết nối lại để hiện 'Đã cập nhật lên X'.
class UpdateSection extends StatefulWidget {
  const UpdateSection({
    super.key,
    required this.serverAddress,
    this.repository,
    this.appVersionLoader,
    this.urlLauncher,
    this.platformOverride,
    this.isWebOverride,
  });

  final String serverAddress;

  /// Mặc định dùng [AppDependencies.update]; test truyền repository giả.
  final UpdateRepository? repository;

  /// Nguồn đọc phiên bản của ứng dụng đang chạy; mặc định dùng `PackageInfo.fromPlatform()`.
  final Future<String?> Function()? appVersionLoader;

  /// Mở liên kết ngoài (vd tải APK trên Android); mặc định dùng `launchUrl`.
  final Future<bool> Function(Uri uri)? urlLauncher;

  /// Cho phép giả lập nền tảng (Android / Linux / macOS) trong widget test.
  final TargetPlatform? platformOverride;

  /// Cho phép giả lập môi trường Web trong widget test.
  final bool? isWebOverride;

  @override
  State<UpdateSection> createState() => _UpdateSectionState();
}

class _UpdateSectionState extends State<UpdateSection> {
  UpdateRepository get _repo => widget.repository ?? AppDependencies.update;


  StreamSubscription<UpdateStatus>? _statusSub;
  StreamSubscription<bool>? _socketSub;

  UpdateStatus? _status;
  bool _initialLoading = true;
  String? _loadError;
  String? _actionError;
  String? _blockedReasonOverride;

  _UpdateBusyAction? _busyAction;
  bool _savingConfig = false;

  bool _autoCheckDraft = false;
  bool _configDirty = false;
  bool _configInitialized = false;

  bool _expectingRestart = false;
  bool _socketLostWhileUpdating = false;
  String? _justUpdatedVersion;

  String? _appVersion;
  bool _copiedCommand = false;
  Timer? _copiedResetTimer;

  int _epoch = 0;

  bool get _anyBusy => _busyAction != null || _savingConfig;

  @override
  void initState() {
    super.initState();
    final cached = _repo.statusFor(widget.serverAddress);
    if (cached != null) {
      _applyIncomingStatus(cached, notify: false);
      _initialLoading = false;
    }
    _subscribe();
    unawaited(_loadAppVersion());
    unawaited(_reconcileStatus(initial: cached == null));
  }

  @override
  void didUpdateWidget(covariant UpdateSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.repository != widget.repository) {
      _statusSub?.cancel();
      _socketSub?.cancel();
      _subscribe();
    }
    if (oldWidget.serverAddress != widget.serverAddress ||
        oldWidget.repository != widget.repository) {
      _epoch++;
      final cached = _repo.statusFor(widget.serverAddress);
      setState(() {
        _status = null;
        _initialLoading = cached == null;
        _loadError = null;
        _actionError = null;
        _blockedReasonOverride = null;
        _busyAction = null;
        _savingConfig = false;
        _configDirty = false;
        _configInitialized = false;
        _expectingRestart = false;
        _socketLostWhileUpdating = false;
        _justUpdatedVersion = null;
        if (cached != null) {
          _applyIncomingStatus(cached, notify: false);
        }
      });
      unawaited(_reconcileStatus(initial: cached == null));
    }
  }

  @override
  void dispose() {
    _statusSub?.cancel();
    _socketSub?.cancel();
    _copiedResetTimer?.cancel();
    super.dispose();
  }

  void _subscribe() {
    _statusSub = _repo.statusStream.listen((incoming) {
      if (!mounted) return;
      _applyIncomingStatus(incoming, notify: true);
    });
    _socketSub = _repo.socketConnectedStream.listen(_onSocketConnectionChanged);
  }

  Future<void> _loadAppVersion() async {
    final loader = widget.appVersionLoader ?? _defaultAppVersionLoader;
    final version = await loader();
    if (!mounted) return;
    setState(() => _appVersion = version?.trim());
  }

  void _onSocketConnectionChanged(bool connected) {
    if (!mounted) return;
    final phase = _status?.state;
    if (!connected) {
      if (_expectingRestart ||
          phase == UpdatePhase.installing ||
          phase == UpdatePhase.restarting) {
        setState(() {
          _expectingRestart = true;
          _socketLostWhileUpdating = true;
          _loadError = null;
          _actionError = null;
        });
      }
      return;
    }

    // Kết nối lại sau khi khởi động lại hoặc mất kết nối: luôn đối soát trạng thái thật bằng GET.
    unawaited(_reconcileStatus(afterReconnect: true));
  }

  void _applyIncomingStatus(UpdateStatus incoming, {required bool notify}) {
    final wasUpdating =
        _expectingRestart ||
        _socketLostWhileUpdating ||
        _status?.isUpdating == true;

    void apply() {
      _status = incoming;
      _initialLoading = false;
      _loadError = null;

      if (incoming.isUpdating) {
        _expectingRestart = true;
        _justUpdatedVersion = null;
        _blockedReasonOverride = null;
      } else if (incoming.state == UpdatePhase.failed) {
        _expectingRestart = false;
        _socketLostWhileUpdating = false;
        _justUpdatedVersion = null;
      } else if (wasUpdating && incoming.ok && !incoming.isUpdating) {
        _expectingRestart = false;
        _socketLostWhileUpdating = false;
        if (incoming.currentVersion.isNotEmpty) {
          _justUpdatedVersion = incoming.currentVersion;
        }
        _actionError = null;
        _blockedReasonOverride = null;
      }

      if (incoming.state != UpdatePhase.ready) {
        _blockedReasonOverride = null;
      } else if (incoming.blockedReason != null) {
        _blockedReasonOverride = incoming.blockedReason;
      }

      if (!_configDirty || !_configInitialized) {
        _autoCheckDraft = incoming.config.autoCheck;
        _configInitialized = true;
      }
    }

    if (notify && mounted) {
      setState(apply);
    } else {
      apply();
    }
  }

  Future<void> _reconcileStatus({
    bool initial = false,
    bool afterReconnect = false,
  }) async {
    final epoch = _epoch;
    if (initial && mounted) {
      setState(() {
        _initialLoading = true;
        _loadError = null;
      });
    }
    try {
      final fetched = await _repo.fetchStatus(widget.serverAddress);
      if (!mounted || epoch != _epoch) return;
      if (fetched.ok || fetched.currentVersion.isNotEmpty) {
        _applyIncomingStatus(fetched, notify: true);
      } else if (_expectingRestart || _socketLostWhileUpdating) {
        // Máy chủ đang khởi động lại nên GET có thể tạm lỗi — không báo mất kết nối.
        setState(() {
          _initialLoading = false;
          _socketLostWhileUpdating = true;
          _loadError = null;
        });
      } else if (_status == null) {
        setState(() {
          _initialLoading = false;
          _loadError =
              fetched.error ?? 'Không tải được trạng thái cập nhật từ máy chủ.';
        });
      } else if (afterReconnect && fetched.error != null) {
        setState(() {
          _loadError = fetched.error;
        });
      }
    } catch (_) {
      if (!mounted || epoch != _epoch) return;
      if (_expectingRestart || _socketLostWhileUpdating) {
        setState(() {
          _initialLoading = false;
          _socketLostWhileUpdating = true;
          _loadError = null;
        });
      } else if (_status == null) {
        setState(() {
          _initialLoading = false;
          _loadError = 'Không kết nối được máy chủ để kiểm tra cập nhật.';
        });
      }
    }
  }

  Future<void> _runStatusAction(
    _UpdateBusyAction action,
    Future<UpdateStatus> Function() request,
    String fallbackError,
  ) async {
    if (_anyBusy) return;
    final epoch = _epoch;
    setState(() {
      _busyAction = action;
      _actionError = null;
      _justUpdatedVersion = null;
      if (action != _UpdateBusyAction.applying) {
        _blockedReasonOverride = null;
      }
    });
    try {
      final res = await request();
      if (!mounted || epoch != _epoch) return;
      if (res.ok) {
        _applyIncomingStatus(res, notify: true);
      } else {
        setState(() {
          _actionError = res.error ?? fallbackError;
        });
      }
    } catch (_) {
      if (!mounted || epoch != _epoch) return;
      setState(() => _actionError = fallbackError);
    } finally {
      if (mounted && epoch == _epoch) {
        await _reconcileStatus();
      }
      if (mounted && epoch == _epoch) {
        setState(() => _busyAction = null);
      }
    }
  }

  Future<void> _checkUpdate() => _runStatusAction(
    _UpdateBusyAction.checking,
    () => _repo.checkUpdate(widget.serverAddress),
    'Không kiểm tra được bản cập nhật. Thử lại sau.',
  );

  Future<void> _downloadUpdate() => _runStatusAction(
    _UpdateBusyAction.downloading,
    () => _repo.downloadUpdate(widget.serverAddress),
    'Không bắt đầu tải bản cập nhật được. Thử lại sau.',
  );

  Future<void> _cancelUpdate() => _runStatusAction(
    _UpdateBusyAction.cancelling,
    () => _repo.cancelUpdate(widget.serverAddress),
    'Không hủy được tiến trình cập nhật. Thử lại sau.',
  );

  Future<void> _applyUpdate({bool force = false}) async {
    if (_anyBusy) return;
    final epoch = _epoch;
    setState(() {
      _busyAction = _UpdateBusyAction.applying;
      _actionError = null;
      _justUpdatedVersion = null;
      if (force) _blockedReasonOverride = null;
    });

    String? password;
    var savePassword = false;
    try {
      for (var attempt = 0; attempt < 5; attempt++) {
        final res = await _repo.applyUpdate(
          widget.serverAddress,
          password: password,
          savePassword: savePassword,
          force: force,
        );
        if (!mounted || epoch != _epoch) return;

        if (res.status != null) {
          _applyIncomingStatus(res.status!, notify: true);
        }

        if (res.needsPassword) {
          final input = await showSshPasswordDialog(
            context,
            hostName: 'Cài đặt cập nhật máy chủ',
            address: widget.serverAddress,
            hint: res.error,
            kind: res.passwordKind ?? 'sudo',
          );
          if (!mounted || epoch != _epoch) return;
          if (input == null) {
            break;
          }
          password = input.password;
          savePassword = input.save;
          continue;
        }

        if (res.isBlocked) {
          setState(() {
            _blockedReasonOverride =
                res.blockedReason ??
                res.error ??
                'Đang có lượt xử lý chạy trên máy chủ.';
          });
          break;
        }

        if (!res.ok) {
          setState(() {
            _actionError =
                res.error ?? 'Không thể cài đặt bản cập nhật. Thử lại sau.';
          });
          break;
        }

        // Thành công: máy chủ sẽ cài và khởi động lại.
        setState(() {
          _expectingRestart = true;
          _blockedReasonOverride = null;
          _actionError = null;
        });
        break;
      }
    } catch (_) {
      if (!mounted || epoch != _epoch) return;
      if (!_expectingRestart) {
        setState(
          () => _actionError = 'Không gửi được lệnh cài đặt cập nhật.',
        );
      }
    } finally {
      if (mounted && epoch == _epoch) {
        await _reconcileStatus();
      }
      if (mounted && epoch == _epoch) {
        setState(() => _busyAction = null);
      }
    }
  }

  Future<void> _confirmForceApply() async {
    if (_anyBusy) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Cài dù đang chạy?'),
        content: const Text(
          'Máy chủ đang có lượt xử lý hoạt động. Cài đặt ngay có thể làm gián đoạn các lượt đang chạy và khởi động lại máy chủ.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Hủy'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Cài ngay'),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) {
      await _applyUpdate(force: true);
    }
  }

  Future<void> _saveConfig() async {
    if (_anyBusy) return;
    final epoch = _epoch;
    // URL cập nhật cố định theo bản build: chỉ gửi autoCheck, giữ nguyên URL hiện tại.
    final nextConfig = UpdateConfig(
      url: _status?.config.url ?? '',
      autoCheck: _autoCheckDraft,
    );
    setState(() {
      _savingConfig = true;
      _actionError = null;
    });
    try {
      final res = await _repo.saveConfig(widget.serverAddress, nextConfig);
      if (!mounted || epoch != _epoch) return;
      if (res.ok) {
        setState(() {
          _configDirty = false;
          _autoCheckDraft = res.config.autoCheck;
        });
      } else {
        setState(() {
          _actionError =
              res.error ?? 'Không lưu được cấu hình cập nhật. Thử lại sau.';
        });
      }
    } catch (_) {
      if (!mounted || epoch != _epoch) return;
      setState(() => _actionError = 'Không lưu được cấu hình cập nhật.');
    } finally {
      if (mounted && epoch == _epoch) {
        await _reconcileStatus();
      }
      if (mounted && epoch == _epoch) {
        setState(() => _savingConfig = false);
      }
    }
  }

  Future<void> _copyInstallCommand(String command) async {
    await Clipboard.setData(ClipboardData(text: command));
    if (!mounted) return;
    _copiedResetTimer?.cancel();
    setState(() => _copiedCommand = true);
    _copiedResetTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copiedCommand = false);
    });
  }

  Future<void> _openApkUrl(String rawUrl) async {
    final uri = Uri.tryParse(rawUrl);
    if (uri == null) {
      setState(() => _actionError = 'Liên kết tải APK không hợp lệ.');
      return;
    }
    try {
      final launcher = widget.urlLauncher ?? _defaultUrlLauncher;
      final launched = await launcher(uri);
      if (!launched && mounted) {
        setState(() => _actionError = 'Không mở được liên kết tải APK.');
      }
    } catch (_) {
      if (mounted) {
        setState(() => _actionError = 'Không mở được liên kết tải APK.');
      }
    }
  }

  String _formatComponents(UpdateStatus status) {
    final parts = <String>[
      if (status.platform == UpdatePlatform.linux) 'Linux',
      if (status.platform == UpdatePlatform.macos) 'macOS',
      if (status.components.server && status.components.ui)
        'Server + UI'
      else if (status.components.server)
        'Server'
      else if (status.components.ui)
        'UI',
    ];
    return parts.join(' · ');
  }

  String _formatDate(String? raw) {
    if (raw == null || raw.trim().isEmpty) return '';
    final parsed = DateTime.tryParse(raw.trim());
    if (parsed == null) return raw.trim();
    final local = parsed.toLocal();
    final d = local.day.toString().padLeft(2, '0');
    final m = local.month.toString().padLeft(2, '0');
    return '$d/$m/${local.year}';
  }

  String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    const kb = 1024;
    const mb = 1024 * 1024;
    if (bytes >= mb) return '${(bytes / mb).toStringAsFixed(1)} MB';
    if (bytes >= kb) return '${(bytes / kb).toStringAsFixed(0)} KB';
    return '$bytes B';
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final statusColors = context.status;
    final textTheme = Theme.of(context).textTheme;
    final reduceMotion = reduceMotionOf(context);
    final animDuration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 200);
    final status = _status;

    final effectiveBlockedReason =
        status?.blockedReason ?? _blockedReasonOverride;

    return Container(
      key: const ValueKey('update-section-card'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Tiêu đề & phiên bản hiện tại
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                Icons.system_update_alt_rounded,
                size: 18,
                color: scheme.primary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Cập nhật máy chủ',
                      style: textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      status != null && status.currentVersion.isNotEmpty
                          ? 'Phiên bản hiện tại: ${status.currentVersion}'
                          : 'Phiên bản hiện tại: Chưa rõ',
                      key: const ValueKey('update-current-version'),
                      style: textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    if (status != null && _formatComponents(status).isNotEmpty)
                      Text(
                        _formatComponents(status),
                        style: textTheme.labelSmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),

          // Khu vực trạng thái chuyển đổi tại chỗ (tôn trọng reduceMotionOf;
          // không bọc AnimatedSize với Duration.zero vì RenderAnimatedSize sẽ tự mutate trong performLayout).
          Builder(
            builder: (context) {
              final statusChild = _buildStatusBody(
                context,
                status: status,
                blockedReason: effectiveBlockedReason,
                scheme: scheme,
                statusColors: statusColors,
                textTheme: textTheme,
              );
              if (reduceMotion) return statusChild;
              return AnimatedSize(
                duration: animDuration,
                alignment: Alignment.topCenter,
                child: AnimatedSwitcher(
                  duration: animDuration,
                  layoutBuilder: (currentChild, previousChildren) => Stack(
                    alignment: Alignment.topLeft,
                    children: [
                      ...previousChildren,
                      ?currentChild,
                    ],
                  ),
                  child: statusChild,
                ),
              );
            },
          ),

          // Thông báo lỗi thao tác (nếu có và không trùng lỗi tải)
          if (_actionError != null && _actionError != _loadError) ...[
            const SizedBox(height: 8),
            Container(
              key: const ValueKey('update-action-error'),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: scheme.errorContainer.withValues(alpha: 0.45),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: scheme.error.withValues(alpha: 0.45),
                ),
              ),
              child: Text(
                _actionError!,
                style: textTheme.bodySmall?.copyWith(color: scheme.error),
              ),
            ),
          ],

          // Cảnh báo khi ứng dụng trên máy khách cũ hơn máy chủ
          if (status != null &&
              isAppOlderThanServer(_appVersion, status.currentVersion)) ...[
            const SizedBox(height: 10),
            _buildClientOutdatedNotice(
              context,
              appVersion: _appVersion!,
              status: status,
              scheme: scheme,
              statusColors: statusColors,
              textTheme: textTheme,
            ),
          ],

          const Divider(height: 22),

          // Cấu hình: tự động kiểm tra + địa chỉ manifest + nút Lưu
          _buildConfigControls(
            context,
            scheme: scheme,
            textTheme: textTheme,
          ),
        ],
      ),
    );
  }

  Widget _buildStatusBody(
    BuildContext context, {
    required UpdateStatus? status,
    required String? blockedReason,
    required ColorScheme scheme,
    required AppStatusColors statusColors,
    required TextTheme textTheme,
  }) {
    if (status == null && _initialLoading) {
      return Padding(
        key: const ValueKey('update-state-loading'),
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          children: [
            const ThrottledSpinner(size: 14, strokeWidth: 2),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                'Đang tải trạng thái cập nhật…',
                style: textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      );
    }

    if (status == null && _loadError != null) {
      return Column(
        key: const ValueKey('update-state-load-error'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            _loadError!,
            style: textTheme.bodySmall?.copyWith(color: scheme.error),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              OutlinedButton.icon(
                key: const ValueKey('update-retry-load-btn'),
                onPressed: _anyBusy
                    ? null
                    : () => unawaited(_reconcileStatus(initial: true)),
                icon: const Icon(Icons.refresh_rounded, size: 16),
                label: const Text('Thử lại'),
              ),
            ],
          ),
        ],
      );
    }

    final current = status ?? const UpdateStatus();

    // Đang khởi động lại hoặc mất socket trong lúc đang cài đặt -> coi là đang cập nhật.
    if (current.state == UpdatePhase.restarting ||
        (_socketLostWhileUpdating &&
            (_expectingRestart || current.state == UpdatePhase.installing))) {
      return Column(
        key: const ValueKey('update-state-restarting'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const ThrottledSpinner(size: 14, strokeWidth: 2),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Đang khởi động lại, tự kết nối lại…',
                  style: textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                    color: scheme.primary,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          const ThrottledLinearProgress(minHeight: 4),
        ],
      );
    }

    switch (current.state) {
      case UpdatePhase.idle:
        final updatedVersion = _justUpdatedVersion;
        return Column(
          key: ValueKey('update-state-idle-${updatedVersion ?? ''}'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(
                  Icons.check_circle_rounded,
                  size: 16,
                  color: statusColors.success,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    updatedVersion != null
                        ? 'Đã cập nhật lên $updatedVersion'
                        : 'Đã là bản mới nhất',
                    style: textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                      color: statusColors.success,
                    ),
                  ),
                ),
              ],
            ),
            if (current.checkedAt != null && updatedVersion == null) ...[
              const SizedBox(height: 2),
              Text(
                'Kiểm tra gần nhất: ${_formatDate(current.checkedAt)}',
                style: textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [_buildCheckButton()],
            ),
          ],
        );

      case UpdatePhase.checking:
        return Column(
          key: const ValueKey('update-state-checking'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const ThrottledSpinner(size: 14, strokeWidth: 2),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Đang kiểm tra cập nhật…',
                    style: textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            const ThrottledLinearProgress(minHeight: 4),
          ],
        );

      case UpdatePhase.available:
        final version = current.latestVersion ?? '';
        final dateText = _formatDate(current.publishedAt);
        return Column(
          key: ValueKey('update-state-available-$version'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              spacing: 6,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  version.isNotEmpty
                      ? 'Có bản $version'
                      : 'Có bản cập nhật mới',
                  style: textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                    color: scheme.primary,
                  ),
                ),
                if (current.mandatory)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: statusColors.warning.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(
                        color: statusColors.warning.withValues(alpha: 0.5),
                      ),
                    ),
                    child: Text(
                      'Bắt buộc',
                      style: textTheme.labelSmall?.copyWith(
                        color: statusColors.warning,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                if (dateText.isNotEmpty)
                  Text(
                    dateText,
                    style: textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
            if (current.notes.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                current.notes,
                style: textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.icon(
                  key: const ValueKey('update-download-btn'),
                  onPressed: _anyBusy ? null : _downloadUpdate,
                  icon: _busyAction == _UpdateBusyAction.downloading
                      ? ThrottledSpinner(
                          size: 14,
                          strokeWidth: 2,
                          color: scheme.onPrimary,
                        )
                      : const Icon(Icons.download_rounded, size: 16),
                  label: Text(
                    _busyAction == _UpdateBusyAction.downloading
                        ? 'Đang tải…'
                        : 'Tải về',
                  ),
                ),
                _buildCheckButton(),
              ],
            ),
          ],
        );

      case UpdatePhase.downloading:
        final progress = current.progress;
        final percent = progress?.percent;
        final fraction = progress?.fraction;
        final label = percent != null ? 'Đang tải $percent%' : 'Đang tải…';
        final sizeDetail =
            progress != null && progress.totalBytes > 0
            ? '${_formatBytes(progress.downloadedBytes)} / ${_formatBytes(progress.totalBytes)}'
            : null;
        return Column(
          key: const ValueKey('update-state-downloading'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    label,
                    style: textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (sizeDetail != null)
                  Text(
                    sizeDetail,
                    style: textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            if (fraction != null)
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: LinearProgressIndicator(
                  key: const ValueKey('update-download-progress'),
                  value: fraction,
                  minHeight: 4,
                ),
              )
            else
              const ThrottledLinearProgress(
                key: ValueKey('update-download-progress-indeterminate'),
                minHeight: 4,
              ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [_buildCancelButton()],
            ),
          ],
        );

      case UpdatePhase.ready:
        final version = current.latestVersion ?? '';
        final dateText = _formatDate(current.publishedAt);
        final isBlocked = blockedReason != null && blockedReason.isNotEmpty;
        return Column(
          key: ValueKey('update-state-ready-$version'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(
                  Icons.inventory_2_rounded,
                  size: 16,
                  color: statusColors.success,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    version.isNotEmpty
                        ? 'Đã tải, sẵn sàng cài ($version)'
                        : 'Đã tải, sẵn sàng cài',
                    style: textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: statusColors.success,
                    ),
                  ),
                ),
              ],
            ),
            if (dateText.isNotEmpty || current.notes.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                [
                  if (dateText.isNotEmpty) dateText,
                  if (current.notes.isNotEmpty) current.notes,
                ].join(' · '),
                style: textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
            if (isBlocked) ...[
              const SizedBox(height: 8),
              Container(
                key: const ValueKey('update-blocked-banner'),
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: statusColors.warning.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: statusColors.warning.withValues(alpha: 0.45),
                  ),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      Icons.warning_amber_rounded,
                      size: 16,
                      color: statusColors.warning,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        blockedReason,
                        style: textTheme.bodySmall?.copyWith(
                          color: statusColors.warning,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.icon(
                  key: const ValueKey('update-install-btn'),
                  onPressed: (_anyBusy || isBlocked)
                      ? null
                      : () => unawaited(_applyUpdate()),
                  icon: _busyAction == _UpdateBusyAction.applying
                      ? ThrottledSpinner(
                          size: 14,
                          strokeWidth: 2,
                          color: scheme.onPrimary,
                        )
                      : const Icon(Icons.install_desktop_rounded, size: 16),
                  label: Text(
                    _busyAction == _UpdateBusyAction.applying
                        ? 'Đang cài…'
                        : 'Cài đặt',
                  ),
                ),
                if (isBlocked)
                  OutlinedButton.icon(
                    key: const ValueKey('update-force-install-btn'),
                    onPressed: _anyBusy ? null : _confirmForceApply,
                    icon: const Icon(Icons.bolt_rounded, size: 16),
                    label: const Text('Cài dù đang chạy'),
                  ),
                _buildCancelButton(),
              ],
            ),
          ],
        );

      case UpdatePhase.installing:
        return Column(
          key: const ValueKey('update-state-installing'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const ThrottledSpinner(size: 14, strokeWidth: 2),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Đang cài…',
                    style: textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                      color: scheme.primary,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            const ThrottledLinearProgress(minHeight: 4),
          ],
        );

      case UpdatePhase.restarting:
        return const SizedBox.shrink();

      case UpdatePhase.failed:
        final errText = current.error ?? 'Lỗi không xác định';
        return Column(
          key: ValueKey('update-state-failed-$errText'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.error_outline_rounded,
                  size: 16,
                  color: scheme.error,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    'Cập nhật thất bại: $errText',
                    style: textTheme.bodySmall?.copyWith(
                      color: scheme.error,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.icon(
                  key: const ValueKey('update-retry-btn'),
                  onPressed: _anyBusy ? null : _checkUpdate,
                  icon: _busyAction == _UpdateBusyAction.checking
                      ? ThrottledSpinner(
                          size: 14,
                          strokeWidth: 2,
                          color: scheme.onPrimary,
                        )
                      : const Icon(Icons.refresh_rounded, size: 16),
                  label: Text(
                    _busyAction == _UpdateBusyAction.checking
                        ? 'Đang kiểm tra…'
                        : 'Thử lại',
                  ),
                ),
              ],
            ),
          ],
        );
    }
  }

  Widget _buildCheckButton() {
    final busyHere = _busyAction == _UpdateBusyAction.checking;
    return OutlinedButton.icon(
      key: const ValueKey('update-check-btn'),
      onPressed: _anyBusy ? null : _checkUpdate,
      icon: busyHere
          ? const ThrottledSpinner(size: 14, strokeWidth: 2)
          : const Icon(Icons.sync_rounded, size: 16),
      label: Text(busyHere ? 'Đang kiểm tra…' : 'Kiểm tra ngay'),
    );
  }

  Widget _buildCancelButton() {
    final busyHere = _busyAction == _UpdateBusyAction.cancelling;
    return OutlinedButton.icon(
      key: const ValueKey('update-cancel-btn'),
      onPressed: _anyBusy ? null : _cancelUpdate,
      icon: busyHere
          ? const ThrottledSpinner(size: 14, strokeWidth: 2)
          : const Icon(Icons.close_rounded, size: 16),
      label: Text(busyHere ? 'Đang hủy…' : 'Hủy'),
    );
  }

  Widget _buildClientOutdatedNotice(
    BuildContext context, {
    required String appVersion,
    required UpdateStatus status,
    required ColorScheme scheme,
    required AppStatusColors statusColors,
    required TextTheme textTheme,
  }) {
    final isWeb = widget.isWebOverride ?? kIsWeb;
    final platform = widget.platformOverride ?? defaultTargetPlatform;
    final isAndroid = !isWeb && platform == TargetPlatform.android;
    final isDesktop =
        !isWeb &&
        (platform == TargetPlatform.linux ||
            platform == TargetPlatform.macOS ||
            platform == TargetPlatform.windows);
    final installCommand = status.installCommand;
    final apkUrl = status.apkUrl;

    return Container(
      key: const ValueKey('update-client-outdated-notice'),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: statusColors.warning.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: statusColors.warning.withValues(alpha: 0.4),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                Icons.info_outline_rounded,
                size: 16,
                color: statusColors.warning,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  'Ứng dụng này là $appVersion, máy chủ là ${status.currentVersion}',
                  style: textTheme.bodySmall?.copyWith(
                    color: scheme.onSurface,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          if (isDesktop &&
              installCommand != null &&
              installCommand.isNotEmpty) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: scheme.outlineVariant),
              ),
              child: SelectableText(
                installCommand,
                key: const ValueKey('update-install-command'),
                style: textTheme.bodySmall?.copyWith(
                  fontFamily: 'monospace',
                  color: scheme.onSurface,
                ),
              ),
            ),
            const SizedBox(height: 6),
            Align(
              alignment: Alignment.centerLeft,
              child: OutlinedButton.icon(
                key: const ValueKey('update-copy-command-btn'),
                onPressed: () => unawaited(_copyInstallCommand(installCommand)),
                icon: Icon(
                  _copiedCommand ? Icons.check_rounded : Icons.copy_rounded,
                  size: 15,
                ),
                label: Text(_copiedCommand ? 'Đã sao chép' : 'Sao chép'),
              ),
            ),
          ],
          if (isAndroid && apkUrl != null && apkUrl.isNotEmpty) ...[
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: FilledButton.icon(
                key: const ValueKey('update-open-apk-btn'),
                onPressed: () => unawaited(_openApkUrl(apkUrl)),
                icon: const Icon(Icons.android_rounded, size: 16),
                label: const Text('Tải APK mới'),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildConfigControls(
    BuildContext context, {
    required ColorScheme scheme,
    required TextTheme textTheme,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                'Tự động kiểm tra cập nhật',
                style: textTheme.bodyMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            Switch(
              key: const ValueKey('update-autocheck-switch'),
              value: _autoCheckDraft,
              onChanged: _savingConfig
                  ? null
                  : (v) => setState(() {
                      _autoCheckDraft = v;
                      _configDirty = true;
                    }),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Text(
              'Địa chỉ cập nhật',
              style: textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                _status?.config.url.isNotEmpty == true
                    ? _status!.config.url
                    : 'Chưa có',
                key: const ValueKey('update-fixed-url-text'),
                style: textTheme.bodySmall?.copyWith(
                  color: scheme.onSurface,
                ),
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Align(
          alignment: Alignment.centerRight,
          child: FilledButton.tonalIcon(
            key: const ValueKey('update-save-config-btn'),
            onPressed: _anyBusy ? null : _saveConfig,
            icon: _savingConfig
                ? const ThrottledSpinner(size: 14, strokeWidth: 2)
                : const Icon(Icons.save_outlined, size: 16),
            label: Text(_savingConfig ? 'Đang lưu…' : 'Lưu'),
          ),
        ),
      ],
    );
  }
}

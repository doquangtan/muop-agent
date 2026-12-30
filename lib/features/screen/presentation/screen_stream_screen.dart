import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/state/server_address_provider.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/glass_scaffold.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/desktop/domain/desktop_entities.dart';
import 'package:muop_agent/features/desktop/domain/desktop_repository.dart';
import 'package:muop_agent/features/screen/domain/remote_host_check.dart';
import 'package:muop_agent/features/screen/domain/screen_entities.dart';
import 'package:muop_agent/features/screen/domain/screen_repository.dart';
import 'package:muop_agent/features/screen/presentation/desktop_hybrid_panel.dart';
import 'package:muop_agent/features/screen/presentation/remote_control_surface.dart';
import 'package:muop_agent/features/screen/presentation/remote_keyboard_bar.dart';
import 'package:muop_agent/features/screen/presentation/screen_unlock_sheet.dart';
import 'package:muop_agent/features/screen/presentation/screen_window_picker_sheet.dart';
import 'package:muop_agent/features/screen/presentation/tile_canvas_controller.dart';
import 'package:muop_agent/features/settings/presentation/settings_screen.dart';

/// Màn hình máy chủ đang được quay, hỗ trợ điều khiển chuột/bàn phím từ xa khi kết nối sang
/// thiết bị khác không phải IP máy hiện tại.
class ScreenStreamScreen extends ConsumerWidget {
  const ScreenStreamScreen({
    super.key,
    this.repository,
    this.desktopRepository,
  });

  /// Cho phép test truyền repository giả; mặc định dùng [AppDependencies.screen]
  final ScreenRepository? repository;

  /// Cho phép test truyền desktop repository giả; mặc định dùng [AppDependencies.desktop]
  final DesktopRepository? desktopRepository;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final address = ref.watch(serverAddressProvider);
    return _ScreenStreamView(
      key: ValueKey(address),
      serverAddress: address,
      mainRepository: repository ?? AppDependencies.screen,
      desktopRepository: desktopRepository ?? AppDependencies.desktop,
    );
  }
}

class _ScreenStreamView extends StatefulWidget {
  const _ScreenStreamView({
    super.key,
    required this.serverAddress,
    required this.mainRepository,
    required this.desktopRepository,
  });

  final String serverAddress;
  final ScreenRepository mainRepository;
  final DesktopRepository desktopRepository;

  @override
  State<_ScreenStreamView> createState() => _ScreenStreamViewState();
}

class _ScreenStreamViewState extends State<_ScreenStreamView> {
  ScreenRepository get _activeRepo => widget.mainRepository;

  late ScreenStatus _status;
  StreamSubscription<ScreenStatus>? _statusSub;
  StreamSubscription<ScreenTileUpdate>? _frameSub;
  StreamSubscription<bool>? _remoteSub;
  StreamSubscription<PointerBlockedEvent>? _inputBlockedSub;

  /// Controller giữ ảnh nền 1080p + lưới ô bẩn; sống suốt vòng đời màn hình nên bật/tắt Remote Control
  /// hay Phóng to/Thu nhỏ không bao giờ bị đen màn hình.
  final TileCanvasController _canvasController = TileCanvasController();
  double? _frameAspectRatio;
  int? _lastActiveScreen;
  int _lastTileSeq = -1;

  /// Đang xem toàn màn hình (khung chiếm cả màn hình, có zoom)
  bool _zoomed = false;

  /// Thanh công cụ nổi ở chế độ toàn màn hình: vị trí kéo (so với góc trên phải) và trạng thái thu nhỏ
  Offset _fsBarOffset = Offset.zero;
  bool _fsBarCollapsed = false;
  final GlobalKey _fsBarKey = GlobalKey(debugLabel: 'FullscreenToolbar');

  /// Danh sách IP cục bộ của máy chạy app + xác nhận từ máy đang xem
  List<String> _localIps = const [];
  bool _localIpsLoaded = false;
  bool? _serverIsRemote;

  /// Trạng thái điều khiển chuột & bàn phím
  bool _controlling = false;
  bool _showKeyboardBar = false;
  bool _rightClickNextTap = false;

  /// Gửi vị trí khi chỉ rê chuột. Mặc định tắt vì mỗi lần gửi làm con trỏ THẬT của máy chủ nhảy theo
  bool _forwardHover = false;
  bool _touchPanZoomMode = false;
  bool _surfaceFocused = false;

  /// Trạng thái đang xin cấp quyền điều khiển trên máy đích
  bool _enablingControl = false;
  String _enableControlError = '';

  /// Trạng thái xin cấp phép dùng chuột (`POST /api/screen/authorize-pointer`) & bị chặn chuột
  bool _authorizingPointer = false;
  int _pointerAuthToken = 0;
  String _pointerDeniedError = '';
  PointerPolicy? _pointerDeniedPolicy;

  /// Bật/tắt ngăn điều khiển Hybrid không chiếm chuột (`desk_*` AT-SPI)
  bool _hybridMode = false;

  /// Trạng thái đang chuyển màn hình / cửa sổ / hủy chờ
  bool _switchingScreen = false;
  bool _stoppingScreen = false;
  int _screenOpEpoch = 0;
  String _switchingScreenLabel = '';
  String _screenSelectError = '';

  final FocusNode _surfaceFocusNode = FocusNode(
    debugLabel: 'RemoteScreenSurface',
  );

  String get _mainDisplayName {
    final host = extractServerHost(widget.serverAddress);
    if (host.isEmpty || host == 'localhost' || host == '127.0.0.1') {
      return 'Máy hiện tại';
    }
    return 'Máy chính ($host)';
  }

  @override
  void initState() {
    super.initState();
    _status = _activeRepo.current;
    _serverIsRemote = _activeRepo.isRemoteClient;
    _attachActiveRepo();
    _loadLocalIps();
  }

  void _attachActiveRepo() {
    final repo = _activeRepo;
    _statusSub?.cancel();
    _remoteSub?.cancel();
    _inputBlockedSub?.cancel();
    _status = repo.current;
    _lastActiveScreen = _status.activeScreen;
    _serverIsRemote = repo.isRemoteClient;
    repo.refresh();
    _statusSub = repo.statusStream.listen((s) {
      if (!mounted) return;
      setState(() {
        _status = s;
        if (s.controlAvailable) {
          _enableControlError = '';
        } else if (_controlling) {
          _stopControlInternal(notifyServer: true);
        }
      });
      _syncPlayback();
    });
    _remoteSub = repo.remoteClientStream.listen((isRemote) {
      if (!mounted) return;
      setState(() {
        _serverIsRemote = isRemote;
        if (!_isRemoteTarget && _controlling) {
          _stopControlInternal(notifyServer: false);
        }
      });
    });
    _inputBlockedSub = repo.inputBlockedStream.listen((event) {
      if (!mounted) return;
      final message = event.error.isNotEmpty
          ? event.error
          : 'Máy chủ đang tắt quyền dùng chuột. Hãy dùng chế độ Không chiếm chuột hoặc bật lại trong Cài đặt.';
      setState(() {
        _pointerAuthToken++;
        _authorizingPointer = false;
        _stopControlInternal(notifyServer: true);
        _pointerDeniedPolicy = event.policy;
        _pointerDeniedError = message;
      });
      _surfaceFocusNode.unfocus();
    });
    _syncPlayback();
  }

  Future<void> _loadLocalIps() async {
    final ips = await widget.mainRepository.localIpAddresses();
    if (!mounted) return;
    setState(() {
      _localIps = ips;
      _localIpsLoaded = true;
      if (!_isRemoteTarget && _controlling) {
        _stopControlInternal(notifyServer: false);
      }
    });
  }

  @override
  void dispose() {
    if (_controlling) {
      _activeRepo.sendInput(RemoteInputEvent.releaseAll());
    }
    // Rời màn hình luôn trả về chiều dọc, kể cả khi đang không phóng to
    _applyOrientation(false);
    _statusSub?.cancel();
    _frameSub?.cancel();
    _remoteSub?.cancel();
    _inputBlockedSub?.cancel();
    _canvasController.dispose();
    _surfaceFocusNode.dispose();
    super.dispose();
  }

  bool get _live => _status.streaming;

  /// Chỉ cho phép điều khiển khi kết nối sang thiết bị khác không phải IP máy hiện tại.
  /// Trước khi đọc xong IP cục bộ (vài ms đầu), tạm giữ `false` để tránh bật nhầm trên máy hiện tại.
  bool get _isRemoteTarget {
    if (!_localIpsLoaded) return false;
    return canUseRemoteControl(
      serverAddress: widget.serverAddress,
      localIps: _localIps,
      serverReportsRemote: _serverIsRemote,
    );
  }

  bool get _controlActive =>
      _controlling && _live && _isRemoteTarget && _status.controlAvailable;

  double get _effectiveAspectRatio => _frameAspectRatio ?? _status.aspectRatio;

  void _stopControlInternal({required bool notifyServer}) {
    final wasControlling = _controlling;
    _controlling = false;
    _showKeyboardBar = false;
    _rightClickNextTap = false;
    _forwardHover = false;
    _touchPanZoomMode = false;
    if (wasControlling && notifyServer) {
      _activeRepo.sendInput(RemoteInputEvent.releaseAll());
    }
  }

  Future<void> _setControlling(bool enabled) async {
    if (!enabled) {
      _pointerAuthToken++;
      setState(() {
        _authorizingPointer = false;
        _stopControlInternal(notifyServer: true);
      });
      _surfaceFocusNode.unfocus();
      return;
    }

    if (_hybridMode ||
        !_live ||
        !_isRemoteTarget ||
        !_status.controlAvailable ||
        _controlling ||
        _authorizingPointer) {
      return;
    }

    final token = ++_pointerAuthToken;
    final targetRepo = _activeRepo;
    // Quy tắc 00.1 & 00.6: phản hồi bận ngay khi bấm, khóa nút chống bấm đúp
    setState(() {
      _authorizingPointer = true;
      _pointerDeniedError = '';
      _pointerDeniedPolicy = null;
    });

    try {
      final auth = await targetRepo.authorizePointer(
        reason: 'Điều khiển màn hình từ ứng dụng',
      );
      if (!mounted || _activeRepo != targetRepo || token != _pointerAuthToken) {
        return;
      }
      if (auth.ok && _live && _isRemoteTarget && _status.controlAvailable) {
        setState(() {
          _authorizingPointer = false;
          _controlling = true;
          _touchPanZoomMode = false;
          _pointerDeniedError = '';
          _pointerDeniedPolicy = null;
        });
        _surfaceFocusNode.requestFocus();
      } else {
        final fallback = auth.policy == PointerPolicy.deny
            ? 'Máy chủ đang tắt quyền dùng chuột. Hãy dùng chế độ Không chiếm chuột hoặc bật lại trong Cài đặt.'
            : 'Chưa được phép dùng chuột trên máy chủ.';
        setState(() {
          _authorizingPointer = false;
          _controlling = false;
          _pointerDeniedPolicy = auth.policy;
          _pointerDeniedError = auth.error.isNotEmpty ? auth.error : fallback;
        });
      }
    } catch (e) {
      if (!mounted || _activeRepo != targetRepo || token != _pointerAuthToken) {
        return;
      }
      setState(() {
        _authorizingPointer = false;
        _controlling = false;
        _pointerDeniedError =
            'Không xin được phép dùng chuột: ${'$e'.replaceFirst('Bad state: ', '')}';
      });
    }
  }

  void _openSettings() {
    Navigator.of(context)
        .push(MaterialPageRoute<void>(builder: (_) => const SettingsScreen()));
  }

  void _switchToHybridMode() {
    _pointerAuthToken++;
    setState(() {
      _authorizingPointer = false;
      _stopControlInternal(notifyServer: true);
      _hybridMode = true;
    });
    _surfaceFocusNode.unfocus();
  }

  Future<void> _requestEnableControl() async {
    if (_enablingControl || !_isRemoteTarget) return;
    // Quy tắc 00.1: phản hồi ngay khi bấm, khoá nút, chờ server xác nhận
    setState(() {
      _enablingControl = true;
      _enableControlError = '';
    });
    final targetRepo = _activeRepo;
    try {
      final latest = await targetRepo.enableControl();
      if (!mounted || _activeRepo != targetRepo) return;
      setState(() {
        _status = latest;
        _enablingControl = false;
        if (!latest.controlAvailable) {
          _enableControlError = latest.controlError.isNotEmpty
              ? latest.controlError
              : 'Chưa bật được quyền điều khiển từ xa trên máy chủ.';
        }
      });
    } catch (e) {
      if (!mounted || _activeRepo != targetRepo) return;
      setState(() {
        _enablingControl = false;
        _enableControlError = '$e'.replaceFirst('Bad state: ', '');
      });
    }
  }

  Future<void> _runScreenOp({
    required String busyLabel,
    required Future<ScreenStatus> Function(ScreenRepository repo) action,
  }) async {
    if (_switchingScreen || _stoppingScreen) return;
    final epoch = ++_screenOpEpoch;
    setState(() {
      _switchingScreen = true;
      _switchingScreenLabel = busyLabel;
      _screenSelectError = '';
    });
    final targetRepo = _activeRepo;
    try {
      final latest = await action(targetRepo);
      if (!mounted || _activeRepo != targetRepo || epoch != _screenOpEpoch) {
        return;
      }
      setState(() {
        _status = latest;
        _switchingScreen = false;
        _switchingScreenLabel = '';
      });
      _syncPlayback();
    } catch (e) {
      if (!mounted || _activeRepo != targetRepo || epoch != _screenOpEpoch) {
        return;
      }
      setState(() {
        _status = targetRepo.current;
        _switchingScreen = false;
        _switchingScreenLabel = '';
        _screenSelectError = '$e'.replaceFirst('Bad state: ', '');
      });
      _syncPlayback();
    }
  }

  Future<void> _selectScreen(int index) {
    if (!_status.isWindowSource && index == _status.activeScreen) {
      return Future.value();
    }
    final seqBeforeSwitch = _lastTileSeq;
    return _runScreenOp(
      busyLabel: 'Đang chuyển sang màn hình #${index + 1}…',
      action: (repo) async {
        final latest = await repo.selectScreen(index);
        if (mounted && _activeRepo == repo && _lastTileSeq == seqBeforeSwitch) {
          // Chưa có khung mới từ màn hình vừa chuyển tới (ví dụ màn hình tĩnh) -> xoá khung cũ
          _canvasController.clear();
          _frameAspectRatio = latest.aspectRatio;
        }
        _lastActiveScreen = latest.activeScreen;
        return latest;
      },
    );
  }

  /// Mở bảng chọn cửa sổ rồi quay riêng cửa sổ đó (máy chủ xác nhận thì mới đổi trạng thái)
  Future<void> _pickWindow() async {
    if (_switchingScreen || _stoppingScreen || _status.starting) return;
    final repo = _activeRepo;
    final picked = await showScreenWindowPicker(
      context,
      repository: repo,
      activeWindowId: _status.isWindowSource ? _status.activeWindow?.id : null,
    );
    if (picked == null || !mounted || _activeRepo != repo) return;
    final seqBeforeSwitch = _lastTileSeq;
    await _runScreenOp(
      busyLabel: 'Đang chuyển sang cửa sổ "${picked.label}"…',
      action: (r) async {
        final latest = await r.selectWindow(picked.id);
        if (mounted && _activeRepo == r && _lastTileSeq == seqBeforeSwitch) {
          _canvasController.clear();
          _frameAspectRatio = latest.aspectRatio;
        }
        return latest;
      },
    );
  }

  /// Rời chế độ cửa sổ, quay lại toàn màn hình
  Future<void> _backToMonitor() {
    final screens = _status.screens;
    final targetIndex = screens.isEmpty
        ? 0
        : (screens.any((s) => s.index == _status.activeScreen)
              ? _status.activeScreen
              : screens.first.index);
    final seqBeforeSwitch = _lastTileSeq;
    return _runScreenOp(
      busyLabel: 'Đang quay lại toàn màn hình…',
      action: (repo) async {
        final latest = await repo.selectScreen(targetIndex);
        if (mounted && _activeRepo == repo && _lastTileSeq == seqBeforeSwitch) {
          _canvasController.clear();
          _frameAspectRatio = latest.aspectRatio;
        }
        _lastActiveScreen = latest.activeScreen;
        return latest;
      },
    );
  }

  /// Hủy ngay cả khi hộp thoại xác nhận trước đó vẫn đang chờ
  Future<void> _stopScreen() async {
    if (_stoppingScreen) return;
    final epoch = ++_screenOpEpoch;
    setState(() {
      _stoppingScreen = true;
      _switchingScreen = false;
      _switchingScreenLabel = '';
      _screenSelectError = '';
    });
    final targetRepo = _activeRepo;
    try {
      final latest = await targetRepo.stopScreen();
      if (!mounted || _activeRepo != targetRepo || epoch != _screenOpEpoch) {
        return;
      }
      setState(() {
        _status = latest;
        _stoppingScreen = false;
      });
      _syncPlayback();
    } catch (e) {
      if (!mounted || _activeRepo != targetRepo || epoch != _screenOpEpoch) {
        return;
      }
      setState(() {
        _stoppingScreen = false;
        _screenSelectError = '$e'.replaceFirst('Bad state: ', '');
      });
    }
  }

  void _sendInput(RemoteInputEvent event) {
    if (!_controlActive) return;
    _activeRepo.sendInput(event);
  }

  Future<void> _openUnlockSheet() async {
    final repo = _activeRepo;
    await showScreenUnlockSheet(
      context,
      repository: repo,
      serverAddress: widget.serverAddress,
      onStatusUpdated: (latest) {
        if (!mounted || _activeRepo != repo) return;
        setState(() => _status = latest);
        _syncPlayback();
      },
    );
  }

  /// Nhận khung khi server đang quay; dừng khi server tắt
  void _syncPlayback() {
    if (!_live) {
      if (_zoomed) _applyOrientation(false);
      _zoomed = false;
      _pointerAuthToken++;
      _authorizingPointer = false;
      _stopControlInternal(notifyServer: true);
      _stopFrames();
      if (mounted) setState(() {});
      return;
    }
    if (_lastActiveScreen != null &&
        _status.activeScreen != _lastActiveScreen) {
      _lastActiveScreen = _status.activeScreen;
      // Chỉ xoá khi kích thước khung đang giữ không khớp màn hình mới (tránh nhấp nháy nếu khung mới đã về trước status)
      if (_canvasController.hasImage &&
          (_canvasController.width != _status.width ||
              _canvasController.height != _status.height)) {
        _canvasController.clear();
        _frameAspectRatio = _status.aspectRatio;
      }
    } else {
      _lastActiveScreen ??= _status.activeScreen;
    }
    if (_frameSub != null) return;
    final repo = _activeRepo;
    _frameSub = repo.watchTileStream().listen((update) {
      if (!mounted || _activeRepo != repo) return;
      _lastTileSeq = update.seq;
      _canvasController.applyUpdate(update);
      if (update.width > 0 && update.height > 0) {
        final nextAspect = update.width / update.height;
        if (_frameAspectRatio == null ||
            (_frameAspectRatio! - nextAspect).abs() > 0.01) {
          setState(() => _frameAspectRatio = nextAspect);
        }
      }
    });
    if (mounted) setState(() {});
  }

  void _stopFrames() {
    _frameSub?.cancel();
    _frameSub = null;
    _lastTileSeq = -1;
    _canvasController.clear();
    _frameAspectRatio = null;
  }

  Future<void> _openViewer(String url) async {
    final messenger = ScaffoldMessenger.of(context);
    final ok = await launchUrl(
      Uri.parse(url),
      mode: LaunchMode.externalApplication,
    );
    if (!ok) {
      messenger.showSnackBar(
        const SnackBar(content: Text('Không mở được trình duyệt.')),
      );
    }
  }

  Future<void> _copyUrl(String url) async {
    await Clipboard.setData(ClipboardData(text: url));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Đã sao chép địa chỉ xem màn hình')),
    );
  }

  /// Bật/tắt chế độ phóng to, kèm xoay màn hình
  void _setZoomed(bool zoomed) {
    setState(() {
      _zoomed = zoomed;
      if (!zoomed) _touchPanZoomMode = false;
    });
    _applyOrientation(zoomed);
  }

  /// Phóng to: xoay ngang và ẩn thanh hệ thống. Thu nhỏ/rời màn hình: khoá về chiều dọc và hiện lại thanh hệ thống.
  /// Chỉ áp dụng trên điện thoại; desktop và web không có xoay màn hình.
  void _applyOrientation(bool landscape) {
    if (kIsWeb) return;
    if (defaultTargetPlatform != TargetPlatform.android &&
        defaultTargetPlatform != TargetPlatform.iOS) {
      return;
    }
    if (landscape) {
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    } else {
      SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.portraitUp,
      ]);
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
  }

  Widget _buildSurface({required bool fill}) {
    return RemoteControlSurface(
      canvasController: _canvasController,
      aspectRatio: _effectiveAspectRatio,
      controlActive: _controlActive,
      focusNode: _surfaceFocusNode,
      onInput: _sendInput,
      fill: fill,
      showFpsBadge: !fill,
      touchPanZoomMode: _touchPanZoomMode,
      forwardHover: _forwardHover,
      rightClickNextTap: _rightClickNextTap,
      onConsumeRightClick: () {
        if (mounted && _rightClickNextTap) {
          setState(() => _rightClickNextTap = false);
        }
      },
      onFocusChanged: (focused) {
        if (mounted && _surfaceFocused != focused) {
          setState(() => _surfaceFocused = focused);
        }
      },
    );
  }

  /// Cửa sổ đang quay đã đóng hoặc luồng dừng: cho chọn lại cửa sổ hoặc quay lại toàn màn hình
  Widget _buildWindowEnded(ColorScheme colorScheme, TextTheme textTheme) {
    final name = _status.activeWindow?.label ?? '';
    return Container(
      key: const Key('screen-window-ended'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: colorScheme.error.withAlpha(140)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            _status.error.isNotEmpty
                ? '${_status.error}${name.isNotEmpty ? ': $name' : ''}'
                : 'Đã dừng quay cửa sổ${name.isNotEmpty ? ': $name' : ''}',
            style: textTheme.bodyMedium?.copyWith(color: colorScheme.error),
          ),
          const SizedBox(height: 8),
          if (_switchingScreen)
            Row(
              children: [
                const ThrottledSpinner(size: 14, strokeWidth: 2),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _switchingScreenLabel,
                    style: textTheme.bodySmall?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            )
          else
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.icon(
                  key: const Key('screen-window-ended-pick'),
                  onPressed: _pickWindow,
                  icon: const Icon(Icons.web_asset_rounded, size: 16),
                  label: const Text('Chọn cửa sổ khác'),
                ),
                OutlinedButton.icon(
                  key: const Key('screen-window-ended-back'),
                  onPressed: _backToMonitor,
                  icon: const Icon(Icons.monitor_rounded, size: 16),
                  label: const Text('Quay lại toàn màn hình'),
                ),
              ],
            ),
          if (_screenSelectError.isNotEmpty) ...[
            const SizedBox(height: 8),
            _buildScreenSelectErrorCard(colorScheme, textTheme),
          ],
        ],
      ),
    );
  }

  /// Nhãn nguồn đang quay trên banner: cửa sổ, một màn hình hoặc nhiều màn hình
  String _sourceLabel() {
    if (_status.isWindowSource) {
      return 'Cửa sổ: ${_status.activeWindow?.label ?? ''}';
    }
    final screens = _status.screens;
    if (screens.length > 1) return 'Màn hình (${screens.length})';
    if (screens.isNotEmpty) {
      final active = screens.firstWhere(
        (s) => s.index == _status.activeScreen,
        orElse: () => screens.first,
      );
      return 'Màn hình: ${active.name}';
    }
    return 'Màn hình: ${_status.width}×${_status.height}';
  }

  /// Thẻ báo lỗi chọn màn hình / cửa sổ (chữ tiếng Việt từ máy chủ, có nút đóng)
  Widget _buildScreenSelectErrorCard(
    ColorScheme colorScheme,
    TextTheme textTheme,
  ) {
    return Container(
      key: const Key('screen-select-error'),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: colorScheme.errorContainer.withAlpha(85),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colorScheme.error.withAlpha(140)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Icon(Icons.error_outline_rounded, size: 16, color: colorScheme.error),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              _screenSelectError,
              style: textTheme.bodySmall?.copyWith(color: colorScheme.error),
            ),
          ),
          IconButton(
            key: const Key('screen-select-error-dismiss'),
            tooltip: 'Đóng thông báo lỗi',
            visualDensity: VisualDensity.compact,
            constraints: const BoxConstraints.tightFor(width: 28, height: 28),
            padding: EdgeInsets.zero,
            onPressed: () => setState(() => _screenSelectError = ''),
            icon: Icon(Icons.close_rounded, size: 15, color: colorScheme.error),
          ),
        ],
      ),
    );
  }

  /// Nút biểu tượng gọn trên banner: chỉ icon, chữ nằm ở tooltip. `active` tô nền để biết đang bật.
  Widget _bannerIcon({
    required Key key,
    required String tooltip,
    required IconData icon,
    required VoidCallback? onPressed,
    bool active = false,
    bool busy = false,
    Color? activeBackground,
    Color? activeForeground,
  }) {
    final scheme = context.scheme;
    return IconButton(
      key: key,
      tooltip: tooltip,
      visualDensity: VisualDensity.compact,
      constraints: const BoxConstraints.tightFor(width: 36, height: 36),
      padding: EdgeInsets.zero,
      style: active
          ? IconButton.styleFrom(
              backgroundColor: activeBackground ?? scheme.primaryContainer,
              foregroundColor: activeForeground ?? scheme.onPrimaryContainer,
            )
          : null,
      onPressed: onPressed,
      icon: busy
          ? const ThrottledSpinner(size: 18, strokeWidth: 2)
          : Icon(icon, size: 20),
    );
  }

  Widget _bannerDivider(ColorScheme colorScheme) => Container(
    width: 1,
    height: 20,
    margin: const EdgeInsets.symmetric(horizontal: 2),
    color: colorScheme.outlineVariant,
  );

  bool get _canShowUnlock => _isRemoteTarget && _status.screenLocked;

  bool get _unlockButtonDisabled =>
      _switchingScreen || _stoppingScreen || _status.starting;

  String _unlockTooltip() {
    if (!_status.controlAvailable) {
      final err = _status.controlError.trim();
      if (err.isNotEmpty) {
        return 'Nhập mã mở khóa màn hình ($err)';
      }
    }
    return 'Nhập mã mở khóa màn hình';
  }

  /// Nút điều khiển chuột/bàn phím trên banner (chỉ khi máy đích cho phép điều khiển)
  List<Widget> _controlBannerItems(ColorScheme colorScheme) {
    if (_hybridMode || !_isRemoteTarget || !_status.controlAvailable) {
      return const [];
    }
    return [
      _bannerIcon(
        key: const Key('remote-control-toggle-btn'),
        tooltip: _authorizingPointer
            ? 'Đang kiểm tra chính sách chuột...'
            : (_controlActive
                  ? 'Đang điều khiển (Bấm để tắt)'
                  : 'Điều khiển chuột & bàn phím'),
        icon: _controlActive ? Icons.mouse_rounded : Icons.mouse_outlined,
        active: _controlActive,
        busy: _authorizingPointer,
        onPressed: _authorizingPointer
            ? null
            : () => unawaited(_setControlling(!_controlActive)),
      ),
      if (_controlActive) ...[
        _bannerIcon(
          key: const Key('remote-keyboard-toggle-btn'),
          tooltip: _showKeyboardBar ? 'Ẩn bàn phím' : 'Bàn phím',
          icon: Icons.keyboard_rounded,
          active: _showKeyboardBar,
          activeBackground: colorScheme.secondaryContainer,
          activeForeground: colorScheme.onSecondaryContainer,
          onPressed: () => setState(() => _showKeyboardBar = !_showKeyboardBar),
        ),
        _bannerIcon(
          key: const Key('remote-right-click-chip'),
          tooltip: _rightClickNextTap
              ? 'Đang chờ chạm chuột phải (bấm để huỷ)'
              : 'Chạm kế tiếp là chuột phải',
          icon: Icons.ads_click_rounded,
          active: _rightClickNextTap,
          activeBackground: colorScheme.tertiaryContainer,
          activeForeground: colorScheme.onTertiaryContainer,
          onPressed: () =>
              setState(() => _rightClickNextTap = !_rightClickNextTap),
        ),
        _bannerIcon(
          key: const Key('remote-hover-toggle'),
          tooltip: _forwardHover
              ? 'Rê chuột: đang bật (con trỏ máy chủ nhảy theo khi rê). Bấm để tắt'
              : 'Rê chuột: đang tắt (chỉ gửi vị trí khi bấm, kéo hoặc cuộn). Bấm để bật',
          icon: _forwardHover ? Icons.near_me_rounded : Icons.near_me_outlined,
          active: _forwardHover,
          activeBackground: colorScheme.errorContainer,
          activeForeground: colorScheme.onErrorContainer,
          onPressed: () => setState(() => _forwardHover = !_forwardHover),
        ),
      ],
    ];
  }

  /// Banner dưới header: mọi nút điều khiển nằm ở đây (chỉ icon) để khung live chiếm phần còn lại
  Widget _buildBanner(ColorScheme colorScheme, TextTheme textTheme) {
    final screens = _status.screens;
    final windowMode = _status.isWindowSource;
    final url = _activeRepo.viewerUrl(_status.viewerUrl);
    final control = _controlBannerItems(colorScheme);
    return Container(
      key: _live ? const Key('screen-display-selector') : null,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: _screenSelectError.isNotEmpty
              ? colorScheme.error.withAlpha(140)
              : colorScheme.outlineVariant,
        ),
      ),
      child: Row(
        children: [
          if (_live) ...[
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  windowMode ? Icons.web_asset_rounded : Icons.monitor_rounded,
                  size: 18,
                  color: colorScheme.primary,
                ),
                const SizedBox(width: 6),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 200),
                  child: Text(
                    _sourceLabel(),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: textTheme.labelLarge?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
              ],
            ),
          ],
          Expanded(
            child: Wrap(
              spacing: 4,
              runSpacing: 4,
              alignment: WrapAlignment.end,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (_live && !windowMode && screens.length > 1)
                  for (final s in screens)
                    Tooltip(
                      message: s.name,
                      child: ChoiceChip(
                        key: Key('screen-select-${s.index}'),
                        visualDensity: VisualDensity.compact,
                        showCheckmark: false,
                        labelPadding: const EdgeInsets.symmetric(horizontal: 2),
                        selected: s.index == _status.activeScreen,
                        label: Text('${s.index + 1}'),
                        onSelected: (_switchingScreen || _stoppingScreen)
                            ? null
                            : (_) => _selectScreen(s.index),
                      ),
                    ),
                if (_live || !windowMode)
                  _bannerIcon(
                    key: const Key('screen-window-picker'),
                    tooltip: windowMode
                        ? 'Đổi cửa sổ'
                        : 'Chọn cửa sổ để quay riêng',
                    icon: Icons.web_asset_rounded,
                    onPressed:
                        (_switchingScreen ||
                            _stoppingScreen ||
                            _status.starting)
                        ? null
                        : _pickWindow,
                  ),
                if (_live) ...[
                  if (windowMode)
                    _bannerIcon(
                      key: const Key('screen-window-back'),
                      tooltip: 'Quay lại toàn màn hình',
                      icon: Icons.monitor_rounded,
                      onPressed: (_switchingScreen || _stoppingScreen)
                          ? null
                          : _backToMonitor,
                    ),
                  if (_canShowUnlock || control.isNotEmpty)
                    _bannerDivider(colorScheme),
                ],
                if (_canShowUnlock)
                  _bannerIcon(
                    key: const Key('screen-unlock-btn'),
                    tooltip: _unlockTooltip(),
                    icon: Icons.lock_open_rounded,
                    onPressed: _unlockButtonDisabled
                        ? null
                        : () => unawaited(_openUnlockSheet()),
                  ),
                if (_live) ...control,
                ...[
                  if (_live) _bannerDivider(colorScheme),
                  _bannerIcon(
                    key: const Key('screen-hybrid-toggle-chip'),
                    tooltip: _hybridMode
                        ? 'Đóng bảng không chiếm chuột'
                        : 'Không chiếm chuột: bấm nút và nhập chữ qua trợ năng',
                    icon: _hybridMode
                        ? Icons.account_tree_rounded
                        : Icons.account_tree_outlined,
                    active: _hybridMode,
                    activeBackground: colorScheme.secondaryContainer,
                    activeForeground: colorScheme.onSecondaryContainer,
                    onPressed: _hybridMode
                        ? () => setState(() => _hybridMode = false)
                        : _switchToHybridMode,
                  ),
                ],
                if (_live) ...[
                  _bannerIcon(
                    key: const Key('screen-zoom-btn'),
                    tooltip: 'Phóng to',
                    icon: Icons.fullscreen_rounded,
                    onPressed: () => _setZoomed(true),
                  ),
                  if (url.isNotEmpty)
                    PopupMenuButton<String>(
                      key: const Key('screen-more-menu'),
                      tooltip: 'Trang xem trên trình duyệt',
                      padding: EdgeInsets.zero,
                      child: const SizedBox(
                        width: 36,
                        height: 36,
                        child: Center(
                          child: Icon(Icons.more_horiz_rounded, size: 20),
                        ),
                      ),
                      onSelected: (v) {
                        if (v == 'open') {
                          unawaited(_openViewer(url));
                        } else {
                          unawaited(_copyUrl(url));
                        }
                      },
                      itemBuilder: (context) => const [
                        PopupMenuItem(
                          value: 'open',
                          child: Text('Mở trang xem trong trình duyệt'),
                        ),
                        PopupMenuItem(
                          value: 'copy',
                          child: Text('Sao chép địa chỉ xem'),
                        ),
                      ],
                    ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// Dòng trạng thái dưới banner: đang chuyển nguồn, lỗi chọn nguồn, hướng dẫn điều khiển, chuột bị chặn
  Widget _buildBannerStatus(ColorScheme colorScheme, TextTheme textTheme) {
    final duration = reduceMotionOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 180);
    final children = <Widget>[];
    final showsWindowEnded =
        !_live && _status.isWindowSource && !_status.starting;
    if (_switchingScreen && !showsWindowEnded) {
      children.add(
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Row(
            children: [
              const ThrottledSpinner(size: 14, strokeWidth: 2),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _switchingScreenLabel,
                  style: textTheme.bodySmall?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    } else if (_live && _screenSelectError.isNotEmpty) {
      children.add(
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: _buildScreenSelectErrorCard(colorScheme, textTheme),
        ),
      );
    }
    if (_live) {
      children.add(_buildRemoteControlStatus(colorScheme, textTheme));
    }
    return AnimatedSize(
      duration: duration,
      curve: Curves.easeOutCubic,
      alignment: Alignment.topCenter,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    );
  }

  /// Bảng Hybrid không chiếm chuột (mở rộng ngay dưới banner khi bật)
  Widget _buildHybridPanel(ColorScheme colorScheme, TextTheme textTheme) {
    final duration = reduceMotionOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 200);
    return AnimatedSize(
      duration: duration,
      curve: Curves.easeOutCubic,
      alignment: Alignment.topCenter,
      child: _hybridMode
          ? Padding(
              key: const Key('screen-hybrid-toggle-bar'),
              padding: const EdgeInsets.only(top: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6, left: 4),
                    child: Text(
                      'Đang mở bảng điều khiển ngữ nghĩa ($_mainDisplayName)',
                      style: textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  DesktopHybridPanel(
                    key: ValueKey('hybrid-${widget.serverAddress}'),
                    serverAddress: widget.serverAddress,
                    repository: widget.desktopRepository,
                  ),
                ],
              ),
            )
          : const SizedBox.shrink(),
    );
  }

  /// Khung toàn màn hình: kéo hai ngón để phóng to/thu nhỏ hoặc bật điều khiển chuột & bàn phím.
  /// Thanh công cụ nổi kéo được tới mọi vị trí và thu nhỏ thành một nút.
  Widget _buildZoomed(ColorScheme colorScheme, TextTheme textTheme) {
    final reduceMotion = reduceMotionOf(context);
    final allowViewerPan = !_controlActive || _touchPanZoomMode;

    return ColoredBox(
      color: colorScheme.scrim,
      child: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final area = constraints.biggest;
                  return Stack(
                    children: [
                      Positioned.fill(
                        child: InteractiveViewer(
                          minScale: 1,
                          maxScale: 5,
                          panEnabled: allowViewerPan,
                          scaleEnabled: allowViewerPan,
                          child: _buildSurface(fill: true),
                        ),
                      ),
                      // Vị trí thật trong Stack (không dùng Transform: vùng bấm phải đi theo thanh khi kéo)
                      Positioned(
                        top: 8 + _fsBarOffset.dy,
                        right: 8 - _fsBarOffset.dx,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (!_fsBarCollapsed) ...[
                              IgnorePointer(
                                child: ScreenFpsBadge(
                                  controller: _canvasController,
                                ),
                              ),
                              const SizedBox(width: 6),
                            ],
                            KeyedSubtree(
                              key: _fsBarKey,
                              child: AnimatedSize(
                                duration: reduceMotion
                                    ? Duration.zero
                                    : const Duration(milliseconds: 160),
                                curve: Curves.easeOutCubic,
                                alignment: Alignment.topRight,
                                child: AnimatedSwitcher(
                                  duration: reduceMotion
                                      ? Duration.zero
                                      : const Duration(milliseconds: 160),
                                  child: _fsBarCollapsed
                                      ? _buildCollapsedFullscreenHandle(
                                          colorScheme,
                                          area,
                                        )
                                      : _buildFloatingFullscreenBar(
                                          colorScheme,
                                          area,
                                        ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
            AnimatedSize(
              duration: reduceMotion
                  ? Duration.zero
                  : const Duration(milliseconds: 180),
              curve: Curves.easeOutCubic,
              child: _screenSelectError.isNotEmpty
                  ? Padding(
                      padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
                      child: _buildScreenSelectErrorCard(
                        colorScheme,
                        textTheme,
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
            AnimatedSize(
              duration: reduceMotion
                  ? Duration.zero
                  : const Duration(milliseconds: 180),
              curve: Curves.easeOutCubic,
              child: _pointerDeniedError.isNotEmpty
                  ? Padding(
                      padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
                      child: _buildPointerDeniedBanner(colorScheme, textTheme),
                    )
                  : const SizedBox.shrink(),
            ),
            AnimatedSize(
              duration: reduceMotion
                  ? Duration.zero
                  : const Duration(milliseconds: 180),
              curve: Curves.easeOutCubic,
              child: _controlActive && _showKeyboardBar
                  ? Padding(
                      padding: const EdgeInsets.fromLTRB(8, 4, 8, 8),
                      child: RemoteKeyboardBar(
                        compact: true,
                        onInput: _sendInput,
                        onOpenUnlock: _canShowUnlock ? _openUnlockSheet : null,
                        onClose: () => setState(() => _showKeyboardBar = false),
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
          ],
        ),
      ),
    );
  }

  /// Kéo thanh công cụ nổi, giữ nó nằm trong khung xem (offset tính từ góc trên phải)
  void _dragFullscreenBar(DragUpdateDetails details, Size area) {
    final box = _fsBarKey.currentContext?.findRenderObject() as RenderBox?;
    final size = box != null && box.hasSize ? box.size : const Size(48, 48);
    final minDx = (-(area.width - size.width - 16)).clamp(-area.width, 0.0);
    final maxDy = (area.height - size.height - 16).clamp(0.0, area.height);
    final next = _fsBarOffset + details.delta;
    setState(() {
      _fsBarOffset = Offset(
        next.dx.clamp(minDx, 0.0).toDouble(),
        next.dy.clamp(0.0, maxDy).toDouble(),
      );
    });
  }

  /// Thanh công cụ đã thu nhỏ: một nút tròn, kéo được, bấm để mở lại
  Widget _buildCollapsedFullscreenHandle(ColorScheme colorScheme, Size area) {
    return GestureDetector(
      key: const ValueKey('fullscreen-bar-collapsed'),
      onPanUpdate: (d) => _dragFullscreenBar(d, area),
      child: Tooltip(
        message: 'Mở thanh công cụ (kéo để di chuyển)',
        child: Material(
          color: colorScheme.surfaceContainerHigh.withAlpha(235),
          shape: CircleBorder(
            side: BorderSide(color: colorScheme.outlineVariant),
          ),
          child: InkWell(
            key: const Key('fullscreen-bar-handle'),
            customBorder: const CircleBorder(),
            onTap: () => setState(() => _fsBarCollapsed = false),
            child: const Padding(
              padding: EdgeInsets.all(10),
              child: Icon(Icons.tune_rounded, size: 22),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildFloatingFullscreenBar(ColorScheme colorScheme, Size area) {
    return Container(
      key: const ValueKey('fullscreen-bar-expanded'),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHigh.withAlpha(235),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: colorScheme.outlineVariant),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          GestureDetector(
            key: const Key('fullscreen-bar-drag'),
            behavior: HitTestBehavior.opaque,
            onPanUpdate: (d) => _dragFullscreenBar(d, area),
            child: Tooltip(
              message: 'Kéo để di chuyển thanh công cụ',
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
                child: Icon(
                  Icons.drag_indicator_rounded,
                  size: 20,
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ),
          if (_status.screens.length > 1)
            PopupMenuButton<int>(
              key: const Key('fullscreen-select-screen'),
              tooltip: 'Đổi màn hình',
              enabled: !_switchingScreen,
              initialValue: _status.activeScreen,
              onSelected: _selectScreen,
              itemBuilder: (context) => [
                for (final s in _status.screens)
                  PopupMenuItem<int>(
                    value: s.index,
                    child: Row(
                      children: [
                        Icon(
                          s.index == _status.activeScreen
                              ? Icons.check_rounded
                              : Icons.monitor_rounded,
                          size: 16,
                        ),
                        const SizedBox(width: 8),
                        Text(s.name),
                      ],
                    ),
                  ),
              ],
              icon: _switchingScreen
                  ? const ThrottledSpinner(size: 18, strokeWidth: 2)
                  : const Icon(Icons.monitor_rounded, size: 20),
            ),
          if (_live && _canShowUnlock)
            IconButton(
              key: const Key('fullscreen-unlock'),
              tooltip: _unlockTooltip(),
              visualDensity: VisualDensity.compact,
              onPressed: _unlockButtonDisabled
                  ? null
                  : () => unawaited(_openUnlockSheet()),
              icon: const Icon(Icons.lock_open_rounded, size: 20),
            ),
          if (!_hybridMode && _isRemoteTarget && _status.controlAvailable) ...[
            IconButton(
              key: const Key('fullscreen-toggle-control'),
              tooltip: _authorizingPointer
                  ? 'Đang kiểm tra chính sách chuột...'
                  : (_controlActive
                        ? 'Tắt điều khiển từ xa'
                        : 'Bật điều khiển chuột & bàn phím'),
              visualDensity: VisualDensity.compact,
              style: _controlActive
                  ? IconButton.styleFrom(
                      backgroundColor: colorScheme.primaryContainer,
                      foregroundColor: colorScheme.onPrimaryContainer,
                    )
                  : null,
              onPressed: _authorizingPointer
                  ? null
                  : () => unawaited(_setControlling(!_controlActive)),
              icon: _authorizingPointer
                  ? const ThrottledSpinner(size: 18, strokeWidth: 2)
                  : Icon(
                      _controlActive
                          ? Icons.mouse_rounded
                          : Icons.mouse_outlined,
                      size: 20,
                    ),
            ),
            if (_controlActive) ...[
              IconButton(
                key: const Key('fullscreen-toggle-keyboard'),
                tooltip: _showKeyboardBar ? 'Ẩn bàn phím' : 'Hiện bàn phím',
                visualDensity: VisualDensity.compact,
                style: _showKeyboardBar
                    ? IconButton.styleFrom(
                        backgroundColor: colorScheme.secondaryContainer,
                        foregroundColor: colorScheme.onSecondaryContainer,
                      )
                    : null,
                onPressed: () =>
                    setState(() => _showKeyboardBar = !_showKeyboardBar),
                icon: const Icon(Icons.keyboard_rounded, size: 20),
              ),
              IconButton(
                key: const Key('fullscreen-right-click'),
                tooltip: _rightClickNextTap
                    ? 'Đang chờ chạm chuột phải (bấm để huỷ)'
                    : 'Chạm kế tiếp là chuột phải',
                visualDensity: VisualDensity.compact,
                style: _rightClickNextTap
                    ? IconButton.styleFrom(
                        backgroundColor: colorScheme.tertiaryContainer,
                        foregroundColor: colorScheme.onTertiaryContainer,
                      )
                    : null,
                onPressed: () =>
                    setState(() => _rightClickNextTap = !_rightClickNextTap),
                icon: const Icon(Icons.ads_click_rounded, size: 20),
              ),
              IconButton(
                key: const Key('fullscreen-toggle-hover'),
                tooltip: _forwardHover
                    ? 'Rê chuột: đang bật (con trỏ máy chủ nhảy theo). Bấm để tắt'
                    : 'Rê chuột: đang tắt (chỉ gửi khi bấm, kéo, cuộn). Bấm để bật',
                visualDensity: VisualDensity.compact,
                style: _forwardHover
                    ? IconButton.styleFrom(
                        backgroundColor: colorScheme.errorContainer,
                        foregroundColor: colorScheme.onErrorContainer,
                      )
                    : null,
                onPressed: () => setState(() => _forwardHover = !_forwardHover),
                icon: Icon(
                  _forwardHover
                      ? Icons.near_me_rounded
                      : Icons.near_me_outlined,
                  size: 20,
                ),
              ),
              IconButton(
                key: const Key('fullscreen-toggle-pan-zoom'),
                tooltip: _touchPanZoomMode
                    ? 'Đang ở chế độ Kéo/Zoom — bấm để quay lại điều khiển'
                    : 'Tạm chuyển sang Kéo/Zoom màn hình',
                visualDensity: VisualDensity.compact,
                style: _touchPanZoomMode
                    ? IconButton.styleFrom(
                        backgroundColor: colorScheme.secondaryContainer,
                        foregroundColor: colorScheme.onSecondaryContainer,
                      )
                    : null,
                onPressed: () =>
                    setState(() => _touchPanZoomMode = !_touchPanZoomMode),
                icon: const Icon(Icons.pinch_rounded, size: 20),
              ),
            ],
          ],
          IconButton(
            key: const Key('fullscreen-collapse-bar'),
            tooltip: 'Thu nhỏ thanh công cụ',
            visualDensity: VisualDensity.compact,
            onPressed: () => setState(() => _fsBarCollapsed = true),
            icon: const Icon(Icons.unfold_less_rounded, size: 20),
          ),
          IconButton(
            key: const Key('fullscreen-exit'),
            tooltip: 'Thu nhỏ',
            visualDensity: VisualDensity.compact,
            onPressed: () => _setZoomed(false),
            icon: const Icon(Icons.fullscreen_exit_rounded, size: 20),
          ),
        ],
      ),
    );
  }

  Widget _buildPointerDeniedBanner(
    ColorScheme colorScheme,
    TextTheme textTheme,
  ) {
    final policyLabel = _pointerDeniedPolicy?.label;
    return Container(
      key: const Key('remote-pointer-denied-banner'),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: colorScheme.errorContainer.withAlpha(85),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colorScheme.error.withAlpha(140)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.block_rounded, size: 18, color: colorScheme.error),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (policyLabel != null)
                      Text(
                        'Chính sách chuột: $policyLabel',
                        style: textTheme.labelMedium?.copyWith(
                          color: colorScheme.error,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    Text(
                      _pointerDeniedError,
                      style: textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurface,
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: 'Đóng thông báo',
                visualDensity: VisualDensity.compact,
                onPressed: () => setState(() {
                  _pointerDeniedError = '';
                  _pointerDeniedPolicy = null;
                }),
                icon: const Icon(Icons.close_rounded, size: 16),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              FilledButton.tonalIcon(
                key: const Key('remote-switch-to-hybrid-btn'),
                onPressed: () {
                  if (_zoomed) _setZoomed(false);
                  _switchToHybridMode();
                },
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
                icon: const Icon(Icons.account_tree_rounded, size: 16),
                label: const Text('Dùng chế độ không chiếm chuột'),
              ),
              OutlinedButton.icon(
                key: const Key('remote-open-settings-btn'),
                onPressed: _openSettings,
                style: OutlinedButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
                icon: const Icon(Icons.settings_outlined, size: 16),
                label: const Text('Mở Cài đặt'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// Trạng thái điều khiển từ xa dưới banner (tự chuyển trạng thái có animation)
  Widget _buildRemoteControlStatus(
    ColorScheme colorScheme,
    TextTheme textTheme,
  ) {
    final reduceMotion = reduceMotionOf(context);
    final duration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 200);

    Widget child;
    if (!_isRemoteTarget) {
      child = Container(
        key: const ValueKey('remote-local-notice'),
        margin: const EdgeInsets.only(top: 8),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: colorScheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: colorScheme.outlineVariant),
        ),
        child: Row(
          children: [
            Icon(
              Icons.desktop_access_disabled_rounded,
              size: 18,
              color: colorScheme.onSurfaceVariant,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                'Đang kết nối máy hiện tại — điều khiển chuột và bàn phím chỉ bật khi kết nối sang thiết bị khác.',
                style: textTheme.bodySmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      );
    } else if (_status.controlAvailable) {
      final hasContent = _controlActive || _pointerDeniedError.isNotEmpty;
      child = hasContent
          ? Container(
              key: const ValueKey('remote-control-ready'),
              margin: const EdgeInsets.only(top: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (_controlActive)
                    Row(
                      children: [
                        Container(
                          width: 8,
                          height: 8,
                          decoration: BoxDecoration(
                            color: context.status.success,
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _surfaceFocused
                                ? 'Chuột và bàn phím đang gửi trực tiếp tới máy chủ từ xa.'
                                : 'Bấm vào khung màn hình để gửi phím trực tiếp, hoặc dùng nút Bàn phím.',
                            style: textTheme.bodySmall?.copyWith(
                              color: colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ],
                    ),
                  AnimatedSize(
                    duration: duration,
                    curve: Curves.easeOutCubic,
                    child: _pointerDeniedError.isNotEmpty
                        ? Padding(
                            padding: const EdgeInsets.only(top: 8),
                            child: _buildPointerDeniedBanner(
                              colorScheme,
                              textTheme,
                            ),
                          )
                        : const SizedBox.shrink(),
                  ),
                ],
              ),
            )
          : const SizedBox.shrink(key: ValueKey('remote-control-idle'));
    } else {
      final reason = _enableControlError.isNotEmpty
          ? _enableControlError
          : (_status.controlError.isNotEmpty
                ? _status.controlError
                : 'Máy chủ chưa bật quyền điều khiển chuột và bàn phím từ xa.');
      child = Container(
        key: const ValueKey('remote-control-permission'),
        margin: const EdgeInsets.only(top: 8),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: colorScheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: _enableControlError.isNotEmpty
                ? colorScheme.error.withAlpha(140)
                : colorScheme.outlineVariant,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  _enableControlError.isNotEmpty
                      ? Icons.error_outline_rounded
                      : Icons.touch_app_outlined,
                  size: 18,
                  color: _enableControlError.isNotEmpty
                      ? colorScheme.error
                      : colorScheme.onSurfaceVariant,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    reason,
                    style: textTheme.bodySmall?.copyWith(
                      color: _enableControlError.isNotEmpty
                          ? colorScheme.error
                          : colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            FilledButton.tonalIcon(
              key: const Key('remote-enable-control-btn'),
              onPressed: _enablingControl ? null : _requestEnableControl,
              icon: _enablingControl
                  ? const ThrottledSpinner(size: 16, strokeWidth: 2)
                  : const Icon(Icons.lock_open_rounded, size: 18),
              label: Text(
                _enablingControl
                    ? 'Đang yêu cầu quyền điều khiển…'
                    : 'Bật quyền điều khiển từ xa',
              ),
            ),
          ],
        ),
      );
    }

    return AnimatedSize(
      duration: duration,
      curve: Curves.easeOutCubic,
      child: AnimatedSwitcher(duration: duration, child: child),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final url = _activeRepo.viewerUrl(_status.viewerUrl);

    final String message;
    final IconData icon;
    if (_live) {
      icon = Icons.cast_connected_rounded;
      message = 'Đang phát trực tiếp ${_status.height}p.';
    } else if (_status.starting) {
      icon = Icons.hourglass_top_rounded;
      message = 'Đang chờ xác nhận chia sẻ màn hình trên máy chủ.';
    } else if (_status.error.isNotEmpty) {
      icon = Icons.error_outline_rounded;
      message = _status.error;
    } else {
      icon = Icons.cast_rounded;
      message = 'Chưa bật quay màn hình. Bật bằng checkbox "Stream màn hình" trên khay hệ thống của máy chủ.';
    }

    final showZoomed = _zoomed && _live;
    return PopScope(
      canPop: !showZoomed,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && showZoomed) _setZoomed(false);
      },
      child: showZoomed
          ? Scaffold(body: _buildZoomed(colorScheme, textTheme))
          : GlassScreenScaffold(
              title: 'Màn hình máy chủ',
              body: _buildPanel(colorScheme, textTheme, url, icon, message),
            ),
    );
  }

  /// Khung live chiếm toàn bộ phần còn lại dưới banner; thanh bàn phím ngay dưới khung
  Widget _buildLiveArea(ColorScheme colorScheme, TextTheme textTheme) {
    final duration = reduceMotionOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 180);
    return Padding(
      key: const Key('screen-live-area'),
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
      child: Column(
        children: [
          Expanded(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: ColoredBox(
                color: colorScheme.scrim,
                child: Stack(
                  children: [
                    Positioned.fill(child: _buildSurface(fill: true)),
                    Positioned(
                      top: 8,
                      right: 8,
                      child: IgnorePointer(
                        child: ScreenFpsBadge(controller: _canvasController),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          AnimatedSize(
            duration: duration,
            curve: Curves.easeOutCubic,
            child: _controlActive && _showKeyboardBar
                ? Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: RemoteKeyboardBar(
                      onInput: _sendInput,
                      onOpenUnlock: _canShowUnlock ? _openUnlockSheet : null,
                      onClose: () => setState(() => _showKeyboardBar = false),
                    ),
                  )
                : const SizedBox.shrink(),
          ),
        ],
      ),
    );
  }

  /// Nội dung khi chưa phát trực tiếp: chờ, lỗi, chưa bật, cửa sổ đã đóng
  Widget _buildStateList(
    ColorScheme colorScheme,
    TextTheme textTheme,
    IconData icon,
    String message,
  ) {
    final showsWindowEnded =
        !_live && !_status.starting && _status.isWindowSource;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
      children: [
        if (showsWindowEnded) ...[
          _buildWindowEnded(colorScheme, textTheme),
          const SizedBox(height: 12),
        ],
        if (!_live && _status.starting) ...[
          const Center(child: ThrottledSpinner(size: 32, strokeWidth: 2)),
        ] else ...[
          Icon(icon, size: 40, color: colorScheme.onSurfaceVariant),
        ],
        const SizedBox(height: 8),
        Text(
          message,
          textAlign: TextAlign.center,
          style: textTheme.bodyMedium?.copyWith(
            color: colorScheme.onSurfaceVariant,
          ),
        ),
        if (!_live && _status.starting) ...[
          const SizedBox(height: 14),
          Center(
            child: Wrap(
              key: const Key('screen-starting-actions'),
              spacing: 10,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: [
                OutlinedButton.icon(
                  key: const Key('screen-cancel-start-btn'),
                  onPressed: _stoppingScreen ? null : _stopScreen,
                  icon: _stoppingScreen
                      ? const ThrottledSpinner(size: 16, strokeWidth: 2)
                      : const Icon(Icons.cancel_outlined, size: 18),
                  label: Text(_stoppingScreen ? 'Đang hủy chờ…' : 'Hủy chờ'),
                ),
              ],
            ),
          ),
        ] else if (!_live) ...[
          const SizedBox(height: 14),
          Center(
            child: Text(
              key: const Key('screen-start-hint'),
              'Chọn một cửa sổ để quay riêng. Để quay toàn màn hình, dùng menu trên máy chủ.',
              textAlign: TextAlign.center,
              style: textTheme.bodyMedium?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
        if (!_live && !showsWindowEnded && _screenSelectError.isNotEmpty) ...[
          const SizedBox(height: 10),
          _buildScreenSelectErrorCard(colorScheme, textTheme),
        ],
      ],
    );
  }

  Widget _buildPanel(
    ColorScheme colorScheme,
    TextTheme textTheme,
    String url,
    IconData icon,
    String message,
  ) {
    return LayoutBuilder(
      builder: (context, constraints) {
        // Vùng nút (banner + bảng Hybrid) tối đa 60% chiều cao, cuộn được; phần còn lại là khung live
        final maxTop = constraints.maxHeight.isFinite
            ? constraints.maxHeight * 0.6
            : 420.0;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: maxTop),
              child: SingleChildScrollView(
                key: const Key('screen-toolbar-scroll'),
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _buildBanner(colorScheme, textTheme),
                    _buildBannerStatus(colorScheme, textTheme),
                    _buildHybridPanel(colorScheme, textTheme),
                  ],
                ),
              ),
            ),
            Expanded(
              child: _live
                  ? _buildLiveArea(colorScheme, textTheme)
                  : _buildStateList(colorScheme, textTheme, icon, message),
            ),
          ],
        );
      },
    );
  }
}

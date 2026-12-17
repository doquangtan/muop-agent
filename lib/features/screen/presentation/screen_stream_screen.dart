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
import 'package:muop_agent/features/bridge/domain/bridge_entities.dart';
import 'package:muop_agent/features/bridge/domain/bridge_repository.dart';
import 'package:muop_agent/features/screen/data/screen_repository_impl.dart';
import 'package:muop_agent/features/screen/domain/remote_host_check.dart';
import 'package:muop_agent/features/screen/domain/screen_entities.dart';
import 'package:muop_agent/features/screen/domain/screen_repository.dart';
import 'package:muop_agent/features/screen/presentation/remote_control_surface.dart';
import 'package:muop_agent/features/screen/presentation/remote_keyboard_bar.dart';
import 'package:muop_agent/features/screen/presentation/tile_canvas_controller.dart';

/// Màn hình máy chủ đang được quay, hỗ trợ chuyển nhanh sang màn hình của máy cầu nối (Bridge)
/// và điều khiển chuột/bàn phím từ xa khi kết nối sang thiết bị khác không phải IP máy hiện tại.
class ScreenStreamScreen extends ConsumerWidget {
  const ScreenStreamScreen({
    super.key,
    this.repository,
    this.bridgeRepository,
    this.peerRepositoryFactory,
  });

  /// Cho phép test truyền repository giả; mặc định dùng [AppDependencies.screen]
  final ScreenRepository? repository;

  /// Cho phép test truyền bridge repository giả; mặc định dùng [AppDependencies.bridge]
  final BridgeRepository? bridgeRepository;

  /// Tạo repository kết nối trực tiếp tới máy cầu nối; mặc định [ScreenRepositoryImpl.connectDirect]
  final ScreenRepository Function(String peerUrl)? peerRepositoryFactory;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final address = ref.watch(serverAddressProvider);
    return _ScreenStreamView(
      key: ValueKey(address),
      serverAddress: address,
      mainRepository: repository ?? AppDependencies.screen,
      bridgeRepository: bridgeRepository ?? AppDependencies.bridge,
      peerRepositoryFactory:
          peerRepositoryFactory ?? ScreenRepositoryImpl.connectDirect,
    );
  }
}

class _ScreenStreamView extends StatefulWidget {
  const _ScreenStreamView({
    super.key,
    required this.serverAddress,
    required this.mainRepository,
    required this.bridgeRepository,
    required this.peerRepositoryFactory,
  });

  final String serverAddress;
  final ScreenRepository mainRepository;
  final BridgeRepository bridgeRepository;
  final ScreenRepository Function(String peerUrl) peerRepositoryFactory;

  @override
  State<_ScreenStreamView> createState() => _ScreenStreamViewState();
}

class _ScreenStreamViewState extends State<_ScreenStreamView> {
  late ScreenRepository _activeRepo;
  ScreenRepository? _ownedPeerRepo;

  /// Thông tin máy cầu nối (Bridge) lấy từ máy chủ chính
  BridgeStatus? _bridgeStatus;
  String _bridgeHostname = '';
  StreamSubscription<BridgeEvent>? _bridgeSub;

  /// `false` = đang xem máy chính; `true` = đang xem & điều khiển máy cầu nối
  bool _viewingBridge = false;
  bool _loadingTarget = false;
  String _targetError = '';
  int _switchToken = 0;

  late ScreenStatus _status;
  StreamSubscription<ScreenStatus>? _statusSub;
  StreamSubscription<ScreenTileUpdate>? _frameSub;
  StreamSubscription<bool>? _remoteSub;

  /// Controller giữ ảnh nền 1080p + lưới ô bẩn; sống suốt vòng đời màn hình nên bật/tắt Remote Control
  /// hay Phóng to/Thu nhỏ không bao giờ bị đen màn hình.
  final TileCanvasController _canvasController = TileCanvasController();
  double? _frameAspectRatio;
  int? _lastActiveScreen;
  int _lastTileSeq = -1;

  /// Đang xem toàn màn hình (khung chiếm cả màn hình, có zoom)
  bool _zoomed = false;

  /// Danh sách IP cục bộ của máy chạy app + xác nhận từ máy đang xem
  List<String> _localIps = const [];
  bool _localIpsLoaded = false;
  bool? _serverIsRemote;

  /// Trạng thái điều khiển chuột & bàn phím
  bool _controlling = false;
  bool _showKeyboardBar = false;
  bool _rightClickNextTap = false;
  bool _touchPanZoomMode = false;
  bool _surfaceFocused = false;

  /// Trạng thái đang xin cấp quyền điều khiển trên máy đích
  bool _enablingControl = false;
  String _enableControlError = '';

  /// Trạng thái đang chuyển màn hình / mở lại hộp thoại chọn màn hình / hủy chờ
  bool _switchingScreen = false;
  bool _stoppingScreen = false;
  int _screenOpEpoch = 0;
  String _switchingScreenLabel = '';
  String _screenSelectError = '';

  final FocusNode _surfaceFocusNode = FocusNode(debugLabel: 'RemoteScreenSurface');

  String get _targetAddress =>
      _viewingBridge && (_bridgeStatus?.url.isNotEmpty ?? false)
          ? _bridgeStatus!.url
          : widget.serverAddress;

  bool get _hasBridgePeer =>
      _bridgeStatus != null &&
      _bridgeStatus!.configured &&
      _bridgeStatus!.url.trim().isNotEmpty;

  String get _bridgeDisplayName {
    if (_bridgeHostname.isNotEmpty) return _bridgeHostname;
    final host = extractServerHost(_bridgeStatus?.url ?? '');
    return host.isNotEmpty ? host : 'Máy cầu nối';
  }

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
    _activeRepo = widget.mainRepository;
    _status = _activeRepo.current;
    _serverIsRemote = _activeRepo.isRemoteClient;
    _attachActiveRepo(_activeRepo);
    _loadLocalIps();
    _initBridgeWatcher();
  }

  void _initBridgeWatcher() {
    unawaited(_refreshBridgeInfo());
    _bridgeSub = widget.bridgeRepository.watchEvents().listen((event) {
      if (!mounted) return;
      if (event.name == 'bridge:status' && event.data is Map) {
        final next = BridgeStatus.fromJson(
          Map<String, dynamic>.from(event.data! as Map),
        );
        final urlChanged = next.url != (_bridgeStatus?.url ?? '');
        setState(() => _bridgeStatus = next);
        if (next.connected && (_bridgeHostname.isEmpty || urlChanged)) {
          unawaited(_fetchBridgeHostname());
        }
        // Nếu người dùng xoá cầu nối khi đang xem máy bridge thì quay lại máy chính
        if (!next.configured && _viewingBridge) {
          unawaited(_switchTarget(toBridge: false));
        } else if (urlChanged && next.configured && _viewingBridge) {
          unawaited(_switchTarget(toBridge: true, forceReconnect: true));
        }
      }
    });
  }

  Future<void> _refreshBridgeInfo() async {
    final st = await widget.bridgeRepository.fetchStatus(widget.serverAddress);
    if (!mounted) return;
    if (!st.ok) return;
    setState(() => _bridgeStatus = st);
    if (st.configured && st.connected) {
      await _fetchBridgeHostname();
    }
  }

  Future<void> _fetchBridgeHostname() async {
    final meta =
        await widget.bridgeRepository.fetchPeerMeta(widget.serverAddress);
    if (!mounted) return;
    final name = meta.hostname.trim();
    if (name.isNotEmpty && name != _bridgeHostname) {
      setState(() => _bridgeHostname = name);
    }
  }

  void _attachActiveRepo(ScreenRepository repo) {
    _statusSub?.cancel();
    _remoteSub?.cancel();
    _activeRepo = repo;
    _status = repo.current;
    _lastActiveScreen = _status.activeScreen;
    _serverIsRemote = repo.isRemoteClient;
    repo.refresh();
    _statusSub = repo.statusStream.listen((s) {
      if (!mounted || _activeRepo != repo) return;
      setState(() {
        _status = s;
        _loadingTarget = false;
        _targetError = '';
        if (s.controlAvailable) {
          _enableControlError = '';
        } else if (_controlling) {
          _stopControlInternal(notifyServer: true);
        }
      });
      _syncPlayback();
    });
    _remoteSub = repo.remoteClientStream.listen((isRemote) {
      if (!mounted || _activeRepo != repo) return;
      setState(() {
        _serverIsRemote = isRemote;
        if (!_isRemoteTarget && _controlling) {
          _stopControlInternal(notifyServer: false);
        }
      });
    });
    _syncPlayback();
  }

  /// Chuyển đổi giữa màn hình máy chính và máy cầu nối (Bridge) ngay trong màn hình này.
  Future<void> _switchTarget({
    required bool toBridge,
    bool forceReconnect = false,
  }) async {
    if (!forceReconnect && toBridge == _viewingBridge && _targetError.isEmpty) {
      return;
    }
    if (toBridge && !_hasBridgePeer) return;

    final token = ++_switchToken;
    // Quy tắc 00.1 & 00.6: nhả phím/chuột đang giữ, phản hồi bận ngay, dọn khung cũ
    _stopControlInternal(notifyServer: true);
    _stopFrames();
    _statusSub?.cancel();
    _remoteSub?.cancel();
    _ownedPeerRepo?.dispose();
    _ownedPeerRepo = null;

    setState(() {
      _viewingBridge = toBridge;
      _loadingTarget = true;
      _targetError = '';
      _enablingControl = false;
      _enableControlError = '';
      _switchingScreen = false;
      _switchingScreenLabel = '';
      _screenSelectError = '';
      _status = const ScreenStatus();
      _serverIsRemote = null;
    });

    final ScreenRepository nextRepo;
    if (toBridge) {
      final peerUrl = _bridgeStatus!.url;
      final peerRepo = widget.peerRepositoryFactory(peerUrl);
      _ownedPeerRepo = peerRepo;
      nextRepo = peerRepo;
    } else {
      nextRepo = widget.mainRepository;
    }

    _attachActiveRepo(nextRepo);

    // Quy tắc 00.4: đối soát trạng thái thật từ REST của máy đích (không chỉ dựa vào socket)
    try {
      final latest = await nextRepo.fetchStatus();
      if (!mounted || token != _switchToken) return;
      setState(() {
        _status = latest;
        _loadingTarget = false;
        _targetError = '';
      });
      _syncPlayback();
    } catch (e) {
      if (!mounted || token != _switchToken) return;
      // Nếu socket đã kịp trả trạng thái live thì không báo lỗi
      if (_status.streaming || _status.starting) {
        setState(() => _loadingTarget = false);
        return;
      }
      setState(() {
        _loadingTarget = false;
        _targetError = toBridge
            ? 'Không kết nối được máy cầu nối ($_bridgeDisplayName). Kiểm tra máy chủ trên máy đó đã chạy chưa.'
            : 'Không lấy được trạng thái màn hình từ máy chính: $e';
      });
    }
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
    _bridgeSub?.cancel();
    _statusSub?.cancel();
    _frameSub?.cancel();
    _remoteSub?.cancel();
    _ownedPeerRepo?.dispose();
    _ownedPeerRepo = null;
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
      serverAddress: _targetAddress,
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
    _touchPanZoomMode = false;
    if (wasControlling && notifyServer) {
      _activeRepo.sendInput(RemoteInputEvent.releaseAll());
    }
  }

  void _setControlling(bool enabled) {
    if (enabled && (!_live || !_isRemoteTarget || !_status.controlAvailable)) {
      return;
    }
    setState(() {
      if (enabled) {
        _controlling = true;
        _touchPanZoomMode = false;
      } else {
        _stopControlInternal(notifyServer: true);
      }
    });
    if (enabled) {
      _surfaceFocusNode.requestFocus();
    } else {
      _surfaceFocusNode.unfocus();
    }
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
        _switchingScreen = false;
        _switchingScreenLabel = '';
        _screenSelectError = '$e'.replaceFirst('Bad state: ', '');
      });
    }
  }

  Future<void> _selectScreen(int index) {
    if (index == _status.activeScreen) return Future.value();
    final seqBeforeSwitch = _lastTileSeq;
    return _runScreenOp(
      busyLabel: 'Đang chuyển sang màn hình #${index + 1}…',
      action: (repo) async {
        final latest = await repo.selectScreen(index);
        if (mounted &&
            _activeRepo == repo &&
            _lastTileSeq == seqBeforeSwitch) {
          // Chưa có khung mới từ màn hình vừa chuyển tới (ví dụ màn hình tĩnh) -> xoá khung cũ
          _canvasController.clear();
          _frameAspectRatio = latest.aspectRatio;
        }
        _lastActiveScreen = latest.activeScreen;
        return latest;
      },
    );
  }

  Future<void> _reselectScreens() => _runScreenOp(
        busyLabel: 'Đang mở chọn màn hình trên máy chủ…',
        action: (repo) => repo.reselectScreens(),
      );

  /// Hủy ngay cả khi `_reselectScreens` / hộp thoại xác nhận trước đó vẫn đang chờ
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

  /// Nhận khung khi server đang quay; dừng khi server tắt
  void _syncPlayback() {
    if (!_live) {
      if (_zoomed) _applyOrientation(false);
      _zoomed = false;
      _stopControlInternal(notifyServer: true);
      _stopFrames();
      if (mounted) setState(() {});
      return;
    }
    if (_lastActiveScreen != null && _status.activeScreen != _lastActiveScreen) {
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
      SystemChrome.setPreferredOrientations(const [DeviceOrientation.portraitUp]);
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

  /// Thẻ chọn màn hình đang stream (hỗ trợ nhiều màn hình & chọn lại nguồn trên Linux)
  Widget _buildMonitorSelector(ColorScheme colorScheme, TextTheme textTheme) {
    final reduceMotion = reduceMotionOf(context);
    final duration =
        reduceMotion ? Duration.zero : const Duration(milliseconds: 180);
    final screens = _status.screens;
    final activeIdx = _status.activeScreen;
    final currentLabel = screens.isNotEmpty
        ? screens
              .firstWhere(
                (s) => s.index == activeIdx,
                orElse: () => screens.first,
              )
              .name
        : '${_status.width}×${_status.height}';

    return Container(
      key: const Key('screen-display-selector'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: _screenSelectError.isNotEmpty
              ? colorScheme.error.withAlpha(140)
              : colorScheme.outlineVariant,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(
                Icons.monitor_rounded,
                size: 18,
                color: colorScheme.primary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  screens.length > 1
                      ? 'Màn hình (${screens.length})'
                      : 'Màn hình: $currentLabel',
                  style: textTheme.labelLarge?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              OutlinedButton.icon(
                key: const Key('screen-reselect-btn'),
                onPressed: _switchingScreen ? null : _reselectScreens,
                style: OutlinedButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                ),
                icon: const Icon(Icons.desktop_windows_rounded, size: 15),
                label: Text(
                  screens.length > 1 ? 'Chọn lại' : 'Chọn nhiều màn hình',
                  style: const TextStyle(fontSize: 12),
                ),
              ),
            ],
          ),
          if (screens.length > 1) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final s in screens)
                  ChoiceChip(
                    key: Key('screen-select-${s.index}'),
                    selected: s.index == activeIdx,
                    label: Text(s.name),
                    onSelected: _switchingScreen
                        ? null
                        : (_) => _selectScreen(s.index),
                  ),
              ],
            ),
          ],
          AnimatedSize(
            duration: duration,
            curve: Curves.easeOutCubic,
            child: _switchingScreen
                ? Padding(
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
                  )
                : (_screenSelectError.isNotEmpty
                    ? Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Text(
                          _screenSelectError,
                          style: textTheme.bodySmall?.copyWith(
                            color: colorScheme.error,
                          ),
                        ),
                      )
                    : const SizedBox.shrink()),
          ),
        ],
      ),
    );
  }

  /// Thanh chuyển nhanh giữa máy chính và máy cầu nối (chỉ hiện khi server có cấu hình Bridge)
  Widget _buildMachineSwitcher(ColorScheme colorScheme, TextTheme textTheme) {
    if (!_hasBridgePeer) return const SizedBox.shrink();
    final bridgeConnected = _bridgeStatus?.connected == true;
    return Container(
      key: const Key('screen-machine-switcher'),
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: colorScheme.outlineVariant),
      ),
      child: Row(
        children: [
          Expanded(
            child: _MachineTabButton(
              key: const Key('screen-switch-main'),
              label: _mainDisplayName,
              icon: Icons.computer_rounded,
              selected: !_viewingBridge,
              onTap: _loadingTarget && !_viewingBridge
                  ? null
                  : () => _switchTarget(toBridge: false),
            ),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: _MachineTabButton(
              key: const Key('screen-switch-bridge'),
              label: _bridgeDisplayName,
              icon: Icons.hub_rounded,
              statusDotColor: bridgeConnected
                  ? context.status.success
                  : colorScheme.onSurfaceVariant.withAlpha(140),
              selected: _viewingBridge,
              onTap: _loadingTarget && _viewingBridge
                  ? null
                  : () => _switchTarget(toBridge: true),
            ),
          ),
        ],
      ),
    );
  }

  /// Khung toàn màn hình: kéo hai ngón để phóng to/thu nhỏ hoặc bật điều khiển chuột & bàn phím
  Widget _buildZoomed(ColorScheme colorScheme, TextTheme textTheme) {
    final reduceMotion = reduceMotionOf(context);
    final allowViewerPan = !_controlActive || _touchPanZoomMode;

    return ColoredBox(
      color: colorScheme.scrim,
      child: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: Stack(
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
                  Positioned(
                    top: 8,
                    right: 8,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IgnorePointer(
                          child: ScreenFpsBadge(controller: _canvasController),
                        ),
                        const SizedBox(width: 6),
                        _buildFloatingFullscreenBar(colorScheme),
                      ],
                    ),
                  ),
                ],
              ),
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

  Widget _buildFloatingFullscreenBar(ColorScheme colorScheme) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHigh.withAlpha(235),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: colorScheme.outlineVariant),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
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
          if (_hasBridgePeer)
            IconButton(
              key: const Key('fullscreen-switch-machine'),
              tooltip: _viewingBridge
                  ? 'Chuyển sang $_mainDisplayName'
                  : 'Chuyển sang $_bridgeDisplayName',
              visualDensity: VisualDensity.compact,
              onPressed: _loadingTarget
                  ? null
                  : () => _switchTarget(toBridge: !_viewingBridge),
              icon: Icon(
                _viewingBridge ? Icons.computer_rounded : Icons.hub_rounded,
                size: 20,
              ),
            ),
          if (_isRemoteTarget && _status.controlAvailable) ...[
            IconButton(
              key: const Key('fullscreen-toggle-control'),
              tooltip: _controlActive
                  ? 'Tắt điều khiển từ xa'
                  : 'Bật điều khiển chuột & bàn phím',
              visualDensity: VisualDensity.compact,
              style: _controlActive
                  ? IconButton.styleFrom(
                      backgroundColor: colorScheme.primaryContainer,
                      foregroundColor: colorScheme.onPrimaryContainer,
                    )
                  : null,
              onPressed: () => _setControlling(!_controlActive),
              icon: Icon(
                _controlActive ? Icons.mouse_rounded : Icons.mouse_outlined,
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
            tooltip: 'Thu nhỏ',
            visualDensity: VisualDensity.compact,
            onPressed: () => _setZoomed(false),
            icon: const Icon(Icons.fullscreen_exit_rounded, size: 20),
          ),
        ],
      ),
    );
  }

  /// Thanh / thẻ điều khiển từ xa tại chỗ (tự chuyển trạng thái có animation)
  Widget _buildRemoteControlSection(
    ColorScheme colorScheme,
    TextTheme textTheme,
  ) {
    final reduceMotion = reduceMotionOf(context);
    final duration =
        reduceMotion ? Duration.zero : const Duration(milliseconds: 200);

    Widget child;
    if (!_isRemoteTarget) {
      child = Container(
        key: const ValueKey('remote-local-notice'),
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
                _hasBridgePeer
                    ? 'Đang xem máy hiện tại — chuyển sang "$_bridgeDisplayName" phía trên để điều khiển chuột và bàn phím từ xa.'
                    : 'Đang kết nối máy hiện tại — điều khiển chuột và bàn phím chỉ bật khi kết nối sang thiết bị khác.',
                style: textTheme.bodySmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      );
    } else if (_status.controlAvailable) {
      child = Container(
        key: const ValueKey('remote-control-ready'),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: _controlActive
              ? colorScheme.primaryContainer.withAlpha(65)
              : colorScheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: _controlActive
                ? colorScheme.primary.withAlpha(150)
                : colorScheme.outlineVariant,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (_controlActive)
                  FilledButton.icon(
                    key: const Key('remote-control-toggle-btn'),
                    onPressed: () => _setControlling(false),
                    icon: const Icon(Icons.mouse_rounded, size: 18),
                    label: const Text('Đang điều khiển (Bấm để tắt)'),
                  )
                else
                  FilledButton.tonalIcon(
                    key: const Key('remote-control-toggle-btn'),
                    onPressed: () => _setControlling(true),
                    icon: const Icon(Icons.mouse_outlined, size: 18),
                    label: const Text('Điều khiển chuột & bàn phím'),
                  ),
                if (_controlActive) ...[
                  OutlinedButton.icon(
                    key: const Key('remote-keyboard-toggle-btn'),
                    onPressed: () =>
                        setState(() => _showKeyboardBar = !_showKeyboardBar),
                    icon: const Icon(Icons.keyboard_rounded, size: 18),
                    label: Text(_showKeyboardBar ? 'Ẩn bàn phím' : 'Bàn phím'),
                  ),
                  FilterChip(
                    key: const Key('remote-right-click-chip'),
                    selected: _rightClickNextTap,
                    label: const Text('Chuột phải'),
                    avatar: const Icon(Icons.ads_click_rounded, size: 16),
                    onSelected: (v) => setState(() => _rightClickNextTap = v),
                  ),
                ],
              ],
            ),
            if (_controlActive) ...[
              const SizedBox(height: 8),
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
                          ? 'Chuột và bàn phím đang gửi trực tiếp tới ${_viewingBridge ? _bridgeDisplayName : "máy chủ từ xa"}.'
                          : 'Bấm vào khung màn hình để gửi phím trực tiếp, hoặc dùng thanh Bàn phím.',
                      style: textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ),
            ],
            AnimatedSize(
              duration: duration,
              curve: Curves.easeOutCubic,
              child: _controlActive && _showKeyboardBar
                  ? Padding(
                      padding: const EdgeInsets.only(top: 10),
                      child: RemoteKeyboardBar(
                        onInput: _sendInput,
                        onClose: () => setState(() => _showKeyboardBar = false),
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
          ],
        ),
      );
    } else {
      final reason = _enableControlError.isNotEmpty
          ? _enableControlError
          : (_status.controlError.isNotEmpty
              ? _status.controlError
              : 'Máy chủ chưa bật quyền điều khiển chuột và bàn phím từ xa.');
      child = Container(
        key: const ValueKey('remote-control-permission'),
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
      child: AnimatedSwitcher(
        duration: duration,
        child: child,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final url = _activeRepo.viewerUrl(_status.viewerUrl);

    final String message;
    final IconData icon;
    if (_loadingTarget) {
      icon = Icons.sync_rounded;
      message = _viewingBridge
          ? 'Đang kết nối tới $_bridgeDisplayName…'
          : 'Đang tải trạng thái màn hình…';
    } else if (_targetError.isNotEmpty) {
      icon = Icons.cloud_off_rounded;
      message = _targetError;
    } else if (_live) {
      icon = Icons.cast_connected_rounded;
      message = _viewingBridge
          ? 'Đang phát trực tiếp ${_status.height}p từ $_bridgeDisplayName.'
          : 'Đang phát trực tiếp ${_status.height}p.';
    } else if (_status.starting) {
      icon = Icons.hourglass_top_rounded;
      message = 'Đang chờ xác nhận chia sẻ màn hình trên máy chủ.';
    } else if (_status.error.isNotEmpty) {
      icon = Icons.error_outline_rounded;
      message = _status.error;
    } else {
      icon = Icons.cast_rounded;
      message = _viewingBridge
          ? 'Máy cầu nối ($_bridgeDisplayName) chưa bật quay màn hình. Hãy bật "Quay màn hình" trên khay hệ thống / menu bar của máy đó.'
          : 'Chưa bật quay màn hình. Bật bằng checkbox "Stream màn hình" trên khay hệ thống của máy chủ.';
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
              title: _viewingBridge
                  ? 'Màn hình · $_bridgeDisplayName'
                  : 'Màn hình máy chủ',
              body: _buildPanel(colorScheme, textTheme, url, icon, message),
            ),
    );
  }

  Widget _buildPanel(
    ColorScheme colorScheme,
    TextTheme textTheme,
    String url,
    IconData icon,
    String message,
  ) {
    final list = ListView(
      padding: EdgeInsets.fromLTRB(16, _hasBridgePeer ? 8 : 16, 16, 16),
      children: [
        if (_loadingTarget) ...[
          const SizedBox(height: 24),
          const Center(child: ThrottledSpinner(size: 32, strokeWidth: 2)),
          const SizedBox(height: 12),
          Text(
            message,
            textAlign: TextAlign.center,
            style: textTheme.bodyMedium?.copyWith(
              color: colorScheme.onSurfaceVariant,
            ),
          ),
        ] else ...[
          if (_live) ...[
            _buildMonitorSelector(colorScheme, textTheme),
            const SizedBox(height: 12),
            _buildSurface(fill: false),
            const SizedBox(height: 12),
            _buildRemoteControlSection(colorScheme, textTheme),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: () => _setZoomed(true),
              icon: const Icon(Icons.fullscreen_rounded),
              label: const Text('Phóng to'),
            ),
            const SizedBox(height: 12),
          ],
          if (!_live && _status.starting && _targetError.isEmpty) ...[
            const Center(child: ThrottledSpinner(size: 32, strokeWidth: 2)),
          ] else ...[
            Icon(
              icon,
              size: 40,
              color: _targetError.isNotEmpty
                  ? colorScheme.error
                  : colorScheme.onSurfaceVariant,
            ),
          ],
          const SizedBox(height: 8),
          Text(
            message,
            textAlign: TextAlign.center,
            style: textTheme.bodyMedium?.copyWith(
              color: _targetError.isNotEmpty
                  ? colorScheme.error
                  : colorScheme.onSurfaceVariant,
            ),
          ),
          if (_targetError.isNotEmpty) ...[
            const SizedBox(height: 12),
            Center(
              child: FilledButton.tonalIcon(
                key: const Key('screen-retry-target-btn'),
                onPressed: () => _switchTarget(
                  toBridge: _viewingBridge,
                  forceReconnect: true,
                ),
                icon: const Icon(Icons.refresh_rounded, size: 18),
                label: const Text('Thử lại'),
              ),
            ),
          ] else if (!_live && _status.starting) ...[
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
                  FilledButton.tonalIcon(
                    key: const Key('screen-reopen-select-btn'),
                    onPressed: (_stoppingScreen || _switchingScreen)
                        ? null
                        : _reselectScreens,
                    icon: _switchingScreen
                        ? const ThrottledSpinner(size: 16, strokeWidth: 2)
                        : const Icon(Icons.desktop_windows_rounded, size: 18),
                    label: Text(
                      _switchingScreen
                          ? 'Đang mở chọn màn hình…'
                          : 'Chọn lại màn hình',
                    ),
                  ),
                ],
              ),
            ),
          ] else if (!_live) ...[
            const SizedBox(height: 14),
            Center(
              child: FilledButton.icon(
                key: const Key('screen-start-btn'),
                onPressed: (_stoppingScreen || _switchingScreen)
                    ? null
                    : _reselectScreens,
                icon: _switchingScreen
                    ? const ThrottledSpinner(size: 16, strokeWidth: 2)
                    : const Icon(Icons.desktop_windows_rounded, size: 18),
                label: Text(
                  _switchingScreen
                      ? 'Đang mở chọn màn hình trên máy chủ…'
                      : 'Bắt đầu chia sẻ / Chọn màn hình',
                ),
              ),
            ),
          ],
          if (!_live && _screenSelectError.isNotEmpty) ...[
            const SizedBox(height: 10),
            Text(
              _screenSelectError,
              textAlign: TextAlign.center,
              style: textTheme.bodySmall?.copyWith(color: colorScheme.error),
            ),
          ],
          if (_live && url.isNotEmpty) ...[
            const SizedBox(height: 16),
            SelectableText(
              url,
              textAlign: TextAlign.center,
              style: textTheme.bodySmall?.copyWith(
                fontFamily: 'monospace',
                color: colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: () => _openViewer(url),
              icon: const Icon(Icons.open_in_new_rounded),
              label: const Text('Mở trang xem trong trình duyệt'),
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: () => _copyUrl(url),
              icon: const Icon(Icons.copy_rounded),
              label: const Text('Sao chép địa chỉ xem'),
            ),
          ],
        ],
      ],
    );
    if (!_hasBridgePeer) return list;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          child: _buildMachineSwitcher(colorScheme, textTheme),
        ),
        Expanded(child: list),
      ],
    );
  }
}

class _MachineTabButton extends StatelessWidget {
  const _MachineTabButton({
    super.key,
    required this.label,
    required this.icon,
    required this.selected,
    this.statusDotColor,
    this.onTap,
  });

  final String label;
  final IconData icon;
  final bool selected;
  final Color? statusDotColor;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Material(
      color: selected ? colorScheme.primaryContainer : Colors.transparent,
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(8),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                icon,
                size: 16,
                color: selected
                    ? colorScheme.onPrimaryContainer
                    : colorScheme.onSurfaceVariant,
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.labelMedium?.copyWith(
                    color: selected
                        ? colorScheme.onPrimaryContainer
                        : colorScheme.onSurfaceVariant,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  ),
                ),
              ),
              if (statusDotColor != null) ...[
                const SizedBox(width: 6),
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    color: statusDotColor,
                    shape: BoxShape.circle,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

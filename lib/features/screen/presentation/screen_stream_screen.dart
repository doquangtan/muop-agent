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
import 'package:muop_agent/features/desktop/domain/desktop_entities.dart';
import 'package:muop_agent/features/desktop/domain/desktop_repository.dart';
import 'package:muop_agent/features/screen/data/screen_repository_impl.dart';
import 'package:muop_agent/features/screen/domain/remote_host_check.dart';
import 'package:muop_agent/features/screen/domain/screen_entities.dart';
import 'package:muop_agent/features/screen/domain/screen_repository.dart';
import 'package:muop_agent/features/screen/presentation/desktop_hybrid_panel.dart';
import 'package:muop_agent/features/screen/presentation/remote_control_surface.dart';
import 'package:muop_agent/features/screen/presentation/remote_keyboard_bar.dart';
import 'package:muop_agent/features/screen/presentation/screen_window_picker_sheet.dart';
import 'package:muop_agent/features/screen/presentation/tile_canvas_controller.dart';
import 'package:muop_agent/features/settings/presentation/settings_screen.dart';

/// Màn hình máy chủ đang được quay, hỗ trợ chuyển nhanh sang màn hình của máy cầu nối (Bridge)
/// và điều khiển chuột/bàn phím từ xa khi kết nối sang thiết bị khác không phải IP máy hiện tại.
class ScreenStreamScreen extends ConsumerWidget {
  const ScreenStreamScreen({
    super.key,
    this.repository,
    this.bridgeRepository,
    this.desktopRepository,
    this.peerRepositoryFactory,
  });

  /// Cho phép test truyền repository giả; mặc định dùng [AppDependencies.screen]
  final ScreenRepository? repository;

  /// Cho phép test truyền bridge repository giả; mặc định dùng [AppDependencies.bridge]
  final BridgeRepository? bridgeRepository;

  /// Cho phép test truyền desktop repository giả; mặc định dùng [AppDependencies.desktop]
  final DesktopRepository? desktopRepository;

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
      desktopRepository: desktopRepository ?? AppDependencies.desktop,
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
    required this.desktopRepository,
    required this.peerRepositoryFactory,
  });

  final String serverAddress;
  final ScreenRepository mainRepository;
  final BridgeRepository bridgeRepository;
  final DesktopRepository desktopRepository;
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

  /// Trạng thái đang chuyển màn hình / mở lại hộp thoại chọn màn hình / hủy chờ
  bool _switchingScreen = false;
  bool _stoppingScreen = false;
  int _screenOpEpoch = 0;
  String _switchingScreenLabel = '';
  String _screenSelectError = '';

  final FocusNode _surfaceFocusNode = FocusNode(
    debugLabel: 'RemoteScreenSurface',
  );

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
    final meta = await widget.bridgeRepository.fetchPeerMeta(
      widget.serverAddress,
    );
    if (!mounted) return;
    final name = meta.hostname.trim();
    if (name.isNotEmpty && name != _bridgeHostname) {
      setState(() => _bridgeHostname = name);
    }
  }

  void _attachActiveRepo(ScreenRepository repo) {
    _statusSub?.cancel();
    _remoteSub?.cancel();
    _inputBlockedSub?.cancel();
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
    _inputBlockedSub = repo.inputBlockedStream.listen((event) {
      if (!mounted || _activeRepo != repo) return;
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
    _pointerAuthToken++;
    _stopControlInternal(notifyServer: true);
    _stopFrames();
    _statusSub?.cancel();
    _remoteSub?.cancel();
    _inputBlockedSub?.cancel();
    _ownedPeerRepo?.dispose();
    _ownedPeerRepo = null;

    setState(() {
      _viewingBridge = toBridge;
      _loadingTarget = true;
      _targetError = '';
      _enablingControl = false;
      _enableControlError = '';
      _authorizingPointer = false;
      _pointerDeniedError = '';
      _pointerDeniedPolicy = null;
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
    _inputBlockedSub?.cancel();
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
  Future<void> _backToMonitor() => _runScreenOp(
    busyLabel: 'Đang quay lại toàn màn hình…',
    action: (repo) async {
      final latest = await repo.selectScreen(0);
      if (mounted && _activeRepo == repo) {
        _canvasController.clear();
        _frameAspectRatio = latest.aspectRatio;
      }
      _lastActiveScreen = latest.activeScreen;
      return latest;
    },
  );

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
            Text(
              _screenSelectError,
              style: textTheme.bodySmall?.copyWith(color: colorScheme.error),
            ),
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
    final scheme = Theme.of(context).colorScheme;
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
                        onSelected: _switchingScreen
                            ? null
                            : (_) => _selectScreen(s.index),
                      ),
                    ),
                if (_live || (!windowMode && _targetError.isEmpty))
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
                      onPressed: _switchingScreen ? null : _backToMonitor,
                    ),
                  if (control.isNotEmpty) _bannerDivider(colorScheme),
                  ...control,
                ],
                if (_targetError.isEmpty) ...[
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
          child: Text(
            _screenSelectError,
            style: textTheme.bodySmall?.copyWith(color: colorScheme.error),
          ),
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
      child: _hybridMode && _targetError.isEmpty
          ? Padding(
              key: const Key('screen-hybrid-toggle-bar'),
              padding: const EdgeInsets.only(top: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6, left: 4),
                    child: Text(
                      'Đang mở bảng điều khiển ngữ nghĩa (${_viewingBridge ? _bridgeDisplayName : _mainDisplayName})',
                      style: textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  DesktopHybridPanel(
                    key: ValueKey('hybrid-$_targetAddress'),
                    serverAddress: _targetAddress,
                    repository: widget.desktopRepository,
                  ),
                ],
              ),
            )
          : const SizedBox.shrink(),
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
                                ? 'Chuột và bàn phím đang gửi trực tiếp tới ${_viewingBridge ? _bridgeDisplayName : "máy chủ từ xa"}.'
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
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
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
          if (!_live && !_status.starting && _status.isWindowSource) ...[
            _buildWindowEnded(colorScheme, textTheme),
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
          if (!_live && _screenSelectError.isNotEmpty) ...[
            const SizedBox(height: 10),
            Text(
              _screenSelectError,
              textAlign: TextAlign.center,
              style: textTheme.bodySmall?.copyWith(color: colorScheme.error),
            ),
          ],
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
                    if (_hasBridgePeer) ...[
                      _buildMachineSwitcher(colorScheme, textTheme),
                      const SizedBox(height: 8),
                    ],
                    if (!_loadingTarget) ...[
                      _buildBanner(colorScheme, textTheme),
                      _buildBannerStatus(colorScheme, textTheme),
                      _buildHybridPanel(colorScheme, textTheme),
                    ],
                  ],
                ),
              ),
            ),
            Expanded(
              child: !_loadingTarget && _targetError.isEmpty && _live
                  ? _buildLiveArea(colorScheme, textTheme)
                  : _buildStateList(colorScheme, textTheme, icon, message),
            ),
          ],
        );
      },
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

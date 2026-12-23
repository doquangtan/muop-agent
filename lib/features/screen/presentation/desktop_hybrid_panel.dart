import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/desktop/domain/desktop_entities.dart';
import 'package:muop_agent/features/desktop/domain/desktop_repository.dart';

/// Các chế độ chỉnh sửa văn bản của `desk_text`.
enum _TextEditOp {
  set('set', 'Thay thế (set)'),
  insert('insert', 'Chèn (insert)'),
  append('append', 'Nối cuối (append)'),
  clear('clear', 'Xóa (clear)');

  const _TextEditOp(this.apiValue, this.label);
  final String apiValue;
  final String label;
}

/// Ngăn điều khiển desktop theo chế độ Hybrid không chiếm chuột (`desk_*` AT-SPI, XDG, MPRIS).
/// Chính sách chuột chỉ chỉnh ở Cài đặt (máy chủ localhost), không nằm ở đây.
class DesktopHybridPanel extends StatefulWidget {
  const DesktopHybridPanel({
    super.key,
    required this.serverAddress,
    this.repository,
  });

  final String serverAddress;
  final DesktopRepository? repository;

  @override
  State<DesktopHybridPanel> createState() => _DesktopHybridPanelState();
}

class _DesktopHybridPanelState extends State<DesktopHybridPanel> {
  static const int _initialVisibleNodes = 30;

  DesktopRepository get _repo => widget.repository ?? AppDependencies.desktop;

  int _epoch = 0;

  // Trạng thái desktop
  DesktopStatus? _status;
  bool _loadingStatus = false;
  String _statusError = '';

  bool _enablingA11y = false;
  String _a11yError = '';

  // Danh sách ứng dụng & cây phần tử
  List<DesktopApp> _apps = const [];
  bool _loadingApps = false;
  String _appsError = '';
  DesktopApp? _selectedApp;

  List<DesktopNode> _nodes = const [];
  bool _nodesTruncated = false;
  bool _loadingNodes = false;
  String _nodesBusyLabel = '';
  String _nodesError = '';
  bool _isFindMode = false;
  bool _findByText = false;
  int _visibleNodeLimit = _initialVisibleNodes;

  // Thao tác từng phần tử & nhập liệu tại chỗ
  final Map<String, String> _busyNodeActions = {};
  final Map<String, ({bool ok, String message})> _nodeFeedback = {};
  String? _editingTextNodeRef;
  _TextEditOp _textEditOp = _TextEditOp.set;

  // Tác vụ nhanh không chiếm chuột (thu gọn / mở rộng tại chỗ)
  bool _showQuickActions = false;
  bool _launchingApp = false;
  ({bool ok, String message})? _launchFeedback;
  bool _openingTarget = false;
  ({bool ok, String message})? _openFeedback;

  bool _mediaBusy = false;
  String _mediaBusyLabel = '';
  List<String> _mediaPlayers = const [];
  String? _selectedMediaPlayer;
  DesktopMediaResult? _mediaStatus;
  String _mediaFeedback = '';
  String _mediaError = '';

  final TextEditingController _findController = TextEditingController();
  final TextEditingController _nodeTextController = TextEditingController();
  final TextEditingController _launchAppController = TextEditingController();
  final TextEditingController _openTargetController = TextEditingController();

  @override
  void initState() {
    super.initState();
    unawaited(_loadInitial());
  }

  @override
  void didUpdateWidget(covariant DesktopHybridPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.serverAddress != widget.serverAddress ||
        oldWidget.repository != widget.repository) {
      _resetForNewTarget();
      unawaited(_loadInitial());
    }
  }

  @override
  void dispose() {
    _epoch++;
    _findController.dispose();
    _nodeTextController.dispose();
    _launchAppController.dispose();
    _openTargetController.dispose();
    super.dispose();
  }

  void _resetForNewTarget() {
    _epoch++;
    _status = null;
    _loadingStatus = false;
    _statusError = '';
    _enablingA11y = false;
    _a11yError = '';
    _apps = const [];
    _loadingApps = false;
    _appsError = '';
    _selectedApp = null;
    _nodes = const [];
    _nodesTruncated = false;
    _loadingNodes = false;
    _nodesBusyLabel = '';
    _nodesError = '';
    _isFindMode = false;
    _visibleNodeLimit = _initialVisibleNodes;
    _busyNodeActions.clear();
    _nodeFeedback.clear();
    _editingTextNodeRef = null;
    _nodeTextController.clear();
    _findController.clear();
    _launchingApp = false;
    _launchFeedback = null;
    _openingTarget = false;
    _openFeedback = null;
    _mediaBusy = false;
    _mediaBusyLabel = '';
    _mediaPlayers = const [];
    _selectedMediaPlayer = null;
    _mediaStatus = null;
    _mediaFeedback = '';
    _mediaError = '';
  }

  Future<void> _loadInitial() async {
    await Future.wait([_loadStatus(), _loadApps()]);
  }

  Future<void> _loadStatus() async {
    final epoch = _epoch;
    final addr = widget.serverAddress;
    if (mounted) {
      setState(() {
        _loadingStatus = true;
        _statusError = '';
      });
    }
    try {
      final res = await _repo.fetchStatus(addr);
      if (!mounted || epoch != _epoch) return;
      setState(() {
        _loadingStatus = false;
        _status = res;
        if (res.ok) {
          _statusError = '';
        } else {
          _statusError = res.error.isNotEmpty
              ? res.error
              : 'Không lấy được trạng thái desktop từ máy chủ.';
        }
      });
    } catch (e) {
      if (!mounted || epoch != _epoch) return;
      setState(() {
        _loadingStatus = false;
        _statusError = 'Lỗi kiểm tra trạng thái desktop: $e';
      });
    }
  }

  Future<void> _enableA11y() async {
    if (_enablingA11y) return;
    final epoch = _epoch;
    final addr = widget.serverAddress;
    setState(() {
      _enablingA11y = true;
      _a11yError = '';
    });

    String err = '';
    try {
      final res = await _repo.enableA11y(addr);
      if (!mounted || epoch != _epoch) return;
      if (!res.ok) {
        err = res.error.isNotEmpty
            ? res.error
            : 'Không mở được trợ năng trên máy chủ.';
      }
    } catch (e) {
      if (!mounted || epoch != _epoch) return;
      err = 'Lỗi mở trợ năng: $e';
    }

    // Đối soát trạng thái thật bằng GET /api/desktop/status
    DesktopStatus? latest;
    try {
      latest = await _repo.fetchStatus(addr);
    } catch (_) {}

    if (!mounted || epoch != _epoch) return;
    final becameEnabled = latest?.ok == true && latest!.a11yEnabled;
    setState(() {
      _enablingA11y = false;
      if (latest != null) {
        _status = latest;
      }
      _a11yError = err;
    });
    if (becameEnabled) {
      unawaited(_loadApps());
    }
  }

  Future<void> _loadApps() async {
    if (_loadingApps) return;
    final epoch = _epoch;
    final addr = widget.serverAddress;
    setState(() {
      _loadingApps = true;
      _appsError = '';
    });
    try {
      final res = await _repo.fetchApps(addr, onlyWithWindows: true);
      if (!mounted || epoch != _epoch) return;
      setState(() {
        _loadingApps = false;
        if (res.ok) {
          _apps = res.apps;
          _appsError = '';
          final selected = _selectedApp;
          if (selected != null) {
            final match = _apps.where(
              (a) =>
                  a.nodeRef == selected.nodeRef ||
                  (_status?.isMacOS == true
                      ? a.pid > 0 &&
                            a.pid == selected.pid &&
                            a.name == selected.name
                      : a.name.isNotEmpty && a.name == selected.name),
            );
            _selectedApp = match.isNotEmpty ? match.first : null;
          }
        } else {
          _appsError = res.error.isNotEmpty
              ? res.error
              : 'Không tải được danh sách ứng dụng.';
        }
      });
    } catch (e) {
      if (!mounted || epoch != _epoch) return;
      setState(() {
        _loadingApps = false;
        _appsError = 'Lỗi tải danh sách ứng dụng: $e';
      });
    }
  }

  Future<void> _selectApp(DesktopApp? app) async {
    final epoch = _epoch;
    setState(() {
      _selectedApp = app;
      _isFindMode = false;
      _nodesError = '';
      _editingTextNodeRef = null;
      _visibleNodeLimit = _initialVisibleNodes;
    });
    if (app == null) {
      setState(() {
        _nodes = const [];
        _nodesTruncated = false;
      });
      return;
    }
    await _loadTreeForSelectedApp(epoch: epoch);
  }

  Future<void> _loadTreeForSelectedApp({int? epoch}) async {
    final app = _selectedApp;
    if (app == null) return;
    final expectedEpoch = epoch ?? _epoch;
    final addr = widget.serverAddress;
    final appKey = _appFilter(app);

    setState(() {
      _loadingNodes = true;
      _nodesBusyLabel =
          'Đang tải phần tử của ${app.name.isNotEmpty ? app.name : app.nodeRef}…';
      _nodesError = '';
      _isFindMode = false;
      _visibleNodeLimit = _initialVisibleNodes;
    });

    try {
      final res = await _repo.fetchTree(
        addr,
        app: appKey,
        interactiveOnly: true,
        maxDepth: 4,
        maxNodes: 150,
      );
      if (!mounted || expectedEpoch != _epoch) return;
      setState(() {
        _loadingNodes = false;
        _nodesBusyLabel = '';
        if (res.ok) {
          _nodes = res.nodes;
          _nodesTruncated = res.truncated;
          _nodesError = '';
        } else {
          _nodes = const [];
          _nodesTruncated = false;
          _nodesError = res.error.isNotEmpty
              ? res.error
              : 'Không đọc được cây phần tử giao diện.';
        }
      });
    } catch (e) {
      if (!mounted || expectedEpoch != _epoch) return;
      setState(() {
        _loadingNodes = false;
        _nodesBusyLabel = '';
        _nodesError = 'Lỗi đọc cây phần tử: $e';
      });
    }
  }

  String _appFilter(DesktopApp app) =>
      _status?.isMacOS == true || app.name.trim().isEmpty
      ? app.nodeRef
      : app.name;

  Future<void> _runFind() async {
    if (_loadingNodes) return;
    final query = _findController.text.trim();
    if (query.isEmpty) {
      if (_selectedApp != null) {
        await _loadTreeForSelectedApp();
      } else {
        setState(() {
          _nodesError = 'Nhập tên hoặc nội dung phần tử để tìm kiếm.';
        });
      }
      return;
    }

    final epoch = _epoch;
    final addr = widget.serverAddress;
    final app = _selectedApp;

    setState(() {
      _loadingNodes = true;
      _nodesBusyLabel = 'Đang tìm "$query"…';
      _nodesError = '';
      _isFindMode = true;
      _editingTextNodeRef = null;
      _visibleNodeLimit = _initialVisibleNodes;
    });

    try {
      final res = await _repo.findNodes(
        addr,
        app: app == null ? null : _appFilter(app),
        nameContains: _findByText ? null : query,
        text: _findByText ? query : null,
        limit: 50,
      );
      if (!mounted || epoch != _epoch) return;
      setState(() {
        _loadingNodes = false;
        _nodesBusyLabel = '';
        if (res.ok) {
          _nodes = res.nodes;
          _nodesTruncated = res.truncated;
          _nodesError = '';
        } else {
          _nodes = const [];
          _nodesTruncated = false;
          _nodesError = res.error.isNotEmpty
              ? res.error
              : 'Không tìm được phần tử phù hợp.';
        }
      });
    } catch (e) {
      if (!mounted || epoch != _epoch) return;
      setState(() {
        _loadingNodes = false;
        _nodesBusyLabel = '';
        _nodesError = 'Lỗi tìm kiếm phần tử: $e';
      });
    }
  }

  Future<void> _performNodeAction(
    DesktopNode node, {
    required String action,
    required String busyLabel,
    required String successLabel,
  }) async {
    final nodeRef = node.nodeRef;
    if (_busyNodeActions.containsKey(nodeRef)) return;
    final epoch = _epoch;
    final addr = widget.serverAddress;

    // Quy tắc 00.1: phản hồi bận ngay trên đúng dòng đó
    setState(() {
      _busyNodeActions[nodeRef] = busyLabel;
      _nodeFeedback.remove(nodeRef);
    });

    DesktopNode? updatedNode;
    bool ok = false;
    String message = '';

    try {
      final res = await _repo.act(addr, ref: nodeRef, action: action);
      if (!mounted || epoch != _epoch) return;
      if (res.ok && res.performed) {
        ok = true;
        message = successLabel;
        updatedNode = res.after;
      } else {
        ok = false;
        message = res.error.isNotEmpty
            ? res.error
            : 'Ứng dụng không thực hiện được thao tác "$action".';
      }
    } catch (e) {
      if (!mounted || epoch != _epoch) return;
      ok = false;
      message = 'Lỗi thao tác phần tử: $e';
    }

    // Làm mới node nếu server chưa trả `after`
    if (ok && updatedNode == null) {
      try {
        final refreshed = await _repo.fetchTree(
          addr,
          ref: nodeRef,
          maxDepth: 0,
          maxNodes: 1,
          interactiveOnly: false,
        );
        if (mounted &&
            epoch == _epoch &&
            refreshed.ok &&
            refreshed.nodes.isNotEmpty) {
          updatedNode = refreshed.nodes.first;
        }
      } catch (_) {}
    }

    if (!mounted || epoch != _epoch) return;
    setState(() {
      _busyNodeActions.remove(nodeRef);
      _nodeFeedback[nodeRef] = (ok: ok, message: message);
      if (updatedNode != null) {
        _replaceNodeInList(nodeRef, updatedNode);
      }
    });
  }

  Future<void> _submitNodeText(DesktopNode node, {String? overrideOp}) async {
    final nodeRef = node.nodeRef;
    if (_busyNodeActions.containsKey(nodeRef)) return;
    final op = overrideOp ?? _textEditOp.apiValue;
    final isPassword = _isPasswordNode(node);
    if (op == 'get' && isPassword) {
      setState(() {
        _nodeFeedback[nodeRef] = (
          ok: false,
          message: 'Không được đọc nội dung trường mật khẩu.',
        );
      });
      return;
    }

    final epoch = _epoch;
    final addr = widget.serverAddress;
    final input = _nodeTextController.text;

    final busyLabel = switch (op) {
      'get' => 'Đang đọc văn bản…',
      'clear' => 'Đang xóa văn bản…',
      _ => 'Đang gửi văn bản…',
    };

    setState(() {
      _busyNodeActions[nodeRef] = busyLabel;
      _nodeFeedback.remove(nodeRef);
    });

    bool ok = false;
    String message = '';
    String? returnedText;

    try {
      final res = await _repo.textOp(
        addr,
        ref: nodeRef,
        op: op,
        text: (op == 'get' || op == 'clear') ? null : input,
      );
      if (!mounted || epoch != _epoch) return;
      if (res.ok && res.performed) {
        ok = true;
        returnedText = res.text;
        if (op == 'get') {
          final content = res.text ?? '';
          _nodeTextController.text = content;
          message = content.isEmpty
              ? 'Ô văn bản đang trống.'
              : 'Đã đọc ${content.length} ký tự${res.truncated ? ' (cắt gọn)' : ''}.';
        } else if (op == 'clear') {
          _nodeTextController.clear();
          message = 'Đã xóa nội dung ô văn bản.';
        } else {
          if (isPassword) {
            _nodeTextController.clear();
          }
          message = 'Đã cập nhật văn bản không chiếm chuột.';
        }
      } else {
        ok = false;
        message = res.error.isNotEmpty
            ? res.error
            : 'Không thể xử lý văn bản trên phần tử này.';
      }
    } catch (e) {
      if (!mounted || epoch != _epoch) return;
      ok = false;
      message = 'Lỗi thao tác văn bản: $e';
    }

    DesktopNode? refreshedNode;
    if (ok && !isPassword) {
      try {
        final refreshed = await _repo.fetchTree(
          addr,
          ref: nodeRef,
          maxDepth: 0,
          maxNodes: 1,
          interactiveOnly: false,
        );
        if (mounted &&
            epoch == _epoch &&
            refreshed.ok &&
            refreshed.nodes.isNotEmpty) {
          refreshedNode = refreshed.nodes.first;
        }
      } catch (_) {}
    }

    if (!mounted || epoch != _epoch) return;
    setState(() {
      _busyNodeActions.remove(nodeRef);
      _nodeFeedback[nodeRef] = (ok: ok, message: message);
      if (refreshedNode != null) {
        _replaceNodeInList(nodeRef, refreshedNode);
      } else if (ok && !isPassword && returnedText != null) {
        _replaceNodeInList(nodeRef, _copyNodeWithText(node, returnedText));
      } else if (ok && op == 'clear' && !isPassword) {
        _replaceNodeInList(nodeRef, _copyNodeWithText(node, ''));
      }
    });
  }

  void _replaceNodeInList(String nodeRef, DesktopNode next) {
    final idx = _nodes.indexWhere((n) => n.nodeRef == nodeRef);
    if (idx < 0) return;
    final updated = List<DesktopNode>.of(_nodes);
    updated[idx] = next;
    _nodes = updated;
  }

  DesktopNode _copyNodeWithText(DesktopNode node, String nextText) =>
      DesktopNode(
        ref: node.ref,
        role: node.role,
        name: node.name,
        description: node.description,
        states: node.states,
        actions: node.actions,
        text: nextText,
        value: node.value,
        bounds: node.bounds,
        depth: node.depth,
        parentRef: node.parentRef,
        childCount: node.childCount,
      );

  Future<void> _launchApp() async {
    final query = _launchAppController.text.trim();
    if (query.isEmpty) {
      setState(() {
        _launchFeedback = (ok: false, message: 'Nhập tên hoặc ID ứng dụng.');
      });
      return;
    }
    if (_launchingApp) return;
    final epoch = _epoch;
    final addr = widget.serverAddress;
    setState(() {
      _launchingApp = true;
      _launchFeedback = null;
    });
    try {
      final res = await _repo.launchApp(addr, app: query);
      if (!mounted || epoch != _epoch) return;
      setState(() {
        _launchingApp = false;
        _launchFeedback = res.ok
            ? (
                ok: true,
                message: res.pid != null
                    ? 'Đã mở "$query" (PID ${res.pid}).'
                    : 'Đã gửi lệnh mở "$query".',
              )
            : (
                ok: false,
                message: res.error.isNotEmpty
                    ? res.error
                    : 'Không mở được ứng dụng "$query".',
              );
      });
      if (res.ok) {
        _launchAppController.clear();
        unawaited(_loadApps());
      }
    } catch (e) {
      if (!mounted || epoch != _epoch) return;
      setState(() {
        _launchingApp = false;
        _launchFeedback = (ok: false, message: 'Lỗi mở ứng dụng: $e');
      });
    }
  }

  Future<void> _openTarget() async {
    final target = _openTargetController.text.trim();
    if (target.isEmpty) {
      setState(() {
        _openFeedback = (ok: false, message: 'Nhập URL hoặc đường dẫn tệp.');
      });
      return;
    }
    if (_openingTarget) return;
    final epoch = _epoch;
    final addr = widget.serverAddress;
    setState(() {
      _openingTarget = true;
      _openFeedback = null;
    });
    try {
      final res = await _repo.openTarget(addr, target: target);
      if (!mounted || epoch != _epoch) return;
      setState(() {
        _openingTarget = false;
        _openFeedback = res.ok
            ? (ok: true, message: 'Đã mở "$target" trên máy chủ.')
            : (
                ok: false,
                message: res.error.isNotEmpty
                    ? res.error
                    : 'Không mở được "$target".',
              );
      });
      if (res.ok) {
        _openTargetController.clear();
      }
    } catch (e) {
      if (!mounted || epoch != _epoch) return;
      setState(() {
        _openingTarget = false;
        _openFeedback = (ok: false, message: 'Lỗi mở URL/tệp: $e');
      });
    }
  }

  Future<void> _runMediaOp(String op, {required String busyLabel}) async {
    if (_mediaBusy) return;
    final epoch = _epoch;
    final addr = widget.serverAddress;
    final player = _selectedMediaPlayer;

    setState(() {
      _mediaBusy = true;
      _mediaBusyLabel = busyLabel;
      _mediaError = '';
      _mediaFeedback = '';
    });

    try {
      final res = await _repo.mediaOp(addr, op: op, player: player);
      if (!mounted || epoch != _epoch) return;
      if (!res.ok) {
        setState(() {
          _mediaBusy = false;
          _mediaBusyLabel = '';
          _mediaError = res.error.isNotEmpty
              ? res.error
              : 'Không thực hiện được lệnh media "$op".';
        });
        return;
      }

      if (op == 'list') {
        setState(() {
          _mediaBusy = false;
          _mediaBusyLabel = '';
          _mediaPlayers = res.players;
          if (_selectedMediaPlayer != null &&
              !_mediaPlayers.contains(_selectedMediaPlayer)) {
            _selectedMediaPlayer = null;
          }
          _mediaFeedback = res.players.isEmpty
              ? 'Không có trình phát MPRIS nào đang chạy.'
              : 'Tìm thấy ${res.players.length} trình phát media.';
        });
        return;
      }

      if (op == 'status') {
        setState(() {
          _mediaBusy = false;
          _mediaBusyLabel = '';
          _mediaStatus = res;
          _mediaFeedback = _formatMediaSummary(res);
        });
        return;
      }

      // Các thao tác phát/dừng/chuyển bài: đối soát trạng thái mới nhất từ server
      DesktopMediaResult? latestStatus;
      try {
        final st = await _repo.mediaOp(
          addr,
          op: 'status',
          player: res.player ?? player,
        );
        if (st.ok) latestStatus = st;
      } catch (_) {}

      if (!mounted || epoch != _epoch) return;
      setState(() {
        _mediaBusy = false;
        _mediaBusyLabel = '';
        if (latestStatus != null) {
          _mediaStatus = latestStatus;
          _mediaFeedback = _formatMediaSummary(latestStatus);
        } else {
          _mediaFeedback =
              'Đã gửi lệnh "$op" tới ${res.player ?? 'trình phát'}.';
        }
      });
    } catch (e) {
      if (!mounted || epoch != _epoch) return;
      setState(() {
        _mediaBusy = false;
        _mediaBusyLabel = '';
        _mediaError = 'Lỗi điều khiển media: $e';
      });
    }
  }

  String _formatMediaSummary(DesktopMediaResult res) {
    final parts = <String>[
      if (res.player != null && res.player!.isNotEmpty) res.player!,
      if (res.status != null && res.status!.isNotEmpty) res.status!,
      if (res.title != null && res.title!.isNotEmpty) res.title!,
    ];
    return parts.isEmpty ? 'Đã cập nhật trạng thái media.' : parts.join(' · ');
  }

  static bool _isPasswordNode(DesktopNode node) {
    final role = node.role.trim().toLowerCase();
    return role == 'password text' || role == 'password';
  }

  static bool _isTextEditableNode(DesktopNode node) {
    final role = node.role.trim().toLowerCase();
    return node.isEditable ||
        role == 'text' ||
        role == 'entry' ||
        role == 'password text' ||
        role == 'document text' ||
        role == 'search entry';
  }

  static bool _supportsPress(DesktopNode node) {
    final actions = node.actions.map((a) => a.toLowerCase()).toSet();
    if (actions.contains('click') ||
        actions.contains('press') ||
        actions.contains('activate')) {
      return true;
    }
    final role = node.role.trim().toLowerCase();
    return role == 'button' ||
        role == 'push button' ||
        role == 'push button menu' ||
        role == 'link' ||
        role == 'menu item' ||
        role == 'page tab' ||
        role == 'list item' ||
        role == 'tree item';
  }

  static String _pressActionName(DesktopNode node) {
    for (final a in node.actions) {
      if (a.toLowerCase() == 'press') return 'press';
    }
    return 'click';
  }

  static bool _supportsToggle(DesktopNode node) {
    final actions = node.actions.map((a) => a.toLowerCase()).toSet();
    if (actions.contains('toggle')) return true;
    final role = node.role.trim().toLowerCase();
    if (role == 'check box' ||
        role == 'toggle button' ||
        role == 'check menu item' ||
        role == 'radio button' ||
        role == 'radio menu item') {
      return true;
    }
    final states = node.states.map((s) => s.toLowerCase()).toSet();
    return states.contains('checked') || states.contains('checkable');
  }

  Duration _animDuration(BuildContext context) => reduceMotionOf(context)
      ? Duration.zero
      : const Duration(milliseconds: 180);

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final duration = _animDuration(context);

    return Container(
      key: const Key('desktop-hybrid-panel'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: colorScheme.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildHeader(colorScheme, textTheme),
          const SizedBox(height: 10),
          AnimatedSize(
            duration: duration,
            curve: Curves.easeOutCubic,
            child: _buildStatusNotice(colorScheme, textTheme),
          ),
          const SizedBox(height: 10),
          _buildAppsSection(colorScheme, textTheme, duration),
          const SizedBox(height: 10),
          _buildFindBar(colorScheme, textTheme),
          const SizedBox(height: 10),
          _buildNodesSection(colorScheme, textTheme, duration),
          if (_status?.isMacOS != true) ...[
            const SizedBox(height: 10),
            _buildQuickActionsSection(colorScheme, textTheme, duration),
          ],
        ],
      ),
    );
  }

  Widget _buildHeader(ColorScheme colorScheme, TextTheme textTheme) {
    return Row(
      children: [
        Icon(Icons.account_tree_rounded, size: 18, color: colorScheme.primary),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            'Điều khiển không chiếm chuột (Hybrid)',
            style: textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
          ),
        ),
        if (_loadingStatus)
          const ThrottledSpinner(size: 14, strokeWidth: 2)
        else
          IconButton(
            key: const Key('hybrid-reload-status-btn'),
            tooltip: 'Làm mới trạng thái desktop',
            visualDensity: VisualDensity.compact,
            onPressed: _loadInitial,
            icon: const Icon(Icons.refresh_rounded, size: 18),
          ),
      ],
    );
  }

  Widget _buildStatusNotice(ColorScheme colorScheme, TextTheme textTheme) {
    if (_statusError.isNotEmpty) {
      return Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Container(
          key: const Key('hybrid-status-error'),
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: colorScheme.errorContainer.withAlpha(80),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: colorScheme.error.withAlpha(120)),
          ),
          child: Row(
            children: [
              Icon(
                Icons.error_outline_rounded,
                size: 16,
                color: colorScheme.error,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _statusError,
                  style: textTheme.bodySmall?.copyWith(
                    color: colorScheme.error,
                  ),
                ),
              ),
              TextButton(
                onPressed: _loadingStatus ? null : _loadStatus,
                child: const Text('Thử lại'),
              ),
            ],
          ),
        ),
      );
    }

    final status = _status;
    if (status == null || !status.ok) return const SizedBox.shrink();

    if (!status.supported) {
      return Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Container(
          key: const Key('hybrid-unsupported-notice'),
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: colorScheme.surfaceContainer,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: colorScheme.outlineVariant),
          ),
          child: Text(
            'Máy chủ hiện không hỗ trợ điều khiển qua trợ năng.',
            style: textTheme.bodySmall?.copyWith(
              color: colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      );
    }

    if (!status.a11yEnabled) {
      return Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Container(
          key: const Key('hybrid-a11y-warning'),
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: context.status.warning.withAlpha(24),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: context.status.warning.withAlpha(120)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    Icons.accessibility_new_rounded,
                    size: 18,
                    color: context.status.warning,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      status.isMacOS
                          ? 'Trên Mac, vào Quyền riêng tư & Bảo mật → Trợ năng và bật Muop Agents Server. Sau đó bấm Làm mới.'
                          : 'Trợ năng AT-SPI đang tắt trên máy chủ. Bật trợ năng để đọc và bấm phần tử không chiếm chuột.',
                      style: textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurface,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerLeft,
                child: FilledButton.tonalIcon(
                  key: const Key('hybrid-enable-a11y-btn'),
                  onPressed: _enablingA11y ? null : _enableA11y,
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                  icon: _enablingA11y
                      ? const ThrottledSpinner(size: 14, strokeWidth: 2)
                      : const Icon(Icons.bolt_rounded, size: 16),
                  label: Text(
                    _enablingA11y
                        ? (status.isMacOS
                              ? 'Đang mở cài đặt…'
                              : 'Đang bật trợ năng…')
                        : (status.isMacOS
                              ? 'Mở Trợ năng trên Mac'
                              : 'Bật trợ năng'),
                  ),
                ),
              ),
              if (_a11yError.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(
                  _a11yError,
                  style: textTheme.bodySmall?.copyWith(
                    color: colorScheme.error,
                  ),
                ),
              ],
            ],
          ),
        ),
      );
    }

    return const SizedBox.shrink();
  }

  Widget _buildAppsSection(
    ColorScheme colorScheme,
    TextTheme textTheme,
    Duration duration,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                'Ứng dụng đang mở',
                style: textTheme.labelLarge?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            if (_selectedApp != null)
              TextButton(
                key: const Key('hybrid-clear-app-btn'),
                onPressed: _loadingNodes ? null : () => _selectApp(null),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                ),
                child: const Text(
                  'Toàn desktop',
                  style: TextStyle(fontSize: 12),
                ),
              ),
            OutlinedButton.icon(
              key: const Key('hybrid-refresh-apps-btn'),
              onPressed: _loadingApps ? null : _loadApps,
              style: OutlinedButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 4,
                ),
              ),
              icon: _loadingApps
                  ? const ThrottledSpinner(size: 13, strokeWidth: 2)
                  : const Icon(Icons.refresh_rounded, size: 15),
              label: Text(
                _loadingApps ? 'Đang tải ứng dụng...' : 'Làm mới',
                style: const TextStyle(fontSize: 12),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        AnimatedSize(
          duration: duration,
          curve: Curves.easeOutCubic,
          child: _appsError.isNotEmpty
              ? Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Text(
                    _appsError,
                    style: textTheme.bodySmall?.copyWith(
                      color: colorScheme.error,
                    ),
                  ),
                )
              : (_apps.isEmpty
                    ? Text(
                        _loadingApps
                            ? 'Đang tải ứng dụng...'
                            : 'Chưa phát hiện ứng dụng nào có cửa sổ đang mở.',
                        style: textTheme.bodySmall?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                        ),
                      )
                    : SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: [
                            for (final app in _apps) ...[
                              ChoiceChip(
                                key: Key('hybrid-app-chip-${app.nodeRef}'),
                                selected: _selectedApp?.nodeRef == app.nodeRef,
                                avatar: app.windows.any((w) => w.focused)
                                    ? Icon(
                                        Icons.circle,
                                        size: 8,
                                        color: context.status.success,
                                      )
                                    : const Icon(Icons.apps_rounded, size: 15),
                                label: Text(
                                  app.windows.length > 1
                                      ? '${app.name} (${app.windows.length})'
                                      : (app.name.isNotEmpty
                                            ? app.name
                                            : app.nodeRef),
                                ),
                                onSelected: _loadingNodes
                                    ? null
                                    : (selected) {
                                        if (selected) {
                                          unawaited(_selectApp(app));
                                        } else {
                                          unawaited(_selectApp(null));
                                        }
                                      },
                              ),
                              const SizedBox(width: 6),
                            ],
                          ],
                        ),
                      )),
        ),
      ],
    );
  }

  Widget _buildFindBar(ColorScheme colorScheme, TextTheme textTheme) {
    final appLabel = _selectedApp?.name;
    final hint = (appLabel != null && appLabel.isNotEmpty)
        ? 'Tìm phần tử trong $appLabel…'
        : 'Tìm phần tử trên toàn desktop…';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: TextField(
                key: const Key('hybrid-find-input'),
                controller: _findController,
                textInputAction: TextInputAction.search,
                onSubmitted: (_) => unawaited(_runFind()),
                decoration: InputDecoration(
                  isDense: true,
                  hintText: hint,
                  prefixIcon: const Icon(Icons.search_rounded, size: 18),
                  suffixIcon: _findController.text.isNotEmpty
                      ? IconButton(
                          tooltip: 'Xóa từ khóa',
                          icon: const Icon(Icons.clear_rounded, size: 16),
                          onPressed: () {
                            setState(() => _findController.clear());
                            if (_selectedApp != null) {
                              unawaited(_loadTreeForSelectedApp());
                            }
                          },
                        )
                      : null,
                ),
                onChanged: (_) => setState(() {}),
              ),
            ),
            const SizedBox(width: 8),
            FilledButton.tonalIcon(
              key: const Key('hybrid-find-btn'),
              onPressed: _loadingNodes ? null : _runFind,
              icon: _loadingNodes
                  ? const ThrottledSpinner(size: 14, strokeWidth: 2)
                  : const Icon(Icons.manage_search_rounded, size: 18),
              label: const Text('Tìm'),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 6,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              'Tìm theo:',
              style: textTheme.labelSmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
            ChoiceChip(
              key: const Key('hybrid-find-mode-name'),
              selected: !_findByText,
              visualDensity: VisualDensity.compact,
              label: const Text(
                'Tên phần tử',
                style: TextStyle(fontSize: 11.5),
              ),
              onSelected: (v) {
                if (v) setState(() => _findByText = false);
              },
            ),
            ChoiceChip(
              key: const Key('hybrid-find-mode-text'),
              selected: _findByText,
              visualDensity: VisualDensity.compact,
              label: const Text('Nội dung', style: TextStyle(fontSize: 11.5)),
              onSelected: (v) {
                if (v) setState(() => _findByText = true);
              },
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildNodesSection(
    ColorScheme colorScheme,
    TextTheme textTheme,
    Duration duration,
  ) {
    final visibleNodes = _nodes.take(_visibleNodeLimit).toList(growable: false);
    final hiddenCount = _nodes.length - visibleNodes.length;

    return Container(
      key: const Key('hybrid-nodes-section'),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainer,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colorScheme.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  _isFindMode
                      ? 'Kết quả tìm kiếm (${_nodes.length})'
                      : (_selectedApp != null
                            ? 'Phần tử tương tác · ${_selectedApp!.name} (${_nodes.length})'
                            : 'Phần tử giao diện'),
                  style: textTheme.labelLarge?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (_selectedApp != null && !_isFindMode)
                IconButton(
                  key: const Key('hybrid-reload-tree-btn'),
                  tooltip: 'Tải lại cây phần tử',
                  visualDensity: VisualDensity.compact,
                  onPressed: _loadingNodes
                      ? null
                      : () => _loadTreeForSelectedApp(),
                  icon: const Icon(Icons.refresh_rounded, size: 16),
                ),
            ],
          ),
          const SizedBox(height: 6),
          AnimatedSize(
            duration: duration,
            curve: Curves.easeOutCubic,
            child: _loadingNodes
                ? Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const ThrottledSpinner(size: 16, strokeWidth: 2),
                        const SizedBox(width: 8),
                        Flexible(
                          child: Text(
                            _nodesBusyLabel.isNotEmpty
                                ? _nodesBusyLabel
                                : 'Đang tải phần tử…',
                            style: textTheme.bodySmall?.copyWith(
                              color: colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ],
                    ),
                  )
                : _nodesError.isNotEmpty
                ? Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Text(
                      _nodesError,
                      style: textTheme.bodySmall?.copyWith(
                        color: colorScheme.error,
                      ),
                    ),
                  )
                : _nodes.isEmpty
                ? Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Text(
                      _isFindMode
                          ? 'Không tìm thấy phần tử nào khớp từ khóa.'
                          : (_selectedApp != null
                                ? 'Ứng dụng này chưa có phần tử tương tác nào khả dụng.'
                                : 'Chọn một ứng dụng ở trên hoặc nhập từ khóa để tìm nút, ô nhập liệu.'),
                      style: textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (_nodesTruncated)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 6),
                          child: Text(
                            'Danh sách được giới hạn (tối đa 150 phần tử). Hãy dùng ô tìm kiếm để lọc nhanh hơn.',
                            style: textTheme.bodySmall?.copyWith(
                              color: colorScheme.onSurfaceVariant,
                              fontSize: 11.5,
                            ),
                          ),
                        ),
                      for (var i = 0; i < visibleNodes.length; i++) ...[
                        _buildNodeCard(
                          visibleNodes[i],
                          colorScheme,
                          textTheme,
                          duration,
                        ),
                        if (i + 1 < visibleNodes.length)
                          const SizedBox(height: 6),
                      ],
                      if (hiddenCount > 0) ...[
                        const SizedBox(height: 8),
                        OutlinedButton(
                          key: const Key('hybrid-show-more-nodes-btn'),
                          onPressed: () => setState(() {
                            _visibleNodeLimit += _initialVisibleNodes;
                          }),
                          child: Text(
                            'Xem thêm ($hiddenCount phần tử còn lại)',
                          ),
                        ),
                      ],
                    ],
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildNodeCard(
    DesktopNode node,
    ColorScheme colorScheme,
    TextTheme textTheme,
    Duration duration,
  ) {
    final nodeRef = node.nodeRef;
    final busyLabel = _busyNodeActions[nodeRef];
    final isBusy = busyLabel != null;
    final feedback = _nodeFeedback[nodeRef];
    final isPassword = _isPasswordNode(node);
    final isMacOS = _status?.isMacOS == true;
    final isEditable = isMacOS
        ? node.isEditable && !isPassword
        : _isTextEditableNode(node);
    final isEditingText = _editingTextNodeRef == nodeRef;
    final canPress = isMacOS
        ? node.actions.contains('press')
        : _supportsPress(node);
    final canToggle = isMacOS
        ? node.actions.contains('toggle')
        : _supportsToggle(node);

    final displayName = node.name.trim().isNotEmpty
        ? node.name.trim()
        : (node.description.trim().isNotEmpty
              ? node.description.trim()
              : '(Không tên)');

    final highlightStates = node.states
        .where(
          (s) => const {
            'focused',
            'editable',
            'checked',
            'pressed',
            'expanded',
            'selected',
            'read-only',
            'busy',
          }.contains(s.toLowerCase()),
        )
        .take(4)
        .toList(growable: false);

    return Container(
      key: Key('hybrid-node-$nodeRef'),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: node.isFocused
              ? colorScheme.primary.withAlpha(140)
              : colorScheme.outlineVariant,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                displayName,
                style: textTheme.bodyMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              if (node.role.isNotEmpty)
                _MetaBadge(label: node.role, color: colorScheme.primary),
              for (final st in highlightStates)
                _MetaBadge(
                  label: st,
                  color: st == 'focused' || st == 'checked'
                      ? context.status.success
                      : colorScheme.secondary,
                ),
            ],
          ),
          if (isPassword) ...[
            const SizedBox(height: 4),
            Text(
              '•••••• (Trường mật khẩu — không hiển thị nội dung)',
              style: textTheme.bodySmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
                fontStyle: FontStyle.italic,
              ),
            ),
          ] else if (node.text != null && node.text!.trim().isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              node.text!.trim(),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: textTheme.bodySmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ],
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (canPress)
                FilledButton.tonalIcon(
                  key: Key('hybrid-act-press-$nodeRef'),
                  onPressed: isBusy
                      ? null
                      : () => _performNodeAction(
                          node,
                          action: _pressActionName(node),
                          busyLabel: 'Đang bấm…',
                          successLabel: 'Đã bấm "$displayName".',
                        ),
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                  ),
                  icon: const Icon(Icons.touch_app_rounded, size: 15),
                  label: const Text('Bấm', style: TextStyle(fontSize: 12)),
                ),
              if (canToggle)
                FilledButton.tonalIcon(
                  key: Key('hybrid-act-toggle-$nodeRef'),
                  onPressed: isBusy
                      ? null
                      : () => _performNodeAction(
                          node,
                          action: 'toggle',
                          busyLabel: 'Đang bật/tắt…',
                          successLabel: 'Đã đổi trạng thái "$displayName".',
                        ),
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                  ),
                  icon: const Icon(Icons.toggle_on_outlined, size: 15),
                  label: const Text('Bật/tắt', style: TextStyle(fontSize: 12)),
                ),
              if (!isMacOS)
                OutlinedButton.icon(
                  key: Key('hybrid-act-focus-$nodeRef'),
                  onPressed: isBusy
                      ? null
                      : () => _performNodeAction(
                          node,
                          action: 'focus',
                          busyLabel: 'Đang focus…',
                          successLabel: 'Đã đặt tiêu điểm vào "$displayName".',
                        ),
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                  ),
                  icon: const Icon(Icons.center_focus_strong_rounded, size: 15),
                  label: const Text('Focus', style: TextStyle(fontSize: 12)),
                ),
              if (isEditable)
                OutlinedButton.icon(
                  key: Key('hybrid-text-edit-toggle-$nodeRef'),
                  onPressed: isBusy
                      ? null
                      : () {
                          setState(() {
                            if (isEditingText) {
                              _editingTextNodeRef = null;
                            } else {
                              _editingTextNodeRef = nodeRef;
                              _textEditOp = _TextEditOp.set;
                              _nodeTextController.text = isPassword
                                  ? ''
                                  : (node.text ?? '');
                            }
                          });
                        },
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                  ),
                  icon: Icon(
                    isEditingText ? Icons.close_rounded : Icons.edit_rounded,
                    size: 15,
                  ),
                  label: Text(
                    isEditingText ? 'Đóng nhập chữ' : 'Nhập chữ',
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
            ],
          ),
          AnimatedSize(
            duration: duration,
            curve: Curves.easeOutCubic,
            child: isBusy
                ? Padding(
                    key: Key('hybrid-node-busy-$nodeRef'),
                    padding: const EdgeInsets.only(top: 6),
                    child: Row(
                      children: [
                        const ThrottledSpinner(size: 13, strokeWidth: 2),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            busyLabel,
                            style: textTheme.bodySmall?.copyWith(
                              color: colorScheme.primary,
                            ),
                          ),
                        ),
                      ],
                    ),
                  )
                : (feedback != null
                      ? Padding(
                          key: Key('hybrid-node-feedback-$nodeRef'),
                          padding: const EdgeInsets.only(top: 6),
                          child: Text(
                            feedback.message,
                            style: textTheme.bodySmall?.copyWith(
                              color: feedback.ok
                                  ? context.status.success
                                  : colorScheme.error,
                            ),
                          ),
                        )
                      : const SizedBox.shrink()),
          ),
          AnimatedSize(
            duration: duration,
            curve: Curves.easeOutCubic,
            child: isEditingText
                ? _buildInlineTextEditor(
                    node,
                    isPassword: isPassword,
                    isBusy: isBusy,
                    colorScheme: colorScheme,
                    textTheme: textTheme,
                  )
                : const SizedBox.shrink(),
          ),
        ],
      ),
    );
  }

  Widget _buildInlineTextEditor(
    DesktopNode node, {
    required bool isPassword,
    required bool isBusy,
    required ColorScheme colorScheme,
    required TextTheme textTheme,
  }) {
    final nodeRef = node.nodeRef;
    final needsTextInput = _textEditOp != _TextEditOp.clear;

    return Container(
      key: Key('hybrid-text-editor-$nodeRef'),
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainer,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: colorScheme.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final op in _TextEditOp.values)
                ChoiceChip(
                  key: Key('hybrid-text-op-${op.apiValue}-$nodeRef'),
                  visualDensity: VisualDensity.compact,
                  selected: _textEditOp == op,
                  label: Text(op.label, style: const TextStyle(fontSize: 11.5)),
                  onSelected: isBusy
                      ? null
                      : (selected) {
                          if (selected) setState(() => _textEditOp = op);
                        },
                ),
            ],
          ),
          if (needsTextInput) ...[
            const SizedBox(height: 8),
            TextField(
              key: Key('hybrid-text-input-$nodeRef'),
              controller: _nodeTextController,
              enabled: !isBusy,
              obscureText: isPassword,
              enableSuggestions: !isPassword,
              autocorrect: !isPassword,
              textInputAction: TextInputAction.send,
              onSubmitted: (_) => unawaited(_submitNodeText(node)),
              decoration: InputDecoration(
                isDense: true,
                hintText: isPassword
                    ? 'Nhập mật khẩu (được ẩn ký tự)…'
                    : 'Nhập văn bản tiếng Việt…',
              ),
            ),
          ],
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              FilledButton.icon(
                key: Key('hybrid-text-submit-$nodeRef'),
                onPressed: isBusy ? null : () => _submitNodeText(node),
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
                icon: isBusy
                    ? const ThrottledSpinner(size: 13, strokeWidth: 2)
                    : const Icon(Icons.send_rounded, size: 15),
                label: Text(
                  _textEditOp == _TextEditOp.clear
                      ? 'Xóa nội dung'
                      : 'Gửi văn bản',
                  style: const TextStyle(fontSize: 12),
                ),
              ),
              if (!isPassword)
                OutlinedButton.icon(
                  key: Key('hybrid-text-get-$nodeRef'),
                  onPressed: isBusy
                      ? null
                      : () => _submitNodeText(node, overrideOp: 'get'),
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                  icon: const Icon(Icons.download_rounded, size: 15),
                  label: const Text(
                    'Đọc (get)',
                    style: TextStyle(fontSize: 12),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildQuickActionsSection(
    ColorScheme colorScheme,
    TextTheme textTheme,
    Duration duration,
  ) {
    return Container(
      key: const Key('hybrid-quick-actions-section'),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainer,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colorScheme.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            key: const Key('hybrid-quick-actions-toggle'),
            borderRadius: BorderRadius.circular(10),
            onTap: () => setState(() => _showQuickActions = !_showQuickActions),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
              child: Row(
                children: [
                  Icon(
                    Icons.flash_on_rounded,
                    size: 16,
                    color: colorScheme.primary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Tác vụ nhanh không chiếm chuột (Mở app, URL, Media)',
                      style: textTheme.labelLarge?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  Icon(
                    _showQuickActions
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    size: 18,
                    color: colorScheme.onSurfaceVariant,
                  ),
                ],
              ),
            ),
          ),
          AnimatedSize(
            duration: duration,
            curve: Curves.easeOutCubic,
            child: _showQuickActions
                ? Padding(
                    padding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        const Divider(height: 12),
                        // 1. Mở ứng dụng (desk_launch)
                        Text(
                          'Mở ứng dụng',
                          style: textTheme.labelMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Row(
                          children: [
                            Expanded(
                              child: TextField(
                                key: const Key('hybrid-launch-input'),
                                controller: _launchAppController,
                                enabled: !_launchingApp,
                                textInputAction: TextInputAction.go,
                                onSubmitted: (_) => unawaited(_launchApp()),
                                decoration: const InputDecoration(
                                  isDense: true,
                                  hintText: 'Tên app hoặc .desktop ID…',
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            FilledButton.tonalIcon(
                              key: const Key('hybrid-launch-btn'),
                              onPressed: _launchingApp ? null : _launchApp,
                              icon: _launchingApp
                                  ? const ThrottledSpinner(
                                      size: 13,
                                      strokeWidth: 2,
                                    )
                                  : const Icon(Icons.launch_rounded, size: 16),
                              label: Text(
                                _launchingApp ? 'Đang mở…' : 'Mở app',
                              ),
                            ),
                          ],
                        ),
                        if (_launchFeedback != null) ...[
                          const SizedBox(height: 4),
                          Text(
                            _launchFeedback!.message,
                            style: textTheme.bodySmall?.copyWith(
                              color: _launchFeedback!.ok
                                  ? context.status.success
                                  : colorScheme.error,
                            ),
                          ),
                        ],
                        const SizedBox(height: 12),
                        // 2. Mở URL / tệp (desk_open)
                        Text(
                          'Mở URL hoặc tệp',
                          style: textTheme.labelMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Row(
                          children: [
                            Expanded(
                              child: TextField(
                                key: const Key('hybrid-open-input'),
                                controller: _openTargetController,
                                enabled: !_openingTarget,
                                textInputAction: TextInputAction.go,
                                onSubmitted: (_) => unawaited(_openTarget()),
                                decoration: const InputDecoration(
                                  isDense: true,
                                  hintText: 'https://... hoặc /đường/dẫn/tệp',
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            FilledButton.tonalIcon(
                              key: const Key('hybrid-open-btn'),
                              onPressed: _openingTarget ? null : _openTarget,
                              icon: _openingTarget
                                  ? const ThrottledSpinner(
                                      size: 13,
                                      strokeWidth: 2,
                                    )
                                  : const Icon(
                                      Icons.open_in_new_rounded,
                                      size: 16,
                                    ),
                              label: Text(
                                _openingTarget ? 'Đang mở…' : 'Mở đích',
                              ),
                            ),
                          ],
                        ),
                        if (_openFeedback != null) ...[
                          const SizedBox(height: 4),
                          Text(
                            _openFeedback!.message,
                            style: textTheme.bodySmall?.copyWith(
                              color: _openFeedback!.ok
                                  ? context.status.success
                                  : colorScheme.error,
                            ),
                          ),
                        ],
                        const SizedBox(height: 12),
                        // 3. Điều khiển Media (desk_media)
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                'Điều khiển Media (MPRIS)',
                                style: textTheme.labelMedium?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            TextButton(
                              key: const Key('hybrid-media-list'),
                              onPressed: _mediaBusy
                                  ? null
                                  : () => _runMediaOp(
                                      'list',
                                      busyLabel:
                                          'Đang lấy danh sách trình phát…',
                                    ),
                              style: TextButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                              ),
                              child: const Text(
                                'Danh sách',
                                style: TextStyle(fontSize: 12),
                              ),
                            ),
                            TextButton(
                              key: const Key('hybrid-media-status'),
                              onPressed: _mediaBusy
                                  ? null
                                  : () => _runMediaOp(
                                      'status',
                                      busyLabel: 'Đang đọc trạng thái media…',
                                    ),
                              style: TextButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                              ),
                              child: const Text(
                                'Trạng thái',
                                style: TextStyle(fontSize: 12),
                              ),
                            ),
                          ],
                        ),
                        if (_mediaPlayers.isNotEmpty) ...[
                          const SizedBox(height: 4),
                          Wrap(
                            spacing: 6,
                            runSpacing: 4,
                            children: [
                              for (final p in _mediaPlayers)
                                ChoiceChip(
                                  key: Key('hybrid-media-player-$p'),
                                  visualDensity: VisualDensity.compact,
                                  selected: _selectedMediaPlayer == p,
                                  label: Text(
                                    p,
                                    style: const TextStyle(fontSize: 11.5),
                                  ),
                                  onSelected: _mediaBusy
                                      ? null
                                      : (sel) => setState(
                                          () => _selectedMediaPlayer = sel
                                              ? p
                                              : null,
                                        ),
                                ),
                            ],
                          ),
                        ],
                        const SizedBox(height: 6),
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            IconButton.filledTonal(
                              key: const Key('hybrid-media-previous'),
                              tooltip: 'Bài trước (previous)',
                              visualDensity: VisualDensity.compact,
                              onPressed: _mediaBusy
                                  ? null
                                  : () => _runMediaOp(
                                      'previous',
                                      busyLabel: 'Đang chuyển bài trước…',
                                    ),
                              icon: const Icon(
                                Icons.skip_previous_rounded,
                                size: 18,
                              ),
                            ),
                            IconButton.filledTonal(
                              key: const Key('hybrid-media-play'),
                              tooltip: 'Phát (play)',
                              visualDensity: VisualDensity.compact,
                              onPressed: _mediaBusy
                                  ? null
                                  : () => _runMediaOp(
                                      'play',
                                      busyLabel: 'Đang phát…',
                                    ),
                              icon: const Icon(
                                Icons.play_arrow_rounded,
                                size: 18,
                              ),
                            ),
                            IconButton.filledTonal(
                              key: const Key('hybrid-media-pause'),
                              tooltip: 'Tạm dừng (pause)',
                              visualDensity: VisualDensity.compact,
                              onPressed: _mediaBusy
                                  ? null
                                  : () => _runMediaOp(
                                      'pause',
                                      busyLabel: 'Đang tạm dừng…',
                                    ),
                              icon: const Icon(Icons.pause_rounded, size: 18),
                            ),
                            OutlinedButton.icon(
                              key: const Key('hybrid-media-toggle'),
                              onPressed: _mediaBusy
                                  ? null
                                  : () => _runMediaOp(
                                      'toggle',
                                      busyLabel: 'Đang đổi phát/dừng…',
                                    ),
                              style: OutlinedButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                              ),
                              icon: const Icon(
                                Icons.play_circle_outline_rounded,
                                size: 16,
                              ),
                              label: const Text(
                                'Phát/Dừng',
                                style: TextStyle(fontSize: 12),
                              ),
                            ),
                            IconButton.filledTonal(
                              key: const Key('hybrid-media-next'),
                              tooltip: 'Bài tiếp (next)',
                              visualDensity: VisualDensity.compact,
                              onPressed: _mediaBusy
                                  ? null
                                  : () => _runMediaOp(
                                      'next',
                                      busyLabel: 'Đang chuyển bài tiếp…',
                                    ),
                              icon: const Icon(
                                Icons.skip_next_rounded,
                                size: 18,
                              ),
                            ),
                          ],
                        ),
                        if (_mediaBusy) ...[
                          const SizedBox(height: 6),
                          Row(
                            children: [
                              const ThrottledSpinner(size: 13, strokeWidth: 2),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  _mediaBusyLabel,
                                  style: textTheme.bodySmall?.copyWith(
                                    color: colorScheme.onSurfaceVariant,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ] else if (_mediaError.isNotEmpty) ...[
                          const SizedBox(height: 6),
                          Text(
                            _mediaError,
                            style: textTheme.bodySmall?.copyWith(
                              color: colorScheme.error,
                            ),
                          ),
                        ] else if (_mediaFeedback.isNotEmpty ||
                            _mediaStatus != null) ...[
                          const SizedBox(height: 6),
                          Text(
                            _mediaFeedback.isNotEmpty
                                ? _mediaFeedback
                                : _formatMediaSummary(_mediaStatus!),
                            style: textTheme.bodySmall?.copyWith(
                              color: colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ],
                    ),
                  )
                : const SizedBox.shrink(),
          ),
        ],
      ),
    );
  }
}

class _MetaBadge extends StatelessWidget {
  const _MetaBadge({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withAlpha(24),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: color.withAlpha(90)),
      ),
      child: Text(
        label,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
          color: color,
          fontSize: 10.5,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

import 'package:material_ui/material_ui.dart';

/// Thông tin tiêu đề mà [GlassScreenScaffold] đang hiển thị, dùng để đẩy lên
/// thanh AppBar dùng chung khi đang chia đôi màn hình với chat.
class PanelHeaderData {
  const PanelHeaderData({
    required this.owner,
    this.title,
    this.titleWidget,
    this.actions,
  });

  final Object owner;
  final String? title;
  final Widget? titleWidget;
  final List<Widget>? actions;
}

/// Kênh truyền tiêu đề/nút hành động từ [GlassScreenScaffold] lên AppBar dùng chung.
/// Tự bỏ qua cập nhật sau khi đã bị [dispose] (tránh lỗi callback cuối khung hình khi đóng Dashboard).
class PanelHeaderNotifier extends ValueNotifier<PanelHeaderData?> {
  PanelHeaderNotifier() : super(null);

  bool _disposed = false;

  void publish(PanelHeaderData data) {
    if (_disposed) return;
    value = data;
  }

  void clearIfOwnedBy(Object owner) {
    if (_disposed) return;
    if (value?.owner == owner) {
      value = null;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// Trên desktop, các màn hình SSH / Docker / log mở ngay trong vùng chính bên phải (sidebar vẫn hiện).
/// Dashboard cung cấp [open] qua scope này; trên mobile không có scope và màn hình được push như cũ.
class PanelScope extends InheritedWidget {
  const PanelScope({
    super.key,
    required this.open,
    required this.close,
    this.splitEnabled,
    this.onSplitChanged,
    this.sharedHeader = false,
    this.headerNotifier,
    required super.child,
  });

  /// Mount một trang vào vùng chính (không push route). Future hoàn thành khi trang bị đóng.
  final Future<void> Function(Widget page) open;

  /// Đóng trang đang hiện trong vùng chính, quay về trang trước đó (hoặc chat)
  final void Function() close;

  /// null = trang hiện tại không hỗ trợ chia đôi với chat; true/false = đang bật/tắt chia đôi.
  final bool? splitEnabled;

  /// Callback khi người dùng bấm checkbox chia đôi ngay trên thanh tiêu đề của panel.
  final ValueChanged<bool>? onSplitChanged;

  /// true = panel đang chia đôi và dùng chung AppBar trên cùng với chat (ẩn AppBar riêng của panel).
  final bool sharedHeader;

  /// Kênh để [GlassScreenScaffold] gửi tiêu đề/nút hành động lên AppBar dùng chung khi [sharedHeader] = true.
  final PanelHeaderNotifier? headerNotifier;

  static PanelScope? maybeOf(BuildContext context) {
    return context.dependOnInheritedWidgetOfExactType<PanelScope>();
  }

  @override
  bool updateShouldNotify(PanelScope oldWidget) =>
      splitEnabled != oldWidget.splitEnabled ||
      onSplitChanged != oldWidget.onSplitChanged ||
      sharedHeader != oldWidget.sharedHeader ||
      headerNotifier != oldWidget.headerNotifier;
}

/// Đóng trang panel đang mở: trong vùng chính (desktop) hoặc pop màn hình (mobile).
void closePanelPage(BuildContext context) {
  final scope = PanelScope.maybeOf(context);
  if (scope != null) {
    scope.close();
    return;
  }
  Navigator.of(context).maybePop();
}

/// Mở một trang: trong vùng chính (desktop) hoặc push full-screen (mobile).
/// Future hoàn thành khi trang đóng, để caller tải lại dữ liệu.
Future<void> openPanelPage(BuildContext context, Widget page) {
  final scope = PanelScope.maybeOf(context);
  if (scope != null) return scope.open(page);
  return Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));
}

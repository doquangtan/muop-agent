import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/state/server_address_provider.dart';
import 'package:muop_agent/core/widgets/glass_scaffold.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/trash/domain/trash_entities.dart';
import 'package:muop_agent/features/trash/domain/trash_repository.dart';

/// Thùng rác: conversation và project đã ẩn. Khôi phục được, hoặc xóa vĩnh viễn (xóa file thật trên máy chủ).
class TrashScreen extends ConsumerWidget {
  const TrashScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final serverAddress = ref.watch(serverAddressProvider);
    return TrashScreenView(
      key: ValueKey(serverAddress),
      serverAddress: serverAddress,
      repository: AppDependencies.trash,
    );
  }
}

class TrashScreenView extends StatefulWidget {
  const TrashScreenView({
    super.key,
    required this.serverAddress,
    required this.repository,
  });

  final String serverAddress;
  final TrashRepository repository;

  @override
  State<TrashScreenView> createState() => _TrashScreenViewState();
}

class _TrashScreenViewState extends State<TrashScreenView> {
  TrashSnapshot? _snapshot;
  bool _loading = true;
  bool _loadFailed = false;

  /// Đang gửi khôi phục/xóa: khóa nút của đúng dòng đó (chống bấm đúp)
  final Set<String> _busy = {};

  /// Nhãn trạng thái bận của từng dòng: "restore" hoặc "purge"
  final Map<String, String> _busyAction = {};

  /// Đang xóa vĩnh viễn tất cả: khóa mọi nút trong thùng rác đến khi máy chủ trả lời
  bool _purgingAll = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (mounted) {
      setState(() {
        _loading = _snapshot == null;
        _loadFailed = false;
      });
    }
    final result = await widget.repository.fetchTrash(widget.serverAddress);
    if (!mounted) return;
    setState(() {
      _loading = false;
      if (result == null) {
        _loadFailed = _snapshot == null;
      } else {
        _snapshot = result;
        _loadFailed = false;
      }
    });
  }

  String _keyOf(String kind, String id) => '$kind:$id';

  void _showMessage(String text) {
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _restore(String kind, String id) async {
    final key = _keyOf(kind, id);
    if (_busy.contains(key) || _purgingAll) return;
    setState(() {
      _busy.add(key);
      _busyAction[key] = 'restore';
    });
    final result = await widget.repository.restore(
      address: widget.serverAddress,
      kind: kind,
      id: id,
    );
    if (!mounted) return;
    setState(() {
      _busy.remove(key);
      _busyAction.remove(key);
    });
    if (!result.ok) {
      _showMessage(result.error);
      return;
    }
    _showMessage('Đã khôi phục');
    // Đối soát: lấy lại danh sách thật từ máy chủ
    await _load();
  }

  Future<void> _purge(
    String kind,
    String id,
    String title,
    int projectConversations,
  ) async {
    final key = _keyOf(kind, id);
    if (_busy.contains(key) || _purgingAll) return;
    final confirmed = await _confirmPurge(
      kind,
      id,
      title,
      projectConversations,
    );
    if (!confirmed || !mounted) return;
    setState(() {
      _busy.add(key);
      _busyAction[key] = 'purge';
    });
    final result = await widget.repository.purge(
      address: widget.serverAddress,
      kind: kind,
      id: id,
    );
    if (!mounted) return;
    setState(() {
      _busy.remove(key);
      _busyAction.remove(key);
    });
    if (!result.ok) {
      _showMessage(result.error);
      return;
    }
    _showMessage('Đã xóa vĩnh viễn');
    await _load();
  }

  /// Xóa vĩnh viễn tất cả. Khóa nút ngay khi xác nhận; xong thì đối soát danh sách thật từ máy chủ,
  /// kể cả khi lỗi (có thể đã xóa một phần).
  Future<void> _purgeAll(TrashSnapshot snapshot) async {
    if (_purgingAll || snapshot.isEmpty) return;
    final confirmed = await _confirmPurgeAll(snapshot);
    if (!confirmed || !mounted) return;
    setState(() => _purgingAll = true);
    final result = await widget.repository.purgeAll(
      address: widget.serverAddress,
    );
    if (!mounted) return;
    setState(() => _purgingAll = false);
    _showMessage(
      result.ok
          ? (result.message.isNotEmpty
                ? result.message
                : 'Đã xóa vĩnh viễn tất cả')
          : result.error,
    );
    await _load();
  }

  /// Hộp thoại xác nhận xóa tất cả.
  Future<bool> _confirmPurgeAll(TrashSnapshot snapshot) async {
    const confirmationText = 'CONFIRM';
    final controller = TextEditingController();
    final result = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            final canConfirm = controller.text.trim() == confirmationText;
            return AlertDialog(
              title: const Text('Xóa vĩnh viễn tất cả?'),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Sẽ XÓA khỏi máy chủ ${snapshot.projects.length} project (cùng mọi conversation trong đó) '
                    'và ${snapshot.conversations.length} conversation đã ẩn. '
                    'Thư mục và transcript bị xóa thật, không hoàn tác được.',
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    key: const Key('trash-confirm-purge-all-field'),
                    controller: controller,
                    autofocus: true,
                    decoration: const InputDecoration(
                      labelText: 'Gõ $confirmationText để xác nhận',
                    ),
                    onChanged: (_) => setDialogState(() {}),
                  ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(false),
                  child: const Text('Hủy'),
                ),
                FilledButton(
                  key: const Key('trash-confirm-purge-all'),
                  style: FilledButton.styleFrom(
                    backgroundColor: Theme.of(ctx).colorScheme.error,
                    foregroundColor: Theme.of(ctx).colorScheme.onError,
                  ),
                  onPressed: canConfirm
                      ? () => Navigator.of(ctx).pop(true)
                      : null,
                  child: const Text('Xóa vĩnh viễn tất cả'),
                ),
              ],
            );
          },
        );
      },
    );
    controller.dispose();
    return result == true;
  }

  /// Hộp thoại xác nhận xóa vĩnh viễn. Project phải gõ đúng tên mới được xác nhận.
  Future<bool> _confirmPurge(
    String kind,
    String id,
    String title,
    int projectConversations,
  ) async {
    final isProject = kind == 'project';
    final controller = TextEditingController();
    final result = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            final canConfirm = !isProject || controller.text.trim() == id;
            return AlertDialog(
              title: Text(
                isProject
                    ? 'Xóa vĩnh viễn project "$id"?'
                    : 'Xóa vĩnh viễn conversation?',
              ),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    isProject
                        ? 'Thư mục project "$id" trên máy chủ sẽ bị XÓA, cùng $projectConversations conversation trong đó. Không hoàn tác được.'
                        : 'Transcript của "$title" sẽ bị XÓA khỏi máy chủ. Không hoàn tác được.',
                  ),
                  if (isProject) ...[
                    const SizedBox(height: 12),
                    TextField(
                      key: const Key('trash-confirm-name-field'),
                      controller: controller,
                      autofocus: true,
                      decoration: InputDecoration(
                        labelText: 'Gõ đúng tên project để xác nhận',
                        hintText: id,
                      ),
                      onChanged: (_) => setDialogState(() {}),
                    ),
                  ],
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(false),
                  child: const Text('Hủy'),
                ),
                FilledButton(
                  key: const Key('trash-confirm-purge'),
                  style: FilledButton.styleFrom(
                    backgroundColor: Theme.of(ctx).colorScheme.error,
                    foregroundColor: Theme.of(ctx).colorScheme.onError,
                  ),
                  onPressed: canConfirm
                      ? () => Navigator.of(ctx).pop(true)
                      : null,
                  child: const Text('Xóa vĩnh viễn'),
                ),
              ],
            );
          },
        );
      },
    );
    controller.dispose();
    return result == true;
  }

  String _formatHidden(String iso) {
    final t = DateTime.tryParse(iso)?.toLocal();
    if (t == null) return '';
    String two(int n) => n.toString().padLeft(2, '0');
    return 'Đã ẩn ${two(t.day)}/${two(t.month)}/${t.year} ${two(t.hour)}:${two(t.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final snapshot = _snapshot;

    Widget body;
    if (_loading && snapshot == null) {
      body = const Center(
        key: Key('trash-loading'),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            ThrottledSpinner(size: 14, strokeWidth: 2),
            SizedBox(width: 10),
            Text('Đang tải thùng rác…'),
          ],
        ),
      );
    } else if (_loadFailed) {
      body = Center(
        key: const Key('trash-error'),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Không tải được thùng rác. Kiểm tra kết nối máy chủ.',
              style: textTheme.bodyMedium?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 12),
            FilledButton.tonal(onPressed: _load, child: const Text('Thử lại')),
          ],
        ),
      );
    } else if (snapshot == null || snapshot.isEmpty) {
      body = Center(
        key: const Key('trash-empty'),
        child: Text(
          'Thùng rác trống',
          style: textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
        ),
      );
    } else {
      body = ListView(
        key: const Key('trash-list'),
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        children: [
          if (snapshot.projects.isNotEmpty) ...[
            _sectionTitle(
              'Project (${snapshot.projects.length})',
              textTheme,
              scheme,
            ),
            for (final p in snapshot.projects)
              _row(
                context,
                rowKey: 'project-${p.name}',
                icon: Icons.folder_outlined,
                title: p.name,
                subtitle: [
                  if (p.projectPath.isNotEmpty) p.projectPath,
                  '${p.sessionCount} conversation',
                  _formatHidden(p.hiddenAt),
                ].where((e) => e.isNotEmpty).join(' · '),
                busyKey: _keyOf('project', p.name),
                onRestore: () => _restore('project', p.name),
                onPurge: () =>
                    _purge('project', p.name, p.name, p.sessionCount),
              ),
            const SizedBox(height: 12),
          ],
          if (snapshot.conversations.isNotEmpty) ...[
            _sectionTitle(
              'Conversation (${snapshot.conversations.length})',
              textTheme,
              scheme,
            ),
            for (final c in snapshot.conversations)
              _row(
                context,
                rowKey: 'conversation-${c.id}',
                icon: Icons.chat_bubble_outline_rounded,
                title: c.title.isEmpty ? c.id : c.title,
                subtitle: [
                  if (c.projectName.isNotEmpty) c.projectName,
                  if (c.source.isNotEmpty) c.source,
                  _formatHidden(c.hiddenAt),
                ].where((e) => e.isNotEmpty).join(' · '),
                busyKey: _keyOf('conversation', c.id),
                chipLabel: c.isSandbox
                    ? (c.accountLabel.isNotEmpty
                          ? c.accountLabel
                          : 'Tài khoản phụ')
                    : null,
                onRestore: () => _restore('conversation', c.id),
                onPurge: () => _purge('conversation', c.id, c.title, 0),
              ),
          ],
        ],
      );
    }

    return GlassScreenScaffold(
      title: 'Thùng rác',
      actions: [
        IconButton(
          tooltip: 'Tải lại',
          onPressed: (_loading || _purgingAll) ? null : _load,
          icon: const Icon(Icons.refresh_rounded),
        ),
      ],
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    'Khôi phục để đưa lại vào danh sách, hoặc xóa vĩnh viễn (xóa file thật trên máy chủ, không hoàn tác).',
                    style: textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
                if (snapshot != null && !snapshot.isEmpty) ...[
                  const SizedBox(width: 12),
                  _purgeAllButton(snapshot, scheme, textTheme),
                ],
              ],
            ),
          ),
          Expanded(child: body),
        ],
      ),
    );
  }

  /// Nút xóa tất cả ở đầu trang. Khi đang xóa, đổi tại chỗ sang nhãn "Đang xóa vĩnh viễn tất cả…".
  Widget _purgeAllButton(
    TrashSnapshot snapshot,
    ColorScheme scheme,
    TextTheme textTheme,
  ) {
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 180),
      child: _purgingAll
          ? Row(
              key: const ValueKey('purge-all-busy'),
              mainAxisSize: MainAxisSize.min,
              children: [
                const ThrottledSpinner(size: 12, strokeWidth: 1.8),
                const SizedBox(width: 6),
                Text(
                  'Đang xóa vĩnh viễn tất cả…',
                  key: const Key('trash-purge-all-busy'),
                  style: textTheme.labelMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            )
          : OutlinedButton.icon(
              key: const ValueKey('purge-all-button'),
              style: OutlinedButton.styleFrom(foregroundColor: scheme.error),
              onPressed: _loading ? null : () => _purgeAll(snapshot),
              icon: const Icon(Icons.delete_forever_rounded, size: 18),
              label: const Text('Xóa vĩnh viễn tất cả'),
            ),
    );
  }

  Widget _sectionTitle(String text, TextTheme textTheme, ColorScheme scheme) {
    return Padding(
      padding: const EdgeInsets.only(top: 8, bottom: 6),
      child: Text(
        text,
        style: textTheme.labelLarge?.copyWith(
          fontWeight: FontWeight.w700,
          color: scheme.onSurface,
        ),
      ),
    );
  }

  Widget _row(
    BuildContext context, {
    required String rowKey,
    required IconData icon,
    required String title,
    required String subtitle,
    required String busyKey,
    required VoidCallback onRestore,
    required VoidCallback onPurge,
    String? chipLabel,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final busy = _busy.contains(busyKey);
    final action = _busyAction[busyKey];
    return Padding(
      key: Key('trash-row-$rowKey'),
      padding: const EdgeInsets.only(bottom: 6),
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          children: [
            Icon(icon, size: 18, color: scheme.onSurfaceVariant),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.bodyMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      if (chipLabel != null) ...[
                        const SizedBox(width: 6),
                        Container(
                          key: Key('trash-account-chip-$rowKey'),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 1,
                          ),
                          decoration: BoxDecoration(
                            color: scheme.secondaryContainer,
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            chipLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: textTheme.labelSmall?.copyWith(
                              color: scheme.onSecondaryContainer,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                  if (subtitle.isNotEmpty)
                    Text(
                      subtitle,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            AnimatedSwitcher(
              duration: const Duration(milliseconds: 180),
              child: busy
                  ? Row(
                      key: ValueKey('busy-$busyKey'),
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const ThrottledSpinner(size: 12, strokeWidth: 1.8),
                        const SizedBox(width: 6),
                        Text(
                          action == 'purge'
                              ? 'Đang xóa vĩnh viễn…'
                              : 'Đang khôi phục…',
                          key: Key('trash-busy-$rowKey'),
                          style: textTheme.labelSmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    )
                  : Row(
                      key: ValueKey('buttons-$busyKey'),
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        TextButton(
                          key: Key('trash-restore-$rowKey'),
                          onPressed: _purgingAll ? null : onRestore,
                          child: const Text('Khôi phục'),
                        ),
                        TextButton(
                          key: Key('trash-purge-$rowKey'),
                          style: TextButton.styleFrom(
                            foregroundColor: scheme.error,
                          ),
                          onPressed: _purgingAll ? null : onPurge,
                          child: const Text('Xóa vĩnh viễn'),
                        ),
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

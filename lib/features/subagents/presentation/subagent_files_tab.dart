import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/server_files/presentation/server_file_browser_sheet.dart';
import 'package:muop_agent/features/subagents/domain/subagent_detail_models.dart';

/// Tab **Tệp thay đổi** hợp nhất của `SubagentDetailView`:
/// - Nhóm tệp thực tế đã thay đổi (`GroupedFileChange`) kèm badge EDIT/WRITE/DEL, `+added / -removed`,
///   nút **Diff** (mở `ServerFileBrowserSheet.showFilePreviewAndDiff` từ mọi màn hình) và nút tải về.
/// - Nếu là task PM có `scopeFiles`, hiện thêm khu vực **Phạm vi dự kiến (PM Scope)** bên dưới và đánh dấu
///   những tệp đã được sub-agent chạm tới.
class SubagentFilesTab extends StatelessWidget {
  const SubagentFilesTab({
    super.key,
    required this.detail,
    required this.onInspectFileChange,
    this.onDownloadFile,
    this.scrollController,
  });

  final SubagentDetail detail;
  final void Function(String filePath, GroupedFileChange? change)
  onInspectFileChange;
  final ValueChanged<String>? onDownloadFile;
  final ScrollController? scrollController;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final grouped = GroupedFileChange.groupRecords(detail.filesTouched);
    final scopeFiles = detail.pmContext?.scopeFiles ?? const <String>[];

    var totalAdded = 0;
    var totalRemoved = 0;
    final modifiedPaths = <String>{};
    for (final f in grouped) {
      totalAdded += f.addedLines;
      totalRemoved += f.removedLines;
      modifiedPaths.add(f.path);
    }

    return ListView(
      controller: scrollController,
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: [
        // 1. Tệp đã thay đổi thực tế
        Row(
          children: [
            Icon(Icons.difference_outlined, size: 15, color: scheme.primary),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                'Đã thay đổi thực tế (${grouped.length})',
                style: textTheme.labelLarge?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            if (totalAdded > 0)
              _LineDeltaPill(
                label: '+$totalAdded',
                color: context.status.success,
              ),
            if (totalAdded > 0 && totalRemoved > 0) const SizedBox(width: 4),
            if (totalRemoved > 0)
              _LineDeltaPill(label: '-$totalRemoved', color: scheme.error),
          ],
        ),
        const SizedBox(height: 8),
        if (grouped.isEmpty)
          Container(
            padding: const EdgeInsets.symmetric(vertical: 22, horizontal: 14),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: scheme.surfaceContainerLow,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: scheme.outlineVariant.withValues(alpha: 0.45),
              ),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.folder_open_rounded,
                  size: 22,
                  color: scheme.onSurfaceVariant.withValues(alpha: 0.7),
                ),
                const SizedBox(height: 6),
                Text(
                  'Sub-agent chưa chỉnh sửa tệp nào.',
                  style: textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          )
        else
          for (final file in grouped)
            Padding(
              padding: const EdgeInsets.only(bottom: 7),
              child: _ChangedFileRow(
                key: ValueKey('subagent-file-${file.path}'),
                file: file,
                onInspect: () => onInspectFileChange(file.path, file),
                onDownload: onDownloadFile != null
                    ? () => onDownloadFile!(file.path)
                    : null,
              ),
            ),

        // 2. Phạm vi dự kiến (PM Scope)
        if (scopeFiles.isNotEmpty) ...[
          const SizedBox(height: 16),
          Row(
            children: [
              Icon(
                Icons.my_location_rounded,
                size: 15,
                color: scheme.onSurfaceVariant,
              ),
              const SizedBox(width: 6),
              Text(
                'Phạm vi dự kiến — PM Scope (${scopeFiles.length})',
                style: textTheme.labelLarge?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Container(
            decoration: BoxDecoration(
              color: scheme.surfaceContainerLow,
              borderRadius: BorderRadius.circular(11),
              border: Border.all(
                color: scheme.outlineVariant.withValues(alpha: 0.45),
              ),
            ),
            child: Column(
              children: [
                for (var i = 0; i < scopeFiles.length; i++) ...[
                  if (i > 0)
                    Divider(
                      height: 1,
                      color: scheme.outlineVariant.withValues(alpha: 0.3),
                    ),
                  _ScopeFileRow(
                    path: scopeFiles[i],
                    touched: _isScopeTouched(scopeFiles[i], modifiedPaths),
                    onTap: () => onInspectFileChange(scopeFiles[i], null),
                  ),
                ],
              ],
            ),
          ),
        ],
      ],
    );
  }

  bool _isScopeTouched(String scopePath, Set<String> modifiedPaths) {
    final norm = scopePath.trim();
    if (norm.isEmpty) return false;
    for (final p in modifiedPaths) {
      if (p == norm || p.endsWith('/$norm') || norm.endsWith('/$p')) {
        return true;
      }
    }
    return false;
  }
}

class _LineDeltaPill extends StatelessWidget {
  const _LineDeltaPill({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.16),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontFamily: 'monospace',
          fontSize: 10.5,
          fontWeight: FontWeight.w800,
          color: color,
        ),
      ),
    );
  }
}

class _ChangedFileRow extends StatelessWidget {
  const _ChangedFileRow({
    super.key,
    required this.file,
    required this.onInspect,
    this.onDownload,
  });

  final GroupedFileChange file;
  final VoidCallback onInspect;
  final VoidCallback? onDownload;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final (String tag, Color tagColor) = _actionMeta(context, file.action);

    return Material(
      color: scheme.surfaceContainerHigh.withValues(alpha: 0.72),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(11),
        side: BorderSide(
          color: scheme.outlineVariant.withValues(alpha: 0.45),
          width: 0.8,
        ),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(11),
        onTap: onInspect,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
          child: Row(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: tagColor.withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(5),
                ),
                child: Text(
                  tag,
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 9.5,
                    fontWeight: FontWeight.w800,
                    color: tagColor,
                  ),
                ),
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      file.basename,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.labelMedium?.copyWith(
                        fontFamily: 'monospace',
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    Text(
                      file.path,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.labelSmall?.copyWith(
                        fontFamily: 'monospace',
                        fontSize: 10,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              if (file.addedLines > 0) ...[
                const SizedBox(width: 6),
                Text(
                  '+${file.addedLines}',
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 11,
                    fontWeight: FontWeight.w800,
                    color: context.status.success,
                  ),
                ),
              ],
              if (file.removedLines > 0) ...[
                const SizedBox(width: 4),
                Text(
                  '-${file.removedLines}',
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 11,
                    fontWeight: FontWeight.w800,
                    color: scheme.error,
                  ),
                ),
              ],
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: scheme.primary.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(7),
                ),
                child: Text(
                  'Diff',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    color: scheme.primary,
                  ),
                ),
              ),
              if (onDownload != null) ...[
                const SizedBox(width: 4),
                IconButton(
                  tooltip: 'Tải tệp về máy',
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints.tightFor(
                    width: 28,
                    height: 28,
                  ),
                  padding: EdgeInsets.zero,
                  onPressed: onDownload,
                  icon: Icon(
                    Icons.download_rounded,
                    size: 16,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  (String, Color) _actionMeta(BuildContext context, String raw) {
    final up = raw.toUpperCase();
    if (up == 'WRITE' || up == 'CREATED' || up == 'CREATE') {
      return ('NEW', context.status.success);
    }
    if (up == 'DELETE' || up == 'DELETED') {
      return ('DEL', context.scheme.error);
    }
    if (up == 'READ') {
      return ('READ', context.scheme.primary);
    }
    return ('EDIT', context.status.warning);
  }
}

class _ScopeFileRow extends StatelessWidget {
  const _ScopeFileRow({
    required this.path,
    required this.touched,
    required this.onTap,
  });

  final String path;
  final bool touched;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Row(
          children: [
            Icon(
              touched
                  ? Icons.check_circle_rounded
                  : Icons.radio_button_unchecked_rounded,
              size: 15,
              color: touched
                  ? context.status.success
                  : scheme.onSurfaceVariant.withValues(alpha: 0.6),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                path,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 11.5,
                  color: touched ? scheme.onSurface : scheme.onSurfaceVariant,
                  fontWeight: touched ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
            ),
            if (touched)
              Text(
                'Đã sửa',
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w600,
                  color: context.status.success,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

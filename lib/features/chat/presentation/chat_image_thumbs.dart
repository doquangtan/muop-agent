import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/authenticated_network_image.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/presentation/chat_image_gallery_dialog.dart';

/// Biểu tượng tệp theo phần mở rộng (không phụ thuộc `dart:io`).
IconData attachmentFileIcon(String filename) {
  final normalized = filename.replaceAll('\\', '/');
  final slash = normalized.lastIndexOf('/');
  final base = slash >= 0 ? normalized.substring(slash + 1) : normalized;
  final dot = base.lastIndexOf('.');
  final ext = (dot > 0 && dot < base.length - 1)
      ? base.substring(dot + 1).toLowerCase()
      : '';
  switch (ext) {
    case 'pdf':
      return Icons.picture_as_pdf_outlined;
    case 'doc':
    case 'docx':
    case 'odt':
    case 'rtf':
    case 'md':
    case 'markdown':
    case 'txt':
    case 'log':
      return Icons.description_outlined;
    case 'xls':
    case 'xlsx':
    case 'ods':
    case 'csv':
    case 'tsv':
      return Icons.table_chart_outlined;
    case 'ppt':
    case 'pptx':
    case 'odp':
      return Icons.slideshow_outlined;
    case 'zip':
    case 'gz':
    case 'gzip':
    case 'tar':
    case '7z':
    case 'rar':
    case 'bz2':
    case 'xz':
      return Icons.folder_zip_outlined;
    case 'dart':
    case 'rs':
    case 'go':
    case 'py':
    case 'js':
    case 'mjs':
    case 'cjs':
    case 'ts':
    case 'tsx':
    case 'jsx':
    case 'json':
    case 'yaml':
    case 'yml':
    case 'toml':
    case 'xml':
    case 'html':
    case 'htm':
    case 'css':
    case 'scss':
    case 'sh':
    case 'bash':
    case 'zsh':
    case 'sql':
    case 'c':
    case 'h':
    case 'cpp':
    case 'hpp':
    case 'cc':
    case 'java':
    case 'kt':
    case 'swift':
    case 'rb':
    case 'php':
      return Icons.code_rounded;
    case 'mp3':
    case 'wav':
    case 'ogg':
    case 'flac':
    case 'm4a':
    case 'aac':
      return Icons.audiotrack_outlined;
    case 'mp4':
    case 'webm':
    case 'mov':
    case 'mkv':
    case 'avi':
      return Icons.videocam_outlined;
    case 'png':
    case 'jpg':
    case 'jpeg':
    case 'webp':
    case 'gif':
    case 'svg':
    case 'bmp':
    case 'ico':
    case 'heic':
      return Icons.image_outlined;
    default:
      return Icons.insert_drive_file_outlined;
  }
}

/// Cắt giữa tên tệp dài để giữ phần đầu và phần đuôi mở rộng (vd. `bao-cao-tai-ch…2026.pdf`).
String middleTruncateFileName(String name, {int maxChars = 24}) {
  final trimmed = name.trim();
  if (trimmed.length <= maxChars || maxChars < 7) return trimmed;
  final dot = trimmed.lastIndexOf('.');
  final extLen = (dot > 0 && dot < trimmed.length - 1)
      ? trimmed.length - dot
      : 0;
  final tailLen = math.min(
    trimmed.length ~/ 2,
    math.max(6, math.min(10, extLen + 3)),
  );
  final headLen = math.max(3, maxChars - tailLen - 1);
  if (headLen + tailLen + 1 >= trimmed.length) return trimmed;
  return '${trimmed.substring(0, headLen)}…${trimmed.substring(trimmed.length - tailLen)}';
}

/// Chip hiển thị một tệp không phải ảnh (dùng ở composer, bong bóng đang gửi và bong bóng lịch sử).
class ChatFileChip extends StatelessWidget {
  const ChatFileChip({
    super.key,
    required this.name,
    this.sizeLabel = '',
    this.onRemove,
    this.onUserBubble = false,
    this.maxWidth = 216,
  });

  final String name;
  final String sizeLabel;
  final VoidCallback? onRemove;
  final bool onUserBubble;
  final double maxWidth;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final chatTheme = context.chatTheme;
    final highContrast = MediaQuery.highContrastOf(context);
    final displayName = middleTruncateFileName(name, maxChars: 24);

    final Color bgColor;
    final Color borderColor;
    final Color iconColor;
    final Color titleColor;
    final Color subtitleColor;
    if (onUserBubble) {
      bgColor = chatTheme.userBubbleText.withValues(
        alpha: highContrast ? 0.2 : 0.12,
      );
      borderColor = chatTheme.userBubbleText.withValues(
        alpha: highContrast ? 0.55 : 0.26,
      );
      iconColor = chatTheme.userBubbleText;
      titleColor = chatTheme.userBubbleText;
      subtitleColor = chatTheme.userBubbleText.withValues(alpha: 0.78);
    } else {
      bgColor = scheme.surfaceContainerHigh;
      borderColor = highContrast ? scheme.outline : scheme.outlineVariant;
      iconColor = scheme.primary;
      titleColor = scheme.onSurface;
      subtitleColor = scheme.onSurfaceVariant;
    }

    final labelColumn = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          displayName,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: titleColor,
            height: 1.2,
          ),
        ),
        if (sizeLabel.isNotEmpty) ...[
          const SizedBox(height: 1),
          Text(
            sizeLabel,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 10.5,
              color: subtitleColor,
              height: 1.15,
            ),
          ),
        ],
      ],
    );

    return ConstrainedBox(
      constraints: BoxConstraints(maxWidth: maxWidth),
      child: Container(
        padding: EdgeInsets.fromLTRB(
          8,
          sizeLabel.isNotEmpty ? 6 : 5,
          onRemove != null ? 4 : 9,
          sizeLabel.isNotEmpty ? 6 : 5,
        ),
        decoration: BoxDecoration(
          color: bgColor,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: borderColor,
            width: highContrast ? 1.1 : 0.8,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(attachmentFileIcon(name), size: 16, color: iconColor),
            const SizedBox(width: 6),
            Flexible(
              child: Tooltip(message: name, child: labelColumn),
            ),
            if (onRemove != null) ...[
              const SizedBox(width: 4),
              Tooltip(
                message: 'Bỏ $name',
                child: InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: onRemove,
                  child: Padding(
                    padding: const EdgeInsets.all(3),
                    child: Icon(
                      Icons.close_rounded,
                      size: 14,
                      color: subtitleColor,
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Nhóm chip tệp đính kèm (từ danh sách [ChatImageAttachment] hoặc danh sách tên tệp lịch sử).
class ChatFileChips extends StatelessWidget {
  const ChatFileChips.attachments({
    super.key,
    required this.files,
    this.alignEnd = true,
    this.onUserBubble = true,
    this.maxChipWidth = 236,
  }) : fileNames = const [];

  const ChatFileChips.names({
    super.key,
    required this.fileNames,
    this.alignEnd = true,
    this.onUserBubble = true,
    this.maxChipWidth = 236,
  }) : files = const [];

  final List<ChatImageAttachment> files;
  final List<String> fileNames;
  final bool alignEnd;
  final bool onUserBubble;
  final double maxChipWidth;

  @override
  Widget build(BuildContext context) {
    final children = <Widget>[
      for (final file in files)
        ChatFileChip(
          name: file.name,
          sizeLabel: file.sizeLabel,
          onUserBubble: onUserBubble,
          maxWidth: maxChipWidth,
        ),
      for (final name in fileNames)
        ChatFileChip(
          name: name,
          onUserBubble: onUserBubble,
          maxWidth: maxChipWidth,
        ),
    ];
    if (children.isEmpty) return const SizedBox.shrink();
    return Wrap(
      alignment: alignEnd ? WrapAlignment.end : WrapAlignment.start,
      spacing: 6,
      runSpacing: 6,
      children: children,
    );
  }
}

/// Ảnh và tệp đính kèm trong bong bóng chat. Tin đang gửi dùng dữ liệu đã chọn, lịch sử dùng URL máy chủ.
class ChatImageThumbs extends StatelessWidget {
  const ChatImageThumbs({
    super.key,
    required this.urls,
    required this.baseUrl,
    this.alignEnd = true,
  }) : images = const [];

  const ChatImageThumbs.outgoing({super.key, required this.images})
    : urls = const [],
      baseUrl = '',
      alignEnd = true;

  final List<String> urls;
  final List<ChatImageAttachment> images;
  final String baseUrl;
  final bool alignEnd;

  static const double _size = 120;
  static const double _spacing = 6;

  @override
  Widget build(BuildContext context) {
    if (images.isNotEmpty) {
      final imageItems = images.where((a) => a.isImage).toList(growable: false);
      final fileItems = images.where((a) => !a.isImage).toList(growable: false);
      if (fileItems.isEmpty) {
        return _buildSingleRowImages(context, imageItems.length, imageItems);
      }
      if (imageItems.isEmpty) {
        return ChatFileChips.attachments(
          files: fileItems,
          alignEnd: alignEnd,
          onUserBubble: true,
        );
      }
      return Column(
        crossAxisAlignment: alignEnd
            ? CrossAxisAlignment.end
            : CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          _buildSingleRowImages(context, imageItems.length, imageItems),
          const SizedBox(height: 6),
          ChatFileChips.attachments(
            files: fileItems,
            alignEnd: alignEnd,
            onUserBubble: true,
          ),
        ],
      );
    }

    return _buildSingleRowImages(context, urls.length, const []);
  }

  Widget _buildSingleRowImages(
    BuildContext context,
    int count,
    List<ChatImageAttachment> imageItems,
  ) {
    if (count <= 0) return const SizedBox.shrink();
    final highContrast = MediaQuery.highContrastOf(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final tileSize = constraints.maxWidth.isFinite && constraints.maxWidth > 0
            ? math.min(_size, constraints.maxWidth)
            : _size;
        final maxFit = constraints.maxWidth.isFinite
            ? math.max(
                1,
                ((constraints.maxWidth + _spacing) / (tileSize + _spacing))
                    .floor(),
              )
            : math.min(count, 4);
        final visibleCount = math.min(count, maxFit);
        final overflowCount = count - visibleCount;

        return Align(
          alignment: alignEnd ? Alignment.centerRight : Alignment.centerLeft,
          widthFactor: 1,
          child: Row(
            key: const Key('chat-image-row'),
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < visibleCount; i++) ...[
                if (i > 0) const SizedBox(width: _spacing),
                _buildTile(
                  context,
                  i,
                  count,
                  imageItems,
                  tileSize: tileSize,
                  overflowCount: i == visibleCount - 1 && overflowCount > 0
                      ? overflowCount
                      : 0,
                  highContrast: highContrast,
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _buildTile(
    BuildContext context,
    int i,
    int count,
    List<ChatImageAttachment> imageItems, {
    required double tileSize,
    required int overflowCount,
    required bool highContrast,
  }) {
    final isOverflowTile = overflowCount > 0;
    final image = _image(context, i, imageItems, sizeOverride: tileSize);
    final content = isOverflowTile
        ? Stack(
            fit: StackFit.expand,
            children: [
              image,
              ColoredBox(
                color: context.scheme.scrim.withValues(
                  alpha: highContrast ? 0.78 : 0.56,
                ),
              ),
              Center(
                child: Text(
                  '+$overflowCount',
                  key: const Key('chat-image-overflow-badge'),
                  style: Theme.of(context).textTheme.titleLarge?.copyWith(
                    color: const Color(0xFFFFFFFF),
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
            ],
          )
        : image;

    return GestureDetector(
      key: Key('chat-image-thumb-$i'),
      onTap: () => showChatImageGalleryDialog(
        context: context,
        itemCount: count,
        initialIndex: i,
        fullImageBuilder: (ctx, idx) =>
            _image(ctx, idx, imageItems, full: true),
        thumbBuilder: (ctx, idx) =>
            _image(ctx, idx, imageItems, sizeOverride: 56),
        labelBuilder: imageItems.isNotEmpty
            ? (idx) => imageItems[idx].name
            : null,
      ),
      child: SizedBox(
        width: tileSize,
        height: tileSize,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(10),
          child: content,
        ),
      ),
    );
  }

  Widget _image(
    BuildContext context,
    int i,
    List<ChatImageAttachment> imageItems, {
    bool full = false,
    double? sizeOverride,
  }) {
    final size = full ? null : (sizeOverride ?? _size);
    final cacheWidth = full ? null : (size != null ? (size * 2).round() : 240);
    final fit = full ? BoxFit.contain : BoxFit.cover;
    Widget error(BuildContext context, Object _) => Container(
      width: size ?? 200,
      height: size ?? 100,
      alignment: Alignment.center,
      color: context.scheme.surfaceContainerHighest,
      child: Text(
        'Không tải được ảnh',
        textAlign: TextAlign.center,
        style: Theme.of(
          context,
        ).textTheme.labelSmall?.copyWith(color: context.scheme.onSurfaceVariant),
      ),
    );
    if (imageItems.isNotEmpty) {
      return Image.memory(
        imageItems[i].bytes,
        width: size,
        height: size,
        fit: fit,
        cacheWidth: cacheWidth,
        errorBuilder: (ctx, e, _) => error(ctx, e),
      );
    }
    return AuthenticatedNetworkImage(
      url: '$baseUrl${urls[i]}',
      width: size,
      height: size,
      fit: fit,
      cacheWidth: cacheWidth,
      errorBuilder: error,
    );
  }
}

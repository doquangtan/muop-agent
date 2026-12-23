import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/authenticated_network_image.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';

/// Ảnh trong bong bóng chat. Tin đang gửi dùng dữ liệu đã chọn, lịch sử dùng URL máy chủ.
class ChatImageThumbs extends StatelessWidget {
  const ChatImageThumbs({
    super.key,
    required this.urls,
    required this.baseUrl,
    this.isPeer = false,
    this.alignEnd = true,
  }) : images = const [];

  const ChatImageThumbs.outgoing({super.key, required this.images})
    : urls = const [],
      baseUrl = '',
      isPeer = false,
      alignEnd = true;

  final List<String> urls;
  final List<ChatImageAttachment> images;
  final String baseUrl;
  final bool alignEnd;
  final bool isPeer;

  static const double _size = 120;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      alignment: alignEnd ? WrapAlignment.end : WrapAlignment.start,
      spacing: 6,
      runSpacing: 6,
      children: [
        for (var i = 0; i < images.length + urls.length; i++)
          GestureDetector(
            onTap: () => showDialog<void>(
              context: context,
              builder: (ctx) => Dialog(
                child: InteractiveViewer(child: _image(ctx, i, full: true)),
              ),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: _image(context, i),
            ),
          ),
      ],
    );
  }

  Widget _image(BuildContext context, int i, {bool full = false}) {
    final size = full ? null : _size;
    final cacheWidth = full ? null : 240;
    final fit = full ? BoxFit.contain : BoxFit.cover;
    Widget error(BuildContext context, Object _) => Container(
      width: size ?? 200,
      height: size ?? 100,
      alignment: Alignment.center,
      color: context.scheme.surfaceContainerHighest,
      child: Text(
        'Không tải được ảnh',
        textAlign: TextAlign.center,
        style: Theme.of(context).textTheme.labelSmall
            ?.copyWith(color: context.scheme.onSurfaceVariant),
      ),
    );
    if (images.isNotEmpty) {
      return Image.memory(
        images[i].bytes,
        width: size,
        height: size,
        fit: fit,
        cacheWidth: cacheWidth,
        errorBuilder: (ctx, e, _) => error(ctx, e),
      );
    }
    final url = isPeer
        ? urls[i].replaceFirst(
            '/api/chat/attachment?',
            '/api/bridge/attachment?',
          )
        : urls[i];
    return AuthenticatedNetworkImage(
      url: '$baseUrl$url',
      width: size,
      height: size,
      fit: fit,
      cacheWidth: cacheWidth,
      errorBuilder: error,
    );
  }
}

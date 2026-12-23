import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';

/// Hiển thị ảnh từ máy chủ (kể cả khi đi qua Proxy yêu cầu Bearer + `Edge_Token` + chữ ký Ed25519).
/// Tự động đi qua `httpRequest` để đính kèm đủ 6 header bảo mật và tự refresh khi 401.
class AuthenticatedNetworkImage extends StatefulWidget {
  const AuthenticatedNetworkImage({
    super.key,
    required this.url,
    this.width,
    this.height,
    this.fit,
    this.cacheWidth,
    this.errorBuilder,
  });

  final String url;
  final double? width;
  final double? height;
  final BoxFit? fit;
  final int? cacheWidth;
  final Widget Function(BuildContext context, Object error)? errorBuilder;

  @override
  State<AuthenticatedNetworkImage> createState() =>
      _AuthenticatedNetworkImageState();
}

class _AuthenticatedNetworkImageState extends State<AuthenticatedNetworkImage> {
  late Future<Uint8List> _future;

  @override
  void initState() {
    super.initState();
    _future = _load();
  }

  @override
  void didUpdateWidget(covariant AuthenticatedNetworkImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url) {
      _future = _load();
    }
  }

  Future<Uint8List> _load() async {
    final reply = await httpRequest(
      'GET',
      Uri.parse(widget.url),
      timeout: const Duration(seconds: 25),
    );
    if (reply.status != 200) {
      throw Exception('HTTP ${reply.status}');
    }
    return reply.bytes;
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<Uint8List>(
      future: _future,
      builder: (context, snapshot) {
        if (snapshot.hasData) {
          return Image.memory(
            snapshot.data!,
            width: widget.width,
            height: widget.height,
            fit: widget.fit,
            cacheWidth: widget.cacheWidth,
            errorBuilder: widget.errorBuilder == null
                ? null
                : (ctx, error, _) => widget.errorBuilder!(ctx, error),
          );
        }
        if (snapshot.hasError) {
          if (widget.errorBuilder != null) {
            return widget.errorBuilder!(context, snapshot.error!);
          }
          return SizedBox(
            width: widget.width ?? 64,
            height: widget.height ?? 64,
            child: const Center(child: Icon(Icons.broken_image_outlined)),
          );
        }
        return SizedBox(
          width: widget.width ?? 64,
          height: widget.height ?? 64,
          child: const Center(child: ThrottledSpinner(strokeWidth: 2)),
        );
      },
    );
  }
}

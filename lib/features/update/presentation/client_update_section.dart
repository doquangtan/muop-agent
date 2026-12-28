import 'dart:async';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/update/domain/update_entities.dart';
import 'package:muop_agent/features/update/domain/update_repository.dart';

/// Trang ứng dụng Mướp Agents trên Google Play (mở app Play Store trên Android).
const String kPlayStoreUrl =
    'https://play.google.com/store/apps/details?id=vn.muop.agents';

/// Phiên bản app đang chạy dạng `MAJOR.MINOR.PATCH-BUILD` (khớp định dạng `version` trong manifest).
Future<String?> _defaultAppVersionLoader() async {
  try {
    final info = await PackageInfo.fromPlatform();
    final version = info.version.trim();
    if (version.isEmpty) return null;
    final build = info.buildNumber.trim();
    return build.isEmpty ? version : '$version-$build';
  } catch (_) {
    return null;
  }
}

Future<bool> _defaultUrlLauncher(Uri uri) =>
    launchUrl(uri, mode: LaunchMode.externalApplication);

/// Nền tảng của ứng dụng đang chạy (thiết bị đang kết nối), dùng để chọn cách tự cập nhật.
enum ClientPlatform { android, ios, linux, macos }

/// Nền tảng client hỗ trợ cập nhật riêng; `null` với web và các nền tảng khác (không hiện thẻ).
ClientPlatform? clientPlatformOf({TargetPlatform? platform, bool? isWeb}) {
  if (isWeb ?? kIsWeb) return null;
  return switch (platform ?? defaultTargetPlatform) {
    TargetPlatform.android => ClientPlatform.android,
    TargetPlatform.iOS => ClientPlatform.ios,
    TargetPlatform.linux => ClientPlatform.linux,
    TargetPlatform.macOS => ClientPlatform.macos,
    _ => null,
  };
}

/// `true` nếu địa chỉ máy chủ là chính máy này (ứng dụng cài cùng máy chủ nên cập nhật theo thẻ máy chủ).
bool isLoopbackServerAddress(String address) {
  final raw = address.trim();
  if (raw.isEmpty) return false;
  final uri = Uri.tryParse(raw.contains('://') ? raw : 'http://$raw');
  final host = uri?.host.toLowerCase() ?? '';
  return host == 'localhost' || host == '127.0.0.1' || host == '::1';
}

/// Cập nhật cho chính ứng dụng trên THIẾT BỊ ĐANG KẾT NỐI, tách riêng khỏi thẻ "Cập nhật máy chủ"
/// (server + giao diện của máy đang kết nối). Nhờ vậy máy chỉ cài client (Android, iOS, Linux/macOS
/// kết nối tới máy chủ khác) vẫn tự cập nhật được app của mình.
///
/// - Số phiên bản mới lấy từ `UpdateStatus.client` (manifest máy chủ đã xác minh chữ ký), so với phiên bản
///   app đang chạy; không phụ thuộc phiên bản máy chủ.
/// - Android: "Tải APK" (asset `android-apk`) và "Mở Google Play".
/// - Linux/macOS: "Tải gói cài đặt" (`.deb` giao diện / `.pkg`) và "Sao chép lệnh cài". Khi kết nối tới
///   chính máy này và máy chủ có cài giao diện thì app được cập nhật cùng thẻ máy chủ nên chỉ hiện ghi chú.
/// - iOS không có kênh tải trong manifest nên chỉ báo có bản mới.
///
/// Tuân thủ mục 00: bấm là hiện "Đang kiểm tra…" ngay, số liệu chỉ đổi khi máy chủ trả lời và được đối soát
/// bằng `GET /api/update/status`, lỗi luôn có chữ tiếng Việt, chuyển trạng thái tại chỗ.
class ClientUpdateSection extends StatefulWidget {
  const ClientUpdateSection({
    super.key,
    required this.serverAddress,
    this.repository,
    this.appVersionLoader,
    this.urlLauncher,
    this.platformOverride,
    this.isWebOverride,
  });

  final String serverAddress;

  /// Mặc định dùng [AppDependencies.update]; test truyền repository giả.
  final UpdateRepository? repository;

  /// Nguồn đọc phiên bản app (`1.1.26-26`); mặc định dùng `PackageInfo`.
  final Future<String?> Function()? appVersionLoader;

  /// Mở liên kết ngoài (APK, Google Play); mặc định dùng `launchUrl`.
  final Future<bool> Function(Uri uri)? urlLauncher;

  final TargetPlatform? platformOverride;
  final bool? isWebOverride;

  @override
  State<ClientUpdateSection> createState() => _ClientUpdateSectionState();
}

class _ClientUpdateSectionState extends State<ClientUpdateSection> {
  UpdateRepository get _repo => widget.repository ?? AppDependencies.update;

  StreamSubscription<UpdateStatus>? _statusSub;
  StreamSubscription<bool>? _socketSub;

  UpdateStatus? _status;
  String? _appVersion;
  bool _loading = true;
  bool _checking = false;
  String? _error;
  int _epoch = 0;

  ClientPlatform? get _platform => clientPlatformOf(
    platform: widget.platformOverride,
    isWeb: widget.isWebOverride,
  );

  bool get _isAndroid => _platform == ClientPlatform.android;

  bool get _isDesktop =>
      _platform == ClientPlatform.linux || _platform == ClientPlatform.macos;

  /// Ứng dụng này cài cùng máy chủ đang kết nối (localhost + máy chủ có giao diện): cập nhật theo thẻ máy chủ.
  bool get _updatedWithServer =>
      _isDesktop &&
      isLoopbackServerAddress(widget.serverAddress) &&
      (_status?.components.ui ?? false);

  bool _copiedCommand = false;
  Timer? _copiedTimer;

  Future<void> _copyInstallCommand(String command) async {
    await Clipboard.setData(ClipboardData(text: command));
    if (!mounted) return;
    _copiedTimer?.cancel();
    setState(() => _copiedCommand = true);
    _copiedTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copiedCommand = false);
    });
  }

  @override
  void initState() {
    super.initState();
    final cached = _repo.statusFor(widget.serverAddress);
    if (cached != null) {
      _status = cached;
      _loading = false;
    }
    _subscribe();
    unawaited(_loadAppVersion());
    unawaited(_reconcile());
  }

  @override
  void didUpdateWidget(covariant ClientUpdateSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.repository != widget.repository) {
      _statusSub?.cancel();
      _socketSub?.cancel();
      _subscribe();
    }
    if (oldWidget.serverAddress != widget.serverAddress ||
        oldWidget.repository != widget.repository) {
      _epoch++;
      final cached = _repo.statusFor(widget.serverAddress);
      setState(() {
        _status = cached;
        _loading = cached == null;
        _checking = false;
        _error = null;
      });
      unawaited(_reconcile());
    }
  }

  @override
  void dispose() {
    _copiedTimer?.cancel();
    _statusSub?.cancel();
    _socketSub?.cancel();
    super.dispose();
  }

  void _subscribe() {
    _statusSub = _repo.statusStream.listen((incoming) {
      if (!mounted) return;
      setState(() {
        _status = incoming;
        _loading = false;
      });
    });
    // Nối lại socket: đối soát trạng thái thật (event có thể bị lỡ lúc mất kết nối).
    _socketSub = _repo.socketConnectedStream.listen((connected) {
      if (connected && mounted) unawaited(_reconcile());
    });
  }

  Future<void> _loadAppVersion() async {
    final loader = widget.appVersionLoader ?? _defaultAppVersionLoader;
    final version = await loader();
    if (!mounted) return;
    setState(() => _appVersion = version?.trim());
  }

  Future<void> _reconcile() async {
    final epoch = _epoch;
    try {
      final fetched = await _repo.fetchStatus(widget.serverAddress);
      if (!mounted || epoch != _epoch) return;
      setState(() {
        _loading = false;
        if (fetched.ok || fetched.currentVersion.isNotEmpty) {
          _status = fetched;
          _error = null;
        } else if (_status == null) {
          _error =
              fetched.error ??
              'Không tải được thông tin bản cập nhật từ máy chủ.';
        }
      });
    } catch (_) {
      if (!mounted || epoch != _epoch) return;
      setState(() {
        _loading = false;
        if (_status == null) {
          _error = 'Không tải được thông tin bản cập nhật từ máy chủ.';
        }
      });
    }
  }

  Future<void> _check() async {
    if (_checking) return;
    final epoch = _epoch;
    setState(() {
      _checking = true;
      _error = null;
    });
    try {
      final result = await _repo.checkUpdate(widget.serverAddress);
      if (!mounted || epoch != _epoch) return;
      setState(() {
        if (result.ok || result.currentVersion.isNotEmpty) _status = result;
        if (!result.ok && result.error != null) _error = result.error;
      });
    } catch (_) {
      if (!mounted || epoch != _epoch) return;
      setState(() => _error = 'Không kiểm tra được bản cập nhật. Thử lại sau.');
    }
    // Đối soát sau thao tác, kể cả khi lỗi, để hiện đúng trạng thái thật.
    await _reconcile();
    if (mounted && epoch == _epoch) setState(() => _checking = false);
  }

  Future<void> _open(String rawUrl, String failMessage) async {
    final uri = Uri.tryParse(rawUrl);
    if (uri == null) {
      setState(() => _error = failMessage);
      return;
    }
    try {
      final launched = await (widget.urlLauncher ?? _defaultUrlLauncher)(uri);
      if (!launched && mounted) setState(() => _error = failMessage);
    } catch (_) {
      if (mounted) setState(() => _error = failMessage);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_platform == null) return const SizedBox.shrink();
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final reduceMotion = reduceMotionOf(context);
    final duration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 200);
    final body = _buildBody(context, scheme, textTheme);

    return Container(
      key: const ValueKey('client-update-card'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                _isDesktop
                    ? Icons.desktop_windows_rounded
                    : Icons.smartphone_rounded,
                size: 18,
                color: scheme.primary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Ứng dụng trên thiết bị này',
                      style: textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      _appVersion == null || _appVersion!.isEmpty
                          ? 'Phiên bản ứng dụng: Chưa rõ'
                          : 'Phiên bản ứng dụng: $_appVersion',
                      key: const ValueKey('client-update-app-version'),
                      style: textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          if (reduceMotion)
            body
          else
            AnimatedSize(
              duration: duration,
              alignment: Alignment.topCenter,
              child: AnimatedSwitcher(
                duration: duration,
                layoutBuilder: (current, previous) => Stack(
                  alignment: Alignment.topLeft,
                  children: [...previous, ?current],
                ),
                child: body,
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildBody(
    BuildContext context,
    ColorScheme scheme,
    TextTheme textTheme,
  ) {
    final status = _status;
    final release = status?.client ?? const ClientRelease();
    final hasUpdate = isClientUpdateAvailable(_appVersion, release);

    final Widget content;
    String stateKey;
    if (_loading && status == null) {
      stateKey = 'loading';
      content = Row(
        children: [
          const ThrottledSpinner(size: 14, strokeWidth: 2),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'Đang tải thông tin bản cập nhật…',
              style: textTheme.bodySmall,
            ),
          ),
        ],
      );
    } else if (hasUpdate) {
      stateKey = 'available';
      content = _buildAvailable(scheme, textTheme, release);
    } else if (!release.hasVersion) {
      stateKey = 'unknown';
      content = Text(
        _error ??
            'Chưa có thông tin bản mới. Bấm "Kiểm tra ngay" để hỏi máy chủ.',
        key: const ValueKey('client-update-unknown'),
        style: textTheme.bodySmall?.copyWith(
          color: _error != null ? scheme.error : scheme.onSurfaceVariant,
        ),
      );
    } else {
      stateKey = 'uptodate';
      content = Text(
        'Ứng dụng đang là bản mới nhất (${release.latestVersion}).',
        key: const ValueKey('client-update-uptodate'),
        style: textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
      );
    }

    return Column(
      key: ValueKey('client-update-$stateKey-${_error != null}'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        content,
        if (_error != null && stateKey != 'unknown') ...[
          const SizedBox(height: 6),
          Text(
            _error!,
            key: const ValueKey('client-update-error'),
            style: textTheme.bodySmall?.copyWith(color: scheme.error),
          ),
        ],
        const SizedBox(height: 10),
        Align(
          alignment: Alignment.centerLeft,
          child: OutlinedButton.icon(
            key: const ValueKey('client-update-check-btn'),
            onPressed: _checking ? null : _check,
            icon: _checking
                ? const ThrottledSpinner(size: 14, strokeWidth: 2)
                : const Icon(Icons.sync_rounded, size: 16),
            label: Text(_checking ? 'Đang kiểm tra…' : 'Kiểm tra ngay'),
          ),
        ),
      ],
    );
  }

  Widget _buildAvailable(
    ColorScheme scheme,
    TextTheme textTheme,
    ClientRelease release,
  ) {
    return Column(
      key: const ValueKey('client-update-available'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Có bản mới ${release.latestVersion}',
          style: textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w700),
        ),
        if (release.notes.trim().isNotEmpty) ...[
          const SizedBox(height: 4),
          Text(
            release.notes.trim(),
            maxLines: 6,
            overflow: TextOverflow.ellipsis,
            style: textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
        const SizedBox(height: 8),
        ..._buildActions(scheme, textTheme, release),
      ],
    );
  }

  List<Widget> _buildActions(
    ColorScheme scheme,
    TextTheme textTheme,
    ClientRelease release,
  ) {
    final note = textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant);
    if (_isAndroid) {
      final apkUrl = release.apkUrl;
      final hasApk = apkUrl != null && apkUrl.isNotEmpty;
      return [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            FilledButton.icon(
              key: const ValueKey('client-update-apk-btn'),
              onPressed: hasApk
                  ? () => unawaited(
                      _open(apkUrl, 'Không mở được liên kết tải APK.'),
                    )
                  : null,
              icon: const Icon(Icons.android_rounded, size: 16),
              label: const Text('Tải APK'),
            ),
            OutlinedButton.icon(
              key: const ValueKey('client-update-play-btn'),
              onPressed: () =>
                  unawaited(_open(kPlayStoreUrl, 'Không mở được Google Play.')),
              icon: const Icon(Icons.shop_rounded, size: 16),
              label: const Text('Mở Google Play'),
            ),
          ],
        ),
        if (!hasApk) ...[
          const SizedBox(height: 4),
          Text(
            'Bản này chưa có tệp APK, hãy dùng Google Play.',
            key: const ValueKey('client-update-no-apk-note'),
            style: note,
          ),
        ],
      ];
    }
    if (_isDesktop) {
      if (_updatedWithServer) {
        return [
          Text(
            'Ứng dụng này cài cùng máy chủ đang kết nối, sẽ được cập nhật khi bạn cập nhật máy chủ ở thẻ bên trên.',
            key: const ValueKey('client-update-with-server-note'),
            style: note,
          ),
        ];
      }
      final pkgUrl = _platform == ClientPlatform.macos
          ? release.macosPkgUrl
          : release.linuxUiUrl;
      final hasPkg = pkgUrl != null && pkgUrl.isNotEmpty;
      final command = _status?.installCommand;
      final hasCommand = command != null && command.isNotEmpty;
      return [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            FilledButton.icon(
              key: const ValueKey('client-update-pkg-btn'),
              onPressed: hasPkg
                  ? () => unawaited(
                      _open(pkgUrl, 'Không mở được liên kết tải gói cài đặt.'),
                    )
                  : null,
              icon: const Icon(Icons.download_rounded, size: 16),
              label: const Text('Tải gói cài đặt'),
            ),
            if (hasCommand)
              OutlinedButton.icon(
                key: const ValueKey('client-update-copy-command-btn'),
                onPressed: () => unawaited(_copyInstallCommand(command)),
                icon: Icon(
                  _copiedCommand ? Icons.check_rounded : Icons.copy_rounded,
                  size: 16,
                ),
                label: Text(
                  _copiedCommand ? 'Đã sao chép' : 'Sao chép lệnh cài',
                ),
              ),
          ],
        ),
        if (hasCommand) ...[
          const SizedBox(height: 6),
          SelectableText(
            command,
            key: const ValueKey('client-update-install-command'),
            style: textTheme.bodySmall?.copyWith(
              fontFamily: 'monospace',
              color: scheme.onSurface,
            ),
          ),
        ],
        if (!hasPkg) ...[
          const SizedBox(height: 4),
          Text(
            'Bản này chưa có gói cài đặt cho thiết bị này, hãy dùng lệnh cài.',
            key: const ValueKey('client-update-no-pkg-note'),
            style: note,
          ),
        ],
      ];
    }
    return [
      Text(
        'Hãy cài lại ứng dụng từ nguồn bạn đã dùng để cập nhật.',
        key: const ValueKey('client-update-ios-note'),
        style: note,
      ),
    ];
  }
}

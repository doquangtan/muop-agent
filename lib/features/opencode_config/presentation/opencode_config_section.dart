import 'dart:async';
import 'dart:convert';

import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/opencode_config/data/opencode_config_repository_impl.dart';
import 'package:muop_agent/features/opencode_config/domain/opencode_config_entities.dart';
import 'package:muop_agent/features/opencode_config/domain/opencode_config_repository.dart';
import 'package:muop_agent/features/opencode_config/presentation/opencode_provider_dialog.dart';

enum _OpencodeTab { form, rawJson }

/// Mục cấu hình `opencode` (`~/.config/opencode/opencode.json`) trong màn Cài đặt.
///
/// Toàn bộ dữ liệu đọc/ghi đi qua Rust server (`/api/opencode/*` + socket `opencode:config:update`).
/// Trạng thái dữ liệu chỉ đổi khi máy chủ xác nhận và luôn đối soát bằng GET sau mỗi lần lưu.
class OpencodeConfigSection extends StatefulWidget {
  const OpencodeConfigSection({
    super.key,
    required this.serverAddress,
    this.repository,
    this.validateDebounce = const Duration(milliseconds: 400),
  });

  final String serverAddress;

  /// Mặc định dùng repository qua [AppDependencies.socket]; test có thể truyền bản giả.
  final OpencodeConfigRepository? repository;

  /// Thời gian chờ debounce trước khi gọi `POST /api/opencode/config/validate` ở tab JSON thô.
  final Duration validateDebounce;

  @override
  State<OpencodeConfigSection> createState() => OpencodeConfigSectionState();
}

class OpencodeConfigSectionState extends State<OpencodeConfigSection> {
  OpencodeConfigRepository? _defaultRepo;

  OpencodeConfigRepository get _repo =>
      widget.repository ??
      (_defaultRepo ??= OpencodeConfigRepositoryImpl(AppDependencies.socket));

  StreamSubscription<void>? _updateSub;
  Timer? _validateDebounceTimer;
  int _loadSeq = 0;
  int _validateSeq = 0;
  int _formSyncVersion = 0;

  bool _loading = true;
  bool _refreshing = false;
  bool _saving = false;
  String? _loadError;

  OpencodeStatus? _status;
  OpencodeConfigData _config = OpencodeConfigData.empty;
  List<OpencodeModelEntry> _serverModels = const [];

  _OpencodeTab _activeTab = _OpencodeTab.form;

  // Bản nháp của tab Biểu mẫu
  String _draftModel = '';
  String _draftSmallModel = '';
  List<OpencodeProviderDraft> _draftProviders = const [];
  bool _formDirty = false;

  // Bản nháp của tab JSON thô
  final TextEditingController _rawCtrl = TextEditingController();
  bool _rawDirty = false;
  bool _validatingRaw = false;
  OpencodeValidationResult? _rawValidation;
  String? _rawValidationError;

  // Phản hồi sau thao tác lưu và thông báo đồng bộ từ socket
  String? _feedbackMessage;
  bool _feedbackIsError = false;
  bool _externalUpdatePending = false;

  bool get _hasUnsavedChanges => _formDirty || _rawDirty;

  @override
  void initState() {
    super.initState();
    _subscribeUpdates();
    unawaited(_loadAll(initial: true));
  }

  @override
  void didUpdateWidget(covariant OpencodeConfigSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.repository != widget.repository) {
      _subscribeUpdates();
      unawaited(_loadAll(initial: true));
    } else if (oldWidget.serverAddress != widget.serverAddress) {
      unawaited(_loadAll(initial: true));
    }
  }

  @override
  void dispose() {
    _validateDebounceTimer?.cancel();
    unawaited(_updateSub?.cancel());
    _rawCtrl.dispose();
    super.dispose();
  }

  void _subscribeUpdates() {
    unawaited(_updateSub?.cancel());
    _updateSub = _repo.configUpdates.listen((_) {
      if (!mounted || _saving) return;
      if (_hasUnsavedChanges) {
        setState(() => _externalUpdatePending = true);
      } else {
        unawaited(_reconcileFromServer(applyDrafts: true));
      }
    });
  }

  /// Tải toàn bộ trạng thái, cấu hình và danh sách model từ máy chủ.
  Future<void> _loadAll({required bool initial}) async {
    final seq = ++_loadSeq;
    setState(() {
      if (initial) {
        _loading = true;
        _loadError = null;
      } else {
        _refreshing = true;
      }
    });

    final results = await Future.wait<dynamic>([
      _repo.fetchStatus(widget.serverAddress),
      _repo.fetchConfig(widget.serverAddress),
      _repo.fetchModels(widget.serverAddress),
    ]);

    if (!mounted || seq != _loadSeq) return;

    final statusRes = results[0] as OpencodeResult<OpencodeStatus>;
    final configRes = results[1] as OpencodeResult<OpencodeConfigData>;
    final modelsRes = results[2] as OpencodeResult<List<OpencodeModelEntry>>;

    if (!statusRes.ok && !configRes.ok) {
      final err = statusRes.error.isNotEmpty
          ? statusRes.error
          : (configRes.error.isNotEmpty
                ? configRes.error
                : 'Không tải được cấu hình opencode từ máy chủ.');
      setState(() {
        _loading = false;
        _refreshing = false;
        if (initial || _status == null) {
          _loadError = err;
        } else {
          _feedbackMessage = err;
          _feedbackIsError = true;
        }
      });
      return;
    }

    setState(() {
      _loading = false;
      _refreshing = false;
      _loadError = null;
      if (statusRes.ok && statusRes.data != null) {
        _status = statusRes.data;
      }
      if (configRes.ok && configRes.data != null) {
        _applyServerConfig(configRes.data!, resetDrafts: true);
      } else if (!configRes.ok) {
        _feedbackMessage = configRes.error;
        _feedbackIsError = true;
      }
      if (modelsRes.ok && modelsRes.data != null) {
        _serverModels = modelsRes.data!;
      }
    });
  }

  /// Đối soát trạng thái thật từ máy chủ sau thao tác lưu hoặc sự kiện socket.
  Future<void> _reconcileFromServer({
    required bool applyDrafts,
    bool preserveFeedback = false,
  }) async {
    final prevMsg = _feedbackMessage;
    final prevIsError = _feedbackIsError;

    final results = await Future.wait<dynamic>([
      _repo.fetchStatus(widget.serverAddress),
      _repo.fetchConfig(widget.serverAddress),
      _repo.fetchModels(widget.serverAddress),
    ]);

    if (!mounted) return;

    final statusRes = results[0] as OpencodeResult<OpencodeStatus>;
    final configRes = results[1] as OpencodeResult<OpencodeConfigData>;
    final modelsRes = results[2] as OpencodeResult<List<OpencodeModelEntry>>;

    setState(() {
      if (statusRes.ok && statusRes.data != null) {
        _status = statusRes.data;
      }
      if (configRes.ok && configRes.data != null) {
        _applyServerConfig(configRes.data!, resetDrafts: applyDrafts);
      }
      if (modelsRes.ok && modelsRes.data != null) {
        _serverModels = modelsRes.data!;
      }
      if (preserveFeedback) {
        _feedbackMessage = prevMsg;
        _feedbackIsError = prevIsError;
      }
    });
  }

  void _applyServerConfig(
    OpencodeConfigData data, {
    required bool resetDrafts,
  }) {
    _config = data;
    if (!resetDrafts) return;

    _draftModel = data.model;
    _draftSmallModel = data.smallModel;
    _draftProviders = [
      for (final p in data.providers) OpencodeProviderDraft.fromConfig(p),
    ];
    _formDirty = false;
    _formSyncVersion++;

    _rawCtrl.text = data.raw.isNotEmpty
        ? data.raw
        : const JsonEncoder.withIndent('  ').convert(data.config);
    _rawDirty = false;
    _rawValidation = null;
    _rawValidationError = null;
    _validatingRaw = false;
    _validateDebounceTimer?.cancel();
    _externalUpdatePending = false;
  }

  void _revertDrafts() {
    if (_saving) return;
    setState(() {
      _applyServerConfig(_config, resetDrafts: true);
      _feedbackMessage = null;
      _feedbackIsError = false;
    });
  }

  Future<void> _addProvider() async {
    if (_saving) return;
    final existingIds = {for (final p in _draftProviders) p.id.trim()};
    final created = await showOpencodeProviderDialog(
      context,
      existingIds: existingIds,
    );
    if (created == null || !mounted) return;
    setState(() {
      _draftProviders = [..._draftProviders, created];
      _formDirty = true;
      _feedbackMessage = null;
    });
  }

  Future<void> _editProvider(int index) async {
    if (_saving) return;
    final current = _draftProviders[index];
    final existingIds = {for (final p in _draftProviders) p.id.trim()};
    final updated = await showOpencodeProviderDialog(
      context,
      initial: current,
      existingIds: existingIds,
    );
    if (updated == null || !mounted) return;
    setState(() {
      final next = List<OpencodeProviderDraft>.of(_draftProviders);
      next[index] = updated;
      _draftProviders = next;
      _formDirty = true;
      _feedbackMessage = null;
    });
  }

  void _deleteProvider(int index) {
    if (_saving) return;
    setState(() {
      final next = List<OpencodeProviderDraft>.of(_draftProviders)
        ..removeAt(index);
      _draftProviders = next;
      _formDirty = true;
      _feedbackMessage = null;
    });
  }

  Future<void> _saveForm() async {
    if (_saving) return;
    final payload = buildOpencodeConfigPayload(
      baseConfig: _config.config,
      model: _draftModel,
      smallModel: _draftSmallModel,
      providers: _draftProviders,
    );

    setState(() {
      _saving = true;
      _feedbackMessage = null;
      _feedbackIsError = false;
    });

    OpencodeResult<OpencodeConfigData> res;
    try {
      res = await _repo.saveConfig(widget.serverAddress, payload);
    } catch (e) {
      res = OpencodeResult.failure('Không lưu được cấu hình: $e');
    }

    if (!mounted) return;

    if (res.ok && res.data != null) {
      setState(() {
        _applyServerConfig(res.data!, resetDrafts: true);
        _feedbackMessage = 'Đã lưu cấu hình opencode.';
        _feedbackIsError = false;
      });
      try {
        await _reconcileFromServer(applyDrafts: true, preserveFeedback: true);
      } finally {
        if (mounted) {
          setState(() => _saving = false);
        }
      }
    } else {
      final errMsg = res.error.isNotEmpty
          ? res.error
          : 'Không lưu được cấu hình opencode.';
      setState(() {
        _feedbackMessage = errMsg;
        _feedbackIsError = true;
      });
      try {
        // Đối soát trạng thái thật từ máy chủ nhưng giữ bản nháp để người dùng sửa tiếp và giữ lỗi hiển thị.
        await _reconcileFromServer(applyDrafts: false, preserveFeedback: true);
      } finally {
        if (mounted) {
          setState(() => _saving = false);
        }
      }
    }
  }

  void _onRawChanged(String text) {
    setState(() {
      _rawDirty = true;
      _feedbackMessage = null;
    });
    _scheduleRawValidation(text);
  }

  /// Debounce một lần khi người dùng gõ JSON thô (tuyệt đối không dùng Timer.periodic polling).
  void _scheduleRawValidation(String text) {
    _validateDebounceTimer?.cancel();
    if (text.trim().isEmpty) {
      setState(() {
        _validatingRaw = false;
        _rawValidation = const OpencodeValidationResult(
          ok: false,
          errors: ['Nội dung JSON không được để trống.'],
        );
        _rawValidationError = null;
      });
      return;
    }

    setState(() {
      _validatingRaw = true;
      _rawValidationError = null;
    });

    final seq = ++_validateSeq;
    _validateDebounceTimer = Timer(widget.validateDebounce, () async {
      final res = await _repo.validateConfig(widget.serverAddress, raw: text);
      if (!mounted || seq != _validateSeq) return;
      setState(() {
        _validatingRaw = false;
        if (res.ok && res.data != null) {
          _rawValidation = res.data;
          _rawValidationError = null;
        } else {
          _rawValidation = null;
          _rawValidationError = res.error.isNotEmpty
              ? res.error
              : 'Không kiểm tra hợp lệ được JSON.';
        }
      });
    });
  }

  Future<void> _saveRaw() async {
    if (_saving) return;
    _validateDebounceTimer?.cancel();

    final rawText = _rawCtrl.text;
    setState(() {
      _saving = true;
      _validatingRaw = false;
      _feedbackMessage = null;
      _feedbackIsError = false;
    });

    OpencodeResult<OpencodeConfigData> res;
    try {
      res = await _repo.saveRawConfig(widget.serverAddress, rawText);
    } catch (e) {
      res = OpencodeResult.failure('Không lưu được cấu hình JSON thô: $e');
    }

    if (!mounted) return;

    if (res.ok && res.data != null) {
      setState(() {
        _applyServerConfig(res.data!, resetDrafts: true);
        _feedbackMessage = 'Đã lưu cấu hình opencode.';
        _feedbackIsError = false;
      });
      try {
        await _reconcileFromServer(applyDrafts: true, preserveFeedback: true);
      } finally {
        if (mounted) {
          setState(() => _saving = false);
        }
      }
    } else {
      final errMsg = res.error.isNotEmpty
          ? res.error
          : 'Không lưu được cấu hình JSON thô.';
      setState(() {
        _feedbackMessage = errMsg;
        _feedbackIsError = true;
      });
      try {
        await _reconcileFromServer(applyDrafts: false, preserveFeedback: true);
      } finally {
        if (mounted) {
          setState(() => _saving = false);
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final reduceMotion = reduceMotionOf(context);
    final animDuration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 200);

    final Widget body;
    if (_loading) {
      body = _buildLoadingView(context);
    } else if (_loadError != null) {
      body = _buildErrorView(context, _loadError!);
    } else {
      body = _buildLoadedContent(context, animDuration);
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final isNarrow = constraints.maxWidth < 600;
        final horizontalPadding = isNarrow ? 14.0 : 24.0;

        return Align(
          alignment: Alignment.topCenter,
          child: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(
              horizontalPadding,
              16,
              horizontalPadding,
              28,
            ),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 820),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'opencode',
                              style: textTheme.titleLarge?.copyWith(
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              'Cấu hình nhà cung cấp, model mặc định và tệp opencode.json trên máy chủ.',
                              style: textTheme.bodySmall?.copyWith(
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 12),
                      FilledButton.tonalIcon(
                        key: const Key('opencode-refresh-button'),
                        onPressed: (_loading || _refreshing || _saving)
                            ? null
                            : () => _loadAll(initial: false),
                        icon: _refreshing
                            ? const ThrottledSpinner(size: 15, strokeWidth: 2)
                            : const Icon(Icons.refresh_rounded, size: 18),
                        label: Text(_refreshing ? 'Đang tải…' : 'Làm mới'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  _MotionAwareSize(
                    reduceMotion: reduceMotion,
                    duration: animDuration,
                    child: AnimatedSwitcher(
                      duration: animDuration,
                      switchInCurve: Curves.easeOutCubic,
                      switchOutCurve: Curves.easeInCubic,
                      child: body,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildLoadingView(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    return Container(
      key: const ValueKey('opencode-loading'),
      padding: const EdgeInsets.symmetric(vertical: 40, horizontal: 16),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: scheme.outlineVariant.withAlpha(140)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const ThrottledSpinner(size: 28, strokeWidth: 3),
          const SizedBox(height: 12),
          Text(
            'Đang tải cấu hình opencode…',
            style: textTheme.bodyMedium?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildErrorView(BuildContext context, String message) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    return Container(
      key: const ValueKey('opencode-load-error'),
      padding: const EdgeInsets.all(24),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: scheme.error.withAlpha(120)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.cloud_off_rounded, size: 42, color: scheme.error),
          const SizedBox(height: 12),
          Text(
            message,
            textAlign: TextAlign.center,
            style: textTheme.bodyMedium?.copyWith(color: scheme.error),
          ),
          const SizedBox(height: 16),
          FilledButton.tonalIcon(
            key: const Key('opencode-retry-button'),
            onPressed: () => _loadAll(initial: true),
            icon: const Icon(Icons.refresh_rounded, size: 18),
            label: const Text('Thử lại'),
          ),
        ],
      ),
    );
  }

  Widget _buildLoadedContent(BuildContext context, Duration animDuration) {
    final status =
        _status ??
        OpencodeStatus(
          installed: false,
          configPath: _config.path,
          configExists: _config.exists,
        );

    final reduceMotion = reduceMotionOf(context);
    return Column(
      key: const ValueKey('opencode-loaded-content'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _OpencodeStatusCard(status: status, fallbackConfigPath: _config.path),
        _MotionAwareSize(
          reduceMotion: reduceMotion,
          duration: animDuration,
          child: _externalUpdatePending
              ? Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: _buildExternalUpdateBanner(context),
                )
              : const SizedBox.shrink(),
        ),
        const SizedBox(height: 16),
        _buildTabBar(context),
        const SizedBox(height: 14),
        _MotionAwareSize(
          reduceMotion: reduceMotion,
          duration: animDuration,
          child: AnimatedSwitcher(
            duration: animDuration,
            switchInCurve: Curves.easeOutCubic,
            switchOutCurve: Curves.easeInCubic,
            child: _activeTab == _OpencodeTab.form
                ? _buildFormTab(context, animDuration)
                : _buildRawTab(context, animDuration),
          ),
        ),
      ],
    );
  }

  Widget _buildExternalUpdateBanner(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    return Material(
      key: const Key('opencode-external-update-banner'),
      color: scheme.secondaryContainer,
      borderRadius: BorderRadius.circular(10),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Row(
          children: [
            Icon(
              Icons.sync_rounded,
              size: 18,
              color: scheme.onSecondaryContainer,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                'Cấu hình opencode trên máy chủ vừa thay đổi. Bấm Tải lại để cập nhật bản mới nhất.',
                style: textTheme.bodySmall?.copyWith(
                  color: scheme.onSecondaryContainer,
                ),
              ),
            ),
            const SizedBox(width: 8),
            TextButton(
              key: const Key('opencode-reload-external'),
              onPressed: _saving
                  ? null
                  : () => _reconcileFromServer(applyDrafts: true),
              child: const Text('Tải lại'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTabBar(BuildContext context) {
    final scheme = context.scheme;
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: scheme.outlineVariant.withAlpha(140)),
      ),
      child: Row(
        children: [
          Expanded(
            child: _TabPillButton(
              key: const Key('opencode-tab-form'),
              label: 'Biểu mẫu',
              icon: Icons.tune_rounded,
              selected: _activeTab == _OpencodeTab.form,
              onTap: _saving
                  ? null
                  : () => setState(() => _activeTab = _OpencodeTab.form),
            ),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: _TabPillButton(
              key: const Key('opencode-tab-raw'),
              label: 'JSON thô',
              icon: Icons.data_object_rounded,
              selected: _activeTab == _OpencodeTab.rawJson,
              onTap: _saving
                  ? null
                  : () => setState(() => _activeTab = _OpencodeTab.rawJson),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFormTab(BuildContext context, Duration animDuration) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final availableModels = mergeAvailableOpencodeModels(
      serverModels: _serverModels,
      draftProviders: _draftProviders,
    );

    return Column(
      key: const ValueKey('opencode-form-view'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!_config.exists) ...[
          _InfoBanner(
            key: const Key('opencode-empty-config-banner'),
            icon: Icons.info_outline_rounded,
            message: 'Chưa có tệp cấu hình trên máy chủ. Hãy thêm provider hoặc chọn model rồi bấm Lưu để tạo tệp mới.',
          ),
          const SizedBox(height: 12),
        ],
        _SectionCard(
          title: 'Model mặc định',
          subtitle: 'Chọn model chính và model nhỏ (small_model) dùng cho tác vụ phụ của opencode.',
          child: LayoutBuilder(
            builder: (context, constraints) {
              final wide = constraints.maxWidth >= 520;
              final primaryDropdown = _buildModelDropdown(
                key: ValueKey(
                  'opencode-default-model-$_formSyncVersion-$_draftModel',
                ),
                fieldKey: const Key('opencode-default-model-dropdown'),
                label: 'Model mặc định',
                selectedValue: _draftModel,
                models: availableModels,
                onChanged: _saving
                    ? null
                    : (val) => setState(() {
                        _draftModel = val ?? '';
                        _formDirty = true;
                        _feedbackMessage = null;
                      }),
              );
              final smallDropdown = _buildModelDropdown(
                key: ValueKey(
                  'opencode-small-model-$_formSyncVersion-$_draftSmallModel',
                ),
                fieldKey: const Key('opencode-small-model-dropdown'),
                label: 'Small model',
                selectedValue: _draftSmallModel,
                models: availableModels,
                onChanged: _saving
                    ? null
                    : (val) => setState(() {
                        _draftSmallModel = val ?? '';
                        _formDirty = true;
                        _feedbackMessage = null;
                      }),
              );
              if (wide) {
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: primaryDropdown),
                    const SizedBox(width: 12),
                    Expanded(child: smallDropdown),
                  ],
                );
              }
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  primaryDropdown,
                  const SizedBox(height: 12),
                  smallDropdown,
                ],
              );
            },
          ),
        ),
        const SizedBox(height: 14),
        _SectionCard(
          title: 'Nhà cung cấp (${_draftProviders.length})',
          subtitle:
              'Khai báo các provider tùy chỉnh (mặc định $kDefaultOpencodeNpm), endpoint và danh sách model.',
          trailing: FilledButton.tonalIcon(
            key: const Key('opencode-add-provider-button'),
            onPressed: _saving ? null : _addProvider,
            icon: const Icon(Icons.add_rounded, size: 18),
            label: const Text('Thêm provider'),
          ),
          child: _draftProviders.isEmpty
              ? Container(
                  key: const Key('opencode-empty-providers'),
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainer,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: scheme.outlineVariant.withAlpha(120),
                    ),
                  ),
                  child: Column(
                    children: [
                      Icon(
                        Icons.hub_outlined,
                        size: 28,
                        color: scheme.onSurfaceVariant,
                      ),
                      const SizedBox(height: 8),
                      Text(
                        'Chưa có provider nào trong cấu hình.',
                        style: textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'Bấm "Thêm provider" để khai báo nhà cung cấp tương thích OpenAI hoặc tùy chỉnh.',
                        textAlign: TextAlign.center,
                        style: textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var i = 0; i < _draftProviders.length; i++) ...[
                      if (i > 0) const SizedBox(height: 10),
                      _ProviderTile(
                        key: ValueKey(
                          'opencode-provider-tile-${_draftProviders[i].id}-$i',
                        ),
                        index: i,
                        provider: _draftProviders[i],
                        busy: _saving,
                        onEdit: () => _editProvider(i),
                        onDelete: () => _deleteProvider(i),
                      ),
                    ],
                  ],
                ),
        ),
        if (_config.warnings.isNotEmpty) ...[
          const SizedBox(height: 12),
          _WarningsCard(warnings: _config.warnings),
        ],
        _MotionAwareSize(
          reduceMotion: reduceMotionOf(context),
          duration: animDuration,
          child: _feedbackMessage != null
              ? Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: _FeedbackBanner(
                    key: ValueKey(
                      'opencode-feedback-$_feedbackIsError-$_feedbackMessage',
                    ),
                    message: _feedbackMessage!,
                    isError: _feedbackIsError,
                  ),
                )
              : const SizedBox.shrink(),
        ),
        const SizedBox(height: 16),
        _buildActionFooter(
          context,
          dirty: _formDirty,
          saveButtonKey: const Key('opencode-save-form-button'),
          onSave: _saveForm,
        ),
      ],
    );
  }

  Widget _buildModelDropdown({
    required Key key,
    required Key fieldKey,
    required String label,
    required String selectedValue,
    required List<OpencodeModelEntry> models,
    required ValueChanged<String?>? onChanged,
  }) {
    final ids = {for (final m in models) m.id};
    final hasCustomSelected =
        selectedValue.isNotEmpty && !ids.contains(selectedValue);

    return KeyedSubtree(
      key: key,
      child: DropdownButtonFormField<String>(
        key: fieldKey,
        initialValue: selectedValue,
        isExpanded: true,
        decoration: InputDecoration(
          labelText: label,
          helperText: models.isEmpty
              ? 'Chưa có model từ máy chủ; có thể thêm provider ở bên dưới.'
              : null,
        ),
        items: [
          const DropdownMenuItem<String>(
            value: '',
            child: Text(
              'Không chọn (dùng mặc định)',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (hasCustomSelected)
            DropdownMenuItem<String>(
              value: selectedValue,
              child: Text(
                '$selectedValue (tùy chỉnh)',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          for (final entry in models)
            DropdownMenuItem<String>(
              value: entry.id,
              child: Text(
                entry.displayLabel,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
        ],
        onChanged: onChanged,
      ),
    );
  }

  Widget _buildRawTab(BuildContext context, Duration animDuration) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;

    return Column(
      key: const ValueKey('opencode-raw-view'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SectionCard(
          title: 'Nội dung JSON thô',
          subtitle: 'Chỉnh sửa trực tiếp nội dung tệp opencode.json. Hệ thống tự kiểm tra hợp lệ sau khi bạn ngừng gõ.',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                key: const Key('opencode-raw-json-field'),
                controller: _rawCtrl,
                enabled: !_saving,
                minLines: 12,
                maxLines: 22,
                keyboardType: TextInputType.multiline,
                style: textTheme.bodySmall?.copyWith(
                  fontFamily: 'monospace',
                  height: 1.45,
                ),
                decoration: const InputDecoration(
                  hintText: '{\n  "model": "...",\n  "provider": {}\n}',
                  alignLabelWithHint: true,
                ),
                onChanged: _onRawChanged,
              ),
              const SizedBox(height: 10),
              _MotionAwareSize(
                reduceMotion: reduceMotionOf(context),
                duration: animDuration,
                child: AnimatedSwitcher(
                  duration: animDuration,
                  child: _buildRawValidationStatus(context),
                ),
              ),
            ],
          ),
        ),
        _MotionAwareSize(
          reduceMotion: reduceMotionOf(context),
          duration: animDuration,
          child: _feedbackMessage != null
              ? Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: _FeedbackBanner(
                    key: ValueKey(
                      'opencode-raw-feedback-$_feedbackIsError-$_feedbackMessage',
                    ),
                    message: _feedbackMessage!,
                    isError: _feedbackIsError,
                  ),
                )
              : const SizedBox.shrink(),
        ),
        const SizedBox(height: 16),
        _buildActionFooter(
          context,
          dirty: _rawDirty,
          saveButtonKey: const Key('opencode-save-raw-button'),
          onSave: _saveRaw,
        ),
        if (_config.warnings.isNotEmpty) ...[
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerLow,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Text(
              'Cảnh báo hiện tại: ${_config.warnings.join('; ')}',
              style: textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildRawValidationStatus(BuildContext context) {
    final scheme = context.scheme;
    final statusColors = context.status;
    final textTheme = Theme.of(context).textTheme;

    if (_validatingRaw) {
      return Container(
        key: const ValueKey('opencode-raw-validating'),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: scheme.surfaceContainer,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          children: [
            const ThrottledSpinner(size: 14, strokeWidth: 2),
            const SizedBox(width: 8),
            Text(
              'Đang kiểm tra hợp lệ…',
              style: textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      );
    }

    if (_rawValidationError != null) {
      return Container(
        key: const ValueKey('opencode-raw-validate-error'),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: scheme.errorContainer,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          children: [
            Icon(
              Icons.error_outline_rounded,
              size: 18,
              color: scheme.onErrorContainer,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                _rawValidationError!,
                style: textTheme.bodySmall?.copyWith(
                  color: scheme.onErrorContainer,
                ),
              ),
            ),
          ],
        ),
      );
    }

    final result = _rawValidation;
    if (result == null) {
      return Align(
        key: const ValueKey('opencode-raw-validate-idle'),
        alignment: Alignment.centerLeft,
        child: Text(
          'Chưa kiểm tra thay đổi mới. Chỉnh sửa nội dung để kiểm tra hợp lệ trực tiếp.',
          style: textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
        ),
      );
    }

    if (result.ok) {
      return Container(
        key: const ValueKey('opencode-raw-valid'),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: scheme.surfaceContainer,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: statusColors.success.withAlpha(140)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  Icons.check_circle_outline_rounded,
                  size: 18,
                  color: statusColors.success,
                ),
                const SizedBox(width: 8),
                Text(
                  'JSON hợp lệ',
                  style: textTheme.bodySmall?.copyWith(
                    color: statusColors.success,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            ),
            if (result.warnings.isNotEmpty) ...[
              const SizedBox(height: 6),
              for (final w in result.warnings)
                Text(
                  '• $w',
                  style: textTheme.bodySmall?.copyWith(
                    color: statusColors.warning,
                  ),
                ),
            ],
          ],
        ),
      );
    }

    return Container(
      key: const ValueKey('opencode-raw-invalid'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: scheme.errorContainer,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.error_outline_rounded,
                size: 18,
                color: scheme.onErrorContainer,
              ),
              const SizedBox(width: 8),
              Text(
                'JSON không hợp lệ',
                style: textTheme.bodySmall?.copyWith(
                  color: scheme.onErrorContainer,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
          if (result.errors.isNotEmpty) ...[
            const SizedBox(height: 6),
            for (final err in result.errors)
              Text(
                '• $err',
                style: textTheme.bodySmall?.copyWith(
                  color: scheme.onErrorContainer,
                ),
              ),
          ],
          if (result.warnings.isNotEmpty) ...[
            const SizedBox(height: 6),
            for (final w in result.warnings)
              Text(
                'Cảnh báo: $w',
                style: textTheme.bodySmall?.copyWith(
                  color: scheme.onErrorContainer,
                ),
              ),
          ],
        ],
      ),
    );
  }

  Widget _buildActionFooter(
    BuildContext context, {
    required bool dirty,
    required Key saveButtonKey,
    required VoidCallback onSave,
  }) {
    final scheme = context.scheme;
    final statusColors = context.status;
    final textTheme = Theme.of(context).textTheme;

    return Wrap(
      spacing: 10,
      runSpacing: 10,
      alignment: WrapAlignment.spaceBetween,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              dirty ? Icons.edit_note_rounded : Icons.check_rounded,
              size: 16,
              color: dirty ? statusColors.warning : scheme.onSurfaceVariant,
            ),
            const SizedBox(width: 6),
            Text(
              dirty ? 'Có thay đổi chưa lưu' : 'Đã đồng bộ với máy chủ',
              style: textTheme.bodySmall?.copyWith(
                color: dirty ? statusColors.warning : scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            OutlinedButton(
              key: const Key('opencode-revert-button'),
              onPressed: (_saving || !dirty) ? null : _revertDrafts,
              child: const Text('Hoàn tác'),
            ),
            FilledButton.icon(
              key: saveButtonKey,
              onPressed: _saving ? null : onSave,
              icon: _saving
                  ? const ThrottledSpinner(size: 16, strokeWidth: 2)
                  : const Icon(Icons.save_rounded, size: 18),
              label: Text(_saving ? 'Đang lưu…' : 'Lưu'),
            ),
          ],
        ),
      ],
    );
  }
}

/// (a) Thẻ trạng thái opencode: đã cài / chưa cài, phiên bản, server đang chạy, đường dẫn file cấu hình.
class _OpencodeStatusCard extends StatelessWidget {
  const _OpencodeStatusCard({
    required this.status,
    required this.fallbackConfigPath,
  });

  final OpencodeStatus status;
  final String fallbackConfigPath;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final statusColors = context.status;
    final textTheme = Theme.of(context).textTheme;
    final accent = status.installed
        ? statusColors.success
        : statusColors.warning;
    final configPath = status.configPath.isNotEmpty
        ? status.configPath
        : fallbackConfigPath;

    return Container(
      key: const Key('opencode-status-card'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: scheme.outlineVariant.withAlpha(140)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(
              status.installed
                  ? Icons.check_circle_rounded
                  : Icons.warning_amber_rounded,
              color: accent,
              size: 22,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      status.installed
                          ? 'Đã cài đặt opencode'
                          : 'Không tìm thấy opencode',
                      style: textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: accent,
                      ),
                    ),
                    if (status.installed && status.version.isNotEmpty)
                      _BadgeChip(
                        label: status.version,
                        background: scheme.primaryContainer,
                        foreground: scheme.onPrimaryContainer,
                      ),
                    if (status.installed)
                      _BadgeChip(
                        label: status.serverRunning
                            ? 'Server đang chạy'
                            : 'Server chưa chạy',
                        background: status.serverRunning
                            ? statusColors.success.withAlpha(36)
                            : scheme.surfaceContainerHighest,
                        foreground: status.serverRunning
                            ? statusColors.success
                            : scheme.onSurfaceVariant,
                      ),
                  ],
                ),
                const SizedBox(height: 6),
                if (!status.installed)
                  Text(
                    'Không tìm thấy lệnh opencode trên máy chủ. Hãy cài đặt opencode để dùng các model của provider này; bạn vẫn có thể chỉnh sẵn tệp cấu hình bên dưới.',
                    style: textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  )
                else if (status.binaryPath.isNotEmpty)
                  Text(
                    'Tệp thực thi: ${status.binaryPath}',
                    style: textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                if (configPath.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        'Tệp cấu hình: $configPath',
                        style: textTheme.bodySmall?.copyWith(
                          color: scheme.onSurface,
                          fontFamily: 'monospace',
                        ),
                      ),
                      _BadgeChip(
                        label: status.configExists
                            ? 'Đã có tệp'
                            : 'Chưa có tệp',
                        background: scheme.surfaceContainerHighest,
                        foreground: scheme.onSurfaceVariant,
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
}

class _ProviderTile extends StatelessWidget {
  const _ProviderTile({
    super.key,
    required this.index,
    required this.provider,
    required this.busy,
    required this.onEdit,
    required this.onDelete,
  });

  final int index;
  final OpencodeProviderDraft provider;
  final bool busy;
  final VoidCallback onEdit;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final statusColors = context.status;
    final textTheme = Theme.of(context).textTheme;
    final title = provider.name.trim().isNotEmpty
        ? provider.name.trim()
        : provider.id;

    final String apiKeyLabel;
    final Color apiKeyColor;
    if (provider.hasPendingNewApiKey) {
      apiKeyLabel = 'API key: Đã nhập khóa mới (chưa lưu)';
      apiKeyColor = statusColors.warning;
    } else if (provider.hasApiKey) {
      final masked = provider.apiKeyMasked.isNotEmpty
          ? provider.apiKeyMasked
          : '••••••••';
      apiKeyLabel = 'API key: $masked';
      apiKeyColor = statusColors.success;
    } else {
      apiKeyLabel = 'API key: Chưa cấu hình';
      apiKeyColor = scheme.onSurfaceVariant;
    }

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.surfaceContainer,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: scheme.outlineVariant.withAlpha(140)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      title,
                      style: textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    _BadgeChip(
                      label: provider.id,
                      background: scheme.surfaceContainerHighest,
                      foreground: scheme.onSurfaceVariant,
                      monospace: true,
                    ),
                    _BadgeChip(
                      label: provider.npm,
                      background: scheme.secondaryContainer.withAlpha(150),
                      foreground: scheme.onSecondaryContainer,
                    ),
                  ],
                ),
              ),
              IconButton(
                key: Key('opencode-provider-edit-$index'),
                tooltip: 'Sửa provider',
                visualDensity: VisualDensity.compact,
                onPressed: busy ? null : onEdit,
                icon: const Icon(Icons.edit_outlined, size: 18),
              ),
              IconButton(
                key: Key('opencode-provider-delete-$index'),
                tooltip: 'Xóa provider',
                visualDensity: VisualDensity.compact,
                onPressed: busy ? null : onDelete,
                icon: Icon(
                  Icons.delete_outline_rounded,
                  size: 18,
                  color: scheme.error,
                ),
              ),
            ],
          ),
          if (provider.baseUrl.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              'Base URL: ${provider.baseUrl}',
              style: textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
          const SizedBox(height: 4),
          Text(
            apiKeyLabel,
            style: textTheme.bodySmall?.copyWith(color: apiKeyColor),
          ),
          const SizedBox(height: 8),
          if (provider.models.isEmpty)
            Text(
              'Chưa khai báo model nào cho provider này.',
              style: textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            )
          else
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final m in provider.models)
                  _BadgeChip(
                    label: _formatModelSummary(m),
                    background: scheme.surfaceContainerHigh,
                    foreground: scheme.onSurface,
                  ),
              ],
            ),
        ],
      ),
    );
  }

  static String _formatModelSummary(OpencodeProviderModel m) {
    final label = m.name.trim().isNotEmpty && m.name.trim() != m.id
        ? '${m.name.trim()} (${m.id})'
        : m.id;
    final limits = <String>[
      if (m.contextLimit != null) 'ctx ${_formatCompactInt(m.contextLimit!)}',
      if (m.outputLimit != null) 'out ${_formatCompactInt(m.outputLimit!)}',
    ];
    if (limits.isEmpty) return label;
    return '$label · ${limits.join(' / ')}';
  }

  static String _formatCompactInt(int n) {
    if (n >= 1000 && n % 1000 == 0) return '${n ~/ 1000}k';
    return '$n';
  }
}

class _SectionCard extends StatelessWidget {
  const _SectionCard({
    required this.title,
    required this.subtitle,
    required this.child,
    this.trailing,
  });

  final String title;
  final String subtitle;
  final Widget child;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: scheme.outlineVariant.withAlpha(140)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 10,
            runSpacing: 8,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
              ?trailing,
            ],
          ),
          const SizedBox(height: 12),
          child,
        ],
      ),
    );
  }
}

class _TabPillButton extends StatelessWidget {
  const _TabPillButton({
    super.key,
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;

    return Material(
      color: selected ? scheme.primaryContainer : scheme.surfaceContainerLow,
      borderRadius: BorderRadius.circular(9),
      child: InkWell(
        borderRadius: BorderRadius.circular(9),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                icon,
                size: 16,
                color: selected
                    ? scheme.onPrimaryContainer
                    : scheme.onSurfaceVariant,
              ),
              const SizedBox(width: 6),
              Text(
                label,
                style: textTheme.labelLarge?.copyWith(
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  color: selected
                      ? scheme.onPrimaryContainer
                      : scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _BadgeChip extends StatelessWidget {
  const _BadgeChip({
    required this.label,
    required this.background,
    required this.foreground,
    this.monospace = false,
  });

  final String label;
  final Color background;
  final Color foreground;
  final bool monospace;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        label,
        style: textTheme.labelSmall?.copyWith(
          color: foreground,
          fontWeight: FontWeight.w600,
          fontFamily: monospace ? 'monospace' : null,
        ),
      ),
    );
  }
}

class _InfoBanner extends StatelessWidget {
  const _InfoBanner({super.key, required this.icon, required this.message});

  final IconData icon;
  final String message;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    return Material(
      color: scheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(10),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Row(
          children: [
            Icon(icon, size: 18, color: scheme.primary),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                message,
                style: textTheme.bodySmall?.copyWith(color: scheme.onSurface),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _WarningsCard extends StatelessWidget {
  const _WarningsCard({required this.warnings});

  final List<String> warnings;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final statusColors = context.status;
    final textTheme = Theme.of(context).textTheme;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: statusColors.warning.withAlpha(140)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.warning_amber_rounded,
                size: 18,
                color: statusColors.warning,
              ),
              const SizedBox(width: 6),
              Text(
                'Cảnh báo cấu hình',
                style: textTheme.labelLarge?.copyWith(
                  color: statusColors.warning,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          for (final w in warnings)
            Text(
              '• $w',
              style: textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
        ],
      ),
    );
  }
}

class _MotionAwareSize extends StatelessWidget {
  const _MotionAwareSize({
    required this.reduceMotion,
    required this.duration,
    required this.child,
  });

  final bool reduceMotion;
  final Duration duration;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (reduceMotion) return child;
    return AnimatedSize(
      duration: duration,
      curve: Curves.easeOutCubic,
      alignment: Alignment.topCenter,
      child: child,
    );
  }
}

class _FeedbackBanner extends StatelessWidget {
  const _FeedbackBanner({
    super.key,
    required this.message,
    required this.isError,
  });

  final String message;
  final bool isError;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final statusColors = context.status;
    final textTheme = Theme.of(context).textTheme;

    final bg = isError
        ? scheme.errorContainer
        : statusColors.success.withAlpha(32);
    final fg = isError ? scheme.onErrorContainer : statusColors.success;

    return Material(
      color: bg,
      borderRadius: BorderRadius.circular(10),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Row(
          children: [
            Icon(
              isError
                  ? Icons.error_outline_rounded
                  : Icons.check_circle_outline_rounded,
              size: 18,
              color: fg,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                message,
                style: textTheme.bodySmall?.copyWith(
                  color: fg,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

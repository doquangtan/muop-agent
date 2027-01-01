import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/opencode_config/domain/opencode_config_entities.dart';

/// Hộp thoại thêm hoặc sửa một provider trong biểu mẫu cấu hình `opencode.json`.
///
/// API key luôn mặc định ẩn; nếu provider đã có khóa trên máy chủ thì ô nhập để trống
/// (giữ nguyên khóa hiện tại) để giá trị che không bao giờ bị gửi lại thành khóa mới.
Future<OpencodeProviderDraft?> showOpencodeProviderDialog(
  BuildContext context, {
  OpencodeProviderDraft? initial,
  required Set<String> existingIds,
}) {
  return showDialog<OpencodeProviderDraft>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) =>
        _OpencodeProviderDialog(initial: initial, existingIds: existingIds),
  );
}

class _ModelRowControllers {
  _ModelRowControllers({
    String id = '',
    String name = '',
    int? contextLimit,
    int? outputLimit,
  }) : idCtrl = TextEditingController(text: id),
       nameCtrl = TextEditingController(text: name),
       contextCtrl = TextEditingController(
         text: contextLimit != null ? '$contextLimit' : '',
       ),
       outputCtrl = TextEditingController(
         text: outputLimit != null ? '$outputLimit' : '',
       );

  final TextEditingController idCtrl;
  final TextEditingController nameCtrl;
  final TextEditingController contextCtrl;
  final TextEditingController outputCtrl;

  void dispose() {
    idCtrl.dispose();
    nameCtrl.dispose();
    contextCtrl.dispose();
    outputCtrl.dispose();
  }
}

class _OpencodeProviderDialog extends StatefulWidget {
  const _OpencodeProviderDialog({
    required this.initial,
    required this.existingIds,
  });

  final OpencodeProviderDraft? initial;
  final Set<String> existingIds;

  @override
  State<_OpencodeProviderDialog> createState() =>
      _OpencodeProviderDialogState();
}

class _OpencodeProviderDialogState extends State<_OpencodeProviderDialog> {
  late final TextEditingController _idCtrl;
  late final TextEditingController _nameCtrl;
  late final TextEditingController _npmCtrl;
  late final TextEditingController _baseUrlCtrl;
  late final TextEditingController _apiKeyCtrl;
  late final List<_ModelRowControllers> _modelRows;

  bool _showApiKey = false;
  String? _error;

  bool get _isEditing => widget.initial != null;
  bool get _hasSavedApiKey => widget.initial?.hasApiKey == true;
  String get _savedMaskedKey => widget.initial?.apiKeyMasked ?? '';

  @override
  void initState() {
    super.initState();
    final init = widget.initial;
    _idCtrl = TextEditingController(text: init?.id ?? '');
    _nameCtrl = TextEditingController(text: init?.name ?? '');
    _npmCtrl = TextEditingController(
      text: (init != null && init.npm.isNotEmpty)
          ? init.npm
          : kDefaultOpencodeNpm,
    );
    _baseUrlCtrl = TextEditingController(text: init?.baseUrl ?? '');
    // Chỉ nạp newApiKey nếu người dùng đã nhập khóa mới trong phiên nháp;
    // KHÔNG BAO GIỜ nạp apiKeyMasked vào ô nhập.
    _apiKeyCtrl = TextEditingController(text: init?.newApiKey ?? '');
    _apiKeyCtrl.addListener(_onApiKeyChanged);

    _modelRows = [
      if (init != null)
        for (final m in init.models)
          _ModelRowControllers(
            id: m.id,
            name: m.name,
            contextLimit: m.contextLimit,
            outputLimit: m.outputLimit,
          ),
    ];
  }

  @override
  void dispose() {
    _apiKeyCtrl.removeListener(_onApiKeyChanged);
    _idCtrl.dispose();
    _nameCtrl.dispose();
    _npmCtrl.dispose();
    _baseUrlCtrl.dispose();
    _apiKeyCtrl.dispose();
    for (final row in _modelRows) {
      row.dispose();
    }
    super.dispose();
  }

  void _onApiKeyChanged() {
    if (mounted) setState(() {});
  }

  void _keepExistingApiKey() {
    _apiKeyCtrl.clear();
    setState(() {
      _showApiKey = false;
      _error = null;
    });
  }

  void _addModelRow() {
    setState(() {
      _modelRows.add(_ModelRowControllers());
      _error = null;
    });
  }

  void _removeModelRow(int index) {
    final removed = _modelRows.removeAt(index);
    removed.dispose();
    setState(() => _error = null);
  }

  void _submit() {
    final id = _idCtrl.text.trim();
    if (id.isEmpty) {
      setState(() => _error = 'Vui lòng nhập ID cho provider.');
      return;
    }
    if (RegExp(r'\s').hasMatch(id)) {
      setState(() => _error = 'ID provider không được chứa khoảng trắng.');
      return;
    }
    final initialId = widget.initial?.id.trim();
    if (id != initialId && widget.existingIds.contains(id)) {
      setState(() => _error = 'ID provider "$id" đã tồn tại.');
      return;
    }

    final npm = _npmCtrl.text.trim().isEmpty
        ? kDefaultOpencodeNpm
        : _npmCtrl.text.trim();
    final baseUrl = _baseUrlCtrl.text.trim();
    if (baseUrl.isNotEmpty) {
      final parsed = Uri.tryParse(baseUrl);
      if (parsed == null ||
          (!parsed.isScheme('http') && !parsed.isScheme('https')) ||
          parsed.host.isEmpty) {
        setState(
          () => _error = 'Base URL phải bắt đầu bằng http:// hoặc https://.',
        );
        return;
      }
    }

    final models = <OpencodeProviderModel>[];
    final seenModelIds = <String>{};
    for (var i = 0; i < _modelRows.length; i++) {
      final row = _modelRows[i];
      final mId = row.idCtrl.text.trim();
      final mName = row.nameCtrl.text.trim();
      final ctxRaw = row.contextCtrl.text.trim();
      final outRaw = row.outputCtrl.text.trim();

      if (mId.isEmpty) {
        setState(
          () =>
              _error = 'Model #${i + 1} chưa có ID. Hãy nhập ID hoặc xóa dòng.',
        );
        return;
      }
      if (!seenModelIds.add(mId)) {
        setState(() => _error = 'ID model "$mId" bị trùng trong provider này.');
        return;
      }

      int? ctxLimit;
      if (ctxRaw.isNotEmpty) {
        ctxLimit = int.tryParse(ctxRaw);
        if (ctxLimit == null || ctxLimit <= 0) {
          setState(
            () => _error =
                'Giới hạn context của model "$mId" phải là số nguyên dương.',
          );
          return;
        }
      }

      int? outLimit;
      if (outRaw.isNotEmpty) {
        outLimit = int.tryParse(outRaw);
        if (outLimit == null || outLimit <= 0) {
          setState(
            () => _error =
                'Giới hạn output của model "$mId" phải là số nguyên dương.',
          );
          return;
        }
      }

      models.add(
        OpencodeProviderModel(
          id: mId,
          name: mName,
          contextLimit: ctxLimit,
          outputLimit: outLimit,
        ),
      );
    }

    final typedKey = _apiKeyCtrl.text.trim();
    // Bảo vệ kép: nếu người dùng lỡ dán đúng chuỗi đã che, coi như giữ nguyên khóa cũ.
    final effectiveNewKey =
        (_savedMaskedKey.isNotEmpty && typedKey == _savedMaskedKey.trim())
        ? ''
        : typedKey;

    final draft = OpencodeProviderDraft(
      id: id,
      originalId: widget.initial?.originalId ?? widget.initial?.id,
      name: _nameCtrl.text.trim(),
      npm: npm,
      baseUrl: baseUrl,
      hasApiKey: _hasSavedApiKey,
      apiKeyMasked: _savedMaskedKey,
      newApiKey: effectiveNewKey,
      models: List.unmodifiable(models),
    );
    Navigator.of(context).pop(draft);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final statusColors = context.status;
    final textTheme = Theme.of(context).textTheme;
    final reduceMotion = reduceMotionOf(context);
    final animDuration = const Duration(milliseconds: 180);
    final hasTypedKey = _apiKeyCtrl.text.trim().isNotEmpty;

    return AlertDialog(
      title: Text(_isEditing ? 'Sửa provider' : 'Thêm provider'),
      content: SizedBox(
        width: 560,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final wide = constraints.maxWidth >= 460;
            return SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  _twoColumnOrStack(
                    wide: wide,
                    first: TextField(
                      key: const Key('opencode-provider-id-field'),
                      controller: _idCtrl,
                      decoration: const InputDecoration(
                        labelText: 'ID provider *',
                        hintText: 'vd: openai-custom',
                      ),
                    ),
                    second: TextField(
                      key: const Key('opencode-provider-name-field'),
                      controller: _nameCtrl,
                      decoration: const InputDecoration(
                        labelText: 'Tên hiển thị',
                        hintText: 'vd: OpenAI tương thích',
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  _twoColumnOrStack(
                    wide: wide,
                    first: TextField(
                      key: const Key('opencode-provider-npm-field'),
                      controller: _npmCtrl,
                      decoration: const InputDecoration(
                        labelText: 'Gói NPM',
                        hintText: kDefaultOpencodeNpm,
                      ),
                    ),
                    second: TextField(
                      key: const Key('opencode-provider-baseurl-field'),
                      controller: _baseUrlCtrl,
                      keyboardType: TextInputType.url,
                      decoration: const InputDecoration(
                        labelText: 'Base URL',
                        hintText: 'https://api.example.com/v1',
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    key: const Key('opencode-provider-apikey-field'),
                    controller: _apiKeyCtrl,
                    obscureText: !_showApiKey,
                    enableSuggestions: false,
                    autocorrect: false,
                    decoration: InputDecoration(
                      labelText: 'API key',
                      hintText: _hasSavedApiKey
                          ? 'Đã lưu (${_savedMaskedKey.isNotEmpty ? _savedMaskedKey : '••••••••'}) — để trống để giữ nguyên'
                          : 'Nhập API key (tùy chọn)',
                      suffixIcon: IconButton(
                        key: const Key('opencode-provider-apikey-toggle'),
                        tooltip: _showApiKey ? 'Ẩn API key' : 'Hiện API key',
                        onPressed: () =>
                            setState(() => _showApiKey = !_showApiKey),
                        icon: Icon(
                          _showApiKey
                              ? Icons.visibility_off_rounded
                              : Icons.visibility_rounded,
                          size: 18,
                        ),
                      ),
                    ),
                  ),
                  if (_hasSavedApiKey) ...[
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Icon(
                          hasTypedKey
                              ? Icons.edit_rounded
                              : Icons.verified_user_outlined,
                          size: 15,
                          color: hasTypedKey
                              ? statusColors.warning
                              : statusColors.success,
                        ),
                        Text(
                          hasTypedKey
                              ? 'Sẽ thay API key hiện tại khi lưu.'
                              : 'Đang giữ nguyên API key đã lưu (${_savedMaskedKey.isNotEmpty ? _savedMaskedKey : '••••••••'}).',
                          style: textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                        if (hasTypedKey)
                          TextButton(
                            key: const Key('opencode-provider-apikey-keep'),
                            onPressed: _keepExistingApiKey,
                            style: TextButton.styleFrom(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 2,
                              ),
                              minimumSize: Size.zero,
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            ),
                            child: const Text('Giữ nguyên'),
                          ),
                      ],
                    ),
                  ],
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          'Danh sách model (${_modelRows.length})',
                          style: textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      FilledButton.tonalIcon(
                        key: const Key('opencode-provider-add-model'),
                        onPressed: _addModelRow,
                        icon: const Icon(Icons.add_rounded, size: 16),
                        label: const Text('Thêm model'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  if (_modelRows.isEmpty)
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: scheme.surfaceContainerLow,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: scheme.outlineVariant.withAlpha(140),
                        ),
                      ),
                      child: Text(
                        'Chưa có model nào. Bấm "Thêm model" để khai báo model cho provider này.',
                        style: textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    )
                  else
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (var i = 0; i < _modelRows.length; i++) ...[
                          if (i > 0) const SizedBox(height: 10),
                          _buildModelEditorCard(
                            context,
                            index: i,
                            row: _modelRows[i],
                            wide: wide,
                          ),
                        ],
                      ],
                    ),
                  if (reduceMotion)
                    _buildErrorBanner(context)
                  else
                    AnimatedSize(
                      duration: animDuration,
                      curve: Curves.easeOutCubic,
                      alignment: Alignment.topCenter,
                      child: _buildErrorBanner(context),
                    ),
                ],
              ),
            );
          },
        ),
      ),
      actions: [
        TextButton(
          key: const Key('opencode-provider-cancel-dialog'),
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Hủy'),
        ),
        FilledButton(
          key: const Key('opencode-provider-save-dialog'),
          onPressed: _submit,
          child: const Text('Xong'),
        ),
      ],
    );
  }

  Widget _buildErrorBanner(BuildContext context) {
    if (_error == null) return const SizedBox.shrink();
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Material(
        color: scheme.errorContainer,
        borderRadius: BorderRadius.circular(8),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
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
                  _error!,
                  style: textTheme.bodySmall?.copyWith(
                    color: scheme.onErrorContainer,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildModelEditorCard(
    BuildContext context, {
    required int index,
    required _ModelRowControllers row,
    required bool wide,
  }) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;

    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: scheme.outlineVariant.withAlpha(140)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'Model #${index + 1}',
                  style: textTheme.labelMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              IconButton(
                key: Key('opencode-model-delete-$index'),
                tooltip: 'Xóa model',
                visualDensity: VisualDensity.compact,
                onPressed: () => _removeModelRow(index),
                icon: Icon(
                  Icons.delete_outline_rounded,
                  size: 18,
                  color: scheme.error,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          _twoColumnOrStack(
            wide: wide,
            first: TextField(
              key: Key('opencode-model-id-$index'),
              controller: row.idCtrl,
              decoration: const InputDecoration(
                labelText: 'ID model *',
                hintText: 'vd: gpt-4o',
              ),
            ),
            second: TextField(
              key: Key('opencode-model-name-$index'),
              controller: row.nameCtrl,
              decoration: const InputDecoration(
                labelText: 'Tên model',
                hintText: 'vd: GPT-4o',
              ),
            ),
          ),
          const SizedBox(height: 8),
          _twoColumnOrStack(
            wide: wide,
            first: TextField(
              key: Key('opencode-model-context-$index'),
              controller: row.contextCtrl,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: 'Giới hạn context',
                hintText: 'vd: 128000',
              ),
            ),
            second: TextField(
              key: Key('opencode-model-output-$index'),
              controller: row.outputCtrl,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: 'Giới hạn output',
                hintText: 'vd: 16384',
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _twoColumnOrStack({
    required bool wide,
    required Widget first,
    required Widget second,
  }) {
    if (!wide) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [first, const SizedBox(height: 10), second],
      );
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(child: first),
        const SizedBox(width: 10),
        Expanded(child: second),
      ],
    );
  }
}

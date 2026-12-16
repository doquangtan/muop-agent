import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/config/server_config.dart';
import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/state/server_address_provider.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/glass_scaffold.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/api_docs/data/openapi_repository.dart';
import 'package:muop_agent/features/api_docs/domain/openapi_exporter.dart';
import 'package:muop_agent/features/api_docs/domain/openapi_models.dart';

/// Màn hình tài liệu & thử nghiệm API theo chuẩn OpenAPI 3.0.3 / Swagger,
/// tối ưu cho việc sao chép JSON, YAML, cURL hoặc Prompt đưa cho AI Model sử dụng.
class ApiDocsScreen extends ConsumerWidget {
  const ApiDocsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final serverAddress = ref.watch(serverAddressProvider);
    return ApiDocsScreenView(
      key: ValueKey(serverAddress),
      serverAddress: serverAddress,
      repository: AppDependencies.apiDocs,
    );
  }
}

class ApiDocsScreenView extends StatefulWidget {
  const ApiDocsScreenView({
    super.key,
    required this.serverAddress,
    required this.repository,
  });

  final String serverAddress;
  final OpenApiRepository repository;

  @override
  State<ApiDocsScreenView> createState() => _ApiDocsScreenViewState();
}

enum _ApiDocsTab { endpoints, schemas, socketio, raw }

class _ApiDocsScreenViewState extends State<ApiDocsScreenView> {
  OpenApiDocument? _document;
  bool _loading = true;
  bool _isFallback = false;
  String _error = '';

  _ApiDocsTab _activeTab = _ApiDocsTab.endpoints;
  String _searchQuery = '';
  String _methodFilter = 'ALL';
  String _tagFilter = 'ALL';
  bool _rawYamlMode = true;

  final Set<String> _expandedOps = <String>{};
  final Set<String> _selectedOps = <String>{};
  final TextEditingController _searchController = TextEditingController();

  String get _baseUrl => normalizeBaseUrl(widget.serverAddress);

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = '';
    });
    final res = await widget.repository.fetchSpec(widget.serverAddress);
    if (!mounted) return;
    setState(() {
      _loading = false;
      if (res.ok) {
        _document = res.document;
        _isFallback = res.isFallback;
        _error = '';
      } else {
        _error = res.error;
      }
    });
  }

  Future<void> _copyText(String text, String label) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text('Đã sao chép $label (${text.length} ký tự)'),
        duration: const Duration(seconds: 2),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  List<OpenApiOperation> _filteredOperations(OpenApiDocument doc) {
    final q = _searchQuery.toLowerCase();
    return doc.operations.where((op) {
      if (_methodFilter != 'ALL' && op.method != _methodFilter) return false;
      if (_tagFilter != 'ALL' && op.tag != _tagFilter) return false;
      if (q.isEmpty) return true;
      return op.path.toLowerCase().contains(q) ||
          op.summary.toLowerCase().contains(q) ||
          op.description.toLowerCase().contains(q) ||
          op.operationId.toLowerCase().contains(q) ||
          op.tag.toLowerCase().contains(q);
    }).toList();
  }

  List<OpenApiOperation> _targetOpsForExport(OpenApiDocument doc) {
    if (_selectedOps.isNotEmpty) {
      return doc.operations
          .where((op) => _selectedOps.contains(op.key))
          .toList();
    }
    final filtered = _filteredOperations(doc);
    return filtered.isEmpty ? doc.operations : filtered;
  }

  void _copyForModel(OpenApiDocument doc) {
    final ops = _targetOpsForExport(doc);
    final prompt = OpenApiExporter.toModelPromptMarkdown(
      doc,
      ops,
      baseUrl: _baseUrl,
      includeSocketEvents: _selectedOps.isEmpty && _tagFilter == 'ALL',
    );
    _copyText(
      prompt,
      _selectedOps.isNotEmpty
          ? 'Prompt cho Model (${ops.length} API đã chọn)'
          : 'Prompt cho Model (${ops.length} API)',
    );
  }

  void _copyOpenApiJson(OpenApiDocument doc) {
    final ops = _targetOpsForExport(doc);
    final subset = OpenApiExporter.buildSubsetSpec(
      doc,
      selectedOps: ops,
      baseUrl: _baseUrl,
    );
    _copyText(
      OpenApiExporter.toPrettyJson(subset),
      _selectedOps.isNotEmpty
          ? 'OpenAPI JSON (${ops.length} API đã chọn)'
          : 'OpenAPI 3.0.3 JSON (${ops.length} API)',
    );
  }

  void _copyOpenApiYaml(OpenApiDocument doc) {
    final ops = _targetOpsForExport(doc);
    final subset = OpenApiExporter.buildSubsetSpec(
      doc,
      selectedOps: ops,
      baseUrl: _baseUrl,
    );
    _copyText(
      OpenApiExporter.toYaml(subset),
      _selectedOps.isNotEmpty
          ? 'OpenAPI YAML (${ops.length} API đã chọn)'
          : 'OpenAPI 3.0.3 YAML (${ops.length} API)',
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final doc = _document;

    return GlassScreenScaffold(
      title: 'OpenAPI / Swagger',
      actions: [
        if (doc != null)
          TextButton.icon(
            key: const Key('api-copy-model-top'),
            onPressed: () => _copyForModel(doc),
            icon: const Icon(Icons.auto_awesome_outlined, size: 16),
            label: Text(
              _selectedOps.isNotEmpty
                  ? 'Copy ${_selectedOps.length} API cho Model'
                  : 'Copy cho Model',
            ),
          ),
        IconButton(
          key: const Key('api-refresh-button'),
          tooltip: 'Tải lại đặc tả từ máy chủ',
          onPressed: _loading ? null : _load,
          icon: _loading
              ? SizedBox(
                  width: 16,
                  height: 16,
                  child: ThrottledSpinner(
                    strokeWidth: 2,
                    color: scheme.primary,
                  ),
                )
              : const Icon(Icons.refresh_rounded, size: 19),
        ),
      ],
      body: _buildBody(context),
    );
  }

  Widget _buildBody(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;

    if (_loading && _document == null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ThrottledSpinner(color: scheme.primary),
            const SizedBox(height: 12),
            Text(
              'Đang tải đặc tả OpenAPI từ máy chủ...',
              style: textTheme.bodyMedium?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      );
    }

    if (_document == null) {
      return Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: Card(
            margin: const EdgeInsets.all(20),
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.cloud_off_rounded,
                    size: 40,
                    color: scheme.error,
                  ),
                  const SizedBox(height: 12),
                  Text(
                    'Không tải được tài liệu OpenAPI',
                    style: textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    _error.isNotEmpty
                        ? _error
                        : 'Không thể kết nối tới $_baseUrl/api/openapi.json',
                    textAlign: TextAlign.center,
                    style: textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 16),
                  FilledButton.icon(
                    onPressed: _loading ? null : _load,
                    icon: const Icon(Icons.refresh_rounded, size: 16),
                    label: const Text('Thử lại'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    final doc = _document!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildHeaderBanner(context, doc),
        _buildTabBar(context, doc),
        Expanded(
          child: switch (_activeTab) {
            _ApiDocsTab.endpoints => _buildEndpointsTab(context, doc),
            _ApiDocsTab.schemas => _buildSchemasTab(context, doc),
            _ApiDocsTab.socketio => _buildSocketIoTab(context, doc),
            _ApiDocsTab.raw => _buildRawSpecTab(context, doc),
          },
        ),
      ],
    );
  }

  Widget _buildHeaderBanner(BuildContext context, OpenApiDocument doc) {
    final scheme = context.scheme;
    final status = context.status;
    final textTheme = Theme.of(context).textTheme;
    final specUrl = '$_baseUrl/api/openapi.json';
    final selectedCount = _selectedOps.length;

    return Container(
      margin: const EdgeInsets.fromLTRB(14, 10, 14, 6),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: scheme.outlineVariant, width: 0.9),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                doc.title,
                style: textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w800,
                ),
              ),
              _Badge(
                label: 'OAS ${doc.openapiVersion}',
                color: status.success,
              ),
              _Badge(
                label: 'v${doc.version}',
                color: scheme.primary,
              ),
              _Badge(
                label: '${doc.operations.length} endpoints',
                color: scheme.secondary,
              ),
            ],
          ),
          if (doc.description.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              doc.description,
              style: textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
          if (_isFallback) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: status.warning.withAlpha(24),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: status.warning.withAlpha(90)),
              ),
              child: Row(
                children: [
                  Icon(Icons.info_outline_rounded, size: 15, color: status.warning),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Máy chủ đang chạy chưa có /api/openapi.json — đang dùng đặc tả OpenAPI tích hợp sẵn (bản đầy đủ sẽ tự nạp khi khởi động lại server mới).',
                      style: TextStyle(fontSize: 11.5, color: status.warning),
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: () => _copyText(specUrl, 'URL OpenAPI'),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 5,
                  ),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerLowest,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: scheme.outlineVariant),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.link_rounded, size: 14, color: scheme.primary),
                      const SizedBox(width: 6),
                      Text(
                        specUrl,
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 11.5,
                          color: scheme.primary,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Icon(
                        Icons.copy_rounded,
                        size: 13,
                        color: scheme.onSurfaceVariant,
                      ),
                    ],
                  ),
                ),
              ),
              FilledButton.tonalIcon(
                key: const Key('api-copy-prompt-btn'),
                onPressed: () => _copyForModel(doc),
                icon: const Icon(Icons.smart_toy_outlined, size: 15),
                label: Text(
                  selectedCount > 0
                      ? 'Copy Prompt Model ($selectedCount)'
                      : 'Copy Prompt Model',
                ),
              ),
              OutlinedButton.icon(
                key: const Key('api-copy-yaml-btn'),
                onPressed: () => _copyOpenApiYaml(doc),
                icon: const Icon(Icons.data_object_rounded, size: 15),
                label: Text(
                  selectedCount > 0
                      ? 'Copy YAML ($selectedCount)'
                      : 'Copy OpenAPI YAML',
                ),
              ),
              OutlinedButton.icon(
                key: const Key('api-copy-json-btn'),
                onPressed: () => _copyOpenApiJson(doc),
                icon: const Icon(Icons.code_rounded, size: 15),
                label: Text(
                  selectedCount > 0
                      ? 'Copy JSON ($selectedCount)'
                      : 'Copy OpenAPI JSON',
                ),
              ),
              if (selectedCount > 0)
                TextButton.icon(
                  onPressed: () => setState(() => _selectedOps.clear()),
                  icon: const Icon(Icons.clear_rounded, size: 15),
                  label: Text('Bỏ chọn ($selectedCount)'),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildTabBar(BuildContext context, OpenApiDocument doc) {
    final scheme = context.scheme;
    final items = <(_ApiDocsTab tab, String label, IconData icon)>[
      (
        _ApiDocsTab.endpoints,
        'Endpoints (${doc.operations.length})',
        Icons.route_rounded,
      ),
      (
        _ApiDocsTab.schemas,
        'Schemas (${doc.schemas.length})',
        Icons.schema_outlined,
      ),
      (
        _ApiDocsTab.socketio,
        'Socket.IO (${doc.socketClientEvents.length + doc.socketServerEvents.length})',
        Icons.bolt_rounded,
      ),
      (_ApiDocsTab.raw, 'Raw OpenAPI', Icons.description_outlined),
    ];

    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
      child: Row(
        children: [
          for (final item in items) ...[
            ChoiceChip(
              selected: _activeTab == item.$1,
              onSelected: (_) => setState(() => _activeTab = item.$1),
              avatar: Icon(
                item.$3,
                size: 15,
                color: _activeTab == item.$1
                    ? scheme.onPrimaryContainer
                    : scheme.onSurfaceVariant,
              ),
              label: Text(item.$2),
            ),
            const SizedBox(width: 8),
          ],
        ],
      ),
    );
  }

  Widget _buildEndpointsTab(BuildContext context, OpenApiDocument doc) {
    final scheme = context.scheme;
    final filtered = _filteredOperations(doc);

    final tagNames = <String>[
      'ALL',
      for (final t in doc.tags)
        if (doc.operations.any((op) => op.tag == t.name)) t.name,
    ];

    // Nhóm các endpoint theo Tag để giữ đúng cấu trúc Swagger UI
    final grouped = <String, List<OpenApiOperation>>{};
    for (final op in filtered) {
      (grouped[op.tag] ??= []).add(op);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 6, 14, 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      key: const Key('api-search-field'),
                      controller: _searchController,
                      onChanged: (v) => setState(() => _searchQuery = v.trim()),
                      decoration: InputDecoration(
                        hintText: 'Tìm path, mô tả, operationId (vd: /api/chat/send)...',
                        prefixIcon: const Icon(Icons.search_rounded, size: 18),
                        isDense: true,
                        suffixIcon: _searchQuery.isNotEmpty
                            ? IconButton(
                                onPressed: () {
                                  _searchController.clear();
                                  setState(() => _searchQuery = '');
                                },
                                icon: const Icon(Icons.close_rounded, size: 16),
                              )
                            : null,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  PopupMenuButton<String>(
                    tooltip: 'Chọn nhanh theo kết quả lọc',
                    icon: const Icon(Icons.checklist_rounded),
                    onSelected: (action) {
                      setState(() {
                        if (action == 'select_filtered') {
                          for (final op in filtered) {
                            _selectedOps.add(op.key);
                          }
                        } else if (action == 'clear') {
                          _selectedOps.clear();
                        } else if (action == 'expand_all') {
                          for (final op in filtered) {
                            _expandedOps.add(op.key);
                          }
                        } else if (action == 'collapse_all') {
                          _expandedOps.clear();
                        }
                      });
                    },
                    itemBuilder: (_) => [
                      PopupMenuItem(
                        value: 'select_filtered',
                        child: Text('Chọn tất cả đang lọc (${filtered.length})'),
                      ),
                      const PopupMenuItem(
                        value: 'clear',
                        child: Text('Bỏ chọn tất cả'),
                      ),
                      const PopupMenuDivider(),
                      const PopupMenuItem(
                        value: 'expand_all',
                        child: Text('Mở rộng tất cả'),
                      ),
                      const PopupMenuItem(
                        value: 'collapse_all',
                        child: Text('Thu gọn tất cả'),
                      ),
                    ],
                  ),
                ],
              ),
              const SizedBox(height: 8),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    for (final m in ['ALL', 'GET', 'POST', 'PUT', 'DELETE']) ...[
                      FilterChip(
                        selected: _methodFilter == m,
                        onSelected: (_) => setState(() => _methodFilter = m),
                        label: Text(m == 'ALL' ? 'Mọi Method' : m),
                        visualDensity: VisualDensity.compact,
                      ),
                      const SizedBox(width: 6),
                    ],
                    const SizedBox(width: 8),
                    for (final tag in tagNames) ...[
                      FilterChip(
                        selected: _tagFilter == tag,
                        onSelected: (_) => setState(() => _tagFilter = tag),
                        label: Text(tag == 'ALL' ? 'Mọi nhóm' : tag),
                        visualDensity: VisualDensity.compact,
                      ),
                      const SizedBox(width: 6),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: filtered.isEmpty
              ? Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.search_off_rounded,
                        size: 36,
                        color: scheme.onSurfaceVariant,
                      ),
                      const SizedBox(height: 8),
                      Text(
                        'Không tìm thấy endpoint nào khớp bộ lọc.',
                        style: TextStyle(color: scheme.onSurfaceVariant),
                      ),
                      const SizedBox(height: 10),
                      OutlinedButton(
                        onPressed: () {
                          _searchController.clear();
                          setState(() {
                            _searchQuery = '';
                            _methodFilter = 'ALL';
                            _tagFilter = 'ALL';
                          });
                        },
                        child: const Text('Xóa bộ lọc'),
                      ),
                    ],
                  ),
                )
              : ListView.builder(
                  padding: const EdgeInsets.fromLTRB(14, 4, 14, 24),
                  itemCount: grouped.length,
                  itemBuilder: (context, groupIdx) {
                    final tag = grouped.keys.elementAt(groupIdx);
                    final ops = grouped[tag]!;
                    final tagDesc = doc.tags
                        .where((t) => t.name == tag)
                        .map((t) => t.description)
                        .firstOrNull;
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(4, 12, 4, 6),
                          child: Row(
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      tag,
                                      style: Theme.of(context)
                                          .textTheme
                                          .titleSmall
                                          ?.copyWith(fontWeight: FontWeight.w800),
                                    ),
                                    if (tagDesc != null && tagDesc.isNotEmpty)
                                      Text(
                                        tagDesc,
                                        style: Theme.of(context)
                                            .textTheme
                                            .bodySmall
                                            ?.copyWith(
                                              color: scheme.onSurfaceVariant,
                                            ),
                                      ),
                                  ],
                                ),
                              ),
                              TextButton.icon(
                                onPressed: () {
                                  final prompt =
                                      OpenApiExporter.toModelPromptMarkdown(
                                    doc,
                                    ops,
                                    baseUrl: _baseUrl,
                                  );
                                  _copyText(prompt, 'nhóm $tag (${ops.length} API)');
                                },
                                icon: const Icon(Icons.copy_rounded, size: 14),
                                label: Text('Copy nhóm (${ops.length})'),
                              ),
                            ],
                          ),
                        ),
                        for (final op in ops)
                          _SwaggerOperationCard(
                            key: ValueKey('op_${op.key}'),
                            document: doc,
                            operation: op,
                            baseUrl: _baseUrl,
                            serverAddress: widget.serverAddress,
                            repository: widget.repository,
                            expanded: _expandedOps.contains(op.key),
                            selected: _selectedOps.contains(op.key),
                            onToggleExpand: () => setState(() {
                              if (!_expandedOps.add(op.key)) {
                                _expandedOps.remove(op.key);
                              }
                            }),
                            onToggleSelect: (val) => setState(() {
                              if (val == true) {
                                _selectedOps.add(op.key);
                              } else {
                                _selectedOps.remove(op.key);
                              }
                            }),
                            onCopyText: _copyText,
                          ),
                      ],
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildSchemasTab(BuildContext context, OpenApiDocument doc) {
    final scheme = context.scheme;
    final entries = doc.schemas.entries.toList();
    if (entries.isEmpty) {
      return Center(
        child: Text(
          'Tài liệu OpenAPI chưa khai báo schema nào.',
          style: TextStyle(color: scheme.onSurfaceVariant),
        ),
      );
    }

    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 24),
      itemCount: entries.length,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (context, index) {
        final entry = entries[index];
        final pretty = OpenApiExporter.toPrettyJson({entry.key: entry.value});
        final props = (entry.value['properties'] as Map?)?.cast<String, dynamic>() ??
            const <String, dynamic>{};
        final requiredFields = (entry.value['required'] as List? ?? const [])
            .map((e) => e.toString())
            .toSet();

        return Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: scheme.outlineVariant, width: 0.9),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(
                    Icons.data_object_rounded,
                    size: 16,
                    color: scheme.primary,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      entry.key,
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontWeight: FontWeight.w800,
                        fontSize: 13.5,
                      ),
                    ),
                  ),
                  TextButton.icon(
                    onPressed: () => _copyText(pretty, 'Schema ${entry.key}'),
                    icon: const Icon(Icons.copy_rounded, size: 14),
                    label: const Text('Copy Schema'),
                  ),
                ],
              ),
              if (props.isNotEmpty) ...[
                const SizedBox(height: 6),
                for (final prop in props.entries)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 2),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SizedBox(
                          width: 170,
                          child: Text(
                            '${prop.key}${requiredFields.contains(prop.key) ? ' *' : ''}',
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 12,
                              fontWeight: requiredFields.contains(prop.key)
                                  ? FontWeight.w700
                                  : FontWeight.w500,
                              color: requiredFields.contains(prop.key)
                                  ? scheme.primary
                                  : scheme.onSurface,
                            ),
                          ),
                        ),
                        Expanded(
                          child: Text(
                            _describeSchemaType(prop.value),
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 11.5,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _buildSocketIoTab(BuildContext context, OpenApiDocument doc) {
    final scheme = context.scheme;
    final status = context.status;

    String buildSocketDoc() {
      final buf = StringBuffer()
        ..writeln('# Socket.IO Realtime Events (`$_baseUrl`, namespace `/`)')
        ..writeln('\n## Client → Server');
      for (final e in doc.socketClientEvents) {
        buf.writeln('- `${e.event}` | payload: `${e.payload}` | ${e.detail}');
      }
      buf.writeln('\n## Server → Client');
      for (final e in doc.socketServerEvents) {
        buf.writeln('- `${e.event}` | payload: `${e.payload}` | ${e.detail}');
      }
      return buf.toString();
    }

    return ListView(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 24),
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                'Giao thức Socket.IO v4 (WebSocket, namespace /)',
                style: Theme.of(context).textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            FilledButton.tonalIcon(
              onPressed: () =>
                  _copyText(buildSocketDoc(), 'tài liệu Socket.IO'),
              icon: const Icon(Icons.copy_rounded, size: 14),
              label: const Text('Copy cho Model'),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Text(
          'Client → Server',
          style: TextStyle(
            fontWeight: FontWeight.w800,
            color: scheme.primary,
          ),
        ),
        const SizedBox(height: 6),
        for (final ev in doc.socketClientEvents)
          _SocketEventTile(ev: ev, badgeColor: scheme.primary),
        const SizedBox(height: 14),
        Text(
          'Server → Client',
          style: TextStyle(
            fontWeight: FontWeight.w800,
            color: status.success,
          ),
        ),
        const SizedBox(height: 6),
        for (final ev in doc.socketServerEvents)
          _SocketEventTile(ev: ev, badgeColor: status.success),
      ],
    );
  }

  Widget _buildRawSpecTab(BuildContext context, OpenApiDocument doc) {
    final scheme = context.scheme;
    final ops = _targetOpsForExport(doc);
    final spec = OpenApiExporter.buildSubsetSpec(
      doc,
      selectedOps: ops,
      baseUrl: _baseUrl,
    );
    final content = _rawYamlMode
        ? OpenApiExporter.toYaml(spec)
        : OpenApiExporter.toPrettyJson(spec);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 8, 14, 6),
          child: Row(
            children: [
              SegmentedButton<bool>(
                segments: const [
                  ButtonSegment<bool>(value: true, label: Text('OpenAPI YAML')),
                  ButtonSegment<bool>(value: false, label: Text('OpenAPI JSON')),
                ],
                selected: {_rawYamlMode},
                onSelectionChanged: (s) =>
                    setState(() => _rawYamlMode = s.first),
                style: const ButtonStyle(visualDensity: VisualDensity.compact),
              ),
              const Spacer(),
              FilledButton.tonalIcon(
                onPressed: () => _copyText(
                  content,
                  _rawYamlMode ? 'OpenAPI YAML' : 'OpenAPI JSON',
                ),
                icon: const Icon(Icons.copy_rounded, size: 15),
                label: const Text('Copy toàn bộ'),
              ),
            ],
          ),
        ),
        Expanded(
          child: Container(
            margin: const EdgeInsets.fromLTRB(14, 0, 14, 14),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerLowest,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: scheme.outlineVariant),
            ),
            child: SingleChildScrollView(
              child: SelectableText(
                content,
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 12,
                  height: 1.45,
                  color: scheme.onSurface,
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _SwaggerOperationCard extends StatefulWidget {
  const _SwaggerOperationCard({
    super.key,
    required this.document,
    required this.operation,
    required this.baseUrl,
    required this.serverAddress,
    required this.repository,
    required this.expanded,
    required this.selected,
    required this.onToggleExpand,
    required this.onToggleSelect,
    required this.onCopyText,
  });

  final OpenApiDocument document;
  final OpenApiOperation operation;
  final String baseUrl;
  final String serverAddress;
  final OpenApiRepository repository;
  final bool expanded;
  final bool selected;
  final VoidCallback onToggleExpand;
  final ValueChanged<bool?> onToggleSelect;
  final Future<void> Function(String text, String label) onCopyText;

  @override
  State<_SwaggerOperationCard> createState() => _SwaggerOperationCardState();
}

class _SwaggerOperationCardState extends State<_SwaggerOperationCard> {
  bool _showTryIt = false;
  bool _executing = false;
  OpenApiExecuteResult? _execResult;
  final Map<String, TextEditingController> _paramControllers = {};
  late TextEditingController _bodyController;

  @override
  void initState() {
    super.initState();
    _initInputs();
  }

  void _initInputs() {
    for (final p in widget.operation.parameters) {
      _paramControllers[p.name] = TextEditingController();
    }
    _bodyController = TextEditingController(
      text: widget.operation.prettyExampleBody,
    );
  }

  @override
  void dispose() {
    for (final c in _paramControllers.values) {
      c.dispose();
    }
    _bodyController.dispose();
    super.dispose();
  }

  Color _methodColor(BuildContext context, String method) {
    final scheme = context.scheme;
    final status = context.status;
    return switch (method.toUpperCase()) {
      'GET' => scheme.secondary,
      'POST' => status.success,
      'PUT' => status.warning,
      'DELETE' => scheme.error,
      _ => scheme.tertiary,
    };
  }

  Future<void> _execute() async {
    if (_executing) return;
    setState(() {
      _executing = true;
    });

    final queryVals = <String, String>{};
    final pathVals = <String, String>{};
    for (final p in widget.operation.parameters) {
      final v = _paramControllers[p.name]?.text ?? '';
      if (p.location == 'path') {
        pathVals[p.name] = v;
      } else {
        queryVals[p.name] = v;
      }
    }

    final res = await widget.repository.executeOperation(
      widget.serverAddress,
      widget.operation,
      queryValues: queryVals,
      pathValues: pathVals,
      body: _bodyController.text,
    );
    if (!mounted) return;
    setState(() {
      _executing = false;
      _execResult = res;
    });
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final status = context.status;
    final op = widget.operation;
    final mColor = _methodColor(context, op.method);
    final reduceMotion = reduceMotionOf(context);

    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(11),
        border: Border.all(
          color: widget.selected
              ? scheme.primary
              : (widget.expanded
                    ? mColor.withAlpha(150)
                    : scheme.outlineVariant),
          width: widget.selected ? 1.4 : 0.9,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(11),
            onTap: widget.onToggleExpand,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              child: Row(
                children: [
                  Checkbox(
                    value: widget.selected,
                    onChanged: widget.onToggleSelect,
                    visualDensity: VisualDensity.compact,
                  ),
                  Container(
                    width: 58,
                    alignment: Alignment.center,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: mColor.withAlpha(32),
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(
                        color: mColor.withAlpha(140),
                        width: 0.9,
                      ),
                    ),
                    child: Text(
                      op.method,
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 11,
                        fontWeight: FontWeight.w800,
                        color: mColor,
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          op.path,
                          style: const TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        if (op.summary.isNotEmpty)
                          Text(
                            op.summary,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: 'Copy nhanh cho Model',
                    visualDensity: VisualDensity.compact,
                    onPressed: () {
                      final prompt = OpenApiExporter.toModelPromptMarkdown(
                        widget.document,
                        [op],
                        baseUrl: widget.baseUrl,
                      );
                      widget.onCopyText(prompt, '${op.method} ${op.path}');
                    },
                    icon: Icon(
                      Icons.copy_rounded,
                      size: 16,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  Icon(
                    widget.expanded
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    color: scheme.onSurfaceVariant,
                  ),
                ],
              ),
            ),
          ),
          AnimatedSize(
            duration: reduceMotion
                ? Duration.zero
                : const Duration(milliseconds: 180),
            curve: Curves.easeOutCubic,
            child: !widget.expanded
                ? const SizedBox.shrink()
                : Container(
                    padding: const EdgeInsets.fromLTRB(14, 10, 14, 14),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerLow,
                      borderRadius: const BorderRadius.vertical(
                        bottom: Radius.circular(10),
                      ),
                      border: Border(
                        top: BorderSide(
                          color: scheme.outlineVariant,
                          width: 0.7,
                        ),
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (op.description.isNotEmpty) ...[
                          Text(
                            op.description,
                            style: TextStyle(
                              fontSize: 12.5,
                              color: scheme.onSurface,
                            ),
                          ),
                          const SizedBox(height: 10),
                        ],
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            FilledButton.tonalIcon(
                              onPressed: () {
                                final prompt =
                                    OpenApiExporter.toModelPromptMarkdown(
                                  widget.document,
                                  [op],
                                  baseUrl: widget.baseUrl,
                                );
                                widget.onCopyText(
                                  prompt,
                                  'Prompt Model (${op.method} ${op.path})',
                                );
                              },
                              icon: const Icon(
                                Icons.smart_toy_outlined,
                                size: 14,
                              ),
                              label: const Text('Copy cho Model'),
                            ),
                            OutlinedButton.icon(
                              onPressed: () {
                                final spec = OpenApiExporter.buildSubsetSpec(
                                  widget.document,
                                  selectedOps: [op],
                                  baseUrl: widget.baseUrl,
                                );
                                widget.onCopyText(
                                  OpenApiExporter.toPrettyJson(spec),
                                  'OpenAPI JSON (${op.path})',
                                );
                              },
                              icon: const Icon(Icons.code_rounded, size: 14),
                              label: const Text('OpenAPI JSON'),
                            ),
                            OutlinedButton.icon(
                              onPressed: () {
                                final spec = OpenApiExporter.buildSubsetSpec(
                                  widget.document,
                                  selectedOps: [op],
                                  baseUrl: widget.baseUrl,
                                );
                                widget.onCopyText(
                                  OpenApiExporter.toYaml(spec),
                                  'OpenAPI YAML (${op.path})',
                                );
                              },
                              icon: const Icon(
                                Icons.data_object_rounded,
                                size: 14,
                              ),
                              label: const Text('OpenAPI YAML'),
                            ),
                            OutlinedButton.icon(
                              onPressed: () {
                                final curl = OpenApiExporter.toCurl(
                                  op,
                                  baseUrl: widget.baseUrl,
                                  bodyOverride: _bodyController.text,
                                );
                                widget.onCopyText(curl, 'cURL');
                              },
                              icon: const Icon(
                                Icons.terminal_rounded,
                                size: 14,
                              ),
                              label: const Text('Copy cURL'),
                            ),
                            OutlinedButton.icon(
                              onPressed: () =>
                                  setState(() => _showTryIt = !_showTryIt),
                              icon: Icon(
                                _showTryIt
                                    ? Icons.close_rounded
                                    : Icons.play_arrow_rounded,
                                size: 15,
                              ),
                              label: Text(
                                _showTryIt ? 'Ẩn thử nghiệm' : 'Thử gọi API',
                              ),
                            ),
                          ],
                        ),
                        if (op.parameters.isNotEmpty) ...[
                          const SizedBox(height: 12),
                          Text(
                            'Tham số (Parameters)',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w800,
                              color: scheme.primary,
                            ),
                          ),
                          const SizedBox(height: 4),
                          for (final p in op.parameters)
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 2.5),
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  SizedBox(
                                    width: 165,
                                    child: Text(
                                      '${p.name}${p.required ? ' *' : ''} (${p.location})',
                                      style: TextStyle(
                                        fontFamily: 'monospace',
                                        fontSize: 11.5,
                                        fontWeight: p.required
                                            ? FontWeight.w700
                                            : FontWeight.w500,
                                        color: p.required
                                            ? scheme.primary
                                            : scheme.onSurface,
                                      ),
                                    ),
                                  ),
                                  Expanded(
                                    child: Text(
                                      '${p.type}${p.description.isNotEmpty ? ' — ${p.description}' : ''}',
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        color: scheme.onSurfaceVariant,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                        ],
                        if (op.requestBodySchema != null) ...[
                          const SizedBox(height: 12),
                          Text(
                            'Request Body (${op.requestBodyMime})',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w800,
                              color: scheme.primary,
                            ),
                          ),
                          const SizedBox(height: 4),
                          _CodePreviewBox(
                            text: op.prettyExampleBody.isNotEmpty
                                ? op.prettyExampleBody
                                : OpenApiExporter.toPrettyJson(
                                    widget.document.resolveSchema(
                                          op.requestBodySchema,
                                        ) ??
                                        op.requestBodySchema!,
                                  ),
                          ),
                        ],
                        if (op.responses.isNotEmpty) ...[
                          const SizedBox(height: 12),
                          Text(
                            'Phản hồi (Responses)',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w800,
                              color: scheme.primary,
                            ),
                          ),
                          const SizedBox(height: 4),
                          for (final resp in op.responses.values) ...[
                            Row(
                              children: [
                                _Badge(
                                  label: resp.statusCode,
                                  color: resp.statusCode.startsWith('2')
                                      ? status.success
                                      : scheme.error,
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    '${resp.description}${resp.mimeType.isNotEmpty ? ' (${resp.mimeType})' : ''}',
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: scheme.onSurfaceVariant,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            if (resp.schema.isNotEmpty) ...[
                              const SizedBox(height: 4),
                              _CodePreviewBox(
                                text: OpenApiExporter.toPrettyJson(
                                  widget.document.resolveSchema(resp.schema) ??
                                      resp.schema,
                                ),
                              ),
                            ],
                            const SizedBox(height: 6),
                          ],
                        ],
                        if (_showTryIt) ...[
                          const Divider(height: 20),
                          Text(
                            'Thử gọi API trực tiếp',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w800,
                              color: mColor,
                            ),
                          ),
                          const SizedBox(height: 8),
                          for (final p in op.parameters) ...[
                            TextField(
                              controller: _paramControllers[p.name],
                              enabled: !_executing,
                              decoration: InputDecoration(
                                isDense: true,
                                labelText:
                                    '${p.name} (${p.location}${p.required ? ', bắt buộc' : ''})',
                                hintText: p.description,
                              ),
                            ),
                            const SizedBox(height: 8),
                          ],
                          if (op.hasJsonBody) ...[
                            TextField(
                              controller: _bodyController,
                              enabled: !_executing,
                              minLines: 4,
                              maxLines: 10,
                              style: const TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 12,
                              ),
                              decoration: const InputDecoration(
                                labelText: 'JSON Body',
                                alignLabelWithHint: true,
                              ),
                            ),
                            const SizedBox(height: 8),
                          ],
                          Row(
                            children: [
                              FilledButton.icon(
                                onPressed: _executing ? null : _execute,
                                icon: _executing
                                    ? SizedBox(
                                        width: 14,
                                        height: 14,
                                        child: ThrottledSpinner(
                                          strokeWidth: 2,
                                          color: scheme.onPrimary,
                                        ),
                                      )
                                    : const Icon(
                                        Icons.send_rounded,
                                        size: 15,
                                      ),
                                label: Text(
                                  _executing ? 'Đang gọi...' : 'Thực thi',
                                ),
                              ),
                            ],
                          ),
                          if (_execResult != null) ...[
                            const SizedBox(height: 10),
                            Row(
                              children: [
                                _Badge(
                                  label: _execResult!.statusCode > 0
                                      ? 'HTTP ${_execResult!.statusCode}'
                                      : 'LỖI',
                                  color: _execResult!.ok
                                      ? status.success
                                      : scheme.error,
                                ),
                                const SizedBox(width: 8),
                                Text(
                                  '${_execResult!.durationMs} ms',
                                  style: TextStyle(
                                    fontFamily: 'monospace',
                                    fontSize: 11.5,
                                    color: scheme.onSurfaceVariant,
                                  ),
                                ),
                                const Spacer(),
                                if (_execResult!.body.isNotEmpty)
                                  TextButton.icon(
                                    onPressed: () => widget.onCopyText(
                                      _execResult!.body,
                                      'Response',
                                    ),
                                    icon: const Icon(
                                      Icons.copy_rounded,
                                      size: 13,
                                    ),
                                    label: const Text('Copy kết quả'),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 4),
                            _CodePreviewBox(
                              text: _execResult!.error.isNotEmpty
                                  ? _execResult!.error
                                  : _execResult!.body,
                            ),
                          ],
                        ],
                      ],
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}

class _SocketEventTile extends StatelessWidget {
  const _SocketEventTile({required this.ev, required this.badgeColor});

  final SocketEventDoc ev;
  final Color badgeColor;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: scheme.outlineVariant, width: 0.8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _Badge(label: ev.event, color: badgeColor),
              Text(
                'Payload: ${ev.payload}',
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 11.5,
                  color: scheme.onSurface,
                ),
              ),
            ],
          ),
          if (ev.detail.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              ev.detail,
              style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
            ),
          ],
        ],
      ),
    );
  }
}

class _CodePreviewBox extends StatelessWidget {
  const _CodePreviewBox({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: scheme.outlineVariant, width: 0.8),
      ),
      child: SelectableText(
        text,
        style: TextStyle(
          fontFamily: 'monospace',
          fontSize: 11.5,
          height: 1.45,
          color: scheme.onSurface,
        ),
      ),
    );
  }
}

class _Badge extends StatelessWidget {
  const _Badge({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: color.withAlpha(30),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: color.withAlpha(120), width: 0.8),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontFamily: 'monospace',
          fontSize: 11,
          fontWeight: FontWeight.w700,
          color: color,
        ),
      ),
    );
  }
}

String _describeSchemaType(dynamic schemaVal) {
  if (schemaVal is! Map) return 'any';
  final ref = schemaVal[r'$ref'];
  if (ref is String) {
    return ref.split('/').last;
  }
  final type = (schemaVal['type'] ?? 'object').toString();
  if (type == 'array' && schemaVal['items'] is Map) {
    return 'array<${_describeSchemaType(schemaVal['items'])}>';
  }
  final enumVals = schemaVal['enum'];
  if (enumVals is List && enumVals.isNotEmpty) {
    return '$type (${enumVals.join(' | ')})';
  }
  return type;
}

import 'dart:convert';

import 'package:muop_agent/features/api_docs/domain/openapi_models.dart';

/// Bộ xuất tài liệu OpenAPI 3.0.3 sang JSON, YAML, cURL và Prompt tối ưu cho AI Model.
class OpenApiExporter {
  const OpenApiExporter._();

  /// Trả về đặc tả OpenAPI 3.0.3 JSON đầy đủ hoặc rút gọn chỉ gồm [selectedOps]
  /// kèm đúng các schema `$ref` liên quan trong `components.schemas`.
  static Map<String, dynamic> buildSubsetSpec(
    OpenApiDocument doc, {
    required List<OpenApiOperation> selectedOps,
    required String baseUrl,
  }) {
    if (selectedOps.length == doc.operations.length &&
        doc.operations.isNotEmpty) {
      final copy = Map<String, dynamic>.from(doc.rawJson);
      if (baseUrl.trim().isNotEmpty) {
        copy['servers'] = [
          {'url': baseUrl.trim(), 'description': 'Active Server'},
        ];
      }
      return copy;
    }

    final paths = <String, Map<String, dynamic>>{};
    final usedTags = <String>{};
    for (final op in selectedOps) {
      usedTags.add(op.tag);
      (paths[op.path] ??= <String, dynamic>{})[op.method.toLowerCase()] =
          op.rawOperation;
    }

    final referencedSchemas = <String>{};
    final queue = <dynamic>[paths];
    while (queue.isNotEmpty) {
      final cur = queue.removeLast();
      if (cur is Map) {
        final ref = cur[r'$ref'];
        if (ref is String && ref.startsWith('#/components/schemas/')) {
          final name = ref.substring('#/components/schemas/'.length);
          if (referencedSchemas.add(name) && doc.schemas.containsKey(name)) {
            queue.add(doc.schemas[name]);
          }
        }
        for (final v in cur.values) {
          queue.add(v);
        }
      } else if (cur is List) {
        queue.addAll(cur);
      }
    }

    return <String, dynamic>{
      'openapi': doc.openapiVersion,
      'info': {
        'title': doc.title,
        'version': doc.version,
        if (doc.description.isNotEmpty) 'description': doc.description,
      },
      'servers': [
        if (baseUrl.trim().isNotEmpty)
          {'url': baseUrl.trim(), 'description': 'Active Server'}
        else
          for (final s in doc.servers)
            {'url': s.url, 'description': s.description},
      ],
      'tags': [
        for (final t in doc.tags)
          if (usedTags.contains(t.name))
            {'name': t.name, 'description': t.description},
      ],
      'paths': paths,
      if (referencedSchemas.isNotEmpty)
        'components': {
          'schemas': {
            for (final name in referencedSchemas.toList()..sort())
              if (doc.schemas.containsKey(name)) name: doc.schemas[name],
          },
        },
    };
  }

  static String toPrettyJson(Map<String, dynamic> spec) =>
      const JsonEncoder.withIndent('  ').convert(spec);

  /// Xuất đặc tả OpenAPI sang YAML chuẩn, gọn hơn JSON để tiết kiệm token cho AI model.
  static String toYaml(dynamic value, {int indent = 0}) {
    final buf = StringBuffer();
    _writeYaml(buf, value, indent);
    return buf.toString().trimRight();
  }

  static void _writeYaml(StringBuffer buf, dynamic value, int indent) {
    final pad = '  ' * indent;
    if (value is Map) {
      if (value.isEmpty) {
        buf.write('{}');
        return;
      }
      var first = true;
      for (final entry in value.entries) {
        if (!first) buf.write('\n$pad');
        first = false;
        final k = _yamlKey(entry.key.toString());
        final v = entry.value;
        if (v is Map && v.isNotEmpty) {
          buf.write('$k:\n${'  ' * (indent + 1)}');
          _writeYaml(buf, v, indent + 1);
        } else if (v is List && v.isNotEmpty) {
          buf.write('$k:\n');
          _writeYamlList(buf, v, indent + 1);
        } else {
          buf.write('$k: ');
          _writeYamlScalarOrEmpty(buf, v);
        }
      }
    } else if (value is List) {
      if (value.isEmpty) {
        buf.write('[]');
        return;
      }
      _writeYamlList(buf, value, indent);
    } else {
      _writeYamlScalarOrEmpty(buf, value);
    }
  }

  static void _writeYamlList(StringBuffer buf, List<dynamic> list, int indent) {
    final pad = '  ' * indent;
    for (int i = 0; i < list.length; i++) {
      final item = list[i];
      if (i > 0) buf.write('\n');
      buf.write('$pad- ');
      if (item is Map && item.isNotEmpty) {
        final entries = item.entries.toList();
        final first = entries.first;
        buf.write('${_yamlKey(first.key.toString())}: ');
        if ((first.value is Map && (first.value as Map).isNotEmpty) ||
            (first.value is List && (first.value as List).isNotEmpty)) {
          buf.write('\n${'  ' * (indent + 2)}');
          _writeYaml(buf, first.value, indent + 2);
        } else {
          _writeYamlScalarOrEmpty(buf, first.value);
        }
        for (int j = 1; j < entries.length; j++) {
          final e = entries[j];
          buf.write('\n${'  ' * (indent + 1)}${_yamlKey(e.key.toString())}: ');
          if ((e.value is Map && (e.value as Map).isNotEmpty) ||
              (e.value is List && (e.value as List).isNotEmpty)) {
            buf.write('\n${'  ' * (indent + 2)}');
            _writeYaml(buf, e.value, indent + 2);
          } else {
            _writeYamlScalarOrEmpty(buf, e.value);
          }
        }
      } else if (item is List && item.isNotEmpty) {
        buf.write('\n');
        _writeYamlList(buf, item, indent + 1);
      } else {
        _writeYamlScalarOrEmpty(buf, item);
      }
    }
  }

  static void _writeYamlScalarOrEmpty(StringBuffer buf, dynamic v) {
    if (v == null) {
      buf.write('null');
    } else if (v is bool || v is num) {
      buf.write(v.toString());
    } else if (v is Map && v.isEmpty) {
      buf.write('{}');
    } else if (v is List && v.isEmpty) {
      buf.write('[]');
    } else {
      buf.write(_yamlString(v.toString()));
    }
  }

  static String _yamlKey(String key) {
    if (RegExp(r'^[a-zA-Z0-9_.-]+$').hasMatch(key) &&
        !const {'true', 'false', 'null', 'yes', 'no', 'on', 'off'}
            .contains(key.toLowerCase())) {
      return key;
    }
    return _yamlString(key);
  }

  static String _yamlString(String s) {
    if (s.isEmpty) return '""';
    final needsQuote = s.contains('\n') ||
        s.contains(':') ||
        s.contains('#') ||
        s.contains('{') ||
        s.contains('}') ||
        s.contains('[') ||
        s.contains(']') ||
        s.contains(',') ||
        s.contains('&') ||
        s.contains('*') ||
        s.contains('!') ||
        s.contains('|') ||
        s.contains('>') ||
        s.contains("'") ||
        s.contains('"') ||
        s.startsWith(' ') ||
        s.endsWith(' ') ||
        s.startsWith('-') ||
        s.startsWith('?') ||
        num.tryParse(s) != null ||
        const {'true', 'false', 'null', 'yes', 'no'}
            .contains(s.toLowerCase());
    if (!needsQuote) return s;
    final escaped = s
        .replaceAll('\\', r'\\')
        .replaceAll('"', r'\"')
        .replaceAll('\n', r'\n');
    return '"$escaped"';
  }

  /// Tạo lệnh `curl` hoàn chỉnh cho một endpoint.
  static String toCurl(
    OpenApiOperation op, {
    required String baseUrl,
    Map<String, String> queryValues = const {},
    Map<String, String> pathValues = const {},
    String? bodyOverride,
  }) {
    var resolvedPath = op.path;
    final queryParts = <String>[];

    for (final p in op.parameters) {
      if (p.location == 'path') {
        final v = (pathValues[p.name] ?? '').trim();
        resolvedPath = resolvedPath.replaceAll(
          '{${p.name}}',
          Uri.encodeComponent(v.isEmpty ? '<${p.name}>' : v),
        );
      } else if (p.location == 'query') {
        final v = (queryValues[p.name] ?? '').trim();
        if (v.isNotEmpty) {
          queryParts.add(
            '${Uri.encodeQueryComponent(p.name)}=${Uri.encodeQueryComponent(v)}',
          );
        } else if (p.required) {
          queryParts.add('${Uri.encodeQueryComponent(p.name)}=<${p.name}>');
        }
      }
    }

    final cleanBase = baseUrl.endsWith('/')
        ? baseUrl.substring(0, baseUrl.length - 1)
        : baseUrl;
    final querySuffix = queryParts.isEmpty ? '' : '?${queryParts.join('&')}';
    final fullUrl = '$cleanBase$resolvedPath$querySuffix';

    final buf = StringBuffer('curl -sS -X ${op.method} "$fullUrl"');
    final body = bodyOverride ?? op.prettyExampleBody;
    if (body.trim().isNotEmpty && op.method != 'GET') {
      final singleLine = _tryCompactJson(body);
      final escaped = singleLine.replaceAll("'", r"'\''");
      buf.write(" \\\n  -H 'Content-Type: ${op.requestBodyMime.isNotEmpty ? op.requestBodyMime : 'application/json'}'");
      buf.write(" \\\n  -d '$escaped'");
    }
    return buf.toString();
  }

  static String _tryCompactJson(String raw) {
    try {
      return jsonEncode(jsonDecode(raw));
    } catch (_) {
      return raw.trim();
    }
  }

  /// Tạo Prompt Markdown tối ưu để copy dán thẳng cho AI Model sử dụng API.
  static String toModelPromptMarkdown(
    OpenApiDocument doc,
    List<OpenApiOperation> ops, {
    required String baseUrl,
    bool includeSocketEvents = false,
  }) {
    final cleanBase = baseUrl.endsWith('/')
        ? baseUrl.substring(0, baseUrl.length - 1)
        : baseUrl;
    final buf = StringBuffer()
      ..writeln('# ${doc.title} (OpenAPI ${doc.openapiVersion}, v${doc.version})')
      ..writeln()
      ..writeln('- **Base URL:** `$cleanBase`')
      ..writeln('- **OpenAPI Spec URL:** `$cleanBase/api/openapi.json`')
      ..writeln('- **Định dạng:** JSON (`camelCase`), CORS mở trong LAN.');
    if (doc.description.isNotEmpty) {
      buf.writeln('- **Ghi chú:** ${doc.description}');
    }
    buf.writeln();

    for (final op in ops) {
      buf.writeln('## `${op.method} ${op.path}`');
      if (op.summary.isNotEmpty) buf.writeln('**${op.summary}**');
      if (op.description.isNotEmpty && op.description != op.summary) {
        buf.writeln(op.description);
      }
      if (op.parameters.isNotEmpty) {
        buf.writeln('\n**Tham số:**');
        for (final p in op.parameters) {
          final req = p.required ? 'bắt buộc' : 'tùy chọn';
          buf.writeln(
            '- `${p.name}` (${p.location}, `${p.type}`, $req)${p.description.isNotEmpty ? ': ${p.description}' : ''}',
          );
        }
      }
      if (op.requestBodySchema != null) {
        final resolved = doc.resolveSchema(op.requestBodySchema);
        buf.writeln('\n**Request Body (`${op.requestBodyMime}`):**');
        if (op.prettyExampleBody.isNotEmpty) {
          buf.writeln('```json\n${op.prettyExampleBody}\n```');
        } else if (resolved != null) {
          buf.writeln('```json\n${toPrettyJson(resolved)}\n```');
        }
      }
      final okResp = op.responses['200'];
      if (okResp != null && okResp.schema.isNotEmpty) {
        final resolved = doc.resolveSchema(okResp.schema) ?? okResp.schema;
        buf.writeln('\n**Response `200`:**');
        buf.writeln('```json\n${toPrettyJson(resolved)}\n```');
      }
      buf.writeln('\n**Ví dụ cURL:**');
      buf.writeln('```bash\n${toCurl(op, baseUrl: cleanBase)}\n```\n');
    }

    if (includeSocketEvents &&
        (doc.socketClientEvents.isNotEmpty ||
            doc.socketServerEvents.isNotEmpty)) {
      buf.writeln('## Socket.IO Events (Namespace `/`, WebSocket)');
      if (doc.socketClientEvents.isNotEmpty) {
        buf.writeln('\n**Client → Server:**');
        for (final e in doc.socketClientEvents) {
          buf.writeln('- `${e.event}` | payload: `${e.payload}` | ${e.detail}');
        }
      }
      if (doc.socketServerEvents.isNotEmpty) {
        buf.writeln('\n**Server → Client:**');
        for (final e in doc.socketServerEvents) {
          buf.writeln('- `${e.event}` | payload: `${e.payload}` | ${e.detail}');
        }
      }
    }

    return buf.toString().trimRight();
  }
}

import 'dart:convert';

class OpenApiServer {
  const OpenApiServer({required this.url, this.description = ''});

  final String url;
  final String description;

  factory OpenApiServer.fromJson(Map<String, dynamic> json) => OpenApiServer(
    url: (json['url'] ?? '').toString(),
    description: (json['description'] ?? '').toString(),
  );
}

class OpenApiTag {
  const OpenApiTag({required this.name, this.description = ''});

  final String name;
  final String description;

  factory OpenApiTag.fromJson(Map<String, dynamic> json) => OpenApiTag(
    name: (json['name'] ?? '').toString(),
    description: (json['description'] ?? '').toString(),
  );
}

class OpenApiParameter {
  const OpenApiParameter({
    required this.name,
    required this.location,
    required this.required,
    required this.description,
    required this.type,
    this.schema = const {},
  });

  final String name;
  final String location;
  final bool required;
  final String description;
  final String type;
  final Map<String, dynamic> schema;

  factory OpenApiParameter.fromJson(Map<String, dynamic> json) {
    final schemaMap = (json['schema'] is Map<String, dynamic>)
        ? (json['schema'] as Map<String, dynamic>)
        : const <String, dynamic>{};
    return OpenApiParameter(
      name: (json['name'] ?? '').toString(),
      location: (json['in'] ?? 'query').toString(),
      required: json['required'] == true,
      description: (json['description'] ?? '').toString(),
      type: (schemaMap['type'] ?? 'string').toString(),
      schema: schemaMap,
    );
  }
}

class OpenApiResponseDoc {
  const OpenApiResponseDoc({
    required this.statusCode,
    required this.description,
    this.mimeType = '',
    this.schema = const {},
  });

  final String statusCode;
  final String description;
  final String mimeType;
  final Map<String, dynamic> schema;
}

class OpenApiOperation {
  const OpenApiOperation({
    required this.method,
    required this.path,
    required this.tag,
    required this.operationId,
    required this.summary,
    required this.description,
    required this.parameters,
    required this.requestBodyRequired,
    required this.requestBodyMime,
    required this.requestBodySchema,
    required this.requestBodyExample,
    required this.responses,
    required this.rawOperation,
  });

  final String method;
  final String path;
  final String tag;
  final String operationId;
  final String summary;
  final String description;
  final List<OpenApiParameter> parameters;
  final bool requestBodyRequired;
  final String requestBodyMime;
  final Map<String, dynamic>? requestBodySchema;
  final dynamic requestBodyExample;
  final Map<String, OpenApiResponseDoc> responses;
  final Map<String, dynamic> rawOperation;

  String get key => '$method $path';

  bool get hasJsonBody => requestBodyMime.contains('json');

  String get prettyExampleBody {
    if (requestBodyExample == null) return '';
    if (requestBodyExample is String) return requestBodyExample as String;
    return const JsonEncoder.withIndent('  ').convert(requestBodyExample);
  }
}

class SocketEventDoc {
  const SocketEventDoc({
    required this.event,
    required this.payload,
    required this.detail,
  });

  final String event;
  final String payload;
  final String detail;
}

class OpenApiDocument {
  const OpenApiDocument({
    required this.rawJson,
    required this.openapiVersion,
    required this.title,
    required this.version,
    required this.description,
    required this.servers,
    required this.tags,
    required this.operations,
    required this.schemas,
    required this.socketClientEvents,
    required this.socketServerEvents,
  });

  final Map<String, dynamic> rawJson;
  final String openapiVersion;
  final String title;
  final String version;
  final String description;
  final List<OpenApiServer> servers;
  final List<OpenApiTag> tags;
  final List<OpenApiOperation> operations;
  final Map<String, Map<String, dynamic>> schemas;
  final List<SocketEventDoc> socketClientEvents;
  final List<SocketEventDoc> socketServerEvents;

  static const List<String> _httpMethods = [
    'get',
    'post',
    'put',
    'patch',
    'delete',
    'options',
    'head',
  ];

  factory OpenApiDocument.fromJson(Map<String, dynamic> json) {
    final info = (json['info'] as Map?)?.cast<String, dynamic>() ?? const {};
    final serversList = <OpenApiServer>[
      for (final item in (json['servers'] as List? ?? const []))
        if (item is Map) OpenApiServer.fromJson(item.cast<String, dynamic>()),
    ];
    final tagsList = <OpenApiTag>[
      for (final item in (json['tags'] as List? ?? const []))
        if (item is Map) OpenApiTag.fromJson(item.cast<String, dynamic>()),
    ];

    final schemasMap = <String, Map<String, dynamic>>{};
    final components = json['components'];
    if (components is Map && components['schemas'] is Map) {
      final rawSchemas = (components['schemas'] as Map).cast<String, dynamic>();
      for (final entry in rawSchemas.entries) {
        if (entry.value is Map) {
          schemasMap[entry.key] = (entry.value as Map).cast<String, dynamic>();
        }
      }
    }

    final ops = <OpenApiOperation>[];
    final paths = (json['paths'] as Map?)?.cast<String, dynamic>() ?? const {};
    for (final pathEntry in paths.entries) {
      final path = pathEntry.key;
      if (pathEntry.value is! Map) continue;
      final pathMap = (pathEntry.value as Map).cast<String, dynamic>();
      final pathLevelParams = <OpenApiParameter>[
        for (final p in (pathMap['parameters'] as List? ?? const []))
          if (p is Map) OpenApiParameter.fromJson(p.cast<String, dynamic>()),
      ];

      for (final method in _httpMethods) {
        final rawOpVal = pathMap[method];
        if (rawOpVal is! Map) continue;
        final rawOp = rawOpVal.cast<String, dynamic>();
        final opTags = (rawOp['tags'] as List? ?? const [])
            .map((e) => e.toString())
            .where((e) => e.isNotEmpty)
            .toList();
        final opParams = <OpenApiParameter>[
          ...pathLevelParams,
          for (final p in (rawOp['parameters'] as List? ?? const []))
            if (p is Map) OpenApiParameter.fromJson(p.cast<String, dynamic>()),
        ];

        var reqRequired = false;
        var reqMime = '';
        Map<String, dynamic>? reqSchema;
        dynamic reqExample;
        final rawReqBody = rawOp['requestBody'];
        if (rawReqBody is Map) {
          reqRequired = rawReqBody['required'] == true;
          final content = rawReqBody['content'];
          if (content is Map && content.isNotEmpty) {
            final mimeEntry = content.entries.first;
            reqMime = mimeEntry.key.toString();
            if (mimeEntry.value is Map) {
              final media = (mimeEntry.value as Map).cast<String, dynamic>();
              if (media['schema'] is Map) {
                reqSchema = (media['schema'] as Map).cast<String, dynamic>();
              }
              reqExample = media['example'];
            }
          }
        }

        final respMap = <String, OpenApiResponseDoc>{};
        final rawResps = rawOp['responses'];
        if (rawResps is Map) {
          for (final rEntry in rawResps.entries) {
            if (rEntry.value is! Map) continue;
            final rVal = (rEntry.value as Map).cast<String, dynamic>();
            var rMime = '';
            var rSchema = const <String, dynamic>{};
            final content = rVal['content'];
            if (content is Map && content.isNotEmpty) {
              final firstMedia = content.entries.first;
              rMime = firstMedia.key.toString();
              if (firstMedia.value is Map &&
                  (firstMedia.value as Map)['schema'] is Map) {
                rSchema = ((firstMedia.value as Map)['schema'] as Map)
                    .cast<String, dynamic>();
              }
            }
            respMap[rEntry.key.toString()] = OpenApiResponseDoc(
              statusCode: rEntry.key.toString(),
              description: (rVal['description'] ?? '').toString(),
              mimeType: rMime,
              schema: rSchema,
            );
          }
        }

        ops.add(
          OpenApiOperation(
            method: method.toUpperCase(),
            path: path,
            tag: opTags.isNotEmpty ? opTags.first : 'Default',
            operationId: (rawOp['operationId'] ?? '').toString(),
            summary: (rawOp['summary'] ?? '').toString(),
            description: (rawOp['description'] ?? '').toString(),
            parameters: opParams,
            requestBodyRequired: reqRequired,
            requestBodyMime: reqMime,
            requestBodySchema: reqSchema,
            requestBodyExample: reqExample,
            responses: respMap,
            rawOperation: rawOp,
          ),
        );
      }
    }

    final clientEvents = <SocketEventDoc>[];
    final serverEvents = <SocketEventDoc>[];
    final sockExt = json['x-socketio-events'];
    if (sockExt is Map) {
      for (final item in (sockExt['clientToServer'] as List? ?? const [])) {
        if (item is Map) {
          clientEvents.add(
            SocketEventDoc(
              event: (item['event'] ?? '').toString(),
              payload: (item['payload'] ?? '—').toString(),
              detail: (item['ack'] ?? '').toString(),
            ),
          );
        }
      }
      for (final item in (sockExt['serverToClient'] as List? ?? const [])) {
        if (item is Map) {
          serverEvents.add(
            SocketEventDoc(
              event: (item['event'] ?? '').toString(),
              payload: (item['payload'] ?? '—').toString(),
              detail: (item['when'] ?? '').toString(),
            ),
          );
        }
      }
    }

    return OpenApiDocument(
      rawJson: json,
      openapiVersion: (json['openapi'] ?? '3.0.3').toString(),
      title: (info['title'] ?? 'OpenAPI Specification').toString(),
      version: (info['version'] ?? '1.0.0').toString(),
      description: (info['description'] ?? '').toString(),
      servers: serversList,
      tags: tagsList,
      operations: ops,
      schemas: schemasMap,
      socketClientEvents: clientEvents,
      socketServerEvents: serverEvents,
    );
  }

  /// Giải tham chiếu `$ref` cấp 1 trong `components.schemas`.
  Map<String, dynamic>? resolveSchema(Map<String, dynamic>? schema) {
    if (schema == null) return null;
    final ref = schema[r'$ref'];
    if (ref is String && ref.startsWith('#/components/schemas/')) {
      final name = ref.substring('#/components/schemas/'.length);
      return schemas[name] ?? schema;
    }
    return schema;
  }
}

import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/context_usage/data/context_usage_repository.dart';

void main() {
  test('địa chỉ trực tiếp: đúng đường dẫn và tham số', () {
    final uri = contextUsageUri('192.168.1.5:8787', 'c1', refresh: true);
    expect(uri.path, '/api/session/context');
    expect(uri.queryParameters, {'id': 'c1', 'refresh': 'true'});
  });

  test('qua Proxy có tiền tố /proxy: giữ nguyên tiền tố', () {
    final uri = contextUsageUri('https://agents.muop.vn/proxy', 'c1');
    expect(
      uri.toString(),
      'https://agents.muop.vn/proxy/api/session/context?id=c1',
    );
  });

  test('qua Proxy không có tiền tố: không thêm gì', () {
    final uri = contextUsageUri('https://proxy.example.com/', 'a b');
    expect(uri.path, '/api/session/context');
    expect(uri.queryParameters['id'], 'a b');
  });
}

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/state/server_address_provider.dart';
import 'package:muop_agent/core/widgets/glass_scaffold.dart';
import 'package:muop_agent/features/agy_auth/presentation/accounts_screen.dart';
import 'package:muop_agent/features/bridge/presentation/bridge_screen.dart';
import 'package:muop_agent/features/delegation/presentation/delegation_settings_section.dart';
import 'package:muop_agent/features/lsp/presentation/lsp_settings_screen.dart';
import 'package:muop_agent/features/proxy_auth/presentation/proxy_access_section.dart';
import 'package:muop_agent/features/screen/domain/remote_host_check.dart';
import 'package:muop_agent/features/settings/presentation/server_config_section.dart';
import 'package:muop_agent/features/settings/presentation/workspace_settings_section.dart';
import 'package:muop_agent/features/telegram/presentation/telegram_settings_section.dart';
import 'package:muop_agent/features/zalobot/presentation/zalobot_settings_section.dart';

/// Màn Cài đặt duy nhất: cấu hình máy chủ (đầu tiên), thư mục project, LSP, cầu nối, tài khoản.
/// Mở bằng nút bánh răng dưới sidebar.
class SettingsScreen extends ConsumerStatefulWidget {
  const SettingsScreen({super.key, this.initialTab = 0});

  final int initialTab;

  @override
  ConsumerState<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends ConsumerState<SettingsScreen>
    with TickerProviderStateMixin {
  TabController? _controller;
  bool? _lastIsLocalhost;

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  TabController _controllerFor(bool isLocalhost, int length) {
    if (_controller == null || _lastIsLocalhost != isLocalhost) {
      final prev = _controller;
      var nextIndex = prev?.index ?? widget.initialTab;
      // Khi ẩn/hiện tab Proxy (index 1) lúc màn đang mở, giữ nguyên tab người dùng đang xem.
      if (prev != null && _lastIsLocalhost != null && nextIndex > 0) {
        if (_lastIsLocalhost! && !isLocalhost) {
          nextIndex -= 1;
        } else if (!_lastIsLocalhost! && isLocalhost) {
          nextIndex += 1;
        }
      }
      _controller = TabController(
        length: length,
        initialIndex: nextIndex.clamp(0, length - 1),
        vsync: this,
      );
      _lastIsLocalhost = isLocalhost;
      if (prev != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) => prev.dispose());
      }
    }
    return _controller!;
  }

  @override
  Widget build(BuildContext context) {
    final address = ref.watch(serverAddressProvider);
    final isLocalhost = isLocalHostAddress(address, const []);
    final tabs = <Tab>[
      const Tab(text: 'Máy chủ'),
      if (isLocalhost) const Tab(text: 'Proxy & Bảo mật'),
      const Tab(text: 'Thư mục project'),
      const Tab(text: 'LSP'),
      const Tab(text: 'Cầu nối'),
      const Tab(text: 'Tài khoản'),
      const Tab(text: 'Điều phối model'),
      const Tab(text: 'Zalo Bot'),
      const Tab(text: 'Telegram Bot'),
    ];
    final controller = _controllerFor(isLocalhost, tabs.length);
    return GlassScreenScaffold(
      title: 'Cài đặt',
      bottom: TabBar(
        controller: controller,
        isScrollable: true,
        dividerColor: Colors.transparent,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        tabs: tabs,
      ),
      body: TabBarView(
        controller: controller,
        children: [
          const ServerConfigSection(key: ValueKey('settings-server-config')),
          if (isLocalhost)
            ProxyAccessSection(
              key: ValueKey('proxy-$address'),
              serverAddress: address,
            ),
          const WorkspaceSettingsSection(
            key: ValueKey('settings-workspace'),
          ),
          LspSettingsScreenView(
            key: ValueKey('lsp-$address'),
            serverAddress: address,
            embedded: true,
          ),
          BridgeScreenView(
            key: ValueKey('bridge-$address'),
            serverAddress: address,
            repository: AppDependencies.bridge,
            embedded: true,
          ),
          AccountsScreenView(
            key: ValueKey('accounts-$address'),
            serverAddress: address,
            embedded: true,
          ),
          DelegationSettingsSection(
            key: ValueKey('delegation-$address'),
            serverAddress: address,
          ),
          ZaloBotSettingsSection(
            key: ValueKey('zalobot-$address'),
            serverAddress: address,
          ),
          TelegramBotSettingsSection(
            key: ValueKey('telegram-$address'),
            serverAddress: address,
          ),
        ],
      ),
    );
  }
}

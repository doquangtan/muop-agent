import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/state/server_address_provider.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/glass_scaffold.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/agy_auth/presentation/accounts_screen.dart';
import 'package:muop_agent/features/asr/presentation/asr_settings_section.dart';
import 'package:muop_agent/features/dashboard/presentation/widgets/chat_theme_picker_sheet.dart';
import 'package:muop_agent/features/delegation/presentation/delegation_settings_section.dart';
import 'package:muop_agent/features/lsp/presentation/lsp_settings_screen.dart';
import 'package:muop_agent/features/opencode_config/presentation/opencode_config_section.dart';
import 'package:muop_agent/features/proxy_auth/presentation/proxy_access_section.dart';
import 'package:muop_agent/features/screen/domain/remote_host_check.dart';
import 'package:muop_agent/features/settings/presentation/server_config_section.dart';
import 'package:muop_agent/features/settings/presentation/workspace_settings_section.dart';
import 'package:muop_agent/features/telegram/presentation/telegram_settings_section.dart';
import 'package:muop_agent/features/zalobot/presentation/zalobot_settings_section.dart';

/// Rộng tối thiểu của vùng nội dung để hiện sidebar cố định; hẹp hơn thì điều hướng 2 cấp (danh mục ↔ chi tiết).
const double kSettingsSidebarBreakpoint = 640;

/// Mục trong menu Cài đặt. [id] ổn định khi mục Proxy ẩn/hiện theo kết nối.
class SettingsMenuItem {
  const SettingsMenuItem({
    required this.id,
    required this.label,
    required this.icon,
    required this.group,
  });

  final String id;
  final String label;
  final IconData icon;
  final String group;
}

/// Danh sách mục menu Cài đặt theo thứ tự hiển thị. Proxy & Bảo mật chỉ có khi kết nối localhost.
List<SettingsMenuItem> settingsMenuItems({required bool isLocalhost}) => [
  const SettingsMenuItem(
    id: 'server',
    label: 'Máy chủ',
    icon: Icons.dns_outlined,
    group: 'Chung',
  ),
  const SettingsMenuItem(
    id: 'appearance',
    label: 'Giao diện & Hình nền',
    icon: Icons.palette_outlined,
    group: 'Chung',
  ),
  if (isLocalhost)
    const SettingsMenuItem(
      id: 'proxy',
      label: 'Proxy & Bảo mật',
      icon: Icons.shield_outlined,
      group: 'Chung',
    ),
  const SettingsMenuItem(
    id: 'workspace',
    label: 'Thư mục project',
    icon: Icons.folder_outlined,
    group: 'Chung',
  ),
  const SettingsMenuItem(
    id: 'lsp',
    label: 'LSP',
    icon: Icons.code_rounded,
    group: 'Công cụ',
  ),
  const SettingsMenuItem(
    id: 'accounts',
    label: 'Tài khoản',
    icon: Icons.manage_accounts_outlined,
    group: 'Công cụ',
  ),
  const SettingsMenuItem(
    id: 'opencode',
    label: 'opencode',
    icon: Icons.terminal_rounded,
    group: 'Công cụ',
  ),
  const SettingsMenuItem(
    id: 'delegation',
    label: 'Điều phối model',
    icon: Icons.account_tree_outlined,
    group: 'Công cụ',
  ),
  const SettingsMenuItem(
    id: 'voice',
    label: 'Giọng nói (TinyASR)',
    icon: Icons.mic_none_rounded,
    group: 'Công cụ',
  ),
  const SettingsMenuItem(
    id: 'zalobot',
    label: 'Zalo Bot',
    icon: Icons.chat_bubble_outline_rounded,
    group: 'Bot',
  ),
  const SettingsMenuItem(
    id: 'telegram',
    label: 'Telegram Bot',
    icon: Icons.send_outlined,
    group: 'Bot',
  ),
];

/// Màn Cài đặt duy nhất: menu dạng sidebar bên trái (máy chủ đầu tiên, giao diện & hình nền, thư mục project,
/// LSP, tài khoản, điều phối model, bot). Màn hẹp điều hướng 2 cấp: nút Back quay về danh mục rồi mới thoát.
/// Mở bằng nút bánh răng dưới sidebar.
class SettingsScreen extends ConsumerStatefulWidget {
  const SettingsScreen({super.key, this.initialTab = 0});

  /// Chỉ số mục menu mở đầu (theo thứ tự hiển thị, kẹp vào khoảng hợp lệ).
  final int initialTab;

  @override
  ConsumerState<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends ConsumerState<SettingsScreen> {
  String? _selectedId;
  bool _mobileShowingMenu = false;

  SettingsMenuItem _resolveSelected(List<SettingsMenuItem> items) {
    final id = _selectedId;
    if (id != null) {
      for (final item in items) {
        if (item.id == id) return item;
      }
      // Mục đang xem biến mất (Proxy khi đổi sang remote): về mục đầu.
      return items.first;
    }
    return items[widget.initialTab.clamp(0, items.length - 1)];
  }

  void _select(SettingsMenuItem item) {
    if (_selectedId == item.id && !_mobileShowingMenu) return;
    setState(() {
      _selectedId = item.id;
      _mobileShowingMenu = false;
    });
  }

  void _showMobileMenu() {
    if (_mobileShowingMenu) return;
    setState(() => _mobileShowingMenu = true);
  }

  Widget _pageFor(String id, String address) => switch (id) {
    'server' => const ServerConfigSection(
      key: ValueKey('settings-server-config'),
    ),
    'appearance' => const _AppearanceSettingsSection(
      key: ValueKey('settings-appearance'),
    ),
    'proxy' => ProxyAccessSection(
      key: ValueKey('proxy-$address'),
      serverAddress: address,
    ),
    'workspace' => const WorkspaceSettingsSection(
      key: ValueKey('settings-workspace'),
    ),
    'lsp' => LspSettingsScreenView(
      key: ValueKey('lsp-$address'),
      serverAddress: address,
      embedded: true,
    ),
    'accounts' => AccountsScreenView(
      key: ValueKey('accounts-$address'),
      serverAddress: address,
      embedded: true,
    ),
    'opencode' => OpencodeConfigSection(
      key: ValueKey('opencode-$address'),
      serverAddress: address,
    ),
    'delegation' => DelegationSettingsSection(
      key: ValueKey('delegation-$address'),
      serverAddress: address,
    ),
    'voice' => AsrSettingsSection(
      key: ValueKey('voice-$address'),
      serverAddress: address,
    ),
    'zalobot' => ZaloBotSettingsSection(
      key: ValueKey('zalobot-$address'),
      serverAddress: address,
    ),
    _ => TelegramBotSettingsSection(
      key: ValueKey('telegram-$address'),
      serverAddress: address,
    ),
  };

  @override
  Widget build(BuildContext context) {
    final address = ref.watch(serverAddressProvider);
    final isLocalhost = isLocalHostAddress(address, const []);
    final items = settingsMenuItems(isLocalhost: isLocalhost);
    final selected = _resolveSelected(items);
    final reduceMotion = reduceMotionOf(context);

    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= kSettingsSidebarBreakpoint;
        final showingMobileMenu = !wide && _mobileShowingMenu;
        final inMobileDetail = !wide && !_mobileShowingMenu;
        final page = AnimatedSwitcher(
          duration: reduceMotion
              ? Duration.zero
              : const Duration(milliseconds: 160),
          child: KeyedSubtree(
            key: ValueKey('settings-page-${selected.id}'),
            child: _pageFor(selected.id, address),
          ),
        );
        final mobileBody = AnimatedSwitcher(
          duration: reduceMotion
              ? Duration.zero
              : const Duration(milliseconds: 180),
          child: showingMobileMenu
              ? SingleChildScrollView(
                  key: const Key('settings-mobile-menu'),
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 20),
                  child: _SettingsMenuList(
                    items: items,
                    selectedId: selected.id,
                    onSelect: _select,
                    showChevron: true,
                  ),
                )
              : KeyedSubtree(
                  key: ValueKey('settings-page-${selected.id}'),
                  child: _pageFor(selected.id, address),
                ),
        );
        return PopScope(
          canPop: !inMobileDetail,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop && inMobileDetail) {
              _showMobileMenu();
            }
          },
          child: GlassScreenScaffold(
            title: (wide || showingMobileMenu) ? 'Cài đặt' : selected.label,
            leading: inMobileDetail
                ? IconButton(
                    key: const Key('settings-mobile-back-to-menu'),
                    tooltip: 'Danh mục cài đặt',
                    onPressed: _showMobileMenu,
                    icon: const Icon(Icons.arrow_back_rounded, size: 20),
                  )
                : null,
            body: wide
                ? Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SizedBox(
                        width: 240,
                        child: SingleChildScrollView(
                          key: const Key('settings-sidebar'),
                          padding: const EdgeInsets.fromLTRB(12, 8, 8, 16),
                          child: _SettingsMenuList(
                            items: items,
                            selectedId: selected.id,
                            onSelect: _select,
                          ),
                        ),
                      ),
                      VerticalDivider(
                        width: 1,
                        thickness: 1,
                        color: context.scheme.outlineVariant.withAlpha(120),
                      ),
                      Expanded(child: page),
                    ],
                  )
                : mobileBody,
          ),
        );
      },
    );
  }
}

/// Danh sách mục menu chia nhóm; dùng cho sidebar và cho bảng menu khi màn hẹp.
class _SettingsMenuList extends StatelessWidget {
  const _SettingsMenuList({
    required this.items,
    required this.selectedId,
    required this.onSelect,
    this.showChevron = false,
  });

  final List<SettingsMenuItem> items;
  final String selectedId;
  final ValueChanged<SettingsMenuItem> onSelect;
  final bool showChevron;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final children = <Widget>[];
    String? group;
    for (final item in items) {
      if (item.group != group) {
        group = item.group;
        children.add(
          Padding(
            padding: EdgeInsets.fromLTRB(10, children.isEmpty ? 4 : 14, 10, 4),
            child: Text(
              item.group.toUpperCase(),
              style: textTheme.labelSmall?.copyWith(
                color: scheme.onSurfaceVariant,
                letterSpacing: 0.8,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        );
      }
      final selected = item.id == selectedId;
      children.add(
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 1),
          child: Material(
            color: selected
                ? scheme.primaryContainer.withAlpha(170)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(10),
            child: InkWell(
              key: Key('settings-menu-${item.id}'),
              borderRadius: BorderRadius.circular(10),
              onTap: () => onSelect(item),
              child: Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: showChevron ? 12 : 10,
                  vertical: showChevron ? 12 : 9,
                ),
                child: Row(
                  children: [
                    Icon(
                      item.icon,
                      size: 18,
                      color: selected
                          ? scheme.onPrimaryContainer
                          : scheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        item.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.bodyMedium?.copyWith(
                          fontWeight: selected
                              ? FontWeight.w700
                              : FontWeight.w500,
                          color: selected
                              ? scheme.onPrimaryContainer
                              : scheme.onSurface,
                        ),
                      ),
                    ),
                    if (showChevron) ...[
                      const SizedBox(width: 8),
                      Icon(
                        Icons.chevron_right_rounded,
                        size: 18,
                        color: selected
                            ? scheme.onPrimaryContainer
                            : scheme.onSurfaceVariant,
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: children,
    );
  }
}

/// Mục Giao diện & Hình nền (trước đây là bảng nổi mở từ header của Dashboard): chọn bộ chủ đề,
/// chế độ Sáng/Tối, tùy chỉnh bong bóng User/AI và hình nền.
class _AppearanceSettingsSection extends StatelessWidget {
  const _AppearanceSettingsSection({super.key});

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 640),
        child: const ChatThemePickerSheet(),
      ),
    );
  }
}

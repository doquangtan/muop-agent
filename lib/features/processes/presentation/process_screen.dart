import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/state/server_address_provider.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/desktop_panel.dart';
import 'package:muop_agent/core/widgets/glass_scaffold.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/processes/domain/process_entities.dart';
import 'package:muop_agent/features/processes/domain/process_repository.dart';
import 'package:muop_agent/features/ssh/domain/ssh_entities.dart';
import 'package:muop_agent/features/ssh/domain/ssh_repository.dart';
import 'package:muop_agent/features/ssh/presentation/ssh_password_dialog.dart';

/// Thời gian tối đa chờ server trả kết quả dừng tiến trình (server có thể hỏi sudo và đọc lại danh sách)
const Duration _killTimeout = Duration(seconds: 70);

/// Thứ tự sắp xếp danh sách
enum ProcessSort { cpu, memory, pid }

String _clock(DateTime? t) {
  if (t == null) return '';
  String two(int v) => v.toString().padLeft(2, '0');
  return '${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
}

String _formatRam(int kb) {
  if (kb >= 1024 * 1024) {
    return '${(kb / 1024 / 1024).toStringAsFixed(1)} GB';
  }
  return '${(kb / 1024).round()} MB';
}

String _formatElapsed(int secs) {
  final d = Duration(seconds: secs);
  if (d.inDays > 0) return '${d.inDays}d ${d.inHours % 24}h';
  if (d.inHours > 0) return '${d.inHours}h ${d.inMinutes % 60}m';
  if (d.inMinutes > 0) return '${d.inMinutes}m ${d.inSeconds % 60}s';
  return '${d.inSeconds}s';
}

String _stateLabel(String state) {
  final first = state.isEmpty ? '' : state[0];
  return switch (first) {
    'R' => 'đang chạy',
    'S' => 'đang chờ',
    'D' => 'chờ I/O',
    'Z' => 'zombie',
    'T' || 't' => 'tạm dừng',
    'I' => 'nhàn rỗi',
    _ => state,
  };
}

/// Danh sách máy SSH đã lưu để mở task manager của máy đó (cùng cách với Docker)
class ProcessHostsScreen extends ConsumerWidget {
  const ProcessHostsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final serverAddress = ref.watch(serverAddressProvider);
    return ProcessHostsScreenView(
      key: ValueKey(serverAddress),
      serverAddress: serverAddress,
    );
  }
}

class ProcessHostsScreenView extends StatefulWidget {
  const ProcessHostsScreenView({
    super.key,
    required this.serverAddress,
    this.ssh,
  });

  final String serverAddress;
  /// Nguồn danh sách máy SSH (mặc định dùng kết nối của app; test thay bằng bản giả)
  final SshRepository? ssh;

  @override
  State<ProcessHostsScreenView> createState() => _ProcessHostsScreenViewState();
}

class _ProcessHostsScreenViewState extends State<ProcessHostsScreenView> {
  List<SshHost>? _hosts;
  String? _loadError;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final repo = widget.ssh ?? AppDependencies.ssh;
      final hosts = await repo.fetchSshHosts(widget.serverAddress);
      if (!mounted) return;
      setState(() {
        _hosts = hosts;
        _loadError = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _loadError = 'Không tải được danh sách máy: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final scheme = context.scheme;
    final hosts = _hosts;
    return GlassScreenScaffold(
      title: 'Tiến trình',
      actions: [
        IconButton(
          tooltip: 'Tải lại',
          onPressed: () {
            setState(() {
              _hosts = null;
              _loadError = null;
            });
            _load();
          },
          icon: const Icon(Icons.refresh_rounded),
        ),
      ],
      body: _loadError != null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(_loadError!, textAlign: TextAlign.center),
              ),
            )
          : hosts == null
              ? const Center(child: ThrottledSpinner(size: 36, strokeWidth: 4))
              : hosts.isEmpty
                  ? Center(
                      child: Text(
                        'Chưa có máy SSH nào. Thêm máy trong mục SSH trước.',
                        style: textTheme.bodyMedium
                            ?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                    )
                  : ListView.separated(
                      padding: const EdgeInsets.all(12),
                      itemCount: hosts.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 6),
                      itemBuilder: (context, i) {
                        final host = hosts[i];
                        return ListTile(
                          key: ValueKey('process-host-${host.id}'),
                          leading: const Icon(Icons.memory_rounded),
                          title: Text(host.name),
                          subtitle: Text('${host.username}@${host.host}'),
                          trailing: const Icon(Icons.chevron_right_rounded),
                          onTap: () => openPanelPage(
                            context,
                            ProcessScreen(
                              hostId: host.id,
                              hostName: host.name,
                            ),
                          ),
                        );
                      },
                    ),
    );
  }
}

/// Task manager của một máy: danh sách tiến trình kèm CPU/RAM, cập nhật realtime qua socket.
/// Màn gắn với server đang kết nối: đổi địa chỉ thì dựng lại và tải lại dữ liệu.
class ProcessScreen extends ConsumerWidget {
  const ProcessScreen({
    super.key,
    required this.hostId,
    required this.hostName,
  });

  final int hostId;
  final String hostName;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final serverAddress = ref.watch(serverAddressProvider);
    return ProcessScreenView(
      key: ValueKey('$serverAddress-$hostId'),
      serverAddress: serverAddress,
      hostId: hostId,
      hostName: hostName,
      repository: AppDependencies.processes,
    );
  }
}

class ProcessScreenView extends StatefulWidget {
  const ProcessScreenView({
    super.key,
    required this.serverAddress,
    required this.hostId,
    required this.hostName,
    required this.repository,
  });

  final String serverAddress;
  final int hostId;
  final String hostName;
  final ProcessRepository repository;

  @override
  State<ProcessScreenView> createState() => _ProcessScreenViewState();
}

class _ProcessScreenViewState extends State<ProcessScreenView> {
  ProcessSnapshot? _snapshot;
  String _error = '';
  bool _loading = true;
  ProcessSort _sort = ProcessSort.cpu;
  String _query = '';
  /// Tiến trình đang gửi tín hiệu (theo PID): khóa nút và hiện "Đang dừng…"
  final Set<int> _busy = <int>{};
  StreamSubscription<ProcessSnapshotResult>? _watch;

  @override
  void initState() {
    super.initState();
    _watch = widget.repository.watchProcesses(widget.hostId).listen(_apply);
    _reload();
  }

  @override
  void dispose() {
    // Hủy đăng ký thì server ngừng chụp khi không còn người xem
    _watch?.cancel();
    super.dispose();
  }

  /// Áp dụng một kết quả đọc (REST hoặc socket). Lỗi giữ danh sách cũ và hiện thông báo.
  void _apply(ProcessSnapshotResult result) {
    if (!mounted) return;
    setState(() {
      _loading = false;
      if (result.ok && result.snapshot != null) {
        _snapshot = result.snapshot;
        _error = '';
      } else if (!result.ok) {
        _error = result.error.isEmpty ? 'Không đọc được tiến trình' : result.error;
      }
    });
  }

  Future<void> _reload() async {
    final result = await widget.repository.fetchSnapshot(
      widget.serverAddress,
      hostId: widget.hostId,
    );
    _apply(result);
  }

  Future<ProcessKillResult> _send(
    ProcessRow process,
    String signal, {
    String password = '',
  }) async {
    try {
      return await widget.repository
          .killProcess(
            widget.serverAddress,
            hostId: widget.hostId,
            pid: process.pid,
            signal: signal,
            password: password,
          )
          .timeout(_killTimeout);
    } on TimeoutException {
      return ProcessKillResult.failure(
        'Server không trả lời kịp. Danh sách sẽ được cập nhật lại.',
      );
    }
  }

  Future<void> _confirmAndKill(ProcessRow process, String signal) async {
    if (_busy.contains(process.pid)) return;
    final label = signal == 'KILL' ? 'Buộc dừng' : 'Kết thúc';
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('$label tiến trình?'),
        content: Text(
          '${process.name} (PID ${process.pid}, ${process.user}).'
          '${signal == 'KILL' ? ' Buộc dừng không cho tiến trình dọn dẹp, có thể mất dữ liệu chưa lưu.' : ''}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Hủy'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(label),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await _kill(process, signal);
  }

  Future<void> _kill(ProcessRow process, String signal) async {
    setState(() => _busy.add(process.pid));
    var result = await _send(process, signal);
    if (result.needsPassword) {
      if (!mounted) return;
      final input = await showSshPasswordDialog(
        context,
        hostName: widget.hostName,
        address: widget.serverAddress,
        kind: 'sudo',
        hint: result.error.isEmpty ? null : result.error,
      );
      if (input == null) {
        if (mounted) setState(() => _busy.remove(process.pid));
        return;
      }
      result = await _send(process, signal, password: input.password);
    }
    if (!mounted) return;
    // Đối soát: lấy danh sách thật từ server sau thao tác (không tin riêng vào sự kiện socket)
    if (result.snapshot != null) {
      _apply(ProcessSnapshotResult(ok: true, error: '', snapshot: result.snapshot));
    } else {
      await _reload();
    }
    if (!mounted) return;
    setState(() => _busy.remove(process.pid));
    final text = result.ok
        ? '${signal == 'KILL' ? 'Đã buộc dừng' : 'Đã kết thúc'} ${process.name} (PID ${process.pid})'
        : result.error;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  List<ProcessRow> _visible(ProcessSnapshot snap) {
    final q = _query.trim().toLowerCase();
    final rows = snap.processes.where((p) {
      if (q.isEmpty) return true;
      return p.name.toLowerCase().contains(q) ||
          p.command.toLowerCase().contains(q) ||
          p.user.toLowerCase().contains(q) ||
          '${p.pid}'.contains(q);
    }).toList();
    switch (_sort) {
      case ProcessSort.cpu:
        rows.sort((a, b) => b.cpuPct.compareTo(a.cpuPct));
      case ProcessSort.memory:
        rows.sort((a, b) => b.rssKb.compareTo(a.rssKb));
      case ProcessSort.pid:
        rows.sort((a, b) => a.pid.compareTo(b.pid));
    }
    return rows;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final snap = _snapshot;

    return GlassScreenScaffold(
      titleWidget: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Tiến trình · ${widget.hostName}', style: textTheme.titleSmall),
          Text(
            snap == null
                ? (_loading ? 'Đang đọc tiến trình…' : 'Chưa có dữ liệu')
                : 'Cập nhật lúc ${_clock(snap.sampledAt)} · ${snap.processes.length} tiến trình',
            style: textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ],
      ),
      actions: [
        IconButton(
          tooltip: 'Tải lại',
          onPressed: _loading ? null : () => _reload(),
          icon: const Icon(Icons.refresh_rounded),
        ),
      ],
      body: snap == null
          ? (_error.isNotEmpty
              ? _ErrorView(message: _error, onRetry: _reload)
              : const Center(child: ThrottledSpinner(size: 36, strokeWidth: 4)))
          : _buildBody(context, snap),
    );
  }

  Widget _buildBody(BuildContext context, ProcessSnapshot snap) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final rows = _visible(snap);
    // CPU tổng của máy: tổng %CPU các tiến trình chia cho số nhân (đúng tỉ lệ so với cả máy)
    // Ưu tiên số liệu tổng do máy đo; không có thì ước lượng từ các tiến trình
    final sumCpu = snap.processes.fold<double>(0, (s, p) => s + p.cpuPct);
    final cpuShare = snap.cpuTotalPct >= 0
        ? snap.cpuTotalPct
        : (snap.cpuCount > 0 ? sumCpu / snap.cpuCount : 0.0);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          child: Row(
            children: [
              Expanded(
                child: _SummaryCard(
                  label: 'CPU máy',
                  value: '${cpuShare.clamp(0, 100).toStringAsFixed(0)}%',
                  detail: '${snap.cpuCount} nhân',
                  fraction: (cpuShare / 100).clamp(0, 1).toDouble(),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: _SummaryCard(
                  label: 'RAM tiến trình',
                  value: _formatRam(snap.processRssKb),
                  detail: 'trên ${_formatRam(snap.memTotalKb)}',
                  fraction: snap.memTotalKb > 0
                      ? (snap.processRssKb / snap.memTotalKb).clamp(0, 1).toDouble()
                      : 0,
                ),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          child: _CoreMeters(cores: snap.cpuCores),
        ),
        if (_error.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
            child: Text(
              'Lần đọc gần nhất lỗi: $_error',
              style: textTheme.labelMedium?.copyWith(color: scheme.error),
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  decoration: const InputDecoration(
                    isDense: true,
                    prefixIcon: Icon(Icons.search_rounded),
                    hintText: 'Tìm theo tên, lệnh, user hoặc PID',
                  ),
                  onChanged: (v) => setState(() => _query = v),
                ),
              ),
              const SizedBox(width: 10),
              PopupMenuButton<ProcessSort>(
                tooltip: 'Sắp xếp',
                initialValue: _sort,
                onSelected: (s) => setState(() => _sort = s),
                itemBuilder: (_) => const [
                  PopupMenuItem(value: ProcessSort.cpu, child: Text('CPU giảm dần')),
                  PopupMenuItem(value: ProcessSort.memory, child: Text('RAM giảm dần')),
                  PopupMenuItem(value: ProcessSort.pid, child: Text('PID tăng dần')),
                ],
                child: Chip(
                  avatar: const Icon(Icons.sort_rounded, size: 16),
                  label: Text(switch (_sort) {
                    ProcessSort.cpu => 'CPU',
                    ProcessSort.memory => 'RAM',
                    ProcessSort.pid => 'PID',
                  }),
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: rows.isEmpty
              ? Center(
                  child: Text(
                    _query.trim().isEmpty
                        ? 'Không có tiến trình nào'
                        : 'Không có tiến trình khớp "${_query.trim()}"',
                    style: textTheme.bodyMedium
                        ?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                )
              : ListView.builder(
                  padding: const EdgeInsets.fromLTRB(12, 4, 12, 16),
                  itemCount: rows.length,
                  itemBuilder: (context, i) {
                    final p = rows[i];
                    return _ProcessTile(
                      key: ValueKey('process-${p.pid}'),
                      process: p,
                      cpuCount: snap.cpuCount,
                      busy: _busy.contains(p.pid),
                      onSignal: (signal) => _confirmAndKill(p, signal),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

/// Mỗi nhân CPU một thanh riêng kèm %, kiểu htop. Danh sách cao quá thì cuộn trong khung này.
class _CoreMeters extends StatelessWidget {
  const _CoreMeters({required this.cores});

  final List<CpuCore> cores;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    if (cores.isEmpty) {
      return Text(
        'Không có số liệu CPU theo nhân trên máy này',
        style: textTheme.labelMedium?.copyWith(color: scheme.onSurfaceVariant),
      );
    }
    return DecoratedBox(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 180),
          child: SingleChildScrollView(
            child: Wrap(
              spacing: 16,
              runSpacing: 6,
              children: [
                for (final core in cores) _CoreMeter(core: core),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _CoreMeter extends StatelessWidget {
  const _CoreMeter({required this.core});

  final CpuCore core;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final pct = core.usagePct.clamp(0, 100).toDouble();
    final color = pct >= 90
        ? scheme.error
        : pct >= 70
            ? context.status.warning
            : scheme.primary;
    return SizedBox(
      width: 200,
      child: Row(
        children: [
          SizedBox(
            width: 26,
            child: Text(
              '${core.index}',
              style: textTheme.labelMedium?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ),
          Expanded(
            child: LinearProgressIndicator(
              value: pct / 100,
              minHeight: 8,
              color: color,
              backgroundColor: scheme.surfaceContainerHighest,
            ),
          ),
          SizedBox(
            width: 52,
            child: Text(
              '${pct.toStringAsFixed(1)}%',
              textAlign: TextAlign.end,
              style: textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }
}

class _SummaryCard extends StatelessWidget {
  const _SummaryCard({
    required this.label,
    required this.value,
    required this.detail,
    required this.fraction,
  });

  final String label;
  final String value;
  final String detail;
  final double fraction;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label, style: textTheme.labelMedium?.copyWith(color: scheme.onSurfaceVariant)),
            const SizedBox(height: 2),
            Text(value, style: textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
            const SizedBox(height: 6),
            LinearProgressIndicator(value: fraction, minHeight: 4),
            const SizedBox(height: 4),
            Text(detail, style: textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant)),
          ],
        ),
      ),
    );
  }
}

class _ProcessTile extends StatelessWidget {
  const _ProcessTile({
    super.key,
    required this.process,
    required this.cpuCount,
    required this.busy,
    required this.onSignal,
  });

  final ProcessRow process;
  final int cpuCount;
  final bool busy;
  final ValueChanged<String> onSignal;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final p = process;
    // Tỉ lệ thanh CPU: so với cả máy (một nhân = 100% / số nhân)
    final cpuFraction = cpuCount > 0
        ? (p.cpuPct / cpuCount / 100).clamp(0, 1).toDouble()
        : 0.0;

    return Card(
      margin: const EdgeInsets.only(bottom: 6),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          p.name,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        'PID ${p.pid} · ${p.user} · ${_stateLabel(p.state)}',
                        style: textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                    ],
                  ),
                  Text(
                    p.command,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                  const SizedBox(height: 6),
                  LinearProgressIndicator(value: cpuFraction, minHeight: 3),
                ],
              ),
            ),
            const SizedBox(width: 10),
            SizedBox(
              width: 92,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text(
                    'CPU ${p.cpuPct.toStringAsFixed(1)}%',
                    style: textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w600),
                  ),
                  Text(
                    'RAM ${_formatRam(p.rssKb)}',
                    style: textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                  Text(
                    '${p.memPct.toStringAsFixed(1)}% · ${_formatElapsed(p.elapsedSecs)}',
                    style: textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                ],
              ),
            ),
            if (busy)
              Padding(
                padding: const EdgeInsets.only(left: 8),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const ThrottledSpinner(size: 16, strokeWidth: 2),
                    const SizedBox(width: 6),
                    Text('Đang dừng…', style: textTheme.labelSmall),
                  ],
                ),
              )
            else
              PopupMenuButton<String>(
                tooltip: 'Tác vụ',
                onSelected: onSignal,
                itemBuilder: (_) => const [
                  PopupMenuItem(value: 'TERM', child: Text('Kết thúc (TERM)')),
                  PopupMenuItem(value: 'KILL', child: Text('Buộc dừng (KILL)')),
                ],
              ),
          ],
        ),
      ),
    );
  }
}

class _ErrorView extends StatelessWidget {
  const _ErrorView({required this.message, required this.onRetry});

  final String message;
  final Future<void> Function() onRetry;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(message, textAlign: TextAlign.center, style: textTheme.bodyMedium),
            const SizedBox(height: 12),
            OutlinedButton(onPressed: () => onRetry(), child: const Text('Thử lại')),
          ],
        ),
      ),
    );
  }
}

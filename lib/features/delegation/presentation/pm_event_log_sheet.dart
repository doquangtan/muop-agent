import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/delegation/presentation/pm_event_row.dart';

/// Mở bảng **Nhật ký sự kiện** dạng modal bottom sheet.
Future<void> showPmEventLogSheet(
  BuildContext context, {
  required String serverAddress,
  required String parentConversationId,
  String? planId,
  DelegationRepository repository = const DelegationRepository(),
  Stream<dynamic>? eventStream,
  Stream<void>? connectEvents,
  List<PmEvent> initialEvents = const [],
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => PmEventLogSheet(
      serverAddress: serverAddress,
      parentConversationId: parentConversationId,
      planId: planId,
      repository: repository,
      eventStream: eventStream,
      connectEvents: connectEvents,
      initialEvents: initialEvents,
    ),
  );
}

/// Bảng **Nhật ký sự kiện** PM: hiện danh sách sự kiện theo thời gian, cập nhật realtime qua
/// socket `pm:event` và đối soát bằng REST GET khi mở, khi bấm làm mới, hoặc khi socket nối lại.
/// Không dùng Timer polling.
class PmEventLogSheet extends StatefulWidget {
  const PmEventLogSheet({
    super.key,
    required this.serverAddress,
    required this.parentConversationId,
    this.planId,
    this.repository = const DelegationRepository(),
    this.eventStream,
    this.connectEvents,
    this.initialEvents = const [],
  });

  final String serverAddress;
  final String parentConversationId;
  final String? planId;
  final DelegationRepository repository;
  final Stream<dynamic>? eventStream;
  final Stream<void>? connectEvents;
  final List<PmEvent> initialEvents;

  @override
  State<PmEventLogSheet> createState() => _PmEventLogSheetState();
}

class _PmEventLogSheetState extends State<PmEventLogSheet> {
  List<PmEvent> _events = const [];
  bool _loading = true;
  bool _refreshing = false;
  String _error = '';
  StreamSubscription<PmEvent>? _eventSub;
  StreamSubscription<void>? _reconnectSub;

  @override
  void initState() {
    super.initState();
    _events = _filterEvents(widget.initialEvents);
    if (_events.isNotEmpty) {
      _loading = false;
    }
    _subscribe();
    unawaited(_reconcile());
  }

  @override
  void didUpdateWidget(covariant PmEventLogSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.parentConversationId != widget.parentConversationId ||
        oldWidget.serverAddress != widget.serverAddress ||
        oldWidget.planId != widget.planId) {
      _eventSub?.cancel();
      _reconnectSub?.cancel();
      _subscribe();
      unawaited(_reconcile());
    }
  }

  List<PmEvent> _filterEvents(Iterable<PmEvent> source) {
    final planFilter = (widget.planId ?? '').trim();
    if (planFilter.isEmpty) return mergePmEvents(const [], source);
    return mergePmEvents(
      const [],
      source.where((e) => e.planId.isEmpty || e.planId == planFilter),
    );
  }

  void _subscribe() {
    _eventSub = widget.repository
        .watchPmEvents(
          parentConversationId: widget.parentConversationId,
          rawStream: widget.eventStream,
        )
        .listen((event) {
          if (!mounted) return;
          final planFilter = (widget.planId ?? '').trim();
          if (planFilter.isNotEmpty &&
              event.planId.isNotEmpty &&
              event.planId != planFilter) {
            return;
          }
          setState(() {
            _events = mergePmEvents(_events, [event]);
            _loading = false;
          });
        });
    _reconnectSub = widget.repository
        .watchReconnect(connectEvents: widget.connectEvents)
        .listen((_) {
          if (!mounted) return;
          unawaited(_reconcile());
        });
  }

  Future<void> _reconcile() async {
    if (_refreshing) return;
    setState(() {
      _refreshing = true;
      if (_events.isEmpty) _loading = true;
      _error = '';
    });
    final res = await widget.repository.fetchEvents(
      widget.serverAddress,
      parentConversationId: widget.parentConversationId,
    );
    if (!mounted) return;
    if (!res.ok) {
      setState(() {
        _loading = false;
        _refreshing = false;
        _error = res.error ?? 'Không tải được nhật ký sự kiện PM.';
      });
      return;
    }
    setState(() {
      _loading = false;
      _refreshing = false;
      _error = '';
      _events = _filterEvents(mergePmEvents(_events, res.events));
    });
  }

  @override
  void dispose() {
    _eventSub?.cancel();
    _reconnectSub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;

    return SafeArea(
      key: const Key('pm-event-log-sheet'),
      child: DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.65,
        maxChildSize: 0.92,
        builder: (_, controller) => Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 0, 10, 8),
              child: Row(
                children: [
                  Icon(Icons.history_rounded, size: 20, color: scheme.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          'Nhật ký sự kiện',
                          style: textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        Text(
                          _refreshing
                              ? 'Đang đối soát…'
                              : '${_events.length} sự kiện',
                          style: textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    key: const Key('pm-event-log-refresh'),
                    tooltip: 'Làm mới nhật ký',
                    onPressed: _refreshing ? null : _reconcile,
                    icon: _refreshing
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: ThrottledSpinner(strokeWidth: 2),
                          )
                        : const Icon(Icons.refresh_rounded, size: 20),
                  ),
                ],
              ),
            ),
            if (_error.isNotEmpty)
              Container(
                key: const Key('pm-event-log-error'),
                width: double.infinity,
                margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: scheme.errorContainer,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.error_outline_rounded,
                      size: 16,
                      color: scheme.onErrorContainer,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _error,
                        style: textTheme.bodySmall?.copyWith(
                          color: scheme.onErrorContainer,
                        ),
                      ),
                    ),
                    TextButton(
                      key: const Key('pm-event-log-retry'),
                      onPressed: _refreshing ? null : _reconcile,
                      child: const Text('Thử lại'),
                    ),
                  ],
                ),
              ),
            Expanded(child: _buildBody(context, controller)),
          ],
        ),
      ),
    );
  }

  Widget _buildBody(BuildContext context, ScrollController controller) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;

    if (_loading && _events.isEmpty) {
      return const Center(
        key: Key('pm-event-log-loading'),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            ThrottledSpinner(size: 18, strokeWidth: 2),
            SizedBox(width: 10),
            Flexible(child: Text('Đang tải nhật ký sự kiện…')),
          ],
        ),
      );
    }

    if (_events.isEmpty) {
      return Center(
        key: const Key('pm-event-log-empty'),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.event_note_outlined,
                size: 28,
                color: scheme.onSurfaceVariant,
              ),
              const SizedBox(height: 8),
              Text(
                'Chưa có sự kiện PM nào.',
                style: textTheme.bodyMedium?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      );
    }

    return ListView.separated(
      key: const Key('pm-event-log-list'),
      controller: controller,
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
      itemCount: _events.length,
      separatorBuilder: (_, _) => const SizedBox(height: 6),
      itemBuilder: (_, index) => PmEventRow(event: _events[index]),
    );
  }
}

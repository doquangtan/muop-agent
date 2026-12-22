part of '../chat_canvas_view.dart';

extension _CanvasExtTurns on _ChatCanvasViewState {
  static final RegExp _codeBlockRegex = RegExp(
    r'```([^\n`]*)\r?\n([\s\S]*?)```',
  );
  static final RegExp _paragraphSplitRegex = RegExp(r'\n\s*\n');

  List<_ParsedResponseSegment> _parseResponseIntoGranularSegments(String raw) {
    final cached = _segmentCache[raw];
    if (cached != null) return cached;

    final result = <_ParsedResponseSegment>[];
    int lastEnd = 0;

    void addTextParagraphs(String textChunk) {
      final trimmed = textChunk.trim();
      if (trimmed.isEmpty) return;
      // Chia các đoạn văn dài theo dòng trống (\n\n) để ListView виртуал hóa từng đoạn mượt mà
      final paragraphs = trimmed.split(_paragraphSplitRegex);
      final buffer = StringBuffer();
      for (final p in paragraphs) {
        if (buffer.length + p.length > 420 && buffer.isNotEmpty) {
          result.add(
            _ParsedResponseSegment(
              isCode: false,
              language: '',
              text: buffer.toString().trim(),
            ),
          );
          buffer.clear();
        }
        if (buffer.isNotEmpty) buffer.write('\n\n');
        buffer.write(p.trim());
      }
      if (buffer.isNotEmpty) {
        result.add(
          _ParsedResponseSegment(
            isCode: false,
            language: '',
            text: buffer.toString().trim(),
          ),
        );
      }
    }

    for (final match in _codeBlockRegex.allMatches(raw)) {
      if (match.start > lastEnd) {
        addTextParagraphs(raw.substring(lastEnd, match.start));
      }
      result.add(
        _ParsedResponseSegment(
          isCode: true,
          language: (match.group(1) ?? '').trim(),
          text: (match.group(2) ?? '').trimRight(),
        ),
      );
      lastEnd = match.end;
    }

    if (lastEnd < raw.length) {
      addTextParagraphs(raw.substring(lastEnd));
    }

    if (_segmentCache.length > 150) {
      _segmentCache.clear();
    }
    _segmentCache[raw] = result;
    return result;
  }

  /// Đếm số lượt hội thoại mà không cần nhóm file (dùng khi phân trang cuộn).
  int _countTurnGroups(List<AgentStep> steps) {
    if (steps.isEmpty) return 0;
    int count = 0;
    bool hasOpenGroup = false;
    for (final step in steps) {
      if (step.type == 'USER_INPUT') {
        if (hasOpenGroup) count++;
        hasOpenGroup = true;
      } else {
        // PM_EVENT và các bước không phải USER_INPUT luôn nằm trong lượt AI.
        hasOpenGroup = true;
      }
    }
    if (hasOpenGroup) count++;
    return count;
  }

  List<_ChatTurnGroup> _buildTurnGroups(
    List<AgentStep> steps,
    List<FileTouchRecord> allFileTouches,
  ) {
    final groups = <_ChatTurnGroup>[];
    final touchesByStep = <int, List<FileTouchRecord>>{};
    for (final f in allFileTouches) {
      (touchesByStep[f.stepIndex] ??= []).add(f);
    }

    AgentStep? currentUser;
    var currentAgentSteps = <AgentStep>[];

    void flushGroup() {
      if (currentUser == null && currentAgentSteps.isEmpty) return;
      final matchedTouches = <FileTouchRecord>[];
      for (final s in currentAgentSteps) {
        final list = touchesByStep[s.stepIndex];
        if (list != null) {
          matchedTouches.addAll(list);
        }
      }
      // Khóa ổn định theo stepIndex đầu tiên của lượt: nạp thêm lịch sử cũ ở đầu
      // không làm dịch key hay trạng thái mở rộng của các lượt đang hiển thị.
      final stableTurnId =
          currentUser?.stepIndex ?? currentAgentSteps.first.stepIndex;
      groups.add(
        _ChatTurnGroup(
          turnIndex: stableTurnId,
          userStep: currentUser,
          agentSteps: currentAgentSteps,
          groupedFiles: GroupedFileChange.groupRecords(matchedTouches),
        ),
      );
    }

    for (final step in steps) {
      if (step.type == 'USER_INPUT') {
        flushGroup();
        currentUser = step;
        currentAgentSteps = <AgentStep>[];
      } else if (step.type == 'PM_EVENT') {
        // Sự kiện vòng lặp PM thuộc lượt AI, không tạo bong bóng người dùng.
        currentAgentSteps.add(step);
      } else {
        currentAgentSteps.add(step);
      }
    }
    flushGroup();

    for (var i = 0; i + 1 < groups.length; i++) {
      groups[i].nextTurnStart = groups[i + 1].userStep?.createdAt;
    }
    return groups;
  }

  /// Phân tách toàn bộ các lượt hội thoại thành danh sách phẳng (`List<_ChatFlatBlock>`)
  /// theo thứ tự từ dưới đáy đi lên (`reverse: true`) để ListView.builder chỉ render
  /// đúng những mảnh nhỏ đang nằm trong khung nhìn.
  List<_ChatFlatBlock> _buildFlatBlocks({
    required List<_ChatTurnGroup> visibleTurns,
    required int remainingOlderTurns,
    required int totalTurnsCount,
  }) {
    final blocks = <_ChatFlatBlock>[];
    final stream = widget.activeStream;
    final streamRunning = stream != null && stream.isRunning;
    // Khi session đang chạy, thinking của stream nằm bên trong thẻ AI của lượt mới nhất
    final liveAttached =
        streamRunning &&
        visibleTurns.isNotEmpty &&
        widget.session?.status == AgentStatus.running;

    // Stream chưa gắn được vào lượt nào (hoặc có lỗi): thẻ AI đứng riêng ở đáy danh sách
    if (stream != null &&
        (streamRunning || stream.error.isNotEmpty) &&
        !liveAttached) {
      blocks.add(
        _ChatFlatBlock(
          kind: _ChatBlockKind.liveStreaming,
          keyId: 'stream_${stream.conversationId}',
          stream: stream,
        ),
      );
    }

    // Tin vừa gửi (chưa có trong lịch sử trên máy chủ) nằm ngay trên thẻ AI đang stream của nó
    final outgoingNow = visibleOutgoing(
      widget.outgoingMessages,
      widget.session?.steps ?? const <AgentStep>[],
      DateTime.now(),
    );
    for (final message in outgoingNow.reversed) {
      blocks.add(
        _ChatFlatBlock(
          kind: _ChatBlockKind.outgoingBubble,
          keyId: 'outgoing_${message.id}',
          outgoing: message,
        ),
      );
    }

    // Duyệt từ mới nhất đến cũ nhất (ListView reverse: block push trước nằm dưới cùng)
    for (int i = visibleTurns.length - 1; i >= 0; i--) {
      final turn = visibleTurns[i];
      final isNewestTurn = i == visibleTurns.length - 1;

      blocks.add(
        _ChatFlatBlock(
          kind: _ChatBlockKind.turnSpacing,
          keyId: 'space_${turn.turnIndex}',
        ),
      );

      // Thẻ phản hồi AI của lượt: tool action (trên giữa), nội dung (trái), file thay đổi (dưới)
      final hasAiContent =
          turn.finalAgentResponse.isNotEmpty ||
          turn.agentSteps.isNotEmpty ||
          turn.groupedFiles.isNotEmpty ||
          (isNewestTurn && liveAttached);
      if (hasAiContent) {
        blocks.add(
          _ChatFlatBlock(
            kind: _ChatBlockKind.aiTurnCard,
            keyId: 'ai_${turn.turnIndex}',
            turn: turn,
            isLastTurn: isNewestTurn,
          ),
        );
      }

      // (Trên cùng của lượt): Bong bóng câu hỏi của User
      if (turn.userStep != null) {
        blocks.add(
          _ChatFlatBlock(
            kind: _ChatBlockKind.userPromptBubble,
            keyId: 'user_${turn.turnIndex}',
            turn: turn,
          ),
        );
      }
    }

    // 3. Banner phân trang tải thêm các lượt hội thoại cũ ở đỉnh danh sách
    final hasMoreLocal = remainingOlderTurns > 0;
    final canFetchServer =
        widget.onLoadOlderHistory != null && !_hasLoadedAllServerHistory;

    if (hasMoreLocal || canFetchServer || _isLoadingMoreTurns) {
      blocks.add(
        _ChatFlatBlock(
          kind: _ChatBlockKind.loadMoreBanner,
          keyId: 'load_more_banner',
          remainingCount: remainingOlderTurns,
          loadedCount: visibleTurns.length,
          totalTurnsCount: totalTurnsCount,
        ),
      );
    }

    return blocks;
  }

  /// Đổi id model thô thành nhãn đọc tự nhiên: tra bảng [widget.modelLabels] trước,
  /// sau đó định dạng `claude-*` / `gemini-*`. Model máy phụ (`peer:`) giữ thêm tên máy.
  String _formatResponseModel(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return trimmed;
    final peer = isPeerModel(trimmed);
    final id = remoteModelId(trimmed);
    String base = '';
    for (final prefix in const ['', 'agy:', 'claude-cli:', 'codex:']) {
      final key = peer ? toPeerModelId('$prefix$id') : '$prefix$id';
      final label = widget.modelLabels[key] ?? widget.modelLabels['$prefix$id'];
      if (label != null && label.isNotEmpty) {
        base = label;
        break;
      }
    }
    if (base.isEmpty) {
      if (id == 'agy') {
        base = 'Antigravity';
      } else if (id == 'claude-cli') {
        base = 'Claude Code';
      } else if (id == 'codex' || id == 'codex-cli') {
        base = 'Codex';
      } else if (id.startsWith('codex:')) {
        base = id.substring('codex:'.length);
      } else if (id.startsWith('claude-')) {
        final parts = id.split('-');
        if (parts.length < 2) {
          base = id;
        } else {
          final family = parts[1].isEmpty
              ? ''
              : parts[1][0].toUpperCase() + parts[1].substring(1);
          final version = parts
              .skip(2)
              .where(
                (p) => p.isNotEmpty && p.length <= 2 && int.tryParse(p) != null,
              )
              .join('.');
          base = version.isEmpty ? 'Claude $family' : 'Claude $family $version';
        }
      } else if (id.startsWith('gemini-')) {
        final parts = id.split('-');
        base = parts
            .where((p) => p.isNotEmpty)
            .map((p) => p[0].toUpperCase() + p.substring(1))
            .join(' ');
      } else {
        base = id;
      }
    }
    if (!peer) return base;
    final host = widget.peerHost.trim();
    return host.isEmpty ? '$base · máy phụ' : '$base · $host';
  }

  String _lastLinesOf(String text, int count) {
    final trimmed = text.trimRight();
    final lines = trimmed.split('\n');
    if (lines.length <= count) return trimmed;
    return lines.sublist(lines.length - count).join('\n');
  }
}

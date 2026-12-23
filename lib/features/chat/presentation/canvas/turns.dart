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

  int _deepValueSignature(Object? value, [int depth = 0]) {
    if (value == null) return 0;
    if (depth > 6) return value.hashCode;
    if (value is Map) {
      var acc = value.length;
      for (final entry in value.entries) {
        acc = Object.hash(
          acc,
          entry.key,
          _deepValueSignature(entry.value, depth + 1),
        );
      }
      return acc;
    }
    if (value is Iterable) {
      return Object.hashAll(
        value.map((item) => _deepValueSignature(item, depth + 1)),
      );
    }
    return value.hashCode;
  }

  int _toolCallSignature(ToolCallInfo tool) => Object.hash(
    tool.name,
    tool.summaryLabel,
    tool.targetPath,
    tool.repoTag,
    tool.resultBrief,
    _deepValueSignature(tool.args),
  );

  /// Chữ ký nội dung đầy đủ của một bước (bao gồm nội dung chữ, thinking, trạng thái, tool call,
  /// token, model và ảnh) để bước ở giữa hoặc đổi nội dung cùng độ dài luôn làm mới đúng lượt.
  int _stepRenderSignature(AgentStep step) => Object.hash(
    step.stepIndex,
    step.source,
    step.type,
    step.status,
    step.createdAt.microsecondsSinceEpoch,
    step.content,
    step.thinking,
    Object.hashAll(step.toolCalls.map(_toolCallSignature)),
    step.inputTokens,
    step.outputTokens,
    step.cacheReadTokens,
    step.agentName,
    step.phase,
    step.vietnameseTitle,
    step.vietnameseDetail,
    step.model,
    step.modelEffort,
    step.provider,
    step.imageCount,
    Object.hashAll(step.imageUrls),
  );

  int _stepsListSignature(List<AgentStep> steps) => Object.hash(
    steps.length,
    Object.hashAll(steps.map(_stepRenderSignature)),
  );

  int _fileTouchSignature(FileTouchRecord record) => Object.hash(
    record.path,
    record.action,
    record.repo,
    record.agentName,
    record.stepIndex,
    record.timestamp.microsecondsSinceEpoch,
    record.addedLines,
    record.removedLines,
    record.diffPreview,
    record.source,
  );

  int _filesTouchedSignature(List<FileTouchRecord> files) =>
      Object.hash(files.length, Object.hashAll(files.map(_fileTouchSignature)));

  int _outgoingMessagesSignature(List<OutgoingMessage> messages) => Object.hash(
    messages.length,
    Object.hashAll(
      messages.map(
        (m) => Object.hash(
          m.id,
          m.status,
          m.error,
          m.text,
          m.imageCount,
          m.targetKey,
          m.conversationId,
          m.rootId,
          m.delivery,
          m.draftId,
          m.serverAddress,
        ),
      ),
    ),
  );

  String _turnStableKey(_ChatTurnGroup turn) {
    final anchor = turn.userStep ?? turn.agentSteps.first;
    return stepKey(anchor);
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

    final seenTurnKeys = <String>{};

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
      // Khóa ổn định theo bước đầu tiên của lượt: nạp thêm lịch sử cũ ở đầu
      // không làm dịch key hay trạng thái mở rộng của các lượt đang hiển thị.
      final anchor = currentUser ?? currentAgentSteps.first;
      final stableTurnId = anchor.stepIndex;
      final stableKey = stepKey(anchor);
      final turnVersion = Object.hash(
        currentUser == null ? 0 : _stepRenderSignature(currentUser),
        Object.hashAll(currentAgentSteps.map(_stepRenderSignature)),
        Object.hashAll(matchedTouches.map(_fileTouchSignature)),
      );
      seenTurnKeys.add(stableKey);
      final cached = _turnGroupCache[stableKey];
      if (cached != null && cached.version == turnVersion) {
        groups.add(cached.group);
        return;
      }
      final group = _ChatTurnGroup(
        turnIndex: stableTurnId,
        userStep: currentUser,
        agentSteps: currentAgentSteps,
        groupedFiles: GroupedFileChange.groupRecords(matchedTouches),
      );
      _turnGroupCache[stableKey] = (version: turnVersion, group: group);
      groups.add(group);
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

    _turnGroupCache.removeWhere((key, _) => !seenTurnKeys.contains(key));

    for (var i = 0; i < groups.length; i++) {
      groups[i].nextTurnStart = i + 1 < groups.length
          ? groups[i + 1].userStep?.createdAt
          : null;
    }
    return groups;
  }

  bool _isWaitingForPrompt(
    List<OutgoingMessage> outgoing,
    ChatTurnStreamState? stream,
  ) {
    final streamPrompt = stream?.userPrompt.trim() ?? '';
    return outgoing.any(
      (m) =>
          m.status != OutgoingStatus.failed &&
          (m.delivery.isEmpty ||
              (m.delivery == 'followUp' &&
                  streamPrompt.isNotEmpty &&
                  streamPrompt == m.text.trim())),
    );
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
    final outgoingNow = visibleOutgoing(
      widget.outgoingMessages,
      widget.session?.steps ?? const <AgentStep>[],
      DateTime.now(),
      turnRunning: _isConversationTurnRunning,
    );
    // Khi bước người dùng chưa có trong lịch sử, lượt cuối vẫn là lượt cũ.
    // Đặt stream dưới tin tạm thay vì ghi đè câu trả lời trước đó.
    final waitingForPrompt = _isWaitingForPrompt(outgoingNow, stream);
    final liveAttached =
        streamRunning &&
        !waitingForPrompt &&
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
      final turnKey = _turnStableKey(turn);

      blocks.add(
        _ChatFlatBlock(
          kind: _ChatBlockKind.turnSpacing,
          keyId: 'space_$turnKey',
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
            keyId: 'ai_$turnKey',
            turn: turn,
            isLastTurn: isNewestTurn,
            waitingForNewTurn: isNewestTurn && waitingForPrompt,
            stream: isNewestTurn && liveAttached ? stream : null,
          ),
        );
      }

      // (Trên cùng của lượt): Bong bóng câu hỏi của User
      if (turn.userStep != null) {
        blocks.add(
          _ChatFlatBlock(
            kind: _ChatBlockKind.userPromptBubble,
            keyId: 'user_$turnKey',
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

  String _formatResponseModel(String raw, String effort) {
    final label = formatModelDisplay(
      raw,
      labels: widget.modelLabels,
      effortLevels: resolveEffortLevels(widget.effortLevels),
      explicitEffort: effort,
    );
    if (!isPeerModel(raw)) return label;
    final host = widget.peerHost.trim();
    return host.isEmpty ? '$label · máy phụ' : '$label · $host';
  }

  String _lastLinesOf(String text, int count) {
    final trimmed = text.trimRight();
    final lines = trimmed.split('\n');
    if (lines.length <= count) return trimmed;
    return lines.sublist(lines.length - count).join('\n');
  }
}

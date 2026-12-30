import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/asr/data/hybrid_asr_repository.dart';
import 'package:muop_agent/features/asr/data/local_asr_isolate.dart';
import 'package:muop_agent/features/asr/data/local_asr_model_store.dart';
import 'package:muop_agent/features/asr/data/local_asr_repository.dart';
import 'package:muop_agent/features/asr/data/tinyasr_ffi_bindings.dart';
import 'package:muop_agent/features/asr/data/tinyasr_ffi_bindings_io.dart'
    show TinyAsrVersionC, TinyAsrVersionDart;
import 'package:muop_agent/features/asr/domain/asr_entities.dart';
import 'package:muop_agent/features/asr/domain/asr_execution_mode.dart';
import 'package:muop_agent/features/asr/domain/asr_repository.dart';

const _serverAddress = 'asr.example.test:8787';

class _ModeStore extends Fake implements LocalAsrModelStore {
  _ModeStore([this.savedMode]);

  AsrExecutionMode? savedMode;

  @override
  Future<AsrExecutionMode?> loadPreferredMode() async => savedMode;

  @override
  Future<void> savePreferredMode(AsrExecutionMode mode) async {
    savedMode = mode;
  }
}

class _RecordingRepository extends Fake implements AsrRepository {
  _RecordingRepository(this.source);

  final String source;
  final fetchAddresses = <String>[];
  final startLanguages = <String?>[];
  final stoppedIds = <String>[];
  final statuses = StreamController<AsrStatus>.broadcast();
  late final status = AsrStatus.fromJson({
    'languageLabel': source,
    'ready': true,
  });
  AsrStartResult? startFailure;

  @override
  Stream<AsrStatus> get statusStream => statuses.stream;

  @override
  Future<AsrStatus> fetchStatus(String serverAddress) async {
    fetchAddresses.add(serverAddress);
    return status;
  }

  @override
  Future<AsrStartResult> startSession({String? language}) async {
    startLanguages.add(language);
    return startFailure ??
        AsrStartResult(
          ok: true,
          sessionId: '$source-${startLanguages.length}',
          language: language ?? 'vi',
        );
  }

  @override
  Future<AsrStopResult> stopSession(String sessionId) async {
    stoppedIds.add(sessionId);
    return AsrStopResult(ok: true, sessionId: sessionId, text: source);
  }
}

class _LocalRepository extends _RecordingRepository
    implements LocalAsrRepository {
  _LocalRepository({required this.isLocalSupported}) : super('local');

  @override
  final bool isLocalSupported;
}

void main() {
  group('TinyAsrTranscriptAccumulator', () {
    test(
      'combines open and tail, joins punctuation and replaces committed text',
      () {
        final accumulator = TinyAsrTranscriptAccumulator();
        expect(
          accumulator.applyJson('''[
        {"type":"partial","open":[{"text":"Xin"}],
         "tail":[{"text":"chào"},{"text":"?","join":true}]}
      ]'''),
          isTrue,
        );
        expect(accumulator.transcript, (
          committed: '',
          partial: 'Xin chào?',
          combined: 'Xin chào?',
        ));

        expect(
          accumulator.applyJson('''[
        {"type":"commit","words":[{"text":"Xin"},{"text":"chào"}]},
        {"type":"commit","words":[{"text":",","join":true}]},
        {"type":"partial","open":[{"text":"thế"}],"tail":[{"text":"giới"}]}
      ]'''),
          isTrue,
        );
        expect(accumulator.transcript, (
          committed: 'Xin chào,',
          partial: 'thế giới',
          combined: 'Xin chào, thế giới',
        ));

        final beforeEou = accumulator.transcript;
        expect(accumulator.applyJson('[{"type":"eou"}]'), isFalse);
        expect(accumulator.transcript, beforeEou);

        expect(
          accumulator.applyJson('''[
        {"type":"replace","words":[{"text":"Chào"},{"text":"bạn"},
         {"text":"!","join":true}]}
      ]'''),
          isTrue,
        );
        expect(accumulator.transcript, (
          committed: 'Chào bạn!',
          partial: '',
          combined: 'Chào bạn!',
        ));
      },
    );

    test(
      'clears a draft on commit even when the combined text is identical',
      () {
        final accumulator = TinyAsrTranscriptAccumulator();
        expect(
          accumulator.applyJson('''[
        {"type":"partial","open":[{"text":"Chào"}],"tail":[]}
      ]'''),
          isTrue,
        );
        expect(
          accumulator.applyJson('''[
        {"type":"commit","words":[{"text":"Chào"}]}
      ]'''),
          isFalse,
        );
        expect(accumulator.transcript, (
          committed: 'Chào',
          partial: '',
          combined: 'Chào',
        ));
      },
    );

    test('ignores malformed JSON and unrelated events', () {
      final accumulator = TinyAsrTranscriptAccumulator();
      accumulator.applyJson('[{"type":"commit","words":[{"text":"Chào"}]}]');
      final initial = accumulator.transcript;
      for (final json in [
        null,
        '',
        '{',
        '{}',
        '[]',
        '[1,{"type":"unknown"}]',
      ]) {
        expect(accumulator.applyJson(json), isFalse, reason: '$json');
        expect(accumulator.transcript, initial);
      }
    });
  });

  group('HybridAsrRepository', () {
    late _LocalRepository local;
    late _RecordingRepository remote;
    late _ModeStore store;

    HybridAsrRepository makeRepository({
      required bool localSupported,
      AsrExecutionMode? savedMode,
    }) {
      local = _LocalRepository(isLocalSupported: localSupported);
      remote = _RecordingRepository('server');
      store = _ModeStore(savedMode);
      addTearDown(local.statuses.close);
      addTearDown(remote.statuses.close);
      return HybridAsrRepository(local: local, remote: remote, store: store);
    }

    test(
      'routes calls and one status subscription across local, server, local',
      () async {
        final repo = makeRepository(localSupported: true);
        final received = <AsrStatus>[];
        addTearDown(repo.statusStream.listen(received.add).cancel);
        expect(repo.isLocalSupported, isTrue);
        expect(repo.mode, AsrExecutionMode.local);

        Future<void> expectRoute({
          required _RecordingRepository active,
          required _RecordingRepository inactive,
          required String language,
        }) async {
          final previousFetches = inactive.fetchAddresses.length;
          final previousStarts = inactive.startLanguages.length;
          final previousStops = inactive.stoppedIds.length;
          expect(await repo.fetchStatus(_serverAddress), same(active.status));
          expect(active.fetchAddresses.last, _serverAddress);
          final started = await repo.startSession(language: language);
          expect(started.ok, isTrue);
          expect(started.language, language);
          expect(active.startLanguages.last, language);
          final stopped = await repo.stopSession(started.sessionId);
          expect(stopped.ok, isTrue);
          expect(stopped.sessionId, started.sessionId);
          expect(stopped.text, active.source);
          expect(active.stoppedIds.last, started.sessionId);
          expect(inactive.fetchAddresses, hasLength(previousFetches));
          expect(inactive.startLanguages, hasLength(previousStarts));
          expect(inactive.stoppedIds, hasLength(previousStops));

          final prior = List<AsrStatus>.of(received);
          inactive.statuses.add(inactive.status);
          active.statuses.add(active.status);
          // Broadcast controllers deliver through microtasks.
          await Future<void>.delayed(Duration.zero);
          expect(received, [...prior, active.status]);
        }

        await expectRoute(active: local, inactive: remote, language: 'vi');
        await repo.setMode(
          AsrExecutionMode.server,
          serverAddress: _serverAddress,
        );
        expect(repo.mode, AsrExecutionMode.server);
        expect(store.savedMode, AsrExecutionMode.server);
        await Future<void>.delayed(Duration.zero);
        expect(received, [local.status, remote.status]);
        await expectRoute(active: remote, inactive: local, language: 'en');

        await repo.setMode(
          AsrExecutionMode.local,
          serverAddress: _serverAddress,
        );
        expect(repo.mode, AsrExecutionMode.local);
        expect(store.savedMode, AsrExecutionMode.local);
        await Future<void>.delayed(Duration.zero);
        expect(received, [
          local.status,
          remote.status,
          remote.status,
          local.status,
        ]);
        await expectRoute(active: local, inactive: remote, language: 'ja');
      },
    );

    test(
      'keeps a live session with its original repository when the mode changes',
      () async {
        final repo = makeRepository(localSupported: true);
        final started = await repo.startSession();
        expect(started.ok, isTrue);
        await repo.setMode(
          AsrExecutionMode.server,
          serverAddress: _serverAddress,
        );
        final stopped = await repo.stopSession(started.sessionId);
        expect(stopped.ok, isTrue);
        expect(local.stoppedIds, [started.sessionId]);
        expect(remote.stoppedIds, isEmpty);
      },
    );

    test(
      'falls back to server when local is unsupported, even with local saved',
      () async {
        final repo = makeRepository(
          localSupported: false,
          savedMode: AsrExecutionMode.local,
        );
        final modes = <AsrExecutionMode>[];
        final received = <AsrStatus>[];
        addTearDown(repo.modeStream.listen(modes.add).cancel);
        addTearDown(repo.statusStream.listen(received.add).cancel);
        expect(repo.isLocalSupported, isFalse);
        expect(repo.mode, AsrExecutionMode.server);
        await Future<void>.delayed(Duration.zero);
        expect(repo.mode, AsrExecutionMode.server);

        await repo.setMode(
          AsrExecutionMode.local,
          serverAddress: _serverAddress,
        );
        expect(repo.mode, AsrExecutionMode.server);
        expect(store.savedMode, AsrExecutionMode.server);
        expect(await repo.fetchStatus(_serverAddress), same(remote.status));
        final started = await repo.startSession(language: 'vi');
        expect(started.ok, isTrue);
        final stopped = await repo.stopSession(started.sessionId);
        expect(stopped.ok, isTrue);
        expect(stopped.text, 'server');

        local.statuses.add(local.status);
        remote.statuses.add(remote.status);
        await Future<void>.delayed(Duration.zero);
        expect(modes, isEmpty);
        expect(received, [remote.status, remote.status]);
        expect(remote.fetchAddresses, [_serverAddress, _serverAddress]);
        expect(remote.startLanguages, ['vi']);
        expect(remote.stoppedIds, [started.sessionId]);
        expect(local.fetchAddresses, isEmpty);
        expect(local.startLanguages, isEmpty);
        expect(local.stoppedIds, isEmpty);
      },
    );

    test(
      'retries the session on server when native becomes unavailable',
      () async {
        final repo = makeRepository(localSupported: true);
        local.startFailure = const AsrStartResult(
          ok: false,
          errorCode: 'native_unavailable',
        );
        final modeChanged = repo.modeStream.first;
        final started = await repo.startSession(language: 'vi');
        expect(started.ok, isTrue);
        expect(await modeChanged, AsrExecutionMode.server);
        expect(repo.mode, AsrExecutionMode.server);
        expect(local.startLanguages, ['vi']);
        expect(remote.startLanguages, ['vi']);
        expect((await repo.stopSession(started.sessionId)).text, 'server');
      },
    );
  });

  group('TinyASR Linux native', () {
    test('loads the repository library and calls tinyasr_version', () {
      expect(isTinyAsrNativeAvailable(), isTrue);
      final library = DynamicLibrary.open(
        File('linux/libs/libtinyasr_ffi.so').absolute.path,
      );
      addTearDown(library.close);
      final tinyasrVersion = library
          .lookupFunction<TinyAsrVersionC, TinyAsrVersionDart>(
            'tinyasr_version',
          );
      expect(tinyasrVersion(), greaterThanOrEqualTo(10));
    }, skip: Platform.isLinux ? false : 'Cần thư viện native Linux.');

    final home = Platform.environment['HOME'];
    final modelsDir = home == null ? null : '$home/.local/share/muop-agent/asr';
    final model = modelsDir == null ? null : File('$modelsDir/vi.tzf');
    final vad = modelsDir == null ? null : File('$modelsDir/silero_vad.onnx');
    final hasModels = model?.existsSync() == true && vad?.existsSync() == true;

    test(
      'runs silent PCM through native sessions and disposes the isolate',
      () async {
        final isolate = LocalAsrIsolate();
        addTearDown(isolate.dispose);
        expect(isolate.isSupported, isTrue);
        final partialsDone = isolate.partialStream.drain<void>();
        final finals = <AsrFinalEvent>[];
        final finalsDone = isolate.finalStream.map(finals.add).drain<void>();
        final sessionIds = <String>[];

        // Open twice to exercise releasing a session and reusing loaded models.
        for (var run = 0; run < 2; run++) {
          final started = await isolate.startSession(
            asrPath: model!.path,
            vadPath: vad!.path,
            language: 'vi',
          );
          expect(
            started.ok,
            isTrue,
            reason: '${started.errorCode}: ${started.error}',
          );
          expect(started.sessionId, isNotEmpty);
          expect(sessionIds, isNot(contains(started.sessionId)));
          expect(started.language, 'vi');
          expect(started.sampleRate, 16000);
          sessionIds.add(started.sessionId);
          isolate.pushPcm16(started.sessionId, Uint8List(32000));
          final stopped = await isolate.stopSession(started.sessionId);
          expect(stopped.ok, isTrue, reason: stopped.error);
          expect(stopped.sessionId, started.sessionId);
          expect(stopped.text.trim(), isEmpty);
        }

        await isolate.dispose();
        await Future.wait([partialsDone, finalsDone]);
        expect(finals.map((event) => event.sessionId), sessionIds);
        expect(finals.map((event) => event.text.trim()), everyElement(isEmpty));
      },
      skip: hasModels
          ? false
          : 'Thiếu vi.tzf hoặc silero_vad.onnx trong thư mục ASR.',
      timeout: const Timeout(Duration(minutes: 2)),
    );
  }, skip: Platform.isLinux ? false : 'Cần thư viện native Linux.');
}

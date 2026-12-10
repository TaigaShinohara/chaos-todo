import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_device_ai/flutter_device_ai.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:chaos_todo/ai_diagnostics.dart';
import 'package:chaos_todo/engine.dart';
import 'package:chaos_todo/graph_models.dart';
import 'package:chaos_todo/graph_store.dart';
import 'package:chaos_todo/on_device_backend.dart';

import 'fake_on_device_client.dart';

/// 端末AIの返答パーサ（サルベージ・要素ごとの寛容化）、再試行、
/// 試行の診断記録（永続化）のテスト。
/// 背景は ROOTCAUSE_AI_v1: 失敗の種類が全部同じ「ルール」に潰れて
/// 見えていたため、まず観測できるようにした。
/// v0.6.0 で端末AI経路がプラグイン＋移植バックエンドに変わり、
/// 検証はフェイククライアント方式へ移行した（旧版は自前チャンネルの
/// モックだった）。

final _now = DateTime(2026, 12, 7, 12, 0);

GraphData twoTaskData() {
  return GraphData(tasks: [
    TaskNode(id: 'a', text: '牛乳を買う', createdAt: DateTime(2026, 12, 6, 9)),
    TaskNode(id: 'b', text: 'パン屋に寄る', createdAt: DateTime(2026, 12, 6, 10)),
  ]);
}

String validJson() => jsonEncode({
      'placements': [
        {
          'taskId': 'a',
          'goalId': null,
          'after': <String>[],
          'before': ['b'],
          'reason': '先に寄れるから',
        },
        {
          'taskId': 'b',
          'goalId': null,
          'after': ['a'],
          'before': <String>[],
          'reason': '帰り道だから',
        },
      ],
      'goalProposal': null,
    });

Future<AiAttemptRecord?> loadRecordAfterFlush() async {
  // organizeTasks の記録保存は非同期（finally で発火）なので少し待つ。
  await Future<void>.delayed(const Duration(milliseconds: 20));
  return AiDiagnosticsStore.load();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('parseAiResponse（v0.5.3 のパーサ）', () {
    test('素のJSONは ok で読める', () {
      final r = parseAiResponse(validJson());
      expect(r.outcome, 'ok');
      expect(r.output!.placements.length, 2);
      expect(r.entriesDropped, 0);
    });

    test('コードフェンス付きでも読める', () {
      final r = parseAiResponse('```json\n${validJson()}\n```');
      expect(r.outcome, 'ok');
      expect(r.output!.placements.length, 2);
    });

    test('前後に説明文があっても読める', () {
      final r = parseAiResponse('はい、並べました。\n${validJson()}\n以上です。');
      expect(r.outcome, 'ok');
      expect(r.output!.placements.length, 2);
    });

    test('途中で切れたJSONは、完成している配置案だけ救える（salvaged）', () {
      // 2件目が途中で切れている（出力トークン切れの典型形）。
      const truncated = '{"placements":['
          '{"taskId":"a","goalId":null,"after":[],"before":["b"],"reason":"先"},'
          '{"taskId":"b","goalId":null,"after":["a"],"befo';
      final r = parseAiResponse(truncated);
      expect(r.outcome, 'salvaged');
      expect(r.output!.placements.length, 1);
      expect(r.output!.placements.single.taskId, 'a');
    });

    test('要素が1件崩れても（taskIdが数値）、その1件だけ除いて残りが残る', () {
      final raw = jsonEncode({
        'placements': [
          {'taskId': 42, 'after': [], 'before': [], 'reason': 'x'},
          {
            'taskId': 'b',
            'goalId': null,
            'after': ['a'],
            'before': <String>[],
            'reason': '次',
          },
        ],
        'goalProposal': null,
      });
      final r = parseAiResponse(raw);
      expect(r.outcome, 'ok');
      expect(r.entriesSeen, 2);
      expect(r.entriesDropped, 1);
      expect(r.output!.placements.single.taskId, 'b');
    });

    test('JSONが無い返答は no-json', () {
      final r = parseAiResponse('すみません、うまく並べられませんでした。');
      expect(r.outcome, 'no-json');
      expect(r.output, isNull);
    });

    test('波括弧はあるが中身が崩壊している場合は decode-failed', () {
      final r = parseAiResponse('{"placements":[{"taskId":');
      expect(r.outcome, 'decode-failed');
      expect(r.output, isNull);
    });

    test('空の返答は empty', () {
      expect(parseAiResponse('').outcome, 'empty');
      expect(parseAiResponse('   ').outcome, 'empty');
    });
  });

  group('診断記録の永続化', () {
    test('AiAttemptRecord の JSON 往復で内容が保たれる', () {
      final record = AiAttemptRecord(
        at: _now,
        platform: 'android',
        selectedCount: 3,
        targetCount: 3,
        statusRaw: 'available',
        statusMapped: 'available',
        generateCalled: true,
        generateKind: 'text',
        rawLength: 512,
        rawHead: '{"placements":[...',
        parseOutcome: 'salvaged',
        parseEntriesSeen: 3,
        parseEntriesDropped: 1,
        retried: true,
        retryParseOutcome: 'ok',
        keptPlacements: 2,
        droppedPlacements: 1,
        finalSource: 'ai',
        fallbackReason: '端末AIで生成できた',
      );
      final restored = AiAttemptRecord.fromJson(record.toJson());
      expect(restored.statusRaw, 'available');
      expect(restored.parseOutcome, 'salvaged');
      expect(restored.retried, isTrue);
      expect(restored.keptPlacements, 2);
      expect(restored.finalSource, 'ai');
      expect(restored.summaryText(), contains('端末AIで並べた'));
    });
  });

  group('整理フローと診断記録（フェイククライアント）', () {
    GraphStore fakeStore(FakeOnDeviceClient fake, GraphData data) {
      final engine = OnDeviceAiEngine(backend: backendWith(fake));
      final store = GraphStore(
        clock: () => _now,
        aiEngine: engine,
        aiAvailability: engine.checkAvailability,
      );
      store.seedData(data);
      return store;
    }

    test('unavailable: AIを試さず、診断に「使えない」が残る', () async {
      final fake = FakeOnDeviceClient(status: OnDeviceStatus.unavailable);
      final store = fakeStore(fake, twoTaskData());
      await store.organizeTasks({'a', 'b'});
      expect(fake.generateCalls, 0);
      final record = await loadRecordAfterFlush();
      expect(record, isNotNull);
      expect(record!.statusRaw, 'unavailable');
      expect(record.generateCalled, isFalse);
      expect(record.finalSource, 'rule');
      expect(record.fallbackReason, contains('使えない'));
    });

    test('読めない返答 → 簡易プロンプトで1回だけ再試行し、成功すれば ai', () async {
      final fake = FakeOnDeviceClient(
        responses: ['並べられませんでした。', validJson()],
      );
      final store = fakeStore(fake, twoTaskData());
      await store.organizeTasks({'a', 'b'});
      expect(fake.generateCalls, 2);
      expect(store.pendingProposals, isNotEmpty);
      expect(store.pendingProposals.every((p) => p.source == 'ai'), isTrue);
      final record = await loadRecordAfterFlush();
      expect(record!.retried, isTrue);
      expect(record.retryParseOutcome, 'ok');
      expect(record.finalSource, 'ai');
    });

    test('切り捨てられた返答はサルベージで ai になり、再試行はしない', () async {
      const truncated = '{"placements":['
          '{"taskId":"a","goalId":null,"after":[],"before":["b"],"reason":"先"},'
          '{"taskId":"b","goalId":null,"after":["a"],"befo';
      final fake = FakeOnDeviceClient(responses: [truncated]);
      final store = fakeStore(fake, twoTaskData());
      await store.organizeTasks({'a', 'b'});
      expect(fake.generateCalls, 1);
      expect(store.pendingProposals.map((p) => p.taskId), ['a']);
      expect(store.pendingProposals.single.source, 'ai');
      final record = await loadRecordAfterFlush();
      expect(record!.parseOutcome, 'salvaged');
      expect(record.rawLength, truncated.length);
      expect(record.finalSource, 'ai');
    });

    test('生成エラーは、詳細（コード＋メッセージ）が診断に残る', () async {
      // v0.5.3 ではネイティブが Map でエラーコードを返していた。
      // v0.6.0 ではプラグイン例外の詳細（コード＋メッセージ）が
      // バックエンドに保全され、診断の nativeMessage へ写る。
      final fake = FakeOnDeviceClient(
        generateError:
            const OnDeviceAiGenerationException('FEATURE_NOT_FOUND'),
      );
      final store = fakeStore(fake, twoTaskData());
      await store.organizeTasks({'a', 'b'});
      // 生成例外はバックエンドが1回だけ再試行する（AICore初回失敗対策）。
      expect(fake.generateCalls, 2);
      expect(store.pendingProposals.every((p) => p.source == 'rule'), isTrue);
      final record = await loadRecordAfterFlush();
      expect(record!.generateKind, 'error');
      expect(record.nativeMessage, contains('GENERATION_FAILED'));
      expect(record.nativeMessage, contains('FEATURE_NOT_FOUND'));
      expect(record.fallbackReason, contains('エラー'));
      expect(record.finalSource, 'rule');
    });

    test('対象が0件の回も、診断に「生成しなかった」が残る', () async {
      final fake = FakeOnDeviceClient();
      final data = GraphData(tasks: [
        TaskNode(
          id: 'a',
          text: '配置済みのタスク',
          createdAt: DateTime(2026, 12, 6, 9),
          status: TaskStatus.placed,
        ),
      ]);
      final store = fakeStore(fake, data);
      await store.organizeTasks({'a'});
      final record = await loadRecordAfterFlush();
      expect(record, isNotNull);
      expect(record!.finalSource, 'none');
      expect(record.targetCount, 0);
      expect(record.selectedCount, 1);
    });
  });
}

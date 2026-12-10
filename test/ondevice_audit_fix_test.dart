import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_device_ai/flutter_device_ai.dart';
import 'package:flutter_device_ai/flutter_device_ai_platform_interface.dart';
import 'package:flutter_device_ai/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:chaos_todo/engine.dart';
import 'package:chaos_todo/graph_models.dart';
import 'package:chaos_todo/graph_store.dart';
import 'package:chaos_todo/on_device_backend.dart';

import 'fake_on_device_client.dart';

/// 端末AI厳格監査（AUDIT_ONDEVICE_AI_v1）の中-1〜中-4／軽-1 の回帰テスト。
/// v0.6.0 で端末AI経路が flutter_device_ai プラグイン＋移植バックエンドに
/// 変わったため、検証方法をフェイククライアント方式へ移行した。
/// - 中-1: 検証は「全体不採用」ではなく1件ごと。壊れた1件だけ落ちて
///   正しい残りが AI 提案として残る。
/// - 中-2: 型の違う JSON が来ても未処理エラーで死なず、綺麗に
///   ルールへフォールバックする（型違いの要素は要素単位で落ちる）。
/// - 中-3: ダウンロード進捗が見える＆生成待ちをやめられる
///   （進捗は設定の「モデルを準備」経路、キャンセルはバックエンド経由）。
/// - 中-4: 失敗の理由が診断に区別して残る（状態確認の失敗／生成エラー詳細）。
/// - 軽-1: 「AIが使えなかった」の注記は提案ごとの生成時点の記録で決まる。

final _now = DateTime(2026, 12, 6, 10, 0);

TaskNode task(
  String id,
  String text, {
  required DateTime createdAt,
  TaskStatus status = TaskStatus.unplaced,
  bool manual = false,
}) {
  return TaskNode(
    id: id,
    text: text,
    createdAt: createdAt,
    status: status,
    manual: manual,
  );
}

GraphData threeTasks() => GraphData(tasks: [
      task('a', '牛乳を買う', createdAt: DateTime(2026, 12, 5, 9)),
      task('b', 'パン屋に寄る', createdAt: DateTime(2026, 12, 5, 10)),
      task('c', '本を返す', createdAt: DateTime(2026, 12, 5, 11)),
    ]);

class FixedAiEngine implements PlacementEngine {
  FixedAiEngine(this.output);
  final EngineOutput? output;
  int calls = 0;
  @override
  Future<EngineOutput?> generate(
      GraphData data, DateTime today, [Set<String>? onlyIds]) async {
    calls++;
    return output;
  }
}

GraphStore storeWith(
  GraphData data, {
  required PlacementEngine ai,
  AiAvailability availability = AiAvailability.available,
}) {
  final store = GraphStore(
    clock: () => _now,
    aiEngine: ai,
    ruleEngine: const RuleBasedEngine(),
    aiAvailability: () async => availability,
  );
  store.seedData(data);
  return store;
}

/// 実エンジン（フェイククライアント）を使うストア。
GraphStore storeWithFake(FakeOnDeviceClient fake, GraphData data) {
  final engine = OnDeviceAiEngine(backend: backendWith(fake));
  final store = GraphStore(
    clock: () => _now,
    aiEngine: engine,
    aiAvailability: engine.checkAvailability,
  );
  store.seedData(data);
  return store;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('中-1: 検証は1件ごと（全体不採用の廃止）', () {
    test('幻覚IDの配置案が混じっても、正しい分は残る', () {
      final out = EngineOutput(placements: [
        PlacementDraft(taskId: 'a', reason: '先'),
        PlacementDraft(taskId: 'ghost', reason: '幻覚'),
        PlacementDraft(taskId: 'b', after: ['a'], reason: '次'),
      ]);
      final v = validateOutput(threeTasks(), out, today: _now);
      expect(v, isNotNull);
      expect(v!.placements.map((p) => p.taskId), ['a', 'b']);
      expect(v.placements[1].after, ['a']);
    });

    test('選んでいないタスクへの配置案だけが落ちる', () {
      final out = EngineOutput(placements: [
        PlacementDraft(taskId: 'a', reason: '選んだ分'),
        PlacementDraft(taskId: 'b', reason: '選んでない分'),
      ]);
      final v = validateOutput(threeTasks(), out,
          allowedTaskIds: {'a'}, today: _now);
      expect(v, isNotNull);
      expect(v!.placements.map((p) => p.taskId), ['a']);
    });

    test('手直し済みタスクへの配置案だけが落ちる', () {
      final data = threeTasks();
      data.tasks.add(task('m', '固定した分',
          createdAt: DateTime(2026, 12, 5, 12),
          status: TaskStatus.placed,
          manual: true));
      final out = EngineOutput(placements: [
        PlacementDraft(taskId: 'm', reason: '動かそうとする'),
        PlacementDraft(taskId: 'a', reason: '通常分'),
      ]);
      final v = validateOutput(data, out, today: _now);
      expect(v, isNotNull);
      expect(v!.placements.map((p) => p.taskId), ['a']);
    });

    test('存在しないゴールへの紐づけだけ外れ、配置案は残る', () {
      final out = EngineOutput(placements: [
        PlacementDraft(taskId: 'a', goalId: 'no-such-goal', reason: 'x'),
      ]);
      final v = validateOutput(threeTasks(), out, today: _now);
      expect(v, isNotNull);
      expect(v!.placements.single.taskId, 'a');
      expect(v.placements.single.goalId, isNull);
    });

    test('未配置のままのタスクへの線は落ち、配置済みへの線は残る', () {
      final data = threeTasks();
      data.tasks.add(task('p', '配置済みの目印',
          createdAt: DateTime(2026, 12, 4, 9), status: TaskStatus.placed));
      final out = EngineOutput(placements: [
        // c は今回一緒に置かれない未配置タスク → 線は落ちる。
        // p は配置済み（目印）→ 線は残る。
        PlacementDraft(taskId: 'a', after: ['c', 'p'], reason: 'x'),
      ]);
      final v = validateOutput(data, out, today: _now);
      expect(v, isNotNull);
      expect(v!.placements.single.after, ['p']);
    });

    test('全部壊れていれば null（ルールへフォールバックできる）', () {
      final out = EngineOutput(placements: [
        PlacementDraft(taskId: 'ghost1', reason: 'x'),
        PlacementDraft(taskId: 'ghost2', reason: 'y'),
      ]);
      expect(validateOutput(threeTasks(), out, today: _now), isNull);
    });

    test('整理経由: 混じった出力でも正しい分だけ AI 提案になり source は ai',
        () async {
      final store = storeWith(
        threeTasks(),
        ai: FixedAiEngine(EngineOutput(placements: [
          PlacementDraft(taskId: 'a', reason: '先'),
          PlacementDraft(taskId: 'ghost', reason: '幻覚'),
          PlacementDraft(taskId: 'b', after: ['a'], reason: '次'),
        ])),
      );
      await store.organizeTasks({'a', 'b', 'c'});
      expect(store.pendingProposals.map((p) => p.taskId), ['a', 'b']);
      expect(store.pendingProposals.every((p) => p.source == 'ai'), isTrue);
    });
  });

  group('中-2: 型の違うJSONでも綺麗にフォールバックする', () {
    test('taskId が数値の壊れた出力 → 未処理エラーにならずルール提案になる',
        () async {
      final broken = jsonEncode({
        'placements': [
          {'taskId': 42, 'after': [], 'before': [], 'reason': 'x'},
        ],
        'goalProposal': null,
      });
      // パース再試行（最大2周）でも同じ壊れた出力が返る想定。
      final fake = FakeOnDeviceClient(responses: [broken, broken]);
      final store = storeWithFake(fake, threeTasks());
      // ここで例外が漏れると organizeTasks の Future がエラーで終わる。
      await store.organizeTasks({'a', 'b', 'c'});
      expect(store.pendingProposals, isNotEmpty);
      expect(store.pendingProposals.every((p) => p.source == 'rule'), isTrue);
    });

    test('after に数値が混じっても、その要素だけ落ちて AI 提案が残る', () async {
      final fake = FakeOnDeviceClient(responses: [
        jsonEncode({
          'placements': [
            {
              'taskId': 'a',
              'goalId': null,
              'after': [123, null],
              'before': <String>[],
              'reason': '先に置く',
            },
            {
              'taskId': 'b',
              'goalId': null,
              'after': ['a'],
              'before': <String>[],
              'reason': '次に置く',
            },
          ],
          'goalProposal': {
            'name': '買い物',
            'taskIds': ['a', 42],
            'reason': 'x',
          },
        }),
      ]);
      final store = storeWithFake(fake, threeTasks());
      await store.organizeTasks({'a', 'b', 'c'});
      final byTask = {for (final p in store.pendingProposals) p.taskId: p};
      expect(byTask.keys, containsAll(['a', 'b']));
      expect(byTask['a']!.source, 'ai');
      expect(byTask['a']!.after, isEmpty); // 数値要素は落ちている
      expect(byTask['b']!.after, ['a']);
      // taskIds の数値要素は要素単位で落ち、残ったメンバーで提案が残る
      // （例外で全体が死なないことが 中-2 の眼目）。
      expect(store.data.goalProposal, isNotNull);
      expect(store.data.goalProposal!.taskIds, ['a']);
      expect(store.data.goalProposal!.source, 'ai');
    });
  });

  group('中-1: プロンプトの ID 指示', () {
    test('IDを正確に写す指示が入っている', () {
      final prompt = OnDeviceAiEngine.buildPrompt(threeTasks(),
          proposalTargets(threeTasks(), _now), _now);
      expect(prompt, contains('正確に写してください'));
      expect(prompt, contains('新しく作ったり'));
      expect(prompt, contains('一覧に無いIDは使わない'));
    });
  });

  group('中-3: ダウンロード進捗とキャンセル', () {
    test('モデル準備の進捗がバックエンドの通知へ届く', () async {
      final platform = FakeOnDeviceAiPlatform(
        availability: const OnDeviceAiAvailability(
          status: ModelFeatureStatus.downloadable,
          reason: AvailabilityReason.modelNotReady,
          message: '',
        ),
      );
      platform.downloadEvents = const [
        ModelDownloadStatus(
            status: ModelFeatureStatus.downloading, progress: 0.5),
        ModelDownloadStatus(status: ModelFeatureStatus.available, progress: 1),
      ];
      FlutterDeviceAiPlatform.instance = platform;
      final backend = OnDeviceBackend(); // 既定クライアント（進捗配線あり）
      final seen = <double?>[];
      backend.downloadProgress.addListener(() {
        seen.add(backend.downloadProgress.value);
      });
      final check = await backend.prepareModel();
      expect(check.status, OnDeviceStatus.available);
      expect(seen, contains(0.5));
    });

    test('生成中のキャンセルがバックエンドへ届き、ルール提案になる', () async {
      final valid = jsonEncode({
        'placements': [
          {
            'taskId': 'a',
            'goalId': null,
            'after': <String>[],
            'before': <String>[],
            'reason': 'x',
          },
        ],
        'goalProposal': null,
      });
      final fake = FakeOnDeviceClient(responses: [valid]);
      fake.generateGate = Completer<void>();
      final store = storeWithFake(fake, threeTasks());
      final future = store.organizeTasks({'a', 'b', 'c'});
      // 生成に入るまで待つ。
      for (var i = 0; i < 50 && fake.generateCalls == 0; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(fake.generateCalls, 1);
      expect(store.generating, isTrue);
      store.cancelGeneration();
      fake.generateGate!.complete(); // 生成が戻った形にして締める
      await future;
      expect(store.generating, isFalse);
      // キャンセルされた生成は採用されず、ルールで並んでいる。
      expect(store.pendingProposals, isNotEmpty);
      expect(store.pendingProposals.every((p) => p.source == 'rule'), isTrue);
    });
  });

  group('中-4: 失敗の理由が診断に残る', () {
    test('状態確認の失敗は checkFailed として区別される', () async {
      final fake = FakeOnDeviceClient(statusError: Exception('native down'));
      final backend = backendWith(fake);
      final check = await backend.diagnose();
      expect(check.status, OnDeviceStatus.checkFailed);
      expect(backend.lastStatus, OnDeviceStatus.checkFailed);
      expect(backend.lastCheck?.status, OnDeviceStatus.checkFailed);
    });

    test('生成エラーの詳細（コード＋メッセージ）が保全される', () async {
      final fake = FakeOnDeviceClient(
        generateError:
            const OnDeviceAiGenerationException('FEATURE_NOT_FOUND'),
      );
      final backend = backendWith(fake);
      final engine = OnDeviceAiEngine(backend: backend);
      final output = await engine.generate(threeTasks(), _now, {'a', 'b', 'c'});
      expect(output, isNull); // 失敗は null → 呼び出し側がルールへ
      expect(backend.lastGenerationErrorDetail, contains('GENERATION_FAILED'));
      expect(
          backend.lastGenerationErrorDetail, contains('FEATURE_NOT_FOUND'));
      // ユーザー向け文面には生メッセージを出さない。
      expect(backend.lastError, isNot(contains('FEATURE_NOT_FOUND')));
    });
  });

  group('軽-1: 注記は提案ごとの生成時点の記録で決まる', () {
    test('AI不可の回のルール提案には記録が付き、保存往復でも残る', () async {
      final store = storeWith(
        threeTasks(),
        ai: FixedAiEngine(null),
        availability: AiAvailability.unavailable,
      );
      await store.organizeTasks({'a', 'b', 'c'});
      expect(store.pendingProposals, isNotEmpty);
      expect(
        store.pendingProposals.every((p) => p.aiUnavailable),
        isTrue,
      );
      final roundTrip = GraphData.fromJson(
          jsonDecode(jsonEncode(store.data.toJson())) as Map<String, dynamic>);
      expect(roundTrip.proposals.every((p) => p.aiUnavailable), isTrue);
      // 採用するとタスク側の記録にも写る（詳細シートの注記用）。
      final targetId = store.pendingProposals.first.taskId;
      store.acceptProposal(store.pendingProposals.first);
      expect(store.data.taskById(targetId)!.placementAiUnavailable, isTrue);
    });

    test('AIを試して失敗した回のルール提案には記録が付かない', () async {
      final store = storeWith(
        threeTasks(),
        ai: FixedAiEngine(null), // available だが生成は失敗（null）
        availability: AiAvailability.available,
      );
      await store.organizeTasks({'a', 'b', 'c'});
      expect(store.pendingProposals, isNotEmpty);
      expect(store.pendingProposals.every((p) => p.source == 'rule'), isTrue);
      expect(store.pendingProposals.every((p) => !p.aiUnavailable), isTrue);
    });
  });
}

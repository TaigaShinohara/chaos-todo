import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:chaos_todo/engine.dart';
import 'package:chaos_todo/graph_models.dart';
import 'package:chaos_todo/graph_store.dart';
import 'package:chaos_todo/layout.dart';
import 'package:chaos_todo/migration.dart';
import 'package:chaos_todo/models.dart';
import 'package:chaos_todo/on_device_backend.dart';

final _now = DateTime(2026, 12, 6, 10, 0);

class NullAiEngine implements PlacementEngine {
  @override
  Future<EngineOutput?> generate(GraphData data, DateTime today, [Set<String>? onlyIds]) async => null;
}

/// 固定の出力を返す端末AIの偽物（呼ばれた回数も数える）。
class FixedAiEngine implements PlacementEngine {
  FixedAiEngine(this.output);
  final EngineOutput? output;
  int calls = 0;
  @override
  Future<EngineOutput?> generate(GraphData data, DateTime today, [Set<String>? onlyIds]) async {
    calls++;
    return output;
  }
}

/// ルールベースへ委譲しつつ呼ばれた回数を数える。
class CountingRuleEngine implements PlacementEngine {
  int calls = 0;
  @override
  Future<EngineOutput?> generate(GraphData data, DateTime today, [Set<String>? onlyIds]) {
    calls++;
    return const RuleBasedEngine().generate(data, today, onlyIds);
  }
}

/// 完了するまで生成が終わらない端末AIの偽物（生成中表示の確認用）。
class BlockingAiEngine implements PlacementEngine {
  final Completer<EngineOutput?> completer = Completer<EngineOutput?>();
  @override
  Future<EngineOutput?> generate(GraphData data, DateTime today, [Set<String>? onlyIds]) =>
      completer.future;
}

GraphStore storeWithEngines(
  GraphData data, {
  required PlacementEngine ai,
  required PlacementEngine rule,
  AiAvailability availability = AiAvailability.unknown,
}) {
  final store = GraphStore(
    clock: () => _now,
    aiEngine: ai,
    ruleEngine: rule,
    aiAvailability: () async => availability,
  );
  store.seedData(data);
  return store;
}

TaskNode task(
  String id,
  String text, {
  required DateTime createdAt,
  TaskStatus status = TaskStatus.unplaced,
  DateTime? dateHint,
  String? goalId,
  bool manual = false,
  DateTime? doneDate,
}) {
  return TaskNode(
    id: id,
    text: text,
    createdAt: createdAt,
    status: status,
    dateHint: dateHint,
    goalId: goalId,
    manual: manual,
    doneDate: doneDate,
  );
}

/// 全ての未配置タスクを選んで整理する（旧 ensureProposals 相当）。
Future<void> organizeAll(GraphStore store) {
  final ids = store.data.tasks
      .where((t) => t.status == TaskStatus.unplaced)
      .map((t) => t.id)
      .toSet();
  return store.organizeTasks(ids);
}

GraphStore storeWith(GraphData data) {
  final store = GraphStore(
    clock: () => _now,
    aiEngine: NullAiEngine(),
    ruleEngine: const RuleBasedEngine(),
    aiAvailability: () async => AiAvailability.unknown,
  );
  store.seedData(data);
  return store;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('データ移行 (v0.2.0 → v2)', () {
    test('件数・本文・完了状態・日付ヒントが無損失で移る', () {
      final legacy = [
        TodoItem(
          id: 'a',
          text: '明日 牛乳を買う',
          createdAt: DateTime(2026, 12, 1, 9),
          date: DateTime(2026, 12, 7),
        ).toJson(),
        TodoItem(
          id: 'b',
          text: '終わったこと',
          createdAt: DateTime(2026, 12, 1, 10),
          done: true,
          doneDate: DateTime(2026, 12, 3),
        ).toJson(),
        TodoItem(
          id: 'c',
          text: '今日やる分',
          createdAt: DateTime(2026, 12, 2, 9),
          todayFlag: true,
        ).toJson(),
        TodoItem(
          id: 'd',
          text: 'ただのメモ',
          createdAt: DateTime(2026, 12, 2, 11),
        ).toJson(),
      ];
      final data = migrateFromV1Json(legacy, _now);
      expect(data.tasks.length, 4);
      final byId = {for (final t in data.tasks) t.id: t};
      expect(byId['a']!.text, '明日 牛乳を買う');
      expect(byId['a']!.status, TaskStatus.unplaced);
      expect(byId['a']!.dateHint, DateTime(2026, 12, 7));
      expect(byId['b']!.status, TaskStatus.done);
      expect(byId['b']!.doneDate, DateTime(2026, 12, 3));
      // todayFlag は「今日」の日付ヒントとして補われる。
      expect(byId['c']!.dateHint, DateTime(2026, 12, 6));
      expect(byId['d']!.dateHint, isNull);
      expect(data.edges, isEmpty);
      expect(data.goals, isEmpty);
    });

    test('load() で移行され、旧キーが残り、新キーが書かれる', () async {
      final legacyJson = jsonEncode([
        TodoItem(
          id: 'x',
          text: '引き継ぎテスト',
          createdAt: DateTime(2026, 12, 1),
        ).toJson(),
      ]);
      SharedPreferences.setMockInitialValues({
        GraphStore.legacyKey: legacyJson,
      });
      final store = GraphStore(clock: () => _now, aiEngine: NullAiEngine());
      await store.load();
      expect(store.tasks.length, 1);
      expect(store.tasks.single.text, '引き継ぎテスト');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(GraphStore.legacyKey), legacyJson);
      expect(prefs.getString(GraphStore.graphKey), isNotNull);

      // 2回目の load は新キーから読み、増殖しない。
      final store2 = GraphStore(clock: () => _now, aiEngine: NullAiEngine());
      await store2.load();
      expect(store2.tasks.length, 1);
    });
  });

  group('AI出力の検証', () {
    GraphData base() => GraphData(tasks: [
          task('a', 'A', createdAt: DateTime(2026, 12, 1), status: TaskStatus.placed),
          task('b', 'B', createdAt: DateTime(2026, 12, 1), status: TaskStatus.placed),
          task('c', 'C', createdAt: DateTime(2026, 12, 2)),
        ], edges: [
          GraphEdge(id: 'e1', from: 'a', to: 'b'),
        ]);

    test('正常な出力は通る', () {
      final out = EngineOutput(placements: [
        PlacementDraft(taskId: 'c', after: ['b'], reason: 'Bのあと'),
      ]);
      final v = validateOutput(base(), out);
      expect(v, isNotNull);
      expect(v!.placements.single.taskId, 'c');
    });

    test('存在しない id への線は落とすが、配置案自体は残る（v0.5.2〜・中-1）', () {
      final out = EngineOutput(placements: [
        PlacementDraft(taskId: 'c', after: ['zzz'], reason: 'x'),
      ]);
      final v = validateOutput(base(), out);
      expect(v, isNotNull);
      expect(v!.placements.single.taskId, 'c');
      expect(v.placements.single.after, isEmpty);
    });

    test('循環を作る線だけを落とし、配置案自体は残る（v0.5.2〜・中-1）', () {
      final out = EngineOutput(placements: [
        PlacementDraft(taskId: 'c', after: ['b'], before: ['a'], reason: 'x'),
      ]);
      final v = validateOutput(base(), out);
      expect(v, isNotNull);
      expect(v!.placements.single.after, ['b']);
      expect(v.placements.single.before, isEmpty);
    });

    test('配置済み・手直し済みタスクへの提案は不採用', () {
      final data = base();
      data.tasks.add(task('m', 'M',
          createdAt: DateTime(2026, 12, 3),
          status: TaskStatus.placed,
          manual: true));
      final out = EngineOutput(placements: [
        PlacementDraft(taskId: 'm', after: ['a'], reason: 'x'),
      ]);
      expect(validateOutput(data, out), isNull);
      final out2 = EngineOutput(placements: [
        PlacementDraft(taskId: 'a', reason: 'x'),
      ]);
      expect(validateOutput(data, out2), isNull);
    });

    test('長い理由は切り詰められる', () {
      final out = EngineOutput(placements: [
        PlacementDraft(taskId: 'c', reason: 'あ' * 60),
      ]);
      final v = validateOutput(base(), out);
      expect(v!.placements.single.reason.length, 30);
    });
  });

  group('ルールベースエンジン', () {
    test('日付順→作成順は表示順に限定し、依存関係を作らない', () async {
      final data = GraphData(tasks: [
        task('n1', '日付なし1', createdAt: DateTime(2026, 12, 1, 9)),
        task('d2', '12月8日の件', createdAt: DateTime(2026, 12, 1, 8), dateHint: DateTime(2026, 12, 8)),
        task('d1', '12月7日の件', createdAt: DateTime(2026, 12, 1, 10), dateHint: DateTime(2026, 12, 7)),
      ]);
      final out = await const RuleBasedEngine().generate(data, _now);
      expect(out!.placements.map((p) => p.taskId).toList(), ['d1', 'd2', 'n1']);
      expect(out.placements[0].after, isEmpty);
      expect(out.placements[1].after, isEmpty);
      expect(out.placements[2].after, isEmpty);
      expect(out.placements[0].reason, '日付に合わせて候補に出します');
      expect(out.placements[2].reason, '好きな順で始められます');
    });

    test('ゴール名のキーワードで結びつく', () async {
      final data = GraphData(
        tasks: [
          task('t1', '引っ越しの見積もりを取る', createdAt: DateTime(2026, 12, 1)),
        ],
        goals: [
          Goal(
            id: 'g1',
            name: '引っ越し',
            status: GoalStatus.adopted,
            createdAt: DateTime(2026, 11, 30),
          ),
        ],
      );
      final out = await const RuleBasedEngine().generate(data, _now);
      expect(out!.placements.single.goalId, 'g1');
    });

    test('共通キーワードからゴール提案が出る', () async {
      final data = GraphData(tasks: [
        task('t1', '旅行の宿を調べる', createdAt: DateTime(2026, 12, 1)),
        task('t2', '旅行のパスポートを確認', createdAt: DateTime(2026, 12, 1, 1)),
        task('t3', '牛乳を買う', createdAt: DateTime(2026, 12, 1, 2)),
      ]);
      final out = await const RuleBasedEngine().generate(data, _now);
      expect(out!.goalProposal, isNotNull);
      expect(out.goalProposal!.name, '旅行');
      expect(out.goalProposal!.taskIds, containsAll(['t1', 't2']));
    });
  });

  group('手直し優先', () {
    test('手直しの線と位置は再提案で変わらない', () async {
      final data = GraphData(
        tasks: [
          task('a', 'A', createdAt: DateTime(2026, 12, 1), status: TaskStatus.placed, manual: true),
          task('b', 'B', createdAt: DateTime(2026, 12, 1), status: TaskStatus.placed),
          task('c', '新しいタスク', createdAt: DateTime(2026, 12, 5)),
        ],
        edges: [
          GraphEdge(id: 'e1', from: 'a', to: 'b', manual: true, origin: 'user'),
        ],
      );
      final store = storeWith(data);
      await organizeAll(store);
      // 未配置の c だけに提案が出る。
      expect(store.pendingProposals.map((p) => p.taskId), ['c']);
      store.acceptProposal(store.pendingProposals.single);
      // 手直しの線はそのまま残っている。
      final manualEdges = store.data.edges.where((e) => e.manual).toList();
      expect(manualEdges.length, 1);
      expect(manualEdges.single.from, 'a');
      expect(manualEdges.single.to, 'b');
      expect(store.data.taskById('a')!.manual, isTrue);
    });

    test('manualPlace で置いたタスクには再提案が出ない', () async {
      final store = storeWith(GraphData(tasks: [
        task('a', 'A', createdAt: DateTime(2026, 12, 1)),
      ]));
      store.manualPlace('a');
      expect(store.data.taskById('a')!.status, TaskStatus.placed);
      expect(store.data.taskById('a')!.manual, isTrue);
      await organizeAll(store);
      expect(store.pendingProposals, isEmpty);
    });
  });

  group('提案のライフサイクル', () {
    test('採用した独立タスクを既存の末尾に連結しない', () async {
      final store = storeWith(GraphData(tasks: [
        task('a', 'A', createdAt: DateTime(2026, 12, 1), status: TaskStatus.placed),
        task('b', 'B', createdAt: DateTime(2026, 12, 2)),
      ]));
      await organizeAll(store);
      final p = store.pendingProposals.single;
      store.acceptProposal(p);
      expect(store.data.taskById('b')!.status, TaskStatus.placed);
      expect(
        store.data.edges.any((e) => e.from == 'a' && e.to == 'b'),
        isFalse,
      );
      expect(store.pendingProposals, isEmpty);
    });

    test('「今日は置かない」と同日は出し直さない', () async {
      final store = storeWith(GraphData(tasks: [
        task('a', 'A', createdAt: DateTime(2026, 12, 1)),
      ]));
      await organizeAll(store);
      expect(store.pendingProposals.length, 1);
      store.rejectProposal(store.pendingProposals.single);
      expect(store.data.taskById('a')!.status, TaskStatus.unplaced);
      await organizeAll(store);
      expect(store.pendingProposals, isEmpty);
    });

    test('未確認の提案は再生成しても同じ形で残る', () async {
      final store = storeWith(GraphData(tasks: [
        task('a', 'A', createdAt: DateTime(2026, 12, 1)),
        task('b', 'B', createdAt: DateTime(2026, 12, 2)),
      ]));
      await organizeAll(store);
      final first = store.pendingProposals.map((p) => p.taskId).toList();
      await organizeAll(store);
      expect(store.pendingProposals.map((p) => p.taskId).toList(), first);
    });

    test('却下したゴール候補は当分再提案されない', () async {
      final store = storeWith(GraphData(tasks: [
        task('t1', '旅行の宿を調べる', createdAt: DateTime(2026, 12, 1)),
        task('t2', '旅行のパスポートを確認', createdAt: DateTime(2026, 12, 1, 1)),
      ]));
      await organizeAll(store);
      expect(store.data.goalProposal, isNotNull);
      store.rejectGoalProposal();
      expect(store.data.goalProposal, isNull);
      await organizeAll(store);
      expect(store.data.goalProposal, isNull);
    });

    test('ゴール提案の採用でタスクが結びつく', () async {
      final store = storeWith(GraphData(tasks: [
        task('t1', '旅行の宿を調べる', createdAt: DateTime(2026, 12, 1)),
        task('t2', '旅行のパスポートを確認', createdAt: DateTime(2026, 12, 1, 1)),
      ]));
      await organizeAll(store);
      store.acceptGoalProposal();
      final goals = store.data.goals
          .where((g) => g.status == GoalStatus.adopted)
          .toList();
      expect(goals.length, 1);
      expect(store.data.taskById('t1')!.goalId, goals.single.id);
      expect(store.data.taskById('t2')!.goalId, goals.single.id);
    });
  });

  group('レイアウトの決定性', () {
    GraphData branched() => GraphData(
          tasks: [
            task('root', '見積もり', createdAt: DateTime(2026, 12, 1), status: TaskStatus.placed),
            task('b1', '段ボール', createdAt: DateTime(2026, 12, 1, 1), status: TaskStatus.placed),
            task('b2', '市役所', createdAt: DateTime(2026, 12, 1, 2), status: TaskStatus.placed),
            task('join', '荷造り開始', createdAt: DateTime(2026, 12, 1, 3), status: TaskStatus.placed),
          ],
          edges: [
            GraphEdge(id: 'e1', from: 'root', to: 'b1'),
            GraphEdge(id: 'e2', from: 'root', to: 'b2'),
            GraphEdge(id: 'e3', from: 'b1', to: 'join'),
            GraphEdge(id: 'e4', from: 'b2', to: 'join'),
          ],
        );

    test('同じデータからは同じ配置になる', () {
      final data = branched();
      final ids = data.tasks.map((t) => t.id).toSet();
      final l1 = computeLayout(data: data, taskIds: ids);
      final l2 = computeLayout(data: data, taskIds: ids);
      for (final id in ids) {
        expect(l1.positions[id]!.x, l2.positions[id]!.x);
        expect(l1.positions[id]!.y, l2.positions[id]!.y);
      }
    });

    test('分岐・収束でノードが重ならず、収束先が親より下に来る', () {
      final data = branched();
      final ids = data.tasks.map((t) => t.id).toSet();
      final l = computeLayout(data: data, taskIds: ids);
      final points =
          l.positions.values.map((p) => '${p.x},${p.y}').toSet();
      expect(points.length, ids.length);
      expect(l.positions['join']!.depth,
          greaterThan(l.positions['b1']!.depth));
      expect(l.positions['b1']!.depth, l.positions['b2']!.depth);
      expect(l.positions['b1']!.x, isNot(l.positions['b2']!.x));
    });

    test('循環データでも落ちない', () {
      final data = GraphData(
        tasks: [
          task('a', 'A', createdAt: DateTime(2026, 12, 1), status: TaskStatus.placed),
          task('b', 'B', createdAt: DateTime(2026, 12, 1), status: TaskStatus.placed),
        ],
        edges: [
          GraphEdge(id: 'e1', from: 'a', to: 'b'),
          GraphEdge(id: 'e2', from: 'b', to: 'a'),
        ],
      );
      final l = computeLayout(data: data, taskIds: {'a', 'b'});
      expect(l.positions.length, 2);
    });
  });

  group('生成元（provenance）とAI優先', () {
    GraphData two() => GraphData(tasks: [
          task('a', 'A', createdAt: DateTime(2026, 12, 1), status: TaskStatus.placed),
          task('b', 'B', createdAt: DateTime(2026, 12, 2)),
        ]);

    test('端末AIが成功したら source は ai で、ルールは呼ばれない', () async {
      final ai = FixedAiEngine(EngineOutput(placements: [
        PlacementDraft(taskId: 'b', after: ['a'], reason: 'AIの理由'),
      ]));
      final rule = CountingRuleEngine();
      final store = storeWithEngines(two(), ai: ai, rule: rule);
      await organizeAll(store);
      expect(ai.calls, 1);
      expect(rule.calls, 0);
      expect(store.pendingProposals.single.source, 'ai');
      expect(store.aiUnavailable, isFalse);
    });

    test('端末AIの出力が不正ならルールに落ちて source は rule', () async {
      // 存在しないタスクへの配置案は落とされ、残りが無ければルールへ。
      // （v0.5.2〜は1件ごとの検証: 参照先IDの幻覚だけなら線を落として
      // 配置案は残る。中-1。ここでは配置案自体が成立しない場合を見る）
      final ai = FixedAiEngine(EngineOutput(placements: [
        PlacementDraft(taskId: 'zzz', reason: '壊れた出力'),
      ]));
      final rule = CountingRuleEngine();
      final store = storeWithEngines(two(), ai: ai, rule: rule);
      await organizeAll(store);
      expect(ai.calls, 1);
      expect(rule.calls, 1);
      expect(store.pendingProposals.single.source, 'rule');
    });

    test('端末AIが null ならルールに落ちて source は rule', () async {
      final rule = CountingRuleEngine();
      final store = storeWithEngines(two(), ai: NullAiEngine(), rule: rule);
      await organizeAll(store);
      expect(rule.calls, 1);
      expect(store.pendingProposals.single.source, 'rule');
    });

    test('AIが使えない端末ではAIを試さず、source は rule で aiUnavailable が立つ',
        () async {
      final ai = FixedAiEngine(EngineOutput(placements: [
        PlacementDraft(taskId: 'b', after: ['a'], reason: 'AIの理由'),
      ]));
      final rule = CountingRuleEngine();
      final store = storeWithEngines(
        two(),
        ai: ai,
        rule: rule,
        availability: AiAvailability.unavailable,
      );
      await organizeAll(store);
      expect(ai.calls, 0);
      expect(rule.calls, 1);
      expect(store.pendingProposals.single.source, 'rule');
      expect(store.aiUnavailable, isTrue);
    });

    test('ダウンロード待ちの間は生成中（aiPreparing）になり、終わると idle に戻る',
        () async {
      final ai = BlockingAiEngine();
      final rule = CountingRuleEngine();
      final store = storeWithEngines(
        two(),
        ai: ai,
        rule: rule,
        availability: AiAvailability.downloadable,
      );
      final future = organizeAll(store);
      await pumpEventQueue();
      expect(store.generating, isTrue);
      expect(store.generationPhase, GenerationPhase.aiPreparing);
      ai.completer.complete(null);
      await future;
      expect(store.generating, isFalse);
      expect(store.generationPhase, GenerationPhase.idle);
      // AIが返せなかったのでルールの提案が rule として残る。
      expect(store.pendingProposals.single.source, 'rule');
    });

    test('ゴール提案にも生成元が記録される（AI経路は ai、ルール経路は rule）',
        () async {
      GraphData pair() => GraphData(tasks: [
            task('t1', '旅行の宿を調べる', createdAt: DateTime(2026, 12, 1)),
            task('t2', '旅行のパスポートを確認', createdAt: DateTime(2026, 12, 1, 1)),
          ]);

      final ai = FixedAiEngine(EngineOutput(
        placements: const [],
        goalProposal: GoalProposalDraft(
          name: '旅行',
          taskIds: ['t1', 't2'],
          reason: 'AIの理由',
        ),
      ));
      final storeAi =
          storeWithEngines(pair(), ai: ai, rule: CountingRuleEngine());
      await organizeAll(storeAi);
      expect(storeAi.data.goalProposal, isNotNull);
      expect(storeAi.data.goalProposal!.source, 'ai');

      final storeRule =
          storeWithEngines(pair(), ai: NullAiEngine(), rule: CountingRuleEngine());
      await organizeAll(storeRule);
      expect(storeRule.data.goalProposal, isNotNull);
      expect(storeRule.data.goalProposal!.source, 'rule');
    });

    test('source が保存形式に往復し、旧形式（source無し）は rule で読む', () {
      final p = Proposal(
        id: 'p1',
        taskId: 'b',
        reason: 'r',
        createdAt: _now,
        source: 'ai',
      );
      expect(Proposal.fromJson(p.toJson()).source, 'ai');

      final gp = GoalProposal(
        id: 'gp1',
        name: '旅行',
        taskIds: const ['t1'],
        reason: 'r',
        createdAt: _now,
        source: 'ai',
      );
      expect(GoalProposal.fromJson(gp.toJson()).source, 'ai');

      final legacyP = Map<String, dynamic>.from(p.toJson())..remove('source');
      expect(Proposal.fromJson(legacyP).source, 'rule');
      final legacyGp = Map<String, dynamic>.from(gp.toJson())..remove('source');
      expect(GoalProposal.fromJson(legacyGp).source, 'rule');
    });
  });

  group('新フロー: 選んで整理（v0.4.0）', () {
    test('選んだタスクだけに提案が出て、選ばなかった分には出ない', () async {
      final store = storeWith(GraphData(tasks: [
        task('a', 'A', createdAt: DateTime(2026, 12, 1)),
        task('b', 'B', createdAt: DateTime(2026, 12, 2)),
        task('c', 'C', createdAt: DateTime(2026, 12, 3)),
      ]));
      await store.organizeTasks({'a', 'c'});
      expect(
        store.pendingProposals.map((p) => p.taskId).toSet(),
        {'a', 'c'},
      );
      expect(store.pendingProposalFor('b'), isNull);
    });

    test('選択が空ならエンジン自体を呼ばない（ゴール提案も出ない）', () async {
      final ai = FixedAiEngine(EngineOutput(placements: const []));
      final rule = CountingRuleEngine();
      final store = storeWithEngines(
        GraphData(tasks: [
          task('t1', '旅行の宿を調べる', createdAt: DateTime(2026, 12, 1)),
          task('t2', '旅行のパスポートを確認', createdAt: DateTime(2026, 12, 1, 1)),
        ]),
        ai: ai,
        rule: rule,
      );
      await store.organizeTasks({});
      expect(ai.calls, 0);
      expect(rule.calls, 0);
      expect(store.data.goalProposal, isNull);
    });

    test('S1回帰: 起動（load）後に放り込んだタスクでも、再起動なしで整理できる',
        () async {
      SharedPreferences.setMockInitialValues({});
      final store = GraphStore(
        clock: () => _now,
        aiEngine: NullAiEngine(),
        ruleEngine: const RuleBasedEngine(),
        aiAvailability: () async => AiAvailability.unknown,
      );
      await store.load();
      final added = store.add('後から入れたタスク');
      await store.organizeTasks({added.id});
      expect(store.pendingProposals.map((p) => p.taskId), [added.id]);
    });

    test('M13: 既に提案があるタスクへのAIの二重提案は、その1件だけ落ちる',
        () async {
      // M13 の担保（二重提案を作らない）は1件ごとの検証でも維持する。
      // v0.5.2〜は全体不採用ではないので、巻き添えで落ちていた c の
      // 正しい配置案は AI 提案として残る（中-1）。
      final data = GraphData(tasks: [
        task('b', 'B', createdAt: DateTime(2026, 12, 1)),
        task('c', 'C', createdAt: DateTime(2026, 12, 2)),
      ]);
      // b には既に未確認の提案がある。
      data.proposals.add(Proposal(
        id: 'p0',
        taskId: 'b',
        reason: '既存の提案',
        createdAt: _now,
      ));
      final ai = FixedAiEngine(EngineOutput(placements: [
        PlacementDraft(taskId: 'b', reason: '二重提案'),
        PlacementDraft(taskId: 'c', reason: 'Cの提案'),
      ]));
      final rule = CountingRuleEngine();
      final store = storeWithEngines(data, ai: ai, rule: rule);
      await store.organizeTasks({'b', 'c'});
      expect(rule.calls, 0);
      // b の提案は元の1件のまま。c には AI の提案が付く。
      expect(
        store.data.proposals
            .where((p) =>
                p.taskId == 'b' && p.status == ProposalStatus.pending)
            .length,
        1,
      );
      expect(store.pendingProposalFor('c')!.source, 'ai');
    });

    test('M13: 生成対象外のタスクへのAI提案は落ちてルールに落ちる',
        () async {
      final ai = FixedAiEngine(EngineOutput(placements: [
        PlacementDraft(taskId: 'b', reason: '対象外への提案'),
      ]));
      final rule = CountingRuleEngine();
      final store = storeWithEngines(
        GraphData(tasks: [
          task('a', 'A', createdAt: DateTime(2026, 12, 1)),
          task('b', 'B', createdAt: DateTime(2026, 12, 2)),
        ]),
        ai: ai,
        rule: rule,
      );
      await store.organizeTasks({'a'});
      expect(rule.calls, 1);
      expect(store.pendingProposals.map((p) => p.taskId), ['a']);
    });

    test('M3: 却下済みゴールと同じ名前のAIゴール提案は落とされ、配置案は残る',
        () async {
      final data = GraphData(
        tasks: [
          task('t1', '旅行の宿を調べる', createdAt: DateTime(2026, 12, 1)),
          task('t2', '旅行のパスポートを確認', createdAt: DateTime(2026, 12, 1, 1)),
        ],
        goals: [
          Goal(
            id: 'gr',
            name: '旅行',
            status: GoalStatus.rejected,
            createdAt: DateTime(2026, 12, 1),
          ),
        ],
      );
      final ai = FixedAiEngine(EngineOutput(
        placements: [
          PlacementDraft(taskId: 't1', reason: 'AIの配置'),
        ],
        goalProposal: GoalProposalDraft(
          name: '旅行',
          taskIds: ['t1', 't2'],
          reason: 'AIのゴール提案',
        ),
      ));
      final store =
          storeWithEngines(data, ai: ai, rule: CountingRuleEngine());
      await store.organizeTasks({'t1', 't2'});
      expect(store.data.goalProposal, isNull);
      expect(store.pendingProposals.map((p) => p.taskId), ['t1']);
      expect(store.pendingProposals.single.source, 'ai');
    });

    test('全部その場所でいい: 未確認の提案をまとめて採用できる', () async {
      final store = storeWith(GraphData(tasks: [
        task('a', 'A', createdAt: DateTime(2026, 12, 1)),
        task('b', 'B', createdAt: DateTime(2026, 12, 2)),
      ]));
      await organizeAll(store);
      expect(store.pendingProposals.length, 2);
      store.acceptAllProposals();
      expect(store.pendingProposals, isEmpty);
      expect(store.data.taskById('a')!.status, TaskStatus.placed);
      expect(store.data.taskById('b')!.status, TaskStatus.placed);
    });
  });

  group('厳格レビュー修正（ストア）', () {
    test('M1: relink は付け替え対象の1本だけを外し、分岐の他の線を残す', () {
      final store = storeWith(GraphData(
        tasks: [
          task('a', 'A', createdAt: DateTime(2026, 12, 1), status: TaskStatus.placed),
          task('b', 'B', createdAt: DateTime(2026, 12, 1), status: TaskStatus.placed),
          task('c', 'C', createdAt: DateTime(2026, 12, 1), status: TaskStatus.placed),
          task('d', 'D', createdAt: DateTime(2026, 12, 1), status: TaskStatus.placed),
        ],
        edges: [
          GraphEdge(id: 'e1', from: 'a', to: 'b'),
          GraphEdge(id: 'e2', from: 'a', to: 'c'),
        ],
      ));
      store.relink('a', 'd', replaceToId: 'b');
      final out = store.data.edges.where((e) => e.from == 'a').toList();
      expect(out.map((e) => e.to).toSet(), {'c', 'd'});

      // 対象未指定で、手直しでない出線が複数ある時は、既存の線を
      // 外さずに足すだけ（画面側が対象を選ばせる前提）。
      final store2 = storeWith(GraphData(
        tasks: [
          task('a', 'A', createdAt: DateTime(2026, 12, 1), status: TaskStatus.placed),
          task('b', 'B', createdAt: DateTime(2026, 12, 1), status: TaskStatus.placed),
          task('c', 'C', createdAt: DateTime(2026, 12, 1), status: TaskStatus.placed),
          task('d', 'D', createdAt: DateTime(2026, 12, 1), status: TaskStatus.placed),
        ],
        edges: [
          GraphEdge(id: 'e1', from: 'a', to: 'b'),
          GraphEdge(id: 'e2', from: 'a', to: 'c'),
        ],
      ));
      store2.relink('a', 'd');
      final out2 = store2.data.edges.where((e) => e.from == 'a').toList();
      expect(out2.map((e) => e.to).toSet(), {'b', 'c', 'd'});
    });

    test('M2: ゴール達成後に完了を取り消すと採用中に戻る', () {
      final store = storeWith(GraphData(
        tasks: [
          task('a', 'A',
              createdAt: DateTime(2026, 12, 1),
              status: TaskStatus.done,
              goalId: 'g1',
              doneDate: DateTime(2026, 12, 5)),
        ],
        goals: [
          Goal(
            id: 'g1',
            name: 'ゴール',
            status: GoalStatus.achieved,
            createdAt: DateTime(2026, 11, 30),
          ),
        ],
      ));
      final a = store.data.taskById('a')!;
      store.toggleDone(a);
      expect(a.status, TaskStatus.placed);
      expect(store.data.goalById('g1')!.status, GoalStatus.adopted);
      // 再び完了にすると達成へ戻る。
      store.toggleDone(a);
      expect(store.data.goalById('g1')!.status, GoalStatus.achieved);
      // メンバーを消しても達成は崩れる（双方向の再判定）。
      store.deleteTask(a);
      expect(store.data.goalById('g1')!.status, GoalStatus.adopted);
    });

    test('M5: ゴールへの引き込みで古い未確認提案が畳まれる', () async {
      final store = storeWith(GraphData(
        tasks: [
          task('a', '引っ越しの段ボール', createdAt: DateTime(2026, 12, 1)),
        ],
        goals: [
          Goal(
            id: 'g1',
            name: '引っ越し',
            status: GoalStatus.adopted,
            createdAt: DateTime(2026, 11, 30),
          ),
        ],
      ));
      await organizeAll(store);
      expect(store.pendingProposalFor('a'), isNotNull);
      store.attachToGoal('a', 'g1');
      expect(store.pendingProposalFor('a'), isNull);
      expect(store.data.taskById('a')!.status, TaskStatus.placed);
    });

    test('M9: 現行キーの読取失敗時は旧キーで上書きせず停止する', () async {
      final legacyJson = jsonEncode([
        TodoItem(
          id: 'x',
          text: '復旧したいタスク',
          createdAt: DateTime(2026, 12, 1),
        ).toJson(),
      ]);
      SharedPreferences.setMockInitialValues({
        GraphStore.graphKey: '{"tasks": [壊れたJSON',
        GraphStore.legacyKey: legacyJson,
      });
      final store = GraphStore(clock: () => _now, aiEngine: NullAiEngine());
      await store.load();
      expect(store.readFailed, isTrue);
      expect(store.loaded, isFalse);
      expect(await store.capture(['新規']), isFalse);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(GraphStore.graphKey), '{"tasks": [壊れたJSON');
      expect(prefs.getString(GraphStore.legacyKey),legacyJson);
    });

    test('L6: 起動時に古い終了済み提案だけが掃除される', () async {
      final data = GraphData(
        tasks: [task('a', 'A', createdAt: DateTime(2026, 12, 1))],
        proposals: [
          Proposal(
            id: 'old-rejected',
            taskId: 'a',
            reason: '古い却下',
            status: ProposalStatus.rejected,
            createdAt: DateTime(2025, 1, 1),
          ),
          Proposal(
            id: 'old-pending',
            taskId: 'a',
            reason: '古い未確認',
            createdAt: DateTime(2025, 1, 1),
          ),
          Proposal(
            id: 'new-rejected',
            taskId: 'a',
            reason: '新しい却下',
            status: ProposalStatus.rejected,
            createdAt: DateTime(2026, 12, 5),
          ),
        ],
      );
      SharedPreferences.setMockInitialValues({
        GraphStore.graphKey: jsonEncode(data.toJson()),
      });
      final store = GraphStore(clock: () => _now, aiEngine: NullAiEngine());
      await store.load();
      expect(
        store.data.proposals.map((p) => p.id).toSet(),
        {'old-pending', 'new-rejected'},
      );
    });

    test('B-6: ワークフローから外すと未配置に戻り、戻すで元通りになる', () {
      final store = storeWith(GraphData(
        tasks: [
          task('a', 'A',
              createdAt: DateTime(2026, 12, 1),
              status: TaskStatus.placed,
              goalId: 'g1'),
          task('b', 'B',
              createdAt: DateTime(2026, 12, 1),
              status: TaskStatus.placed,
              goalId: 'g1'),
          task('c', 'C',
              createdAt: DateTime(2026, 12, 1),
              status: TaskStatus.placed,
              goalId: 'g1'),
        ],
        edges: [
          GraphEdge(id: 'e1', from: 'a', to: 'b'),
          GraphEdge(id: 'e2', from: 'b', to: 'c'),
        ],
        goals: [
          Goal(
            id: 'g1',
            name: 'ゴール',
            status: GoalStatus.adopted,
            createdAt: DateTime(2026, 11, 30),
          ),
        ],
      ));
      final removed = store.removeFromWorkflow('b');
      expect(removed, isNotNull);
      final b = store.data.taskById('b')!;
      expect(b.status, TaskStatus.unplaced);
      expect(b.goalId, isNull);
      // 橋渡しノードを外しても a と c は自動ではつながらない。
      expect(store.data.edges, isEmpty);
      // 戻すと状態も線も元通り。
      store.restoreToWorkflow(removed!);
      expect(b.status, TaskStatus.placed);
      expect(b.goalId, 'g1');
      expect(store.data.edges.length, 2);
    });

    test('M10: ゴールをしまうとタスクは残り、所属だけが外れる', () {
      final store = storeWith(GraphData(
        tasks: [
          task('a', 'A',
              createdAt: DateTime(2026, 12, 1),
              status: TaskStatus.placed,
              goalId: 'g1'),
        ],
        edges: [
          GraphEdge(id: 'e0', from: goalRef('g1'), to: 'a'),
        ],
        goals: [
          Goal(
            id: 'g1',
            name: 'ゴール',
            status: GoalStatus.adopted,
            createdAt: DateTime(2026, 11, 30),
          ),
        ],
      ));
      store.deleteGoal('g1');
      expect(store.data.goals, isEmpty);
      final a = store.data.taskById('a')!;
      expect(a.status, TaskStatus.placed);
      expect(a.goalId, isNull);
      expect(store.data.edges, isEmpty);
    });

    test('L12: 手直し位置（manualOrder）が親の並び順より優先される', () {
      final data = GraphData(
        tasks: [
          task('p1', '親1', createdAt: DateTime(2026, 12, 1), status: TaskStatus.placed),
          task('p2', '親2', createdAt: DateTime(2026, 12, 1, 1), status: TaskStatus.placed),
          task('c1', '子1', createdAt: DateTime(2026, 12, 1, 2), status: TaskStatus.placed),
          task('c2', '子2', createdAt: DateTime(2026, 12, 1, 3), status: TaskStatus.placed),
        ],
        edges: [
          GraphEdge(id: 'e1', from: 'p2', to: 'c1'),
          GraphEdge(id: 'e2', from: 'p1', to: 'c2'),
        ],
      );
      // 手直しなしでは、親が左（p1）の子 c2 が左に来る。
      final ids = data.tasks.map((t) => t.id).toSet();
      final l1 = computeLayout(data: data, taskIds: ids);
      expect(l1.positions['c2']!.x, lessThan(l1.positions['c1']!.x));
      // c1 に手直し位置（左寄せ）を付けると、親の順より優先される。
      data.taskById('c1')!.manualOrder = -1;
      final l2 = computeLayout(data: data, taskIds: ids);
      expect(l2.positions['c1']!.x, lessThan(l2.positions['c2']!.x));
    });

    test('M11: 「この先」に完了済みタスクが混ざらない', () {
      final data = GraphData(tasks: [
        task('today', '今日の分',
            createdAt: DateTime(2026, 12, 5),
            status: TaskStatus.placed,
            dateHint: DateTime(2026, 12, 6)),
        task('doneOld', '昨日終わった分',
            createdAt: DateTime(2026, 12, 4),
            status: TaskStatus.done,
            doneDate: DateTime(2026, 12, 5)),
        task('future', '先の分',
            createdAt: DateTime(2026, 12, 5),
            status: TaskStatus.placed,
            dateHint: DateTime(2026, 12, 20)),
      ]);
      final s = todayScope(data, _now);
      expect(s.faint, {'future'});
      expect(s.scope.contains('doneOld'), isFalse);
    });
  });

  group('再審査の軽6件（v0.4.1）', () {
    test('N2: 右へ置き直した手直しノードが、手直しでない兄弟より左端に来ない', () {
      final data = GraphData(
        tasks: [
          task('p', '親', createdAt: DateTime(2026, 12, 1), status: TaskStatus.placed),
          task('a', '子A', createdAt: DateTime(2026, 12, 1, 1), status: TaskStatus.placed),
          task('b', '子B', createdAt: DateTime(2026, 12, 1, 2), status: TaskStatus.placed),
          task('c', '子C', createdAt: DateTime(2026, 12, 1, 3), status: TaskStatus.placed),
        ],
        edges: [
          GraphEdge(id: 'e1', from: 'p', to: 'a'),
          GraphEdge(id: 'e2', from: 'p', to: 'b'),
          GraphEdge(id: 'e3', from: 'p', to: 'c'),
        ],
      );
      final ids = data.tasks.map((t) => t.id).toSet();
      // 手直しなしでは作成順に a, b, c と並ぶ。
      final l1 = computeLayout(data: data, taskIds: ids);
      expect(l1.positions['a']!.x, lessThan(l1.positions['b']!.x));
      expect(l1.positions['b']!.x, lessThan(l1.positions['c']!.x));
      // a を右端（列2の位置）へ置き直したら、b・c より右に来る
      // （手直し位置を持つだけで常に先頭、にはならない）。
      final a = data.taskById('a')!;
      a.manual = true;
      a.manualOrder = 2.0;
      final l2 = computeLayout(data: data, taskIds: ids);
      expect(l2.positions['a']!.x, greaterThan(l2.positions['b']!.x));
      expect(l2.positions['a']!.x, greaterThan(l2.positions['c']!.x));
    });

    test('N3: ゴール提案のメンバーが選択集合の外を含むと、ゴール提案だけ落ちる', () {
      final data = GraphData(tasks: [
        task('in', '選んだ分', createdAt: DateTime(2026, 12, 5)),
        task('out', '選んでない分', createdAt: DateTime(2026, 12, 5, 1)),
      ]);
      final output = EngineOutput(
        placements: [
          PlacementDraft(taskId: 'in', reason: '理由'),
        ],
        goalProposal: GoalProposalDraft(
          name: 'まとめ',
          taskIds: ['in', 'out'],
          reason: '同じ話題だから',
        ),
      );
      final v =
          validateOutput(data, output, allowedTaskIds: {'in'}, today: _now);
      expect(v, isNotNull);
      expect(v!.placements.length, 1);
      expect(v.goalProposal, isNull);
    });

    test('N3: ゴール提案のメンバーが全て選択集合内なら通る', () {
      final data = GraphData(tasks: [
        task('a', 'A', createdAt: DateTime(2026, 12, 5)),
        task('b', 'B', createdAt: DateTime(2026, 12, 5, 1)),
      ]);
      final output = EngineOutput(
        placements: const [],
        goalProposal: GoalProposalDraft(
          name: 'まとめ',
          taskIds: ['a', 'b'],
          reason: '理由',
        ),
      );
      final v =
          validateOutput(data, output, allowedTaskIds: {'a', 'b'}, today: _now);
      expect(v, isNotNull);
      expect(v!.goalProposal, isNotNull);
    });

    test('N3: 整理経由でも、選んでいないタスクはゴール提案に混ざらない', () async {
      final store = storeWithEngines(
        GraphData(tasks: [
          task('in', '選んだ分', createdAt: DateTime(2026, 12, 5)),
          task('out', '選んでない分', createdAt: DateTime(2026, 12, 5, 1)),
        ]),
        ai: FixedAiEngine(EngineOutput(
          placements: [PlacementDraft(taskId: 'in', reason: '理由')],
          goalProposal: GoalProposalDraft(
            name: 'まとめ',
            taskIds: ['in', 'out'],
            reason: '理由',
          ),
        )),
        rule: const RuleBasedEngine(),
      );
      await store.organizeTasks({'in'});
      expect(store.pendingProposals.map((p) => p.taskId), ['in']);
      expect(store.data.goalProposal, isNull);
    });

    test('N4: 外す→再整理→戻す、でも未確認提案が残らず線も復元される', () async {
      final store = storeWith(GraphData(
        tasks: [
          task('a', 'A',
              createdAt: DateTime(2026, 12, 1), status: TaskStatus.placed),
          task('b', 'B',
              createdAt: DateTime(2026, 12, 1, 1), status: TaskStatus.placed),
        ],
        edges: [GraphEdge(id: 'e1', from: 'a', to: 'b')],
      ));
      final removed = store.removeFromWorkflow('b');
      expect(removed, isNotNull);
      // 外した直後に同じタスクを選んで整理すると、未確認提案が付く。
      await store.organizeTasks({'b'});
      expect(store.pendingProposalFor('b'), isNotNull);
      // ここで「戻す」を押しても、提案は畳まれて配置済みに残らない。
      store.restoreToWorkflow(removed!);
      final b = store.data.taskById('b')!;
      expect(b.status, TaskStatus.placed);
      expect(store.pendingProposalFor('b'), isNull);
      expect(store.data.edges.length, 1);
    });

    test('N4: 復元時に相手タスクが消えていたら、行き先のない線は戻らない', () {
      final store = storeWith(GraphData(
        tasks: [
          task('a', 'A',
              createdAt: DateTime(2026, 12, 1), status: TaskStatus.placed),
          task('b', 'B',
              createdAt: DateTime(2026, 12, 1, 1), status: TaskStatus.placed),
        ],
        edges: [GraphEdge(id: 'e1', from: 'a', to: 'b')],
      ));
      final removed = store.removeFromWorkflow('b')!;
      store.deleteTask(store.data.taskById('a')!);
      store.restoreToWorkflow(removed);
      expect(store.data.taskById('b')!.status, TaskStatus.placed);
      expect(store.data.edges, isEmpty);
    });

    test('N6: 入線のない配置でも生成元がタスクに残り、保存の往復でも消えない', () async {
      final store = storeWith(GraphData(tasks: [
        task('solo', '単独タスク', createdAt: DateTime(2026, 12, 5)),
      ]));
      await organizeAll(store);
      final p = store.pendingProposalFor('solo');
      expect(p, isNotNull);
      expect(p!.after, isEmpty); // 先頭タスク＝入線のない配置
      store.acceptProposal(p);
      final t = store.data.taskById('solo')!;
      expect(t.status, TaskStatus.placed);
      expect(t.placementSource, 'rule');
      final roundTrip = GraphData.fromJson(
          jsonDecode(jsonEncode(store.data.toJson()))
              as Map<String, dynamic>);
      expect(roundTrip.taskById('solo')!.placementSource, 'rule');
    });

    test('N1: 今日「今日は置かない」したタスクは同日だけ対象外で、翌日には戻る', () {
      final data = GraphData(tasks: [
        task('a', 'A', createdAt: DateTime(2026, 12, 5)),
      ]);
      data.taskById('a')!.proposalRejectedAt = _now;
      expect(proposalTargets(data, _now, onlyIds: {'a'}), isEmpty);
      expect(
        proposalTargets(data, _now.add(const Duration(days: 1)),
                onlyIds: {'a'})
            .length,
        1,
      );
    });
  });
}

import 'package:flutter_test/flutter_test.dart';

import 'package:chaos_todo/engine.dart';
import 'package:chaos_todo/graph_models.dart';
import 'package:chaos_todo/graph_store.dart';
import 'package:chaos_todo/layout.dart';

final _now = DateTime(2026, 12, 6, 10, 0);

class NullAiEngine implements PlacementEngine {
  @override
  Future<EngineOutput?> generate(GraphData data, DateTime today, [Set<String>? onlyIds]) async => null;
}

GraphStore newStore() {
  final store = GraphStore(
    clock: () => _now,
    aiEngine: NullAiEngine(),
    ruleEngine: const RuleBasedEngine(),
  );
  store.seedData(GraphData());
  return store;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('ダミーデータ', () {
    test('入れると見本一式（ゴール1・道8・未配置3・完了2）が入る', () {
      final store = newStore();
      expect(store.hasDummyData, isFalse);

      store.insertDummyData();

      expect(store.hasDummyData, isTrue);
      final data = store.data;
      final goals = data.goals.where((g) => g.isDummy).toList();
      expect(goals, hasLength(1));
      expect(goals.single.name, '引っ越しの準備');
      expect(goals.single.status, GoalStatus.adopted);

      final chain =
          data.tasks.where((t) => t.isDummy && t.goalId == goals.single.id);
      expect(chain, hasLength(8));
      expect(
        chain.where((t) => t.status == TaskStatus.done),
        hasLength(2),
      );
      expect(
        chain.where((t) => t.status == TaskStatus.placed),
        hasLength(6),
      );
      expect(
        data.tasks.where(
            (t) => t.isDummy && t.status == TaskStatus.unplaced),
        hasLength(3),
      );

      // 分岐（t2→t3,t4）と収束（t3,t4→t5）の線が引かれている。
      final tos = data.edges
          .where((e) => e.from == 'dummy_t2')
          .map((e) => e.to)
          .toSet();
      expect(tos, {'dummy_t3', 'dummy_t4'});
      final froms = data.edges
          .where((e) => e.to == 'dummy_t5')
          .map((e) => e.from)
          .toSet();
      expect(froms, {'dummy_t3', 'dummy_t4'});
      // ゴールの印から道が始まる。
      expect(
        data.edges.any(
            (e) => e.from == goalRef(goals.single.id) && e.to == 'dummy_t1'),
        isTrue,
      );

      // 今日の図の範囲に道のタスクが入る（完了分は今日完了として見える）。
      final scope = todayScope(data, DateTime(2026, 12, 6));
      for (var i = 1; i <= 8; i++) {
        expect(scope.scope, contains('dummy_t$i'), reason: 'dummy_t$i');
      }
    });

    test('2回入れても二重にならない（入れ直しになる）', () {
      final store = newStore();
      store.insertDummyData();
      final counts = (
        tasks: store.data.tasks.length,
        edges: store.data.edges.length,
        goals: store.data.goals.length,
      );

      store.insertDummyData();

      expect(store.data.tasks.length, counts.tasks);
      expect(store.data.edges.length, counts.edges);
      expect(store.data.goals.length, counts.goals);
      expect(
        store.data.tasks.where((t) => t.id == 'dummy_t1'),
        hasLength(1),
      );
    });

    test('消すとダミーだけが消えて、本物のデータは残る', () {
      final store = newStore();
      // 本物のデータを先に用意する。
      final realGoal = Goal(
        id: 'real_g',
        name: '本物のゴール',
        status: GoalStatus.adopted,
        createdAt: _now,
        taskIds: const ['real_t'],
      );
      final realTask = TaskNode(
        id: 'real_t',
        text: '本物のタスク',
        createdAt: _now,
        status: TaskStatus.placed,
        goalId: 'real_g',
      );
      final realEdge = GraphEdge(
        id: 'real_e',
        from: goalRef('real_g'),
        to: 'real_t',
        origin: 'user',
      );
      store.seedData(GraphData(
        tasks: [realTask],
        edges: [realEdge],
        goals: [realGoal],
      ));

      store.insertDummyData();
      // ダミー宛の提案があっても一緒に消える。
      store.data.proposals.add(Proposal(
        id: 'p_dummy',
        taskId: 'dummy_t3',
        reason: 'x',
        createdAt: _now,
      ));
      store.data.proposals.add(Proposal(
        id: 'p_real',
        taskId: 'real_t',
        reason: 'x',
        createdAt: _now,
      ));

      store.removeDummyData();

      expect(store.hasDummyData, isFalse);
      expect(store.data.tasks.map((t) => t.id), ['real_t']);
      expect(store.data.goals.map((g) => g.id), ['real_g']);
      expect(store.data.edges.map((e) => e.id), ['real_e']);
      expect(store.data.proposals.map((p) => p.id), ['p_real']);
    });

    test('ダミーが無いときに消しても何も起きない', () {
      final store = newStore();
      store.removeDummyData();
      expect(store.data.tasks, isEmpty);
      expect(store.hasDummyData, isFalse);
    });

    test('isDummy が保存形式に往復する', () {
      final store = newStore();
      store.insertDummyData();
      final restored = GraphData.fromJson(store.data.toJson());
      expect(restored.tasks.every((t) => t.isDummy), isTrue);
      expect(restored.goals.single.isDummy, isTrue);
    });
  });
}

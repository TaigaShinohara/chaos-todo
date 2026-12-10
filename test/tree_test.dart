import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:chaos_todo/engine.dart';
import 'package:chaos_todo/graph_models.dart';
import 'package:chaos_todo/graph_store.dart';
import 'package:chaos_todo/trees.dart';

final _now = DateTime(2026, 12, 6, 10, 0);

class NullAiEngine implements PlacementEngine {
  @override
  Future<EngineOutput?> generate(
          GraphData data, DateTime today, [Set<String>? onlyIds]) async =>
      null;
}

TaskNode task(
  String id,
  String text, {
  required DateTime createdAt,
  TaskStatus status = TaskStatus.placed,
  String? goalId,
}) {
  return TaskNode(
    id: id,
    text: text,
    createdAt: createdAt,
    status: status,
    goalId: goalId,
  );
}

GraphEdge edge(String id, String from, String to) =>
    GraphEdge(id: id, from: from, to: to);

/// ゴールツリー（分岐＋暗黙の線つき）／ゴールなしツリー／単独タスク／
/// 未配置タスクが混ざった材料。
GraphData fixture() {
  return GraphData(
    tasks: [
      task('m1', '見積もり', createdAt: DateTime(2026, 12, 4, 9), goalId: 'goal1'),
      task('m2', '市役所に電話', createdAt: DateTime(2026, 12, 4, 10), goalId: 'goal1'),
      task('m3', '荷造り', createdAt: DateTime(2026, 12, 4, 11), goalId: 'goal1'),
      // ゴール所属だけで線はない（暗黙の線でゴールツリーに入る）。
      task('m4', '転出届', createdAt: DateTime(2026, 12, 4, 12), goalId: 'goal1'),
      task('s1', '買い物リスト', createdAt: DateTime(2026, 12, 5, 9)),
      task('s2', '買い物に行く', createdAt: DateTime(2026, 12, 5, 10)),
      // 配置済みだが単独（未接続グループ行き）。
      task('x1', '掃除する', createdAt: DateTime(2026, 12, 5, 11)),
      // 未配置は図・見直しの対象外。
      task('u1', 'まだ放り込んだだけ',
          createdAt: DateTime(2026, 12, 6, 9), status: TaskStatus.unplaced),
    ],
    edges: [
      edge('e0', goalRef('goal1'), 'm1'),
      edge('e1', 'm1', 'm2'),
      edge('e2', 'm1', 'm3'),
      edge('e3', 's1', 's2'),
    ],
    goals: [
      Goal(
        id: 'goal1',
        name: '引っ越し',
        status: GoalStatus.adopted,
        createdAt: DateTime(2026, 12, 1),
      ),
    ],
  );
}

Set<String> placedIds(GraphData data) => {
      for (final t in data.tasks)
        if (t.status == TaskStatus.placed || t.status == TaskStatus.done)
          t.id,
    };

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('ツリー分割', () {
    test('ゴールツリー／通常ツリー／未接続グループに分かれる', () {
      final data = fixture();
      final trees = partitionTrees(data, placedIds(data));
      expect(trees.length, 3);

      final goalTree = trees[0];
      expect(goalTree.hasGoal, isTrue);
      expect(goalTree.goalId, 'goal1');
      expect(goalTree.title, '引っ越し');
      expect(goalTree.taskIds, {'m1', 'm2', 'm3', 'm4'});
      expect(goalTree.rootIds, [goalRef('goal1')]);

      final plain = trees[1];
      expect(plain.hasGoal, isFalse);
      expect(plain.taskIds, {'s1', 's2'});
      expect(plain.title, '買い物リスト');
      expect(plain.rootIds, ['s1']);

      final unconnected = trees[2];
      expect(unconnected.isUnconnectedGroup, isTrue);
      expect(unconnected.taskIds, {'x1'});
      expect(unconnected.title, 'まだつながっていないタスク');
    });

    test('未配置タスクはどのツリーにも入らない', () {
      final data = fixture();
      final trees = partitionTrees(data, placedIds(data));
      for (final t in trees) {
        expect(t.taskIds.contains('u1'), isFalse);
      }
    });

    test('ゴール所属だけのタスクは暗黙の線でゴールツリーに入る', () {
      final data = fixture();
      final trees = partitionTrees(data, placedIds(data));
      final goalTree = trees.firstWhere((t) => t.goalId == 'goal1');
      expect(goalTree.links, contains((goalRef('goal1'), 'm4')));
      // 実線ではないので edges には入らない。
      expect(
        goalTree.edges.any((e) => e.from == goalRef('goal1') && e.to == 'm4'),
        isFalse,
      );
    });

    test('提案の仮の線（extraEdges）でゴーストがツリーに付く', () {
      final data = fixture();
      final ids = {...placedIds(data), 'u1'};
      final trees = partitionTrees(
        data,
        ids,
        extraEdges: [('m2', 'u1')],
      );
      final goalTree = trees.firstWhere((t) => t.goalId == 'goal1');
      expect(goalTree.taskIds, contains('u1'));
      // u1 が付いたので未接続グループには残らない。
      final unconnected = trees.firstWhere((t) => t.isUnconnectedGroup);
      expect(unconnected.taskIds, {'x1'});
    });

    test('同じデータからは必ず同じ分割になる（決定性）', () {
      final data = fixture();
      final a = partitionTrees(data, placedIds(data));
      final b = partitionTrees(data, placedIds(data));
      expect(
        a.map((t) => t.key).toList(),
        b.map((t) => t.key).toList(),
      );
      for (var i = 0; i < a.length; i++) {
        expect(a[i].nodeIds, b[i].nodeIds);
        expect(a[i].links, b[i].links);
      }
    });
  });

  group('ツリーレイアウト', () {
    test('子は必ず親より下に来て、深さも深くなる（分岐・収束）', () {
      final data = fixture();
      // 収束先 m5（m2 と m3 の両方から受ける）を足す。
      data.tasks.add(
          task('m5', '引っ越し当日', createdAt: DateTime(2026, 12, 4, 13), goalId: 'goal1'));
      data.edges.add(edge('e4', 'm2', 'm5'));
      data.edges.add(edge('e5', 'm3', 'm5'));
      final ids = {...placedIds(data), 'm5'};
      final goalTree = partitionTrees(data, ids)
          .firstWhere((t) => t.goalId == 'goal1');
      final layout = computeTreeLayout(data: data, tree: goalTree);

      for (final (from, to) in goalTree.links) {
        final pf = layout[from]!;
        final pt = layout[to]!;
        expect(pt.y, greaterThan(pf.y), reason: '$from → $to は下方向');
        expect(pt.depth, greaterThan(pf.depth), reason: '$from → $to は深く');
      }
      // 行は全ノードで重ならない。
      final rows = layout.positions.values.map((p) => p.row).toSet();
      expect(rows.length, layout.positions.length);
      // ゴールが先頭（行0・深さ0）。
      final g = layout[goalRef('goal1')]!;
      expect(g.row, 0);
      expect(g.depth, 0);
      // 収束先は両方の親より深い。
      expect(layout['m5']!.depth, greaterThan(layout['m2']!.depth));
      expect(layout['m5']!.depth, greaterThan(layout['m3']!.depth));
      // 子は親より字下げされる（x が大きい）。
      expect(layout['m2']!.x, greaterThan(layout['m1']!.x));
    });

    test('レイアウトは決定的', () {
      final data = fixture();
      final tree = partitionTrees(data, placedIds(data)).first;
      final a = computeTreeLayout(data: data, tree: tree);
      final b = computeTreeLayout(data: data, tree: tree);
      for (final key in a.positions.keys) {
        expect(a[key]!.x, b[key]!.x);
        expect(a[key]!.y, b[key]!.y);
        expect(a[key]!.row, b[key]!.row);
      }
    });

    test('循環データでも落ちず、全ノードに位置が付く', () {
      final data = GraphData(
        tasks: [
          task('a', 'A', createdAt: DateTime(2026, 12, 4, 9)),
          task('b', 'B', createdAt: DateTime(2026, 12, 4, 10)),
        ],
        edges: [edge('c1', 'a', 'b'), edge('c2', 'b', 'a')],
      );
      final trees = partitionTrees(data, {'a', 'b'});
      expect(trees, hasLength(1));
      final layout = computeTreeLayout(data: data, tree: trees.single);
      expect(layout.positions.keys, containsAll(['a', 'b']));
    });
  });

  group('見直しの材料', () {
    test('ツリーごとのつながりと未接続が組み立つ', () {
      final data = fixture();
      final review = buildConnectionReview(data);
      expect(review.groups.length, 2);

      final goalGroup = review.groups[0];
      expect(goalGroup.tree.goalId, 'goal1');
      final pairs = goalGroup.connections
          .map((c) => '${c.fromRef}>${c.toRef}')
          .toList();
      expect(pairs, containsAll([
        '${goalRef('goal1')}>m1',
        'm1>m2',
        'm1>m3',
        '${goalRef('goal1')}>m4',
      ]));
      // 暗黙の線（ゴール所属のみ）は implicit で edgeId なし。
      final implicit = goalGroup.connections
          .firstWhere((c) => c.toRef == 'm4');
      expect(implicit.implicit, isTrue);
      expect(implicit.edgeId, isNull);
      final real = goalGroup.connections.firstWhere((c) => c.toRef == 'm1');
      expect(real.implicit, isFalse);
      expect(real.edgeId, 'e0');

      expect(review.unconnected.map((t) => t.id), ['x1']);
    });
  });

  group('見直しの操作（ストア）', () {
    GraphStore seeded(GraphData data) {
      final store = GraphStore(clock: () => _now, aiEngine: NullAiEngine());
      store.seedData(data);
      return store;
    }

    test('線を外す→戻すで元通りになる', () {
      final data = fixture();
      final store = seeded(data);
      final removed = store.removeEdgeById('e1');
      expect(removed, isNotNull);
      expect(data.edges.any((e) => e.id == 'e1'), isFalse);
      store.restoreEdge(removed!);
      expect(data.edges.any((e) => e.id == 'e1'), isTrue);
    });

    test('つなぎ先を変えると線が付け替わり、手直しフラグが立つ', () {
      final data = fixture();
      final store = seeded(data);
      final old = store.reconnectEdge('e3', newFrom: 'm3');
      expect(old, isNotNull);
      expect(old!.from, 's1');
      expect(old.to, 's2');
      final e = data.edges.firstWhere((e) => e.id == 'e3');
      expect(e.from, 'm3');
      expect(e.to, 's2');
      expect(e.manual, isTrue);
      // 戻すと元の前後になる。
      store.restoreEdgeEndpoints('e3', old.from, old.to);
      expect(e.from, 's1');
      expect(e.to, 's2');
    });

    test('循環になる付け替えはできない', () {
      final data = fixture();
      final store = seeded(data);
      expect(store.canConnect('m2', 'm1'), isFalse); // m1→m2 の逆は循環
      expect(store.canConnect('m1', 'm2'), isFalse); // 重複
      expect(store.canConnect('m1', 'm1'), isFalse); // 自己線
      expect(store.reconnectEdge('e1', newFrom: 'm2'), isNull);
      final e = data.edges.firstWhere((e) => e.id == 'e1');
      expect(e.from, 'm1');
      expect(e.to, 'm2');
    });

    test('未接続タスクをつなぐと見直しの未接続から消える', () {
      final data = fixture();
      final store = seeded(data);
      final e = store.connectTaskAfter('x1', 's2');
      expect(e, isNotNull);
      expect(e!.from, 's2');
      expect(e.to, 'x1');
      expect(e.manual, isTrue);
      final review = buildConnectionReview(data);
      expect(review.unconnected, isEmpty);
    });

    test('ゴールへの付け外し（暗黙の線）', () {
      final data = fixture();
      final store = seeded(data);
      final prev = store.attachGoalLink('x1', 'goal1');
      expect(prev, isNull); // 元は未所属
      expect(data.taskById('x1')!.goalId, 'goal1');
      final review = buildConnectionReview(data);
      expect(review.unconnected, isEmpty);
      final goalGroup = review.groups.firstWhere((g) => g.tree.goalId == 'goal1');
      expect(
        goalGroup.connections
            .any((c) => c.implicit && c.toRef == 'x1'),
        isTrue,
      );
      final detached = store.detachGoalLink('x1');
      expect(detached, 'goal1');
      expect(data.taskById('x1')!.goalId, isNull);
      store.restoreGoalLink('x1', detached);
      expect(data.taskById('x1')!.goalId, 'goal1');
    });

    test('edgeCreatesCycle の基本', () {
      final data = fixture();
      expect(edgeCreatesCycle(data, 'm3', 'm1'), isTrue);
      expect(edgeCreatesCycle(data, 'm3', 'x1'), isFalse);
      // 付け替え中は自分の線を無いものとして数える。
      expect(
        edgeCreatesCycle(data, 'm1', 'm2', ignoreEdgeId: 'e1'),
        isFalse,
      );
    });
  });
}

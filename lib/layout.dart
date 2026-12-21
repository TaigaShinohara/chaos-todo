import 'models.dart';
import 'graph_models.dart';

/// ノード図の自動配置（SPEC v2「レイアウト」）。
///
/// - 縦方向の流れ: 上＝先、下＝後。ゴールの印は先頭
/// - つながりをたどった深さ（最長路）で段を決め、同じ段は横に並べる
/// - 同じ段の並びは親の並び順に寄せる（交差を減らす）
/// - 決定性: 同じデータからは必ず同じ配置。同点は作成日時→id 順
/// - 手直し位置（manualDepth / manualOrder）が自動配置より優先
/// - 循環データでも落ちない（深さ計算は反復上限つき）

class NodePos {
  const NodePos({required this.x, required this.y, required this.depth, required this.order});
  final double x;
  final double y;
  final int depth;
  final int order;
}

class GraphLayout {
  GraphLayout({required this.positions, required this.width, required this.height});

  /// キー: タスク id、または goalRef(ゴール id)。
  final Map<String, NodePos> positions;
  final double width;
  final double height;

  NodePos? operator [](String key) => positions[key];
}

const double kColWidth = 148;
const double kRowHeight = 116;
const double kTopPad = 30;
const double kSidePad = 60;

/// [taskIds] の範囲（＋関係するゴールの印）だけを配置する。
GraphLayout computeLayout({
  required GraphData data,
  required Set<String> taskIds,
  double colWidth = kColWidth,
  double rowHeight = kRowHeight,
  List<(String, String)> extraEdges = const [],
}) {
  final tasks = <String, TaskNode>{};
  for (final t in data.tasks) {
    if (taskIds.contains(t.id)) tasks[t.id] = t;
  }
  // ゴールの印: 範囲内のタスクが属する採用済みゴール。
  final goalIds = <String>{};
  for (final t in tasks.values) {
    final g = t.goalId == null ? null : data.goalById(t.goalId!);
    if (g != null &&
        (g.status == GoalStatus.adopted || g.status == GoalStatus.achieved)) {
      goalIds.add(g.id);
    }
  }

  final nodes = <String>{...tasks.keys, for (final g in goalIds) goalRef(g)};

  // 隣接（範囲内のみ）。明示エッジ＋「ゴール未所属でない・入線なし」タスクへの
  // ゴールからの暗黙の線。
  final parents = <String, List<String>>{for (final n in nodes) n: []};
  final children = <String, List<String>>{for (final n in nodes) n: []};
  void link(String from, String to) {
    if (from == to || !nodes.contains(from) || !nodes.contains(to)) return;
    if (children[from]!.contains(to)) return;
    children[from]!.add(to);
    parents[to]!.add(from);
  }

  for (final e in data.edges) {
    link(e.from, e.to);
  }
  for (final (from, to) in extraEdges) {
    link(from, to);
  }
  final hasIncoming = <String>{
    for (final e in data.edges)
      if (nodes.contains(e.to) && nodes.contains(e.from)) e.to,
  };
  for (final t in tasks.values) {
    if (t.goalId != null && goalIds.contains(t.goalId) && !hasIncoming.contains(t.id)) {
      link(goalRef(t.goalId!), t.id);
    }
  }

  // 深さ = 根からの最長路（反復緩和・上限つきで循環でも止まる）。
  final depth = <String, int>{for (final n in nodes) n: 0};
  for (var i = 0; i < nodes.length + 1; i++) {
    var changed = false;
    for (final n in nodes) {
      for (final c in children[n]!) {
        if (depth[c]! < depth[n]! + 1) {
          depth[c] = depth[n]! + 1;
          changed = true;
        }
      }
    }
    if (!changed) break;
  }
  // 手直し位置の深さが優先。
  for (final t in tasks.values) {
    if (t.manualDepth != null) depth[t.id] = t.manualDepth!;
  }

  // 段ごとにまとめる。
  final levels = <int, List<String>>{};
  for (final n in nodes) {
    levels.putIfAbsent(depth[n]!, () => []).add(n);
  }
  final sortedDepths = levels.keys.toList()..sort();

  DateTime createdOf(String id) {
    if (isGoalRef(id)) {
      return data.goalById(goalIdOfRef(id))?.createdAt ?? DateTime(0);
    }
    return tasks[id]?.createdAt ?? DateTime(0);
  }

  double? manualOrderOf(String id) =>
      isGoalRef(id) ? null : tasks[id]?.manualOrder;

  final orderOf = <String, int>{};
  final positions = <String, NodePos>{};
  var maxBreadth = 1;
  for (final d in sortedDepths) {
    final level = levels[d]!;
    // 並びの物差しは全ノード共通の「列位置」（小さいほど左）。
    // - 手直し位置（manualOrder）は列単位の値そのもの
    //   （ドラッグのドロップ位置 dx / 列幅で記録される）
    // - 手直しでないノードは、親の並び順（最も左の親の列番号）に寄せる
    // - 親が範囲内にいないノードは、作成順に後ろへ回す
    // 手直しの有無で優劣を付けず同じ物差しで比べるので、右へ置き直した
    // ノードが手直しでない兄弟より左端に来ることはない（L12 の残件・N2）。
    final byCreated = [...level]..sort((a, b) {
        final c = createdOf(a).compareTo(createdOf(b));
        return c != 0 ? c : a.compareTo(b);
      });
    final createdRank = <String, int>{
      for (var i = 0; i < byCreated.length; i++) byCreated[i]: i,
    };
    double sortKey(String id) {
      final m = manualOrderOf(id);
      if (m != null) return m;
      var best = double.infinity;
      for (final p in parents[id]!) {
        final o = orderOf[p];
        if (o != null && o < best) best = o.toDouble();
      }
      if (best != double.infinity) return best;
      // 親が範囲内にいない（段の先頭など）: 作成順で後ろに並べる。
      return 1000000.0 + createdRank[id]!;
    }

    level.sort((a, b) {
      final ka = sortKey(a);
      final kb = sortKey(b);
      if (ka != kb) return ka.compareTo(kb);
      final ca = createdOf(a).compareTo(createdOf(b));
      if (ca != 0) return ca;
      return a.compareTo(b);
    });
    if (level.length > maxBreadth) maxBreadth = level.length;
    for (var i = 0; i < level.length; i++) {
      orderOf[level[i]] = i;
    }
  }

  final width = maxBreadth * colWidth + kSidePad * 2;
  for (final d in sortedDepths) {
    final level = levels[d]!;
    for (var i = 0; i < level.length; i++) {
      final id = level[i];
      positions[id] = NodePos(
        x: width / 2 + (i - (level.length - 1) / 2) * colWidth,
        y: kTopPad + d * rowHeight,
        depth: d,
        order: i,
      );
    }
  }
  final maxDepth = sortedDepths.isEmpty ? 0 : sortedDepths.last;
  return GraphLayout(
    positions: positions,
    width: width,
    height: kTopPad * 2 + (maxDepth + 1) * rowHeight,
  );
}

/// 画面②の「今日の道」の範囲を決める。
///
/// 実体で描くのは: 今日以前の日付ヒント（または日付なし）の配置済みタスク、
/// 今日完了したタスク、その前後1手。それ以外は淡い点に省略する。
({Set<String> scope, Set<String> faint}) todayScope(GraphData data, DateTime today) {
  final t = DateTime(today.year, today.month, today.day);
  final placed = <String, TaskNode>{};
  for (final task in data.tasks) {
    if (task.status == TaskStatus.placed || task.status == TaskStatus.done) {
      placed[task.id] = task;
    }
  }
  final core = <String>{};
  for (final task in placed.values) {
    if (task.status == TaskStatus.done) {
      if (task.doneDate != null &&
          DateTime(task.doneDate!.year, task.doneDate!.month, task.doneDate!.day) == t) {
        core.add(task.id);
      }
      continue;
    }
    final hint = task.dateHint;
    if (hint == null || !DateTime(hint.year, hint.month, hint.day).isAfter(t)) {
      core.add(task.id);
    }
  }
  final scope = {...core};
  for (final e in data.edges) {
    if (core.contains(e.from) && placed.containsKey(e.to)) scope.add(e.to);
    if (core.contains(e.to) && placed.containsKey(e.from)) scope.add(e.from);
  }
  // 「この先」はこれからの分だけ。完了済み（今日分は scope に入る）は
  // 混ぜない（終わったものが「これから」に見えないように）。
  final faint = placed.keys
      .where((id) => placed[id]!.status != TaskStatus.done)
      .toSet()
      .difference(scope);
  return (scope: scope, faint: faint);
}

/// 表示範囲外の親も含む。道の名前や仮の線は前提条件にしない。
Set<String> nextTaskIds(GraphData data, Set<String> scope, {DateTime? today}) {
  final unfinished = {
    for (final task in data.tasks)
      if (task.status != TaskStatus.done) task.id,
  };
  final blocked = {
    for (final edge in data.edges)
      if (unfinished.contains(edge.from) && data.requiresCompletion(edge)) edge.to,
  };
  return {
    for (final task in data.tasks)
      if (scope.contains(task.id) &&
          task.status == TaskStatus.placed &&
          !blocked.contains(task.id) &&
          (today == null || task.dateHint == null ||
              !dateOnly(task.dateHint!).isAfter(dateOnly(today))))
        task.id,
  };
}

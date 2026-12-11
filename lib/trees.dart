import 'graph_models.dart';

/// ツリー分割と上から下のツリーレイアウト（v0.7.0〜）。
///
/// 本人の要望（2026-12-07）:
/// - タスクをツリーごとに分ける
/// - ツリーは上から下に伸びていくようにする（スマホで見やすく）
///
/// ## ツリーの定義
///
/// 図に出すタスク（＋関係するゴールの印）を、つながりで結ばれた
/// まとまり（連結成分）ごとに分けたものが「ツリー」。
///
/// - リンクとして数えるもの: 実線（GraphEdge）／提案の仮の線
///   （extraEdges）／ゴールからの暗黙の線（ゴール所属で入線のない
///   タスクへ。layout.dart の computeLayout と同じ規則）
/// - ゴールの印を含むツリーは「ゴールツリー」で、ゴールの印が根になる
/// - ゴールを含まないツリーは、入線のないタスクが根になる
/// - リンクが1本もないタスク（単独）は、1件ずつ分けずに全部まとめて
///   1つの「未接続グループ」（isUnconnectedGroup）にする。
///   図では「まだつながっていないタスク」の見出しで一番下に出る
/// - 並び順は決定的: ゴールツリー（ゴールの作成順）→ 通常ツリー
///   （根の作成順）→ 未接続グループ。同じデータからは必ず同じ分割になる

class WorkflowTree {
  WorkflowTree({
    required this.key,
    required this.goalId,
    required this.nodeIds,
    required this.taskIds,
    required this.edges,
    required this.links,
    required this.rootIds,
    required this.isUnconnectedGroup,
    required this.title,
  });

  /// 安定したキー（セクションの識別用）。
  final String key;

  /// ゴールツリーのゴール id。ゴールなしツリー・未接続グループは null。
  final String? goalId;

  /// ノード id の並び（goalRef を含む。順序は決定的）。
  final List<String> nodeIds;

  /// このツリーに属するタスク id。
  final Set<String> taskIds;

  /// ツリー内の実線だけ。
  final List<GraphEdge> edges;

  /// 描画・レイアウトに使うリンク全部（実線＋仮の線＋暗黙の線）。
  final List<(String, String)> links;

  /// 入線のないノード（goalRef を含めば先頭）。
  final List<String> rootIds;

  /// リンクのないタスクをまとめたグループか。
  final bool isUnconnectedGroup;

  /// セクションの見出し（ゴール名／根のタスク／未接続グループの名前）。
  final String title;

  bool get hasGoal => goalId != null;
}

/// [taskIds] の範囲をツリーに分割する。
///
/// ゴールの印は、範囲内のタスクが属する採用済み／達成済みゴールと、
/// 範囲内のタスクへ goalRef から実線が来ているゴールを対象にする
/// （computeLayout と同じ考え方）。
List<WorkflowTree> partitionTrees(
  GraphData data,
  Set<String> taskIds, {
  List<(String, String)> extraEdges = const [],
}) {
  final tasks = <String, TaskNode>{};
  for (final t in data.tasks) {
    if (taskIds.contains(t.id)) tasks[t.id] = t;
  }
  if (tasks.isEmpty) return const [];

  // ゴールの印の対象。
  final goalIds = <String>{};
  for (final t in tasks.values) {
    final g = t.goalId == null ? null : data.goalById(t.goalId!);
    if (g != null &&
        (g.status == GoalStatus.adopted || g.status == GoalStatus.achieved)) {
      goalIds.add(g.id);
    }
  }
  for (final e in data.edges) {
    if (isGoalRef(e.from) && tasks.containsKey(e.to)) {
      final g = data.goalById(goalIdOfRef(e.from));
      if (g != null &&
          (g.status == GoalStatus.adopted ||
              g.status == GoalStatus.achieved)) {
        goalIds.add(g.id);
      }
    }
  }

  final nodes = <String>{...tasks.keys, for (final g in goalIds) goalRef(g)};

  // リンクを集める（重複・自己リンク・範囲外は除く）。
  final links = <(String, String)>[];
  final linkKeys = <String>{};
  void link(String from, String to) {
    if (from == to || !nodes.contains(from) || !nodes.contains(to)) return;
    if (!linkKeys.add('$from>$to')) return;
    links.add((from, to));
  }

  for (final e in data.edges) {
    link(e.from, e.to);
  }
  for (final (from, to) in extraEdges) {
    link(from, to);
  }
  final hasIncoming = <String>{for (final l in links) l.$2};
  for (final t in tasks.values) {
    if (t.goalId != null &&
        goalIds.contains(t.goalId) &&
        !hasIncoming.contains(t.id)) {
      link(goalRef(t.goalId!), t.id);
    }
  }

  // 連結成分（union-find、無向で数える）。
  final parent = <String, String>{for (final n in nodes) n: n};
  String find(String x) {
    var root = x;
    while (parent[root] != root) {
      root = parent[root]!;
    }
    var cur = x;
    while (parent[cur] != root) {
      final next = parent[cur]!;
      parent[cur] = root;
      cur = next;
    }
    return root;
  }

  for (final (from, to) in links) {
    final ra = find(from);
    final rb = find(to);
    if (ra != rb) parent[ra] = rb;
  }
  final components = <String, List<String>>{};
  for (final n in nodes) {
    components.putIfAbsent(find(n), () => []).add(n);
  }

  DateTime createdOf(String id) {
    if (isGoalRef(id)) {
      return data.goalById(goalIdOfRef(id))?.createdAt ?? DateTime(0);
    }
    return tasks[id]?.createdAt ?? DateTime(0);
  }

  int cmpNode(String a, String b) {
    // goalRef は常に先頭側へ。
    final ga = isGoalRef(a) ? 0 : 1;
    final gb = isGoalRef(b) ? 0 : 1;
    if (ga != gb) return ga - gb;
    final c = createdOf(a).compareTo(createdOf(b));
    return c != 0 ? c : a.compareTo(b);
  }

  final trees = <WorkflowTree>[];
  final isolated = <String>[];

  for (final members in components.values) {
    final memberSet = members.toSet();
    final compLinks = [
      for (final l in links)
        if (memberSet.contains(l.$1) && memberSet.contains(l.$2)) l,
    ];
    final compGoalRefs = members.where(isGoalRef).toList();
    if (compLinks.isEmpty && compGoalRefs.isEmpty && members.length == 1) {
      // リンクのない単独タスクは未接続グループへ回す。
      isolated.add(members.single);
      continue;
    }
    // ゴールツリーのゴール: 複数ゴールが1成分に混ざる時は一番古いゴール。
    String? treeGoalId;
    if (compGoalRefs.isNotEmpty) {
      final sorted = [...compGoalRefs]..sort(cmpNode);
      treeGoalId = goalIdOfRef(sorted.first);
    }
    final incoming = <String>{for (final l in compLinks) l.$2};
    final roots = members.where((n) => !incoming.contains(n)).toList()
      ..sort(cmpNode);
    final sortedMembers = [...members]..sort(cmpNode);
    final compTaskIds = members.where((n) => !isGoalRef(n)).toSet();
    final goal = treeGoalId == null ? null : data.goalById(treeGoalId);
    final String title;
    if (goal != null) {
      title = goal.name;
    } else {
      final rootTask = roots
          .map((r) => tasks[r])
          .whereType<TaskNode>()
          .firstOrNull;
      title = rootTask?.text ?? 'つながり';
    }
    trees.add(WorkflowTree(
      key: treeGoalId != null
          ? 'goal:$treeGoalId'
          : 'tree:${sortedMembers.first}',
      goalId: treeGoalId,
      nodeIds: sortedMembers,
      taskIds: compTaskIds,
      edges: [
        for (final e in data.edges)
          if (memberSet.contains(e.from) && memberSet.contains(e.to)) e,
      ],
      links: compLinks,
      rootIds: roots,
      isUnconnectedGroup: false,
      title: title,
    ));
  }

  // ツリーの並び: ゴールツリー（ゴール作成順）→ 通常ツリー（根の作成順）。
  trees.sort((a, b) {
    final ga = a.hasGoal ? 0 : 1;
    final gb = b.hasGoal ? 0 : 1;
    if (ga != gb) return ga - gb;
    final ra = a.rootIds.isEmpty ? a.nodeIds.first : a.rootIds.first;
    final rb = b.rootIds.isEmpty ? b.nodeIds.first : b.rootIds.first;
    final c = createdOf(ra).compareTo(createdOf(rb));
    return c != 0 ? c : a.key.compareTo(b.key);
  });

  if (isolated.isNotEmpty) {
    isolated.sort(cmpNode);
    trees.add(WorkflowTree(
      key: 'unconnected',
      goalId: null,
      nodeIds: isolated,
      taskIds: isolated.toSet(),
      edges: const [],
      links: const [],
      rootIds: isolated,
      isUnconnectedGroup: true,
      title: 'まだつながっていないタスク',
    ));
  }
  return trees;
}

// ---------------------------------------------------------------------------
// 上から下のツリーレイアウト
// ---------------------------------------------------------------------------

class TreeNodePos {
  const TreeNodePos({
    required this.x,
    required this.y,
    required this.depth,
    required this.row,
  });

  /// ノード中心の x（深さで字下げされる）。
  final double x;

  /// ノード中心の y（根から深さ優先で上から下へ増える）。
  final double y;
  final int depth;
  final int row;
}

class TreeLayoutResult {
  const TreeLayoutResult({
    required this.positions,
    required this.width,
    required this.height,
    required this.maxDepth,
  });

  /// キー: タスク id、または goalRef(ゴール id)。値は中心座標。
  final Map<String, TreeNodePos> positions;
  final double width;
  final double height;
  final int maxDepth;

  TreeNodePos? operator [](String key) => positions[key];
}

/// 1ツリー分を「上から下」へ配置する。
///
/// - 根が一番上、子は必ず親より下（行は深さの層順に決める。
///   深さは最長路なので、収束先も全部の親より下に来る）
/// - 深さは字下げ（x）で表す。横スクロールは不要な前提の幅に収める
/// - 同じ深さの中では、親の行に近い順→作成順→id 順（決定性）
/// - 手直しの深さ（manualDepth）は自動の深さより優先する
///   （その場合だけ「子が親より下」の保証より本人の置き方を取る）
/// - 循環データでも落ちない（深さ計算は反復上限つき）
TreeLayoutResult computeTreeLayout({
  required GraphData data,
  required WorkflowTree tree,
  double indent = 30,
  double rowHeight = 68,
  double leftPad = 27,
  double topPad = 10,
  double nodeDiameter = 46,
}) {
  final nodes = tree.nodeIds.toSet();
  final children = <String, List<String>>{for (final n in nodes) n: []};
  final parents = <String, List<String>>{for (final n in nodes) n: []};
  for (final (from, to) in tree.links) {
    if (!nodes.contains(from) || !nodes.contains(to)) continue;
    if (children[from]!.contains(to)) continue;
    children[from]!.add(to);
    parents[to]!.add(from);
  }

  DateTime createdOf(String id) {
    if (isGoalRef(id)) {
      return data.goalById(goalIdOfRef(id))?.createdAt ?? DateTime(0);
    }
    return data.taskById(id)?.createdAt ?? DateTime(0);
  }

  int cmpNode(String a, String b) {
    final ga = isGoalRef(a) ? 0 : 1;
    final gb = isGoalRef(b) ? 0 : 1;
    if (ga != gb) return ga - gb;
    final c = createdOf(a).compareTo(createdOf(b));
    return c != 0 ? c : a.compareTo(b);
  }

  // 深さ = 根からの最長路（反復緩和・上限つき）。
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
  for (final id in nodes) {
    if (isGoalRef(id)) continue;
    final manual = data.taskById(id)?.manualDepth;
    if (manual != null) depth[id] = manual;
  }

  // 行は深さの層順に決める。深さは最長路なので、子は全部の親より
  // 必ず下の層に来る（収束でも崩れない）。同じ深さの中では、
  // 親の行が小さい順→手直しの並び→作成順→id 順で並べる。
  final byDepth = <int, List<String>>{};
  for (final n in nodes) {
    byDepth.putIfAbsent(depth[n]!, () => []).add(n);
  }
  final sortedDepths = byDepth.keys.toList()..sort();
  final rowOf = <String, int>{};
  final order = <String>[];
  for (final d in sortedDepths) {
    final layer = byDepth[d]!;
    double parentKey(String id) {
      var best = double.infinity;
      for (final p in parents[id]!) {
        final r = rowOf[p];
        if (r != null && r < best) best = r.toDouble();
      }
      return best;
    }

    double manualKey(String id) {
      final manual =
          isGoalRef(id) ? null : data.taskById(id)?.manualOrder;
      if (manual != null) return manual;
      final byCreated = [...layer]..sort(cmpNode);
      return 1000000.0 + byCreated.indexOf(id);
    }

    layer.sort((a, b) {
      final pa = parentKey(a);
      final pb = parentKey(b);
      if (pa != pb) return pa.compareTo(pb);
      final ma = manualKey(a);
      final mb = manualKey(b);
      if (ma != mb) return ma.compareTo(mb);
      return cmpNode(a, b);
    });
    for (final id in layer) {
      rowOf[id] = order.length;
      order.add(id);
    }
  }

  final positions = <String, TreeNodePos>{};
  var maxDepth = 0;
  for (var row = 0; row < order.length; row++) {
    final id = order[row];
    final d = depth[id]!;
    if (d > maxDepth) maxDepth = d;
    positions[id] = TreeNodePos(
      x: leftPad + d * indent + nodeDiameter / 2,
      y: topPad + row * rowHeight + nodeDiameter / 2,
      depth: d,
      row: row,
    );
  }
  return TreeLayoutResult(
    positions: positions,
    width: leftPad * 2 + maxDepth * indent + nodeDiameter + 220,
    height: topPad * 2 + order.length * rowHeight,
    maxDepth: maxDepth,
  );
}

/// 画面幅に収まるように、深さ1段あたりの字下げ（px）を決める。
///
/// 字下げ 30px のままだと、深いツリーでは行の文字の幅が無くなり、
/// 行の横幅があふれる（深さ11前後〜）。ノード（左余白・直径・間隔）と
/// 文字の最小幅 [minLabelWidth] を残せる範囲まで字下げを縮める。
/// 下限は [minIndent]、上限は [maxIndent]（通常の見た目）。
double fitTreeIndent({
  required double screenWidth,
  required int maxDepth,
  double maxIndent = 30,
  double minIndent = 6,
  double minLabelWidth = 120,
  double leftPad = 27,
  double nodeDiameter = 46,
  double gapAfterNode = 10,
  double rightGap = 12,
}) {
  if (maxDepth <= 0) return maxIndent;
  final room = screenWidth -
      leftPad -
      nodeDiameter -
      gapAfterNode -
      rightGap -
      minLabelWidth;
  return (room / maxDepth).clamp(minIndent, maxIndent).toDouble();
}

// ---------------------------------------------------------------------------
// つながりの見直し（レビュー）用モデル
// ---------------------------------------------------------------------------

/// 見直し画面の1行分のつながり。
class ReviewConnection {
  const ReviewConnection({
    required this.fromRef,
    required this.toRef,
    required this.implicit,
    this.edgeId,
  });

  /// 前のタスク id、または goalRef(ゴール id)。
  final String fromRef;

  /// 次のタスク id。
  final String toRef;

  /// 実線ではなく「ゴール所属から来る暗黙の線」か。
  /// 暗黙の線は外す＝ゴールから外す、として扱う（線そのものは無い）。
  final bool implicit;

  /// 実線の id（implicit の時は null）。
  final String? edgeId;
}

/// 見直し画面の1グループ（= 1ツリー）分のつながり。
class ReviewGroup {
  const ReviewGroup({required this.tree, required this.connections});
  final WorkflowTree tree;
  final List<ReviewConnection> connections;
}

/// 全タスクのつながりを見直すための材料を組み立てる。
///
/// 対象は配置済み・完了のタスク全部（図の「今日の道」の範囲ではない）。
/// 戻り値: groups = ツリーごとのつながり一覧（図の見た目の順）、
/// unconnected = まだつながっていないタスク（作成順）。
({List<ReviewGroup> groups, List<TaskNode> unconnected})
    buildConnectionReview(GraphData data) {
  final scope = <String>{
    for (final t in data.tasks)
      if (t.status == TaskStatus.placed || t.status == TaskStatus.done) t.id,
  };
  final trees = partitionTrees(data, scope);
  final groups = <ReviewGroup>[];
  final unconnected = <TaskNode>[];
  for (final tree in trees) {
    if (tree.isUnconnectedGroup) {
      final list = [
        for (final id in tree.taskIds)
          if (data.taskById(id) != null) data.taskById(id)!,
      ]..sort((a, b) {
          final c = a.createdAt.compareTo(b.createdAt);
          return c != 0 ? c : a.id.compareTo(b.id);
        });
      unconnected.addAll(list);
      continue;
    }
    final realKeys = {for (final e in tree.edges) '${e.from}>${e.to}'};
    final layout = computeTreeLayout(data: data, tree: tree);
    int rowOf(String ref) => layout[ref]?.row ?? 1 << 30;
    final connections = <ReviewConnection>[];
    for (final e in tree.edges) {
      connections.add(ReviewConnection(
        fromRef: e.from,
        toRef: e.to,
        implicit: false,
        edgeId: e.id,
      ));
    }
    // 暗黙の線（ゴール所属のみで線がないもの）も1行として出す。
    for (final (from, to) in tree.links) {
      if (realKeys.contains('$from>$to')) continue;
      if (!isGoalRef(from)) continue;
      connections.add(ReviewConnection(fromRef: from, toRef: to, implicit: true));
    }
    connections.sort((a, b) {
      final ra = rowOf(a.fromRef);
      final rb = rowOf(b.fromRef);
      if (ra != rb) return ra - rb;
      return rowOf(a.toRef) - rowOf(b.toRef);
    });
    groups.add(ReviewGroup(tree: tree, connections: connections));
  }
  return (groups: groups, unconnected: unconnected);
}

/// from→to の線を足すと循環ができるか（[ignoreEdgeId] の線は無いものとして数える）。
bool edgeCreatesCycle(
  GraphData data,
  String from,
  String to, {
  String? ignoreEdgeId,
}) {
  final adj = <String, List<String>>{};
  for (final e in data.edges) {
    if (e.id == ignoreEdgeId) continue;
    adj.putIfAbsent(e.from, () => []).add(e.to);
  }
  final stack = [to];
  final visited = <String>{};
  while (stack.isNotEmpty) {
    final cur = stack.removeLast();
    if (cur == from) return true;
    if (!visited.add(cur)) continue;
    stack.addAll(adj[cur] ?? const []);
  }
  return false;
}

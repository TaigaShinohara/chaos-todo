import 'models.dart';

/// JSON のリストを「文字列だけの実リスト」に寄せる。
/// `.cast<String>()` の遅延キャストは、壊れたデータに数値などが
/// 混じっていると読む側で TypeError として漏れるため使わない
/// （監査 中-2 と同種の対策を保存データ側にも）。
List<String> stringListFromJson(dynamic v) {
  if (v is! List) return const [];
  return [for (final e in v) if (e is String) e];
}

/// カオスtodo v2 のデータモデル（SPEC v2）。
/// タスク（ノード）／つながり（エッジ）／ゴール／AI提案 の4種。

enum TaskStatus { unplaced, placed, done }

enum GoalStatus { proposed, adopted, rejected, achieved }

enum ProposalStatus { pending, accepted, rejected, held }

/// ゴール id をエッジの from に使うときの接頭辞（図の先頭）。
String goalRef(String goalId) => 'goal:$goalId';

bool isGoalRef(String ref) => ref.startsWith('goal:');

String goalIdOfRef(String ref) => ref.substring('goal:'.length);

class TaskNode {
  TaskNode({
    required this.id,
    required this.text,
    required this.createdAt,
    this.status = TaskStatus.unplaced,
    this.goalId,
    this.dateHint,
    this.memo = false,
    this.manual = false,
    this.manualDepth,
    this.manualOrder,
    this.doneDate,
    this.reason,
    this.proposalRejectedAt,
    this.placementSource,
    this.placementAiUnavailable = false,
    this.isDummy = false,
  });

  final String id;
  String text;
  final DateTime createdAt;
  TaskStatus status;
  bool memo;
  String? goalId;
  DateTime? dateHint;

  /// 本人がドラッグ／つなぎ直しで決めた箇所。true の箇所はAIが上書きしない。
  bool manual;
  int? manualDepth;
  double? manualOrder;
  DateTime? doneDate;

  /// 直近に採用された配置の理由（一言）。詳細シートに出す。
  String? reason;

  /// 直近に採用された配置の由来（'ai' | 'rule' | 'user'）。
  /// 入線のない配置（先頭タスクなど）でも詳細シートに生成元を出すために、
  /// 線の origin から推定せずタスク側に持つ（N6）。
  String? placementSource;

  /// その配置が作られた時点で「この端末では端末AIが使えない」と
  /// 分かっていたか（詳細シートの生成元ラベルの注記用。軽-1）。
  /// 提案の aiUnavailable を採用時に写す。手直し配置では false。
  bool placementAiUnavailable;

  /// 「まだ置いとく」を選んだ日時。同日中は同じ提案を出し直さない。
  DateTime? proposalRejectedAt;

  /// 設定から入れた見本データか。true のものだけ「ダミーデータを消す」の対象。
  final bool isDummy;

  Map<String, dynamic> toJson() => {
        'id': id,
        'text': text,
        'memo': memo,
        'createdAt': createdAt.toIso8601String(),
        'status': status.name,
        'goalId': goalId,
        'dateHint': dateHint?.toIso8601String(),
        'manual': manual,
        'manualDepth': manualDepth,
        'manualOrder': manualOrder,
        'doneDate': doneDate?.toIso8601String(),
        'reason': reason,
        'proposalRejectedAt': proposalRejectedAt?.toIso8601String(),
        'placementSource': placementSource,
        'placementAiUnavailable': placementAiUnavailable,
        'isDummy': isDummy,
      };

  factory TaskNode.fromJson(Map<String, dynamic> j) {
    DateTime? p(dynamic v) => v == null ? null : DateTime.parse(v as String);
    return TaskNode(
      id: j['id'] as String,
      text: j['text'] as String,
      memo: j['memo'] == true,
      createdAt: DateTime.parse(j['createdAt'] as String),
      status: TaskStatus.values.firstWhere(
        (e) => e.name == (j['status'] as String? ?? 'unplaced'),
        orElse: () => TaskStatus.unplaced,
      ),
      goalId: j['goalId'] as String?,
      dateHint: p(j['dateHint']),
      manual: j['manual'] as bool? ?? false,
      manualDepth: (j['manualDepth'] as num?)?.toInt(),
      manualOrder: (j['manualOrder'] as num?)?.toDouble(),
      doneDate: p(j['doneDate']),
      reason: j['reason'] as String?,
      proposalRejectedAt: p(j['proposalRejectedAt']),
      // 旧データ（placementSource 無し）は null のまま読み、シート側は
      // 線の origin からの推定にフォールバックする。
      placementSource: j['placementSource'] as String?,
      placementAiUnavailable: j['placementAiUnavailable'] as bool? ?? false,
      isDummy: j['isDummy'] as bool? ?? false,
    );
  }
}

class GraphEdge {
  GraphEdge({
    required this.id,
    required this.from,
    required this.to,
    this.manual = false,
    this.origin = 'ai',
  });

  final String id;

  /// 前のタスク id、または goalRef(ゴール id)。
  /// 見直し画面の「つなぎ先を変える」で付け替えるため可変（v0.7.0〜）。
  String from;

  /// 次のタスク id。
  String to;

  /// 本人が引いた／引き直した線。AIが消したり付け替えたりしない。
  bool manual;

  /// 'ai' | 'rule' | 'user'
  final String origin;

  Map<String, dynamic> toJson() => {
        'id': id,
        'from': from,
        'to': to,
        'manual': manual,
        'origin': origin,
      };

  factory GraphEdge.fromJson(Map<String, dynamic> j) => GraphEdge(
        id: j['id'] as String,
        from: j['from'] as String,
        to: j['to'] as String,
        manual: j['manual'] as bool? ?? false,
        origin: j['origin'] as String? ?? 'ai',
      );
}

class Goal {
  Goal({
    required this.id,
    required this.name,
    required this.status,
    required this.createdAt,
    this.taskIds = const [],
    this.isDummy = false,
  });

  final String id;
  String name;
  GoalStatus status;
  final DateTime createdAt;

  /// 設定から入れた見本データか。true のものだけ「ダミーデータを消す」の対象。
  final bool isDummy;

  /// 提案・却下の記録用（採用後はタスク側の goalId が正本）。
  List<String> taskIds;

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'status': status.name,
        'createdAt': createdAt.toIso8601String(),
        'taskIds': taskIds,
        'isDummy': isDummy,
      };

  factory Goal.fromJson(Map<String, dynamic> j) => Goal(
        id: j['id'] as String,
        name: j['name'] as String,
        status: GoalStatus.values.firstWhere(
          (e) => e.name == (j['status'] as String? ?? 'adopted'),
          orElse: () => GoalStatus.adopted,
        ),
        createdAt: DateTime.parse(j['createdAt'] as String),
        taskIds: stringListFromJson(j['taskIds']),
        isDummy: j['isDummy'] as bool? ?? false,
      );
}

/// AI提案（配置案）。基本単位は「タスク1件＋関わる線」。
class Proposal {
  Proposal({
    required this.id,
    required this.taskId,
    this.goalId,
    this.after = const [],
    this.before = const [],
    required this.reason,
    this.status = ProposalStatus.pending,
    required this.createdAt,
    this.source = 'rule',
    this.aiUnavailable = false,
  });

  final String id;
  final String taskId;
  final String? goalId;
  final List<String> after;
  final List<String> before;
  final String reason;
  ProposalStatus status;
  final DateTime createdAt;

  /// 'ai' | 'rule'（生成元。v0.3.2〜確認シートと図の画面にラベル表示する。
  /// 本人の指示 2026-12-06 で SPEC v2 の「表示上の差は付けない」を改訂）
  final String source;

  /// この提案が作られた時点で「この端末では端末AIが使えない」と
  /// 分かっていたか（生成時点の記録。軽-1 の修正）。
  /// 以前は表示時にセッション全体の現在値を見ていたため、後から状態が
  /// 変わると過去の提案にも注記が付いたり外れたりした。生成した瞬間の
  /// 事実を提案ごとに持ち、ラベルはそれだけを見る。
  /// 旧データ（記録なし）は false = 注記なし（分からない事は言わない）。
  final bool aiUnavailable;

  Map<String, dynamic> toJson() => {
        'id': id,
        'taskId': taskId,
        'goalId': goalId,
        'after': after,
        'before': before,
        'reason': reason,
        'status': status.name,
        'createdAt': createdAt.toIso8601String(),
        'source': source,
        'aiUnavailable': aiUnavailable,
      };

  factory Proposal.fromJson(Map<String, dynamic> j) => Proposal(
        id: j['id'] as String,
        taskId: j['taskId'] as String,
        goalId: j['goalId'] as String?,
        after: stringListFromJson(j['after']),
        before: stringListFromJson(j['before']),
        reason: j['reason'] as String? ?? '',
        status: ProposalStatus.values.firstWhere(
          (e) => e.name == (j['status'] as String? ?? 'pending'),
          orElse: () => ProposalStatus.pending,
        ),
        createdAt: DateTime.parse(j['createdAt'] as String),
        source: j['source'] as String? ?? 'rule',
        aiUnavailable: j['aiUnavailable'] as bool? ?? false,
      );
}

/// ゴールの新規提案（別枠・同時に未確認1件まで）。
class GoalProposal {
  GoalProposal({
    required this.id,
    required this.name,
    required this.taskIds,
    required this.reason,
    required this.createdAt,
    this.source = 'rule',
    this.aiUnavailable = false,
  });

  final String id;
  final String name;
  final List<String> taskIds;
  final String reason;
  final DateTime createdAt;

  /// 'ai' | 'rule'（生成元。配置提案と同じくラベル表示に使う）
  final String source;

  /// 生成時点で「この端末では端末AIが使えない」と分かっていたか
  /// （Proposal.aiUnavailable と同じ。生成時点の記録）。
  final bool aiUnavailable;

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'taskIds': taskIds,
        'reason': reason,
        'createdAt': createdAt.toIso8601String(),
        'source': source,
        'aiUnavailable': aiUnavailable,
      };

  factory GoalProposal.fromJson(Map<String, dynamic> j) => GoalProposal(
        id: j['id'] as String,
        name: j['name'] as String,
        taskIds: stringListFromJson(j['taskIds']),
        reason: j['reason'] as String? ?? '',
        createdAt: DateTime.parse(j['createdAt'] as String),
        // 旧データ（source 無し）は 'rule' として読む（AI生成と偽らない）。
        source: j['source'] as String? ?? 'rule',
        aiUnavailable: j['aiUnavailable'] as bool? ?? false,
      );
}

/// v2 の保存データ全体（新キー chaos_todo_graph_v2 に JSON で持つ）。
class GraphData {
  GraphData({
    List<TaskNode>? tasks,
    List<GraphEdge>? edges,
    List<Goal>? goals,
    List<Proposal>? proposals,
    this.goalProposal,
    List<GoalProposal>? laterGoals,
  })  : laterGoals = laterGoals ?? [], tasks = tasks ?? [],
        edges = edges ?? [],
        goals = goals ?? [],
        proposals = proposals ?? [];

  final List<TaskNode> tasks;
  final List<GraphEdge> edges;
  final List<Goal> goals;
  final List<Proposal> proposals;
  GoalProposal? goalProposal;
  final List<GoalProposal> laterGoals;

  /// 自動提案の並びに着手制限はない。旧版の見本の線も考慮する。
  bool requiresCompletion(GraphEdge edge) =>
      !isGoalRef(edge.from) && (edge.manual ||
        (taskById(edge.from)?.isDummy == true && taskById(edge.to)?.isDummy == true));

  Iterable<TaskNode> members(String goalId) => tasks.where(
      (t) => t.goalId == goalId && t.status != TaskStatus.unplaced);

  TaskNode? taskById(String id) {
    for (final t in tasks) {
      if (t.id == id) return t;
    }
    return null;
  }

  Goal? goalById(String id) {
    for (final g in goals) {
      if (g.id == id) return g;
    }
    return null;
  }

  Map<String, dynamic> toJson() => {
        'tasks': tasks.map((e) => e.toJson()).toList(),
        'edges': edges.map((e) => e.toJson()).toList(),
        'goals': goals.map((e) => e.toJson()).toList(),
        'proposals': proposals.map((e) => e.toJson()).toList(),
        'goalProposal': goalProposal?.toJson(),
        'laterGoals': laterGoals.map((g)=>g.toJson()).toList(),
      };

  factory GraphData.fromJson(Map<String, dynamic> j) {
    List<T> list<T>(String key, T Function(Map<String, dynamic>) f) =>
        (j[key] as List<dynamic>? ?? [])
            .map((e) => f(e as Map<String, dynamic>))
            .toList();
    return GraphData(
      tasks: list('tasks', TaskNode.fromJson),
      edges: list('edges', GraphEdge.fromJson),
      goals: list('goals', Goal.fromJson),
      laterGoals: list('laterGoals',GoalProposal.fromJson),
      proposals: list('proposals', Proposal.fromJson),
      goalProposal: j['goalProposal'] == null
          ? null
          : GoalProposal.fromJson(j['goalProposal'] as Map<String, dynamic>),
    );
  }
}

/// 日付だけの比較（models.dart の dateOnly と同じ意味）。
DateTime dayOnly(DateTime d) => dateOnly(d);

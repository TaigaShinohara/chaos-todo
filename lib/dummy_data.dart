import 'graph_models.dart';

/// 設定から入れる見本データ（見た目確認用）。
///
/// ゴール1件＋タスク8件の道（分岐と収束を含む、うち2件は完了済み）と
/// 未配置タスク3件。すべて isDummy=true で、本物のデータとは混ざらない。
/// 日付は「今日」を基準に置くので、図の画面で今日の道としてそのまま見える。
/// 線は確定済みの配置として直接引く（未確認の提案は作らない）。
GraphData buildDummyData(DateTime now) {
  final today = DateTime(now.year, now.month, now.day);
  final goalId = 'dummy_goal';

  TaskNode placed(
    String id,
    String text,
    int hoursAgo, {
    bool done = false,
    int hintPlusDays = 0,
    String? reason,
  }) {
    return TaskNode(
      id: id,
      text: text,
      createdAt: now.subtract(Duration(hours: hoursAgo)),
      status: done ? TaskStatus.done : TaskStatus.placed,
      goalId: goalId,
      dateHint: today.add(Duration(days: hintPlusDays)),
      doneDate: done ? today : null,
      reason: reason,
      isDummy: true,
    );
  }

  final tasks = <TaskNode>[
    placed('dummy_t1', '引っ越し業者に見積もりを頼む', 30,
        done: true, reason: 'まず最初の一歩として置いたよ'),
    placed('dummy_t2', '段ボールを買う', 29, done: true),
    placed('dummy_t3', '本を箱に詰める', 28),
    placed('dummy_t4', '衣類を箱に詰める', 27),
    placed('dummy_t5', '荷造りを仕上げる', 26, reason: '2つの箱詰めが揃ったら進めるよ'),
    placed('dummy_t6', '電気・ガスの解約を連絡する', 25),
    placed('dummy_t7', '新居の鍵を受け取る', 24),
    placed('dummy_t8', '引っ越し当日に立ち会う', 23, hintPlusDays: 3),
    TaskNode(
      id: 'dummy_u1',
      text: '粗大ごみの回収日を調べる',
      createdAt: now.subtract(const Duration(hours: 3)),
      isDummy: true,
    ),
    TaskNode(
      id: 'dummy_u2',
      text: '転出届を出す',
      createdAt: now.subtract(const Duration(hours: 2)),
      isDummy: true,
    ),
    TaskNode(
      id: 'dummy_u3',
      text: 'インターネットの移転手続きをする',
      createdAt: now.subtract(const Duration(hours: 1)),
      isDummy: true,
    ),
  ];

  GraphEdge edge(String id, String from, String to) => GraphEdge(
        id: id,
        from: from,
        to: to,
        origin: 'rule',
      );

  final edges = <GraphEdge>[
    edge('dummy_e0', goalRef(goalId), 'dummy_t1'),
    edge('dummy_e1', 'dummy_t1', 'dummy_t2'),
    // 分岐: t2 から t3 / t4 の2つの道に分かれる。
    edge('dummy_e2', 'dummy_t2', 'dummy_t3'),
    edge('dummy_e3', 'dummy_t2', 'dummy_t4'),
    // 収束: t3 / t4 が t5 に集まる。
    edge('dummy_e4', 'dummy_t3', 'dummy_t5'),
    edge('dummy_e5', 'dummy_t4', 'dummy_t5'),
    edge('dummy_e6', 'dummy_t5', 'dummy_t6'),
    edge('dummy_e7', 'dummy_t6', 'dummy_t7'),
    edge('dummy_e8', 'dummy_t7', 'dummy_t8'),
  ];

  final goal = Goal(
    id: goalId,
    name: '引っ越しの準備',
    status: GoalStatus.adopted,
    createdAt: now.subtract(const Duration(hours: 31)),
    taskIds: [for (var i = 1; i <= 8; i++) 'dummy_t$i'],
    isDummy: true,
  );

  return GraphData(tasks: tasks, edges: edges, goals: [goal]);
}

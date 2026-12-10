import 'graph_models.dart';
import 'models.dart';

/// v0.2.0（キー chaos_todo_items_v1 の TodoItem JSON 配列）→ v2 グラフへの移行。
///
/// SPEC v2「データの引き継ぎ」:
/// - id／本文／作成日時: そのまま
/// - date → 日付ヒント
/// - done → 状態: 完了（doneDate を引き継ぐ）。未完了 → 未配置
/// - todayFlag のものは、日付ヒントがなければ「今日」を補う
/// - ゴール・つながり・提案は空から始める。旧キーは消さない（呼び出し側の責務）
GraphData migrateFromV1Json(List<dynamic> rawItems, DateTime now) {
  final today = dateOnly(now);
  final tasks = <TaskNode>[];
  for (final raw in rawItems) {
    final item = TodoItem.fromJson(raw as Map<String, dynamic>);
    var hint = item.date;
    if (hint == null && item.todayFlag) hint = today;
    tasks.add(TaskNode(
      id: item.id,
      text: item.text,
      createdAt: item.createdAt,
      status: item.done ? TaskStatus.done : TaskStatus.unplaced,
      dateHint: hint,
      doneDate: item.done ? item.doneDate : null,
    ));
  }
  tasks.sort((a, b) => a.createdAt.compareTo(b.createdAt));
  return GraphData(tasks: tasks);
}

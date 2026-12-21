import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// Test double for the platform store behind SharedPreferences.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:chaos_todo/engine.dart';
import 'package:chaos_todo/graph_store.dart';
import 'package:chaos_todo/graph_models.dart';
import 'package:chaos_todo/main.dart';
import 'package:chaos_todo/layout.dart';
import 'package:chaos_todo/on_device_backend.dart';

import 'widget_test.dart' show seededStore;

class SlowDisk extends InMemorySharedPreferencesStore {
  SlowDisk() : super.empty();
  final gate = Completer<void>();
  bool fail = true;

  @override
  Future<bool> setValue(String type, String key, Object value) async {
    await gate.future;
    if (fail) return false;
    return super.setValue(type, key, value);
  }
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('遅い保存中の連投・メモと未送信原稿を分け、失敗後に一度ずつ保存する', (t) async {
    SharedPreferences.resetStatic();
    final disk = SlowDisk();
    SharedPreferencesStorePlatform.instance = disk;
    var now = DateTime(2026, 12, 5, 23, 59);
    final s = GraphStore(clock: () => now);
    await t.pumpWidget(ChaosTodoApp(store: s));
    await t.pumpAndSettle();
    final field = find.byType(TextField);
    await t.enterText(field, '明日 牛乳');
    await t.testTextInput.receiveAction(TextInputAction.done);
    await t.pump();
    await t.enterText(field, '行きたい場所');
    await t.tap(find.text('メモに残す'));
    await t.pump();
    await t.enterText(field, '書きかけ');
    disk.gate.complete();
    await t.pumpAndSettle();
    expect(s.tasks, isEmpty);
    expect(find.text('言葉 · 明日 牛乳'), findsOneWidget);
    expect(find.text('メモ · 行きたい場所'), findsOneWidget);
    expect((await SharedPreferences.getInstance()).getString(GraphStore.graphKey), isNull);
    now = DateTime(2026, 12, 6);
    disk.fail = false;
    await t.ensureVisible(find.text('もう一度保存'));
    await t.tap(find.text('もう一度保存'));
    await t.pumpAndSettle();
    expect(t.widget<TextField>(field).controller!.text, '書きかけ');
    SharedPreferences.resetStatic();
    final restored = GraphStore();
    await restored.load();
    expect(restored.tasks.map((t) => t.text), ['明日 牛乳', '行きたい場所']);
    expect(restored.tasks.first.dateHint, now);
    expect(restored.tasks.map((t) => t.memo), [false, true]);
    disk.fail = true;
    s.updateText(s.tasks.first, '牛乳2本');
    await t.pumpAndSettle();
    expect(s.writeFailed, isTrue);
    disk.fail = false;
    await t.tap(find.text('再保存'));
    await t.pumpAndSettle();
    expect(s.writeFailed, isFalse);
    SharedPreferences.resetStatic();
    final after = GraphStore();
    await after.load();
    expect(after.tasks.first.text, '牛乳2本');
  });

  test('読み込み失敗で元データを上書きせず、復旧すると再読込できる', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(GraphStore.graphKey, '{}');
    final s = GraphStore();
    await s.load();
    expect(s.readFailed, isTrue);
    expect(await s.capture(['牛乳']), isFalse);
    expect(prefs.getString(GraphStore.graphKey), '{}');
    await prefs.setString(GraphStore.graphKey, '{"tasks":[]}');
    await s.load();
    expect(await s.capture(['牛乳']), isTrue);
  });

  test('未来・参考線・手動の順番を区別し日付の編集を反映する', () async {
    final s = seededStore(GraphData());
    final pair = s.addBatch(['明日 粗大ごみを出す', '牛乳を買う']);
    final ids = pair.map((t) => t.id).toSet();
    await s.organizeTasks(ids);
    s.acceptAllProposals();
    expect(s.data.edges, isEmpty);
    Set<String> ready() => nextTaskIds(s.data, ids, today: s.today());
    expect(ready(), {pair.last.id});
    final edge = GraphEdge(id: 'e', from: pair.first.id, to: pair.last.id);
    s.data.edges.add(edge);
    expect(ready(), {pair.last.id});
    edge.manual = true;
    expect(ready(), isEmpty);
    s.updateText(pair.first, '今日 粗大ごみを出す');
    expect(ready(), {pair.first.id});
    s.updateText(pair.first, '粗大ごみを出す');
    expect(pair.first.dateHint, isNull);
  });

  test('未決の名前は再訪でき、別のまとまりの発見と進捗を妨げない', () async {
    final s = seededStore(GraphData());
    Future<void> organize(List<String> words) =>
        s.organizeTasks(s.addBatch(words).map((t) => t.id).toSet());
    await organize(['机を片付けたい', '照明を買いたい', '配線を整理', '椅子を調べる']);
    expect(s.data.goalProposal!.name, '作業部屋を整える');
    s.laterGoalProposal();
    s.acceptAllProposals();
    await organize(['ホテルを探す', '航空券を買う']);
    expect(s.data.goalProposal!.name, '旅の準備');
    s.acceptGoalProposal();
    final goal = s.data.goals.single;
    expect(s.data.members(goal.id), isEmpty);
    expect(goal.status, GoalStatus.adopted);
    s.acceptAllProposals();
    for (final t in s.data.members(goal.id)) {
      s.toggleDone(t);
    }
    expect(goal.status, GoalStatus.achieved);
    expect(matchesGoal('旅の準備', '会議の準備'), isFalse);
    await s.retrySave();
    final restored = GraphStore();
    await restored.load();
    restored.revisitGoal(restored.data.laterGoals.single);
    restored.acceptGoalProposal(name: '仕事場をつくる');
    expect(restored.data.members(restored.data.goals.last.id), hasLength(4));
  });

  test('編集で古い提案を破棄し、メモは再整理に混ぜない', () async {
    final s = seededStore(GraphData());
    final pair = s.addBatch(['机を買う', '椅子を買う']);
    final ids = pair.map((e) => e.id).toSet();
    await s.organizeTasks(ids);
    s.updateText(pair.first, '映画');
    s.setMemo(pair.last, true);
    expect(s.data.goalProposal, isNull);
    expect(s.pendingProposals, isEmpty);
    await s.organizeTasks(ids);
    expect(s.pendingProposals.single.taskId, pair.first.id);
  });

  testWidgets('道にいない前提を説明し、順番を外して戻せる', (t) async {
    final s = seededStore(GraphData());
    final pair = s.addBatch(['箱を買う', '本を詰める']);
    pair.last.status = TaskStatus.placed;
    s.data.edges.add(
      GraphEdge(id: 'e', from: pair.first.id, to: pair.last.id, manual: true),
    );
    await t.pumpWidget(ChaosTodoApp(store: s));
    await t.pumpAndSettle();
    await t.tap(find.text('道'));
    await t.pumpAndSettle();
    expect(find.text('「箱を買う」はまだ道に置いていません。'), findsOneWidget);
    final button = find.text('この順番を外す');
    await t.ensureVisible(button);
    await t.tap(button);
    await t.pumpAndSettle();
    expect(s.data.edges, isEmpty);
    expect(find.text('まずは、ここから'), findsOneWidget);
    await t.tap(find.text('戻す'));
    await t.pumpAndSettle();
    expect(s.data.edges.single.manual, isTrue);
    expect(button, findsOneWidget);
  });

  test('状態確認中に中止した整理は、次の整理が終わっても提案を追加しない', () async {
    final lateReply = Completer<AiAvailability>();
    var first = true;
    final s = GraphStore(
      aiAvailability: () {
        if (first) {
          first = false;
          return lateReply.future;
        }
        return Future.value(AiAvailability.unavailable);
      },
    );
    await s.load();
    final pair = s.addBatch(['箱を買う', '本を詰める']);
    final pending = s.organizeTasks({pair.first.id});
    s.cancelGeneration();
    await pending.timeout(const Duration(seconds: 2));
    await s.organizeTasks({pair.last.id});
    lateReply.complete(AiAvailability.unavailable);
    await Future<void>.delayed(Duration.zero);
    expect(s.pendingProposals.single.taskId, pair.last.id);
  });

  testWidgets('文字200%でも生成元を一度だけ示し、明日の予定より今日の候補を先に確認する', (t) async {
    t.view.physicalSize = const Size(320, 700);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    t.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    final s = GraphStore(
      clock: () => DateTime(2026, 12, 21),
      aiAvailability: () async => AiAvailability.unavailable,
    );
    await s.load();
    final pair = s.addBatch(['明日 粗大ごみを出す', '牛乳を買う']);
    await s.organizeTasks(pair.map((t) => t.id).toSet());
    await t.pumpWidget(ChaosTodoApp(store: s));
    await t.pumpAndSettle();
    await t.tap(find.text('道'));
    await t.pumpAndSettle();
    expect(find.textContaining('AIが使えなかった'), findsNothing);
    expect(find.text('設定で準備する'), findsNothing);
    final label = find.text('ルールで並べたよ');
    expect(label, findsOneWidget);
    expect(t.getRect(label).right, lessThanOrEqualTo(320));
    expect(
      t.getTopLeft(find.text('今日の候補 · 1件')).dy,
      lessThan(t.getTopLeft(find.text('12月22日から · 1件')).dy),
    );
    final inspect = find.text('ひとつずつ見る');
    await t.ensureVisible(inspect);
    await t.pumpAndSettle();
    await t.tap(inspect);
    await t.pumpAndSettle();
    expect(find.text('好きな順で始められます'), findsOneWidget);
    expect(t.takeException(), isNull);
  });
}

import 'package:chaos_todo/dummy_data.dart';
import 'package:chaos_todo/graph_models.dart';
import 'package:chaos_todo/graph_screens.dart';
import 'package:chaos_todo/graph_store.dart';
import 'package:chaos_todo/layout.dart';
import 'package:chaos_todo/main.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'widget_test.dart' show seededStore, wrap, graphFixture;

void main() {
  final today = DateTime(2026, 12, 6);
  final step = find.byKey(const ValueKey('first-step'));
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('分岐、合流、取消。実親が範囲外や未配置でも待つ。未来は日付が来てから', () {
    final data = buildDummyData(today);
    final store = seededStore(data);
    Set<String> ready(DateTime day) =>
        nextTaskIds(data, todayScope(data, day).scope, today: day);
    expect(ready(today), {'dummy_t3', 'dummy_t4'});
    final a = data.taskById('dummy_t3')!;
    final b = data.taskById('dummy_t4')!;
    store.toggleDone(a);
    expect(ready(today), {'dummy_t4'});
    store.toggleDone(b);
    expect(ready(today), {'dummy_t5'});
    store.toggleDone(a);
    expect(nextTaskIds(data, {'dummy_t5'}, today: today), isEmpty);
    a.status = TaskStatus.unplaced;
    expect(ready(today), isEmpty);
    a.status = TaskStatus.placed;
    a.dateHint = today.add(const Duration(days: 1));
    expect(ready(today), isEmpty);
    expect(ready(a.dateHint!), {'dummy_t3'});
  });

  testWidgets('貼り付けを中止しても原文を保持し、行ごとの保存は一括で復元可能', (tester) async {
    final store = seededStore(GraphData());
    await tester.pumpWidget(
      wrap(
        CaptureScreen(
          store: store,
          isActive: true,
          sharedText: ValueNotifier(null),
          onGoToGraph: () {},
        ),
      ),
    );
    final field = find.byType(TextField);
    const input = '  本を詰める\n\n 明日 箱を買う ';
    await tester.enterText(field, input);
    Future<void> press(String text) async {
      await tester.tap(find.text(text));
      await tester.pumpAndSettle();
    }

    await tester.tap(find.byTooltip('落とす'));
    await tester.pumpAndSettle();
    await press('書き直す');
    expect(tester.widget<TextField>(field).controller!.text, input);
    expect(store.tasks, isEmpty);
    await tester.tap(find.byTooltip('落とす'));
    await tester.pumpAndSettle();
    var changes = 0;
    store.addListener(() => changes++);
    await press('行ごとに2件');
    expect(changes, 1);
    expect(tester.widget<TextField>(field).focusNode!.hasFocus, isFalse);
    final restored = GraphStore();
    await restored.load();
    expect(restored.tasks.map((t) => t.text), ['本を詰める', '明日 箱を買う']);
    expect(restored.tasks.last.dateHint, DateTime(2026, 12, 7));
    await tester.enterText(field, input);
    await tester.tap(find.byTooltip('落とす'));
    await tester.pumpAndSettle();
    await press('そのまま1件');
    expect(store.tasks.last.text, input.trim());
  });

  testWidgets('別の一歩から完了し、合流待ちの間は残った一歩を表示。戻すと再計算', (tester) async {
    final store = seededStore(buildDummyData(today));
    await tester.pumpWidget(wrap(GraphScreen(store: store)));
    Finder inStep(String text) =>
        find.descendant(of: step, matching: find.text(text));
    expect(inStep('本を箱に詰める'), findsOneWidget);
    await tester.tap(find.textContaining('別の一歩'));
    await tester.pumpAndSettle();
    expect(inStep('衣類を箱に詰める'), findsOneWidget);
    await tester.tap(step);
    await tester.pumpAndSettle();
    await tester.tap(find.text('終わった'));
    await tester.pumpAndSettle();
    expect(inStep('本を箱に詰める'), findsOneWidget);
    expect(find.textContaining('別の一歩'), findsNothing);
    store.toggleDone(store.data.taskById('dummy_t4')!);
    await tester.pumpAndSettle();
    expect(find.textContaining('別の一歩'), findsOneWidget);
    await tester.tap(find.text('歩みと道の名前'));
    await tester.pumpAndSettle();
    expect(find.text('8件のうち2件完了'), findsOneWidget);
    expect(find.textContaining('これまでに2件'), findsOneWidget);
  });

  testWidgets('配置を保留して名前の提案だけ残っても一歩に戻れる', (tester) async {
    final data = graphFixture()
      ..goalProposal = GoalProposal(
        id: 'gp',
        name: '暮らし',
        taskIds: ['milk'],
        reason: '',
        createdAt: today,
      );
    data.proposals.add(
      Proposal(
        id: 'p',
        taskId: 'milk',
        after: ['call'],
        reason: '',
        createdAt: today,
      ),
    );
    final store = seededStore(data);
    await tester.pumpWidget(wrap(GraphScreen(store: store)));
    expect(step, findsNothing);
    expect(find.textContaining('仮置き'), findsOneWidget);
    expect(find.text('全部今日は置かない'), findsNothing);
    await tester.tap(find.text('確認・置き直し'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('今日は置かない'));
    await tester.pumpAndSettle();
    expect(step, findsOneWidget);
    expect(find.text('暮らし'), findsOneWidget);
  });

  testWidgets('320幅・文字200%・動き軽減で道と見直しをスクロールできる', (tester) async {
    tester.view.physicalSize = const Size(320, 520);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final store = seededStore(buildDummyData(today));
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            disableAnimations: true,
            textScaler: const TextScaler.linear(2),
          ),
          child: child!,
        ),
        home: Scaffold(body: GraphScreen(store: store)),
      ),
    );
    await tester.ensureVisible(find.text('引っ越し当日に立ち会う'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.ensureVisible(find.text('つながりを見直す'));
    await tester.tap(find.text('つながりを見直す'));
    await tester.pumpAndSettle();
    expect(find.byType(ConnectionReviewScreen), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('開いたまま日をまたぐと、保留を解除して未来の一歩を表示する', (tester) async {
    var now = DateTime(2026, 12, 6, 23, 59, 59);
    final store = GraphStore(clock: () => now);
    final data = GraphData(
      tasks: [
        TaskNode(
          id: 'later',
          text: '保留中',
          createdAt: now,
          proposalRejectedAt: now,
        ),
        TaskNode(
          id: 'future',
          text: '明日の用事',
          createdAt: now,
          status: TaskStatus.placed,
          dateHint: DateTime(2026, 12, 7),
        ),
      ],
    );
    store.seedData(data);
    await tester.pumpWidget(MaterialApp(home: HomeShell(store: store)));
    await tester.pumpAndSettle();
    expect(find.text('今日はお休み'), findsOneWidget);
    await tester.tap(find.text('道'));
    await tester.pumpAndSettle();
    expect(step, findsNothing);
    now = DateTime(2026, 12, 7);
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(step, findsOneWidget);
    await tester.tap(find.text('落とす'));
    await tester.pumpAndSettle();
    expect(find.text('つないで'), findsOneWidget);
  });

  testWidgets('連投して仮置きを一件ずつ確認し、そのまま最初の一歩へ進む', (tester) async {
    final store = seededStore(GraphData());
    await tester.pumpWidget(MaterialApp(home: HomeShell(store: store)));
    await tester.pumpAndSettle();
    for (final line in ['箱を買う', '荷物を詰める']) {
      await tester.enterText(find.byType(TextField), line);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(
        tester.widget<TextField>(find.byType(TextField)).focusNode!.hasFocus,
        isTrue,
      );
    }
    await tester.tap(find.text('つないで'));
    await tester.pumpAndSettle();
    for (final n in [2, 1]) {
      await tester.tap(find.text(n==1?'確認・置き直し':'ひとつずつ見る'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('その場所でいい'));
      await tester.pumpAndSettle();
    }
    expect(store.pendingProposals, isEmpty);
    expect(step, findsOneWidget);
  });
}

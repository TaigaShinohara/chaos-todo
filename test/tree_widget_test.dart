// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:chaos_todo/engine.dart';
import 'package:chaos_todo/graph_models.dart';
import 'package:chaos_todo/graph_screens.dart';
import 'package:chaos_todo/graph_store.dart';
import 'package:chaos_todo/on_device_backend.dart';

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

/// ゴールツリー／ゴールなしツリー／単独タスクが混ざった材料（図用）。
GraphData fixture() {
  return GraphData(
    tasks: [
      task('m1', '見積もり', createdAt: DateTime(2026, 12, 4, 9), goalId: 'goal1'),
      task('m2', '市役所に電話', createdAt: DateTime(2026, 12, 4, 10), goalId: 'goal1'),
      task('m3', '荷造り', createdAt: DateTime(2026, 12, 4, 11), goalId: 'goal1'),
      task('m4', '転出届', createdAt: DateTime(2026, 12, 4, 12), goalId: 'goal1'),
      task('s1', '買い物リスト', createdAt: DateTime(2026, 12, 5, 9)),
      task('s2', '買い物に行く', createdAt: DateTime(2026, 12, 5, 10)),
      task('x1', '掃除する', createdAt: DateTime(2026, 12, 5, 11)),
    ],
    edges: [
      GraphEdge(id: 'e0', from: goalRef('goal1'), to: 'm1'),
      GraphEdge(id: 'e1', from: 'm1', to: 'm2'),
      GraphEdge(id: 'e2', from: 'm1', to: 'm3'),
      GraphEdge(id: 'e3', from: 's1', to: 's2'),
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

GraphStore seededStore(GraphData data) {
  final store = GraphStore(
    clock: () => _now,
    aiEngine: NullAiEngine(),
    ruleEngine: const RuleBasedEngine(),
    aiAvailability: () async => AiAvailability.unknown,
  );
  store.seedData(data);
  return store;
}

Widget wrapGraph(Widget child) {
  return MaterialApp(
    theme: ThemeData(scaffoldBackgroundColor: kBg, useMaterial3: true),
    home: Scaffold(body: SafeArea(child: child)),
  );
}

Future<void> tallView(WidgetTester tester) async {
  tester.view.physicalSize = const Size(400, 1400);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('図: ツリーごとに分かれ、未接続の見出しが出る', (tester) async {
    await tallView(tester);
    final store = seededStore(fixture());
    await tester.pumpWidget(wrapGraph(GraphScreen(store: store)));
    await tester.pumpAndSettle();

    // ゴールツリー（ゴールの印＋名前が見出しになる）。
    expect(find.text('引っ越し'), findsOneWidget);
    expect(find.text('見積もり'), findsOneWidget);
    expect(find.text('転出届'), findsOneWidget);
    // ゴールなしツリー（根のタスクが見出しにもノードにも出る）。
    expect(find.text('買い物リスト'), findsWidgets);
    expect(find.text('買い物に行く'), findsOneWidget);
    // 線のない言葉は、見出しの丸印なしで玉として出る。
    expect(find.text('まだつながっていないタスク'), findsNothing);
    expect(find.text('掃除する'), findsOneWidget);
    // 見直しへの入口。
    expect(find.text('つながりを見直す'), findsOneWidget);
  });

  testWidgets('深い（縦に長い）ツリーでも行があふれず、文字が残る', (tester) async {
    await tallView(tester);
    // 14段の一本道（深さ13）。字下げ30pxのままだと行があふれる。
    final tasks = [
      for (var i = 0; i < 14; i++)
        task('d$i', '深い$i', createdAt: DateTime(2026, 12, 1, i)),
    ];
    final edges = [
      for (var i = 0; i < 13; i++)
        GraphEdge(id: 'de$i', from: 'd$i', to: 'd${i + 1}'),
    ];
    final store = seededStore(GraphData(tasks: tasks, edges: edges));
    await tester.pumpWidget(wrapGraph(GraphScreen(store: store)));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('深い13'), findsOneWidget);
  });

  testWidgets('見直し: 線を外して「戻す」で元に戻る', (tester) async {
    await tallView(tester);
    final data = fixture();
    final store = seededStore(data);
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(scaffoldBackgroundColor: kBg, useMaterial3: true),
      home: ConnectionReviewScreen(store: store),
    ));
    await tester.pumpAndSettle();

    expect(find.text('ゴール：引っ越し → 見積もり'), findsOneWidget);
    expect(find.text('見積もり → 市役所に電話'), findsOneWidget);
    expect(find.text('買い物リスト → 買い物に行く'), findsOneWidget);
    expect(find.text('まだつながっていないタスク'), findsOneWidget);

    final before = data.edges.length;
    // 先頭のつながり（ゴール→見積もり）の「外す」。
    await tester.tap(find.text('外す').first);
    await tester.pumpAndSettle();
    expect(data.edges.length, before - 1);
    expect(find.text('つながりを外しました'), findsOneWidget);

    await tester.tap(find.text('戻す'));
    await tester.pumpAndSettle();
    expect(data.edges.length, before);
    expect(data.edges.any((e) => e.id == 'e0'), isTrue);
  });

  testWidgets('見直し: つなぎ先を変えると線が付け替わる', (tester) async {
    await tallView(tester);
    final data = fixture();
    final store = seededStore(data);
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(scaffoldBackgroundColor: kBg, useMaterial3: true),
      home: ConnectionReviewScreen(store: store),
    ));
    await tester.pumpAndSettle();

    // 「買い物リスト → 買い物に行く」の行のボタン（4番目）。
    await tester.tap(find.text('つなぎ先を変える').at(3));
    await tester.pumpAndSettle();
    expect(find.text('どちらを変える？'), findsOneWidget);
    await tester.tap(find.text('次のタスクを変える'));
    await tester.pumpAndSettle();
    expect(find.text('次に置くもの'), findsOneWidget);
    // 候補の「掃除する」（シート側に出ている方）を選ぶ。
    await tester.tap(find.text('掃除する').last);
    await tester.pumpAndSettle();

    final e = data.edges.firstWhere((e) => e.id == 'e3');
    expect(e.from, 's1');
    expect(e.to, 'x1');
    expect(find.text('つなぎ先を変えました'), findsOneWidget);
  });

  testWidgets('見直し: 未接続タスクをゴールにつなげる', (tester) async {
    await tallView(tester);
    final data = fixture();
    final store = seededStore(data);
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(scaffoldBackgroundColor: kBg, useMaterial3: true),
      home: ConnectionReviewScreen(store: store),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.text('つなぐ'));
    await tester.pumpAndSettle();
    expect(find.text('「掃除する」の前に置くもの'), findsOneWidget);
    await tester.tap(find.text('ゴール：引っ越し'));
    await tester.pumpAndSettle();
    expect(data.taskById('x1')!.goalId, 'goal1');
    expect(find.text('ゴールにつなぎました'), findsOneWidget);
  });

  group('ゴールデン（ツリー表示）', () {
    Future<void> setSize(WidgetTester tester) async {
      tester.view.physicalSize = const Size(400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
    }

    testWidgets('図: ツリー表示', (tester) async {
      await setSize(tester);
      final store = seededStore(fixture());
      await tester.pumpWidget(wrapGraph(GraphScreen(store: store)));
      await tester.pumpAndSettle();
      await expectLater(
        find.byType(GraphScreen),
        matchesGoldenFile('goldens/graph_trees.png'),
      );
    });

    testWidgets('見直し画面', (tester) async {
      await setSize(tester);
      final store = seededStore(fixture());
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData(scaffoldBackgroundColor: kBg, useMaterial3: true),
        home: ConnectionReviewScreen(store: store),
      ));
      await tester.pumpAndSettle();
      await expectLater(
        find.byType(ConnectionReviewScreen),
        matchesGoldenFile('goldens/review.png'),
      );
    });
  });
}

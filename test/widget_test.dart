import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:chaos_todo/engine.dart';
import 'package:chaos_todo/graph_models.dart';
import 'package:chaos_todo/graph_screens.dart';
import 'package:chaos_todo/graph_store.dart';
import 'package:chaos_todo/main.dart';
import 'package:chaos_todo/native_bridge.dart';
import 'package:chaos_todo/on_device_backend.dart';

final _now = DateTime(2026, 12, 6, 10, 0);

class NullAiEngine implements PlacementEngine {
  @override
  Future<EngineOutput?> generate(GraphData data, DateTime today, [Set<String>? onlyIds]) async => null;
}

/// 完了するまで生成が終わらない端末AIの偽物（生成中表示の確認用）。
class BlockingAiEngine implements PlacementEngine {
  final Completer<EngineOutput?> completer = Completer<EngineOutput?>();
  @override
  Future<EngineOutput?> generate(GraphData data, DateTime today, [Set<String>? onlyIds]) =>
      completer.future;
}

TaskNode task(
  String id,
  String text, {
  required DateTime createdAt,
  TaskStatus status = TaskStatus.unplaced,
  DateTime? dateHint,
  String? goalId,
  DateTime? doneDate,
  String? reason,
}) {
  return TaskNode(
    id: id,
    text: text,
    createdAt: createdAt,
    status: status,
    dateHint: dateHint,
    goalId: goalId,
    doneDate: doneDate,
    reason: reason,
  );
}

GraphStore seededStore(GraphData data) {
  final store = GraphStore(
    clock: () => _now,
    aiEngine: NullAiEngine(),
    ruleEngine: const RuleBasedEngine(),
    // テスト環境ではチャンネルが応答しないため、状態確認は unknown で固定する
    // （AIを試して null → ルールへ、という従来の流れはそのまま再現される）。
    aiAvailability: () async => AiAvailability.unknown,
  );
  store.seedData(data);
  return store;
}

GraphData graphFixture() {
  return GraphData(
    tasks: [
      task('g-root', '見積もり',
          createdAt: DateTime(2026, 12, 4, 9),
          status: TaskStatus.done,
          goalId: 'goal1',
          doneDate: _now),
      task('call', '市役所に電話',
          createdAt: DateTime(2026, 12, 4, 10),
          status: TaskStatus.placed,
          goalId: 'goal1',
          reason: '転出手続きのため'),
      task('pack', '荷造り開始',
          createdAt: DateTime(2026, 12, 4, 11),
          status: TaskStatus.placed,
          goalId: 'goal1'),
      task('milk', '牛乳を買う', createdAt: DateTime(2026, 12, 6, 9)),
    ],
    edges: [
      GraphEdge(id: 'e1', from: 'g-root', to: 'call'),
      GraphEdge(id: 'e2', from: 'call', to: 'pack'),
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

Widget wrap(Widget child) {
  return MaterialApp(
    theme: ThemeData(scaffoldBackgroundColor: kBg, useMaterial3: true),
    home: Scaffold(body: SafeArea(child: child)),
  );
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('画面1: 入力してEnterで保存され、未配置のタスクになる', (tester) async {
    final store = seededStore(GraphData());
    await tester.pumpWidget(ChaosTodoApp(store: store));
    await tester.pump();

    final field = find.descendant(
      of: find.byType(CaptureScreen),
      matching: find.byType(TextField),
    );
    expect(field, findsOneWidget);
    expect(find.text('例：明日 牛乳を買う'), findsOneWidget);

    await tester.enterText(field, '牛乳を買う');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();

    expect(store.tasks.length, 1);
    expect(store.tasks.single.text, '牛乳を買う');
    expect(store.tasks.single.status, TaskStatus.unplaced);
    expect(find.text('✓ 牛乳を買う'), findsOneWidget);
    expect(tester.widget<TextField>(field).controller!.text, isEmpty);
  });

  testWidgets('画面2: 図にノードが出て、未配置は図に出ない（リスト側の担当）',
      (tester) async {
    final store = seededStore(graphFixture());
    await tester.pumpWidget(wrap(GraphScreen(store: store)));
    await tester.pump();

    expect(find.text('引っ越し'), findsOneWidget);
    expect(find.text('市役所に電話'), findsWidgets);
    expect(find.text('荷造り開始'), findsWidgets);
    // 未配置のタスクは②には出ない（①のタスクリストで扱う）。
    // 開いただけでは自動生成もしない。
    expect(find.text('牛乳を買う'), findsNothing);
    expect(store.pendingProposals, isEmpty);
  });

  testWidgets('画面2: 提案の仮ノードをタップすると確認シートが出て、採用できる',
      (tester) async {
    final data = graphFixture();
    data.proposals.add(Proposal(
      id: 'p1',
      taskId: 'milk',
      after: ['call'],
      reason: '電話のついでに寄れるから',
      createdAt: _now,
      source: 'rule',
    ));
    final store = seededStore(data);
    await tester.pumpWidget(wrap(GraphScreen(store: store)));
    await tester.pump();

    await tester.tap(find.text('牛乳を買う').first);
    await tester.pumpAndSettle();
    if (find.text('こう並べてみたよ').evaluate().isEmpty) {
      await tester.tap(find.text('牛乳を買う').last);
      await tester.pumpAndSettle();
    }
    expect(find.text('こう並べてみたよ'), findsOneWidget);
    expect(find.text('その場所でいい'), findsOneWidget);
    expect(find.text('今日は置かない'), findsOneWidget);

    await tester.tap(find.text('その場所でいい'));
    await tester.pumpAndSettle();
    expect(store.data.taskById('milk')!.status, TaskStatus.placed);
    expect(
      store.data.edges.any((e) => e.from == 'call' && e.to == 'milk'),
      isTrue,
    );
  });

  testWidgets('画面2: AI生成の提案シートには「端末AIが並べたよ」が出る',
      (tester) async {
    final data = graphFixture();
    data.proposals.add(Proposal(
      id: 'p1',
      taskId: 'milk',
      after: ['call'],
      reason: '電話のついでに寄れるから',
      createdAt: _now,
      source: 'ai',
    ));
    final store = seededStore(data);
    await tester.pumpWidget(wrap(GraphScreen(store: store)));
    await tester.pump();

    await tester.tap(find.text('牛乳を買う').first);
    await tester.pumpAndSettle();
    if (find.text('こう並べてみたよ').evaluate().isEmpty) {
      await tester.tap(find.text('牛乳を買う').last);
      await tester.pumpAndSettle();
    }
    expect(find.text('こう並べてみたよ'), findsOneWidget);
    // シートの中の生成元ラベル（図側のチップと区別してシート内だけを見る）。
    expect(
      find.descendant(
        of: find.byType(BottomSheet),
        matching: find.text('端末AIが並べたよ'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byType(BottomSheet),
        matching: find.text('ルールで並べたよ'),
      ),
      findsNothing,
    );
  });

  testWidgets('画面2: ルール生成の提案シートには「ルールで並べたよ」が出て、AIとは言わない',
      (tester) async {
    final data = graphFixture();
    data.proposals.add(Proposal(
      id: 'p1',
      taskId: 'milk',
      after: ['call'],
      reason: '入れた順に置いたよ',
      createdAt: _now,
      source: 'rule',
    ));
    final store = seededStore(data);
    await tester.pumpWidget(wrap(GraphScreen(store: store)));
    await tester.pump();

    await tester.tap(find.text('牛乳を買う').first);
    await tester.pumpAndSettle();
    if (find.text('こう並べてみたよ').evaluate().isEmpty) {
      await tester.tap(find.text('牛乳を買う').last);
      await tester.pumpAndSettle();
    }
    expect(find.text('こう並べてみたよ'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(BottomSheet),
        matching: find.text('ルールで並べたよ'),
      ),
      findsOneWidget,
    );
    expect(find.text('端末AIが並べたよ'), findsNothing);
  });

  testWidgets('画面2: 端末AIの生成中は「AIが並べているよ」が出て、終わると消える',
      (tester) async {
    final ai = BlockingAiEngine();
    final store = GraphStore(
      clock: () => _now,
      aiEngine: ai,
      ruleEngine: const RuleBasedEngine(),
      aiAvailability: () async => AiAvailability.available,
    );
    store.seedData(GraphData(tasks: [
      task('a', '牛乳を買う', createdAt: DateTime(2026, 12, 6, 9)),
    ]));
    await tester.pumpWidget(wrap(GraphScreen(store: store)));
    await tester.pump();
    // 生成は「選んで整理」からだけ起きる。
    final future = store.organizeTasks({'a'});
    await tester.pump();
    expect(find.text('AIが並べているよ'), findsOneWidget);

    ai.completer.complete(null);
    await future;
    await tester.pumpAndSettle();
    expect(find.text('AIが並べているよ'), findsNothing);
    // AIが返せなかった分はルールの提案になり、ラベルもルールになる。
    expect(store.pendingProposals.single.source, 'rule');
    expect(find.text('ルールで並べたよ'), findsWidgets);
  });

  testWidgets('画面2: ノードをタップすると詳細シートが出る', (tester) async {
    final store = seededStore(graphFixture());
    await tester.pumpWidget(wrap(GraphScreen(store: store)));
    await tester.pump();

    await tester.tap(find.text('市役所に電話').first);
    await tester.pumpAndSettle();
    expect(find.text('転出手続きのため'), findsOneWidget);
    expect(find.text('✓ 終わった'), findsOneWidget);
    expect(find.text('置き直す'), findsOneWidget);

    await tester.tap(find.text('✓ 終わった'));
    await tester.pumpAndSettle();
    expect(store.data.taskById('call')!.status, TaskStatus.done);
  });

  testWidgets('画面2: 今日の道が全部済むと「今日はもう終わり」', (tester) async {
    final data = GraphData(tasks: [
      task('a', '終わったこと',
          createdAt: DateTime(2026, 12, 5, 9),
          status: TaskStatus.done,
          doneDate: _now),
    ]);
    final store = seededStore(data);
    await tester.pumpWidget(wrap(GraphScreen(store: store)));
    await tester.pump();
    expect(find.text('今日はもう終わり'), findsOneWidget);
  });

  testWidgets('画面3: ゴール提案カードの採用でゴールが生まれる', (tester) async {
    final data = GraphData(
      tasks: [
        task('t1', '宿を調べる', createdAt: DateTime(2026, 12, 5, 9)),
        task('t2', 'パスポート確認', createdAt: DateTime(2026, 12, 5, 10)),
      ],
      goalProposal: GoalProposal(
        id: 'gp1',
        name: '旅行',
        taskIds: ['t1', 't2'],
        reason: '同じ言葉が多かったから',
        createdAt: _now,
      ),
    );
    final store = seededStore(data);
    await tester.pumpWidget(wrap(GoalScreen(store: store)));
    await tester.pump();

    expect(find.text('新しいゴールかも'), findsOneWidget);
    await tester.tap(find.text('採用'));
    await tester.pumpAndSettle();
    expect(
      store.data.goals.any((g) => g.status == GoalStatus.adopted),
      isTrue,
    );
    expect(find.text('旅行'), findsWidgets);
  });

  testWidgets('画面3: ゴール提案カードに生成元ラベルが出る', (tester) async {
    final data = GraphData(
      tasks: [
        task('t1', '宿を調べる', createdAt: DateTime(2026, 12, 5, 9)),
        task('t2', 'パスポート確認', createdAt: DateTime(2026, 12, 5, 10)),
      ],
      goalProposal: GoalProposal(
        id: 'gp1',
        name: '旅行',
        taskIds: ['t1', 't2'],
        reason: 'まとまりがありそうだから',
        createdAt: _now,
        source: 'ai',
      ),
    );
    final store = seededStore(data);
    await tester.pumpWidget(wrap(GoalScreen(store: store)));
    await tester.pump();

    expect(find.text('新しいゴールかも'), findsOneWidget);
    expect(find.text('端末AIが並べたよ'), findsOneWidget);
    expect(find.text('ルールで並べたよ'), findsNothing);
  });

  group('画面1 タスクリストと新フロー', () {
    Widget capture(Widget child) => wrap(child);

    CaptureScreen captureScreen(GraphStore store, {VoidCallback? onGo}) {
      return CaptureScreen(
        store: store,
        isActive: true,
        sharedText: ValueNotifier<String?>(null),
        onGoToGraph: onGo ?? () {},
      );
    }

    testWidgets('リストに全タスクと状態チップが出る', (tester) async {
      final data = graphFixture();
      data.proposals.add(Proposal(
        id: 'p1',
        taskId: 'milk',
        after: ['call'],
        reason: '電話のついでに寄れるから',
        createdAt: _now,
        source: 'rule',
      ));
      final store = seededStore(data);
      await tester.pumpWidget(capture(captureScreen(store)));
      await tester.pump();

      // 配置済み・完了・未配置（提案中）が一覧で見える。
      expect(find.text('市役所に電話'), findsOneWidget);
      expect(find.text('荷造り開始'), findsOneWidget);
      expect(find.text('見積もり'), findsOneWidget);
      expect(find.text('牛乳を買う'), findsOneWidget);
      expect(find.text('ワークフロー'), findsWidgets);
      expect(find.text('提案を確認中'), findsOneWidget);
    });

    testWidgets('選んで整理すると、選んだ分だけ提案が出て図タブへ移る', (tester) async {
      final store = seededStore(GraphData(tasks: [
        task('milk', '牛乳を買う', createdAt: DateTime(2026, 12, 6, 9)),
        task('egg', '卵を買う', createdAt: DateTime(2026, 12, 6, 9, 30)),
      ]));
      await tester.pumpWidget(ChaosTodoApp(store: store));
      await tester.pump();

      await tester.tap(find.text('選ぶ'));
      await tester.pump();
      await tester.tap(find.text('牛乳を買う'));
      await tester.pump();
      expect(find.text('1件をワークフローに整理'), findsOneWidget);

      await tester.tap(find.text('1件をワークフローに整理'));
      await tester.pumpAndSettle();

      // 選んだ牛乳だけに提案が出て、卵には出ない。
      expect(store.pendingProposals.map((p) => p.taskId), ['milk']);
      // 図タブ（index 1）へ移っている。
      final stack = tester.widget<IndexedStack>(find.byType(IndexedStack));
      expect(stack.index, 1);
    });

    testWidgets('L11: 未配置タスクの詳細シートに完了ボタンと「外す」が出ない',
        (tester) async {
      final store = seededStore(graphFixture());
      await tester.pumpWidget(capture(captureScreen(store)));
      await tester.pump();

      await tester.tap(find.text('牛乳を買う'));
      await tester.pumpAndSettle();
      expect(find.text('編集'), findsOneWidget);
      expect(find.text('✓ 終わった'), findsNothing);
      expect(find.text('ワークフローから外す'), findsNothing);
    });

    testWidgets('B-6: 詳細シートからワークフローから外して、戻せる', (tester) async {
      final store = seededStore(graphFixture());
      await tester.pumpWidget(wrap(GraphScreen(store: store)));
      await tester.pump();

      await tester.tap(find.text('市役所に電話').first);
      await tester.pumpAndSettle();
      expect(find.text('ワークフローから外す'), findsOneWidget);

      await tester.tap(find.text('ワークフローから外す'));
      await tester.pumpAndSettle();
      expect(store.data.taskById('call')!.status, TaskStatus.unplaced);
      expect(find.text('ワークフローから外しました'), findsOneWidget);

      await tester.tap(find.text('戻す'));
      await tester.pumpAndSettle();
      expect(store.data.taskById('call')!.status, TaskStatus.placed);
    });

    testWidgets('S2: 横に広い図でも横スクロールで端のノードに到達できる',
        (tester) async {
      final data = GraphData(
        tasks: [
          task('root', '起点',
              createdAt: DateTime(2026, 12, 5, 9),
              status: TaskStatus.placed),
          for (var i = 1; i <= 4; i++)
            task('c$i', '子$i',
                createdAt: DateTime(2026, 12, 5, 9, i),
                status: TaskStatus.placed),
        ],
        edges: [
          for (var i = 1; i <= 4; i++)
            GraphEdge(id: 'e$i', from: 'root', to: 'c$i'),
        ],
      );
      final store = seededStore(data);
      await tester.pumpWidget(wrap(GraphScreen(store: store)));
      await tester.pump();

      // 横にドラッグして一番右の子を表示範囲まで持ってくる。
      await tester.drag(find.byType(GraphCanvas), const Offset(-320, 0));
      await tester.pumpAndSettle();

      await tester.tap(find.text('子4'));
      await tester.pumpAndSettle();
      // 端のノードの詳細シートが開ける＝到達できる。
      expect(find.text('✓ 終わった'), findsOneWidget);
    });
  });

  group('再審査の軽（v0.4.1）', () {
    testWidgets('N1: 今日「今日は置かない」したタスクは「今日はお休み」で選べない',
        (tester) async {
      final data = GraphData(tasks: [
        task('rest', '今日は置いとく分', createdAt: DateTime(2026, 12, 6, 8)),
        task('free', '選べる分', createdAt: DateTime(2026, 12, 6, 9)),
      ]);
      data.taskById('rest')!.proposalRejectedAt = _now;
      final store = seededStore(data);
      await tester.pumpWidget(wrap(CaptureScreen(
        store: store,
        isActive: true,
        sharedText: ValueNotifier<String?>(null),
        onGoToGraph: () {},
      )));
      await tester.pump();

      // 理由がチップで見える（お休み中／通常の未配置）。
      expect(find.text('今日はお休み'), findsOneWidget);
      expect(find.text('未配置'), findsOneWidget);

      await tester.tap(find.text('選ぶ'));
      await tester.pump();
      await tester.tap(find.text('今日は置いとく分'));
      await tester.pump();
      // お休み中はタップしても選べない（整理が黙って空振りしない）。
      expect(find.text('0件をワークフローに整理'), findsOneWidget);
      await tester.tap(find.text('選べる分'));
      await tester.pump();
      expect(find.text('1件をワークフローに整理'), findsOneWidget);
    });

    testWidgets('N6: 入線のない先頭タスクの詳細シートにも生成元が出る',
        (tester) async {
      final store = seededStore(GraphData(tasks: [
        task('solo', '単独タスク', createdAt: DateTime(2026, 12, 6, 9)),
      ]));
      await store.organizeTasks({'solo'});
      final p = store.pendingProposalFor('solo');
      expect(p, isNotNull);
      expect(p!.after, isEmpty); // 先頭＝入線なしの配置
      store.acceptProposal(p);
      await tester.pumpWidget(wrap(GraphScreen(store: store)));
      await tester.pump();

      await tester.tap(find.text('単独タスク').first);
      await tester.pumpAndSettle();
      expect(find.text('ルールで並べたよ'), findsOneWidget);
    });
  });

  group('画面2 ゴールデン', () {
    Future<void> setSize(WidgetTester tester) async {
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
    }

    testWidgets('通常の状態', (tester) async {
      await setSize(tester);
      final store = seededStore(graphFixture());
      await tester.pumpWidget(wrap(GraphScreen(store: store)));
      await tester.pumpAndSettle();
      await expectLater(
        find.byType(GraphScreen),
        matchesGoldenFile('goldens/graph_normal.png'),
      );
    });

    testWidgets('提案が出ている状態', (tester) async {
      await setSize(tester);
      final data = graphFixture();
      data.proposals.add(Proposal(
        id: 'p1',
        taskId: 'milk',
        after: ['call'],
        reason: '電話のついでに寄れるから',
        createdAt: _now,
        source: 'rule',
      ));
      final store = seededStore(data);
      await tester.pumpWidget(wrap(GraphScreen(store: store)));
      await tester.pumpAndSettle();
      await expectLater(
        find.byType(GraphScreen),
        matchesGoldenFile('goldens/graph_proposal.png'),
      );
    });

    testWidgets('全部済んだ状態', (tester) async {
      await setSize(tester);
      final data = GraphData(tasks: [
        task('a', '終わったこと',
            createdAt: DateTime(2026, 12, 5, 9),
            status: TaskStatus.done,
            doneDate: _now),
      ]);
      final store = seededStore(data);
      await tester.pumpWidget(wrap(GraphScreen(store: store)));
      await tester.pumpAndSettle();
      await expectLater(
        find.byType(GraphScreen),
        matchesGoldenFile('goldens/graph_done.png'),
      );
    });

    testWidgets('画面1 タスクリスト', (tester) async {
      await setSize(tester);
      final data = graphFixture();
      data.proposals.add(Proposal(
        id: 'p1',
        taskId: 'milk',
        after: ['call'],
        reason: '電話のついでに寄れるから',
        createdAt: _now,
        source: 'rule',
      ));
      final store = seededStore(data);
      await tester.pumpWidget(wrap(CaptureScreen(
        store: store,
        isActive: false,
        sharedText: ValueNotifier<String?>(null),
        onGoToGraph: () {},
      )));
      await tester.pumpAndSettle();
      await expectLater(
        find.byType(CaptureScreen),
        matchesGoldenFile('goldens/capture_list.png'),
      );
    });
  });
}

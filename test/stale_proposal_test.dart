import 'dart:convert';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:chaos_todo/engine.dart';
import 'package:chaos_todo/graph_models.dart';
import 'package:chaos_todo/graph_store.dart';
import 'package:chaos_todo/main.dart';
import 'package:chaos_todo/on_device_backend.dart';

/// v0.5.1 回帰: 「印が提案を確認中にしかならない」事故（FIX_v0.5.1）。
///
/// 実機の保存データには v0.3.x 時代の検証漏れ（REVIEW_STRICT_v1 M13）で
/// 同じタスクへの未確認提案が複数残っていた。解消操作は最初の1件しか
/// 畳まなかったため、却下しても印が「提案を確認中」のまま固定された。
/// ここでは (1) load 時の正規化で幽霊・重複が掃除されること、
/// (2) 解消操作が全部まとめて畳むこと、(3) スクリーンショット相当の
/// 画面で印が実際に変わること、を固定する。

final _now = DateTime(2026, 12, 6, 21, 30);

class NullAiEngine implements PlacementEngine {
  @override
  Future<EngineOutput?> generate(GraphData data, DateTime today,
          [Set<String>? onlyIds]) async =>
      null;
}

GraphStore makeStore() => GraphStore(
      clock: () => _now,
      aiEngine: NullAiEngine(),
      ruleEngine: const RuleBasedEngine(),
      aiAvailability: () async => AiAvailability.unknown,
    );

TaskNode unplaced(String id, String text, DateTime createdAt) =>
    TaskNode(id: id, text: text, createdAt: createdAt);

Proposal pending(String id, String taskId, DateTime createdAt,
        {List<String> after = const [], String? goalId}) =>
    Proposal(
      id: id,
      taskId: taskId,
      goalId: goalId,
      after: after,
      reason: '入れた順に置いたよ',
      createdAt: createdAt,
      source: 'rule',
    );

/// スクリーンショット相当の保存 JSON: 自前タスク8件、それぞれに
/// v0.3.x 時代の古い未確認提案＋新しい未確認提案（重複）が付いている。
Map<String, dynamic> screenshotJson({bool withDuplicates = true}) {
  final texts = [
    '粗大ごみの回収日を調べる',
    '転出届を出す',
    'インターネットの移転手続き',
    'テスト',
    'テスト',
    'テスト2',
    '1',
    '2',
  ];
  final tasks = <Map<String, dynamic>>[];
  final proposals = <Map<String, dynamic>>[];
  for (var i = 0; i < texts.length; i++) {
    final id = 'u${i + 1}';
    tasks.add(unplaced(id, texts[i], DateTime(2026, 12, 6, 20, i)).toJson());
    if (withDuplicates) {
      proposals.add(pending('old${i + 1}', id, DateTime(2026, 12, 3, 9),
              after: i == 0 ? const [] : ['u$i'])
          .toJson());
    }
    proposals.add(pending('p${i + 1}', id, DateTime(2026, 12, 6, 20, 30),
            after: i == 0 ? const [] : ['u$i'])
        .toJson());
  }
  tasks.add(TaskNode(
    id: 'd1',
    text: '引っ越し当日に立ち会う',
    createdAt: DateTime(2026, 12, 5, 9),
    status: TaskStatus.placed,
    dateHint: DateTime(2026, 12, 9),
  ).toJson());
  return {
    'tasks': tasks,
    'edges': <dynamic>[],
    'goals': <dynamic>[],
    'proposals': proposals,
    'goalProposal': null,
  };
}

Future<GraphStore> loadFrom(Map<String, dynamic> json) async {
  SharedPreferences.setMockInitialValues({
    GraphStore.graphKey: jsonEncode(json),
  });
  final store = makeStore();
  await store.load();
  return store;
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('load 時の正規化（幽霊・重複提案の掃除）', () {
    test('同じタスクへの未確認提案は最新の1件だけが残る', () async {
      final store = await loadFrom(screenshotJson());
      expect(store.pendingProposals.length, 8);
      final ids = store.pendingProposals.map((p) => p.id).toSet();
      expect(ids, {
        'p1', 'p2', 'p3', 'p4', 'p5', 'p6', 'p7', 'p8',
      }, reason: '古い重複（old*）は全部落ち、最新の1件ずつだけが残る');
      // 掃除した状態が保存し直されている（次回起動も綺麗なまま）。
      final prefs = await SharedPreferences.getInstance();
      final saved = jsonDecode(prefs.getString(GraphStore.graphKey)!)
          as Map<String, dynamic>;
      expect((saved['proposals'] as List).length, 8);
    });

    test('配置済みタスクに付いた未確認提案は幽霊として落ちる', () async {
      final json = screenshotJson(withDuplicates: false);
      (json['proposals'] as List).add(
          pending('ghost', 'd1', DateTime(2026, 12, 6, 20, 31)).toJson());
      final store = await loadFrom(json);
      expect(store.pendingProposalFor('d1'), isNull);
      expect(store.pendingProposals.length, 8);
    });

    test('存在しないタスク／ゴールを指す未確認提案は落ちる', () async {
      final json = screenshotJson(withDuplicates: false);
      (json['proposals'] as List)
          .add(pending('no-task', 'missing', DateTime(2026, 12, 6, 20, 31))
              .toJson());
      (json['proposals'] as List).add(pending(
              'no-goal', 'u1', DateTime(2026, 12, 6, 20, 32),
              goalId: 'gone')
          .toJson());
      final store = await loadFrom(json);
      expect(store.pendingProposals.map((p) => p.id),
          isNot(contains('no-task')));
      expect(store.pendingProposals.map((p) => p.id),
          isNot(contains('no-goal')));
      // u1 の正規の提案は残る。
      expect(store.pendingProposalFor('u1')!.id, 'p1');
    });

    test('生きている提案は load で消えない', () async {
      final store = await loadFrom(screenshotJson(withDuplicates: false));
      expect(store.pendingProposals.length, 8);
      expect(store.pendingProposalFor('u3')!.id, 'p3');
    });
  });

  group('解消操作は重複を全部畳む', () {
    GraphStore dupStore() {
      final store = makeStore();
      store.seedData(GraphData(
        tasks: [unplaced('a', '牛乳を買う', DateTime(2026, 12, 6, 9))],
        proposals: [
          pending('p1', 'a', DateTime(2026, 12, 5, 9)),
          pending('p2', 'a', DateTime(2026, 12, 6, 9)),
        ],
      ));
      return store;
    }

    test('「今日は置かない」1回で重複が全部却下され、印が解消する', () {
      final store = dupStore();
      store.rejectProposal(store.pendingProposalFor('a')!);
      expect(store.pendingProposalFor('a'), isNull);
      expect(store.pendingProposals, isEmpty);
    });

    test('「その場所でいい」1回で重複が全部畳まれ、配置される', () {
      final store = dupStore();
      store.acceptProposal(store.pendingProposalFor('a')!);
      expect(store.pendingProposals, isEmpty);
      expect(store.data.taskById('a')!.status, TaskStatus.placed);
    });

    test('「全部今日は置かない」で全タスクの未確認提案が畳まれる', () {
      final store = makeStore();
      store.seedData(GraphData(
        tasks: [
          unplaced('a', '牛乳を買う', DateTime(2026, 12, 6, 9)),
          unplaced('b', '卵を買う', DateTime(2026, 12, 6, 10)),
        ],
        proposals: [
          pending('p1', 'a', DateTime(2026, 12, 6, 11)),
          pending('p2', 'b', DateTime(2026, 12, 6, 11)),
        ],
      ));
      store.dismissAllProposals();
      expect(store.pendingProposals, isEmpty);
      // 1件ずつの「今日は置かない」と同じく、同日抑制が付く。
      expect(store.data.taskById('a')!.proposalRejectedAt, _now);
      expect(store.data.taskById('b')!.proposalRejectedAt, _now);
    });
  });

  group('画面（スクリーンショット再現）', () {
    testWidgets('重複入りの保存データでも、行タップ→「今日は置かない」で印が変わる',
        (tester) async {
      tester.view.physicalSize = const Size(800, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final store = await loadFrom(screenshotJson());
      await tester.pumpWidget(ChaosTodoApp(store: store));
      await tester.pumpAndSettle();
      expect(find.text('提案を確認中'), findsWidgets);

      await tester.tap(find.text('転出届を出す'));
      await tester.pumpAndSettle();
      expect(find.text('こう並べてみたよ'), findsOneWidget);

      await tester.tap(find.text('今日は置かない'));
      await tester.pumpAndSettle();
      expect(store.pendingProposalFor('u2'), isNull);
      // 印は「提案を確認中」ではなく「今日はお休み」になる。
      expect(find.text('今日はお休み'), findsOneWidget);
    });

    testWidgets('図タブの「全部今日は置かない」で全件の印が解消する', (tester) async {
      final store = await loadFrom(screenshotJson());
      await tester.pumpWidget(ChaosTodoApp(store: store));
      await tester.pumpAndSettle();

      await tester.tap(find.text('道'));
      await tester.pumpAndSettle();
      expect(find.textContaining('件を道に置く'), findsOneWidget);
      expect(find.text('全部今日は置かない'), findsOneWidget);

      await tester.tap(find.text('全部今日は置かない'));
      await tester.pumpAndSettle();
      expect(store.pendingProposals, isEmpty);

      await tester.tap(find.text('落とす'));
      await tester.pumpAndSettle();
      expect(find.text('提案を確認中'), findsNothing);
      expect(find.text('今日はお休み'), findsWidgets);
    });

    testWidgets('幽霊提案（配置済みタスク分）は図の「全部…」ボタンを出さない',
        (tester) async {
      final json = screenshotJson(withDuplicates: false);
      // 自前タスクの提案を全部消し、配置済みタスクへの幽霊だけ残す。
      json['proposals'] = [
        pending('ghost', 'd1', DateTime(2026, 12, 6, 20, 31)).toJson(),
      ];
      final store = await loadFrom(json);
      expect(store.pendingProposals, isEmpty);
      await tester.pumpWidget(ChaosTodoApp(store: store));
      await tester.pumpAndSettle();
      await tester.tap(find.text('道'));
      await tester.pumpAndSettle();
      expect(find.textContaining('件を道に置く'), findsNothing);
      expect(find.text('全部今日は置かない'), findsNothing);
    });
  });
}

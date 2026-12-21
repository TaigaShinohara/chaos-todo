import 'dart:convert';

import 'ai_diagnostics.dart';
import 'graph_models.dart';
import 'models.dart';
import 'on_device_backend.dart';

/// AI配置エンジンの出力（1件＝タスク1件の配置案）。
class PlacementDraft {
  PlacementDraft({
    required this.taskId,
    this.goalId,
    this.after = const [],
    this.before = const [],
    required this.reason,
  });

  final String taskId;
  final String? goalId;
  final List<String> after;
  final List<String> before;
  final String reason;

  factory PlacementDraft.fromJson(Map<String, dynamic> j) => PlacementDraft(
        taskId: j['taskId'] as String,
        goalId: j['goalId'] as String?,
        after: stringListOf(j['after']),
        before: stringListOf(j['before']),
        reason: j['reason'] as String? ?? '',
      );
}

/// JSON のリストを「文字列だけの実リスト」に寄せる（中-2 の修正）。
/// `.cast<String>()` の遅延キャストは、要素に数値などが混じると
/// 読む側（検証）で TypeError として漏れ、try/catch の外で生成が
/// 無言で死ぬ分岐を作っていた。ここで要素を実際に走査して
/// 文字列でない要素は落とし、常に実体の文字列リストを返す。
List<String> stringListOf(dynamic v) {
  if (v is! List) return const [];
  return [for (final e in v) if (e is String) e];
}

class GoalProposalDraft {
  GoalProposalDraft({required this.name, required this.taskIds, required this.reason});
  final String name;
  final List<String> taskIds;
  final String reason;
}

class EngineOutput {
  EngineOutput({required this.placements, this.goalProposal});
  final List<PlacementDraft> placements;
  final GoalProposalDraft? goalProposal;
}

/// 配置エンジンの共通インターフェース。
/// 端末AI・ルールベースはこの後ろに隠れ、呼び出し側は差を知らない。
abstract class PlacementEngine {
  /// 生成できなければ null（呼び出し側がフォールバックする）。
  /// [onlyIds] が渡されたら、そのタスクだけを対象にする
  /// （v0.4.0〜: 生成は「選んで整理ボタン」の対象分だけ）。
  Future<EngineOutput?> generate(GraphData data, DateTime today,
      [Set<String>? onlyIds]);
}

/// 提案の対象になるタスク: 未配置・未完了・未確認の提案なし・
/// 「まだ置いとく」を今日選んだものは除く（同日抑制は SPEC v2 改訂で正式化）。
/// [onlyIds] が渡されたら、その集合に入っているものだけに絞る。
List<TaskNode> proposalTargets(GraphData data, DateTime today,
    {Set<String>? onlyIds}) {
  final pending = <String>{
    for (final p in data.proposals)
      if (p.status == ProposalStatus.pending) p.taskId,
  };
  final t = dateOnly(today);
  final list = data.tasks.where((task) {
    if (task.memo || task.status != TaskStatus.unplaced) return false;
    if (onlyIds != null && !onlyIds.contains(task.id)) return false;
    if (pending.contains(task.id)) return false;
    final r = task.proposalRejectedAt;
    if (r != null && isSameDay(r, t)) return false;
    return true;
  }).toList();
  list.sort((a, b) {
    final ah = a.dateHint;
    final bh = b.dateHint;
    if (ah != null && bh != null) {
      final c = ah.compareTo(bh);
      if (c != 0) return c;
    } else if (ah != null) {
      return -1;
    } else if (bh != null) {
      return 1;
    }
    final c = a.createdAt.compareTo(b.createdAt);
    if (c != 0) return c;
    return a.id.compareTo(b.id);
  });
  return list;
}

/// ゴール名・本文からキーワードを取り出す（分かち書き＋助詞で割る）。
List<String> keywordsOf(String text) {
  final parts = text
      .split(RegExp(r'[\s　、。・:：/／「」『』()（）]+'))
      .expand((s) => s.split(RegExp(r'(?<=[ぁ-んァ-ヶ一-龠])の|を|に|へ|と|や|は|が')))
      .map((s) => s.trim())
      .where((s) => s.length >= 2)
      .toList();
  return parts;
}

/// 理由の字数の上限（プロンプトの指示と検証で一致させる）。
const int kReasonMaxLength = 30;

/// エンジン出力の検証（SPEC v2、v0.5.2 で「全体不採用」から
/// 「1件ごとの採用判定」に変更。中-1 の修正）。
///
/// 小さな端末モデルは ID を1つ幻覚・混入させることが珍しくなく、
/// 全体不採用だと生成に成功しても丸ごと捨てられ、実機では永遠に
/// ルール表示しか出なかった。そこで:
/// - 配置案は1件ずつ見る。対象タスクが「存在しない／未配置でない／
///   手直し済み／生成対象外／既に未確認の提案がある／重複」のものは
///   その1件だけを落とし、残りは生かす。
/// - 線（after/before）の参照先も1本ずつ見る。存在しない ID・自分自身・
///   「この出力で一緒に置かれない未配置タスク」への参照・循環を作る線は
///   その線だけを落とす（配置済みタスクへの目印の線は残す。配置済み
///   タスク自体は動かさないので手直しを上書きしない）。
/// - goalId が存在しない／採用中でないゴールを指す場合は、紐づけだけ
///   外して配置案は残す。
/// - 1件も残らず、ゴール提案も無ければ null（呼び出し側はルールへ）。
/// 理由の長さは切り詰めて通す。
/// ゴール提案は、メンバーが1つでも不正なら提案ごと落とす（配置案は
/// 巻き込まない。N3）。却下済みゴール（30日以内）と名前が一致する
/// ものも両エンジン共通で落とす。
({List<PlacementDraft> placements, GoalProposalDraft? goalProposal})?
    validateOutput(
  GraphData data,
  EngineOutput output, {
  Set<String>? allowedTaskIds,
  DateTime? today,
}) {
  final pendingTaskIds = <String>{
    for (final p in data.proposals)
      if (p.status == ProposalStatus.pending) p.taskId,
  };
  // 検証用の線集合（既存＋提案分を積んで循環を見る）。
  final edges = <(String, String)>[
    for (final e in data.edges) (e.from, e.to),
  ];

  bool createsCycle(String from, String to) {
    if (from == to) return true;
    final adj = <String, List<String>>{};
    for (final (f, t) in [...edges, (from, to)]) {
      adj.putIfAbsent(f, () => []).add(t);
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

  // 第1パス: 配置案ごとに対象タスクの採否だけを決める
  // （線の採否は「一緒に置かれるタスク集合」が決まってから見る）。
  final kept = <PlacementDraft>[];
  final keptIds = <String>{};
  for (final d in output.placements) {
    final task = data.taskById(d.taskId);
    // 存在しない／未配置でない／手直し済みのタスクは提案対象にできない。
    if (task == null || task.memo || task.status != TaskStatus.unplaced || task.manual) {
      continue;
    }
    // 生成対象外のタスク／既に未確認の提案があるタスクへの提案は落とす。
    if (allowedTaskIds != null && !allowedTaskIds.contains(d.taskId)) {
      continue;
    }
    if (pendingTaskIds.contains(d.taskId)) continue;
    if (!keptIds.add(d.taskId)) continue; // 重複は先勝ち
    kept.add(d);
  }

  // 参照先として有効なのは: 既に配置済み（目印として使うだけで動かさない）
  // か、この出力で一緒に置かれるタスクだけ。未配置のままのタスクへの線は
  // 宙に浮くので落とす。
  bool refOk(String ref, String selfId) {
    if (ref == selfId) return false;
    final t = data.taskById(ref);
    if (t == null) return false;
    if (t.status != TaskStatus.unplaced) return true;
    return keptIds.contains(ref);
  }

  final cleaned = <PlacementDraft>[];
  for (final d in kept) {
    String? goalId = d.goalId;
    if (goalId != null) {
      final g = data.goalById(goalId);
      if (g == null || g.status != GoalStatus.adopted) goalId = null;
    }
    final after = <String>[];
    for (final a in d.after) {
      if (!refOk(a, d.taskId) || after.contains(a)) continue;
      if (createsCycle(a, d.taskId)) continue;
      edges.add((a, d.taskId));
      after.add(a);
    }
    final before = <String>[];
    for (final b in d.before) {
      if (!refOk(b, d.taskId) || before.contains(b)) continue;
      if (createsCycle(d.taskId, b)) continue;
      edges.add((d.taskId, b));
      before.add(b);
    }
    var reason = d.reason.trim();
    if (reason.length > kReasonMaxLength) {
      reason = reason.substring(0, kReasonMaxLength);
    }
    cleaned.add(PlacementDraft(
      taskId: d.taskId,
      goalId: goalId,
      after: after,
      before: before,
      reason: reason,
    ));
  }

  GoalProposalDraft? goalProposal = output.goalProposal;
  if (goalProposal != null) {
    if (goalProposal.name.trim().isEmpty || goalProposal.taskIds.isEmpty) {
      goalProposal = null;
    } else {
      for (final id in goalProposal.taskIds) {
        final t = data.taskById(id);
        if (t == null || t.memo || t.status != TaskStatus.unplaced) {
          goalProposal = null;
          break;
        }
      }
    }
    // ゴール提案のメンバーも、配置案と同じく選択集合の内側だけに限る
    // （選ばなかったタスクに提案を作らない約束の担保。N3）。
    if (goalProposal != null && allowedTaskIds != null) {
      if (goalProposal.taskIds.any((id) => !allowedTaskIds.contains(id))) {
        goalProposal = null;
      }
    }
    // 却下した候補は当分（目安30日）再提案しない。抑制は検証側で
    // 両エンジン共通に効かせる（ゴール提案だけを落とし、配置案は残す）。
    if (goalProposal != null) {
      final now = today ?? DateTime.now();
      final proposedName = goalProposal.name.trim();
      for (final g in data.goals) {
        if (g.status == GoalStatus.rejected &&
            g.name == proposedName &&
            now.difference(g.createdAt).inDays < 30) {
          goalProposal = null;
          break;
        }
      }
    }
  }
  // 1件も残らずゴール提案も無ければ「生成できなかった」として null
  // （呼び出し側はルールベースへフォールバックする）。
  if (cleaned.isEmpty && goalProposal == null) return null;
  return (placements: cleaned, goalProposal: goalProposal);
}

const themes = {
  '作業部屋を整える': ['机', '照明', '配線', '椅子', 'デスク', 'モニター'],
  '引っ越しの準備': ['引っ越し', '引越', '転出届', '荷造り', '新居', '段ボール'],
  '旅の準備': ['ホテル', '航空券', 'パスポート', '観光地', '宿泊', '旅程'],
  'アプリを公開する': ['ストア', 'スクリーンショット', 'アイコン', '審査に出', 'リリース'],
};
const _generic = {
  '今日',
  '明日',
  '明後日',
  'する',
  'したい',
  '買う',
  '調べる',
  '行く',
  '見る',
  'やる',
  '予約',
  '確認',
  '準備',
};

bool matchesGoal(String name, String text) {
  final words = themes[name] ?? keywordsOf(name).where((w) => !_generic.contains(w));
  return words.any(text.contains);
}

/// ルールベースエンジン（v0.2.0 の資産: 日付判定・作成順・キーワード一致）。
class RuleBasedEngine implements PlacementEngine {
  const RuleBasedEngine();

  @override
  Future<EngineOutput?> generate(
    GraphData data,
    DateTime today, [
    Set<String>? onlyIds,
  ]) async {
    final targets = proposalTargets(data, today, onlyIds: onlyIds);
    final placements = <PlacementDraft>[];

    // 同じ目的を持つことと、順番に取り組むことは別。
    for (final task in targets) {
      final goalId = task.goalId ?? _matchGoal(data, task);
      placements.add(
        PlacementDraft(
          taskId: task.id,
          goalId: goalId,
          reason: goalId != null
              ? '「${data.goalById(goalId)?.name}」に関連'
              : task.dateHint == null
              ? '好きな順で始められます'
              : '日付に合わせて候補に出します',
        ),
      );
    }
    return EngineOutput(
      placements: placements,
      goalProposal: _goalProposal(
        data,
        targets.where((t) => t.goalId == null && _matchGoal(data, t) == null).toList(),
        today,
      ),
    );
  }

  String? _matchGoal(GraphData data, TaskNode task) {
    for (final g in data.goals) {
      if (g.status != GoalStatus.adopted) continue;
      if (matchesGoal(g.name, task.text)) return g.id;
    }
    return null;
  }

  GoalProposalDraft? _goalProposal(GraphData data, List<TaskNode> targets, DateTime today) {
    if (data.goalProposal != null || targets.length < 2) return null;
    // 2件以上のタスクに共通するキーワードを探す。
    final counts = <String, Set<String>>{};
    for (final t in targets) {
      for (final word in keywordsOf(t.text).toSet()) {
        if (_generic.contains(word)) continue;
        counts.putIfAbsent(word, () => {}).add(t.id);
      }
    }
    String? best;
    var bestCount = 1;
    for (final entry in counts.entries) {
      if (entry.value.length > bestCount ||
          (entry.value.length == bestCount &&
              best != null &&
              (entry.key.length > best.length ||
                  (entry.key.length == best.length && entry.key.compareTo(best) < 0)))) {
        best = entry.key;
        bestCount = entry.value.length;
      }
    }
    // 少なくとも2種類の手掛かりがあるときだけ。採用は本人に委ねる。
    if (best == null) {
      for (final theme in themes.entries) {
        final hits = <String>{};
        final ids = <String>{};
        for (final t in targets) {
          for (final word in theme.value.where(t.text.contains)) {
            hits.add(word);
            ids.add(t.id);
          }
        }
        if (hits.length >= 2 && ids.length > bestCount) {
          best = theme.key;
          bestCount = ids.length;
          counts[best] = ids;
        }
      }
    }
    if (best == null) return null;
    // 却下した候補は当分（目安30日）再提案しない。
    for (final g in data.goals) {
      if (g.status == GoalStatus.rejected && g.name == best) {
        if (today.difference(g.createdAt).inDays < 30) return null;
      }
    }
    final ids = counts[best]!.toList()
      ..sort((a, b) {
        final c = data.taskById(a)!.createdAt.compareTo(data.taskById(b)!.createdAt);
        return c != 0 ? c : a.compareTo(b);
      });
    return GoalProposalDraft(
      name: best,
      taskIds: ids,
      reason: themes.containsKey(best) ? '同じ目的に向かう言葉かもしれません' : '「$best」が共通しています',
    );
  }
}

/// 端末AIの返答の読み取り結果（v0.5.3〜）。
/// outcome: 'ok'（丸ごと読めた）| 'salvaged'（途中まで読めて、完成した
/// 配置案だけ救えた）| 'no-json'（JSONらしいものが無い）|
/// 'decode-failed'（JSONはあるが崩れている）| 'empty'（返答が空）。
class AiParseResult {
  AiParseResult({
    this.output,
    required this.outcome,
    this.entriesSeen = 0,
    this.entriesDropped = 0,
  });

  final EngineOutput? output;
  final String outcome;

  /// placements 配列に現れた要素の総数と、形が崩れていて除いた数。
  final int entriesSeen;
  final int entriesDropped;

  /// 使える中身（配置案かゴール提案）が1つでもあるか。
  bool get hasUsable =>
      output != null &&
      (output!.placements.isNotEmpty || output!.goalProposal != null);
}

/// 波括弧の対応を数えて、[start] の `{` に対応する `}` の位置を返す。
/// 文字列リテラルとエスケープを考慮する。対応が閉じなければ -1
/// （＝返答が途中で切れている）。
int _matchingBrace(String s, int start) {
  var depth = 0;
  var inString = false;
  var escaped = false;
  for (var i = start; i < s.length; i++) {
    final c = s[i];
    if (inString) {
      if (escaped) {
        escaped = false;
      } else if (c == '\\') {
        escaped = true;
      } else if (c == '"') {
        inString = false;
      }
      continue;
    }
    if (c == '"') {
      inString = true;
    } else if (c == '{') {
      depth++;
    } else if (c == '}') {
      depth--;
      if (depth == 0) return i;
    }
  }
  return -1;
}

/// 配置案1件を寛容に読む。形が崩れた要素は null（呼び出し側がその1件
/// だけを除く）。v0.5.2 までは `as` キャストの例外で返答全体が
/// 死んでいた（パース段階の全損。ROOTCAUSE_AI_v1 §3）。
PlacementDraft? _draftFromJson(dynamic v) {
  if (v is! Map) return null;
  final id = v['taskId'];
  if (id is! String || id.isEmpty) return null;
  final goalId = v['goalId'];
  final reason = v['reason'];
  return PlacementDraft(
    taskId: id,
    goalId: goalId is String ? goalId : null,
    after: stringListOf(v['after']),
    before: stringListOf(v['before']),
    reason: reason is String ? reason : '',
  );
}

GoalProposalDraft? _goalProposalFromJson(dynamic v) {
  if (v is! Map) return null;
  final name = v['name'];
  final reason = v['reason'];
  return GoalProposalDraft(
    name: name is String ? name : '',
    taskIds: stringListOf(v['taskIds']),
    reason: reason is String ? reason : '',
  );
}

/// 解読できた JSON オブジェクトから、要素ごとに寛容に出力を組み立てる。
({EngineOutput output, int seen, int dropped}) _outputFromDecoded(
    Map<dynamic, dynamic> decoded) {
  final placements = <PlacementDraft>[];
  var seen = 0;
  var dropped = 0;
  final rawList = decoded['placements'];
  if (rawList is List) {
    for (final p in rawList) {
      seen++;
      final d = _draftFromJson(p);
      if (d == null) {
        dropped++;
      } else {
        placements.add(d);
      }
    }
  }
  return (
    output: EngineOutput(
      placements: placements,
      goalProposal: _goalProposalFromJson(decoded['goalProposal']),
    ),
    seen: seen,
    dropped: dropped,
  );
}

/// 切り捨てられた JSON から、完成している配置案オブジェクトだけを
/// 救う（サルベージ）。`"placements": [ {...}, {...}, {` のように
/// 途中で切れていても、閉じている要素は個別に読める。
({List<PlacementDraft> placements, GoalProposalDraft? goalProposal, int seen})
    _salvage(String s) {
  final placements = <PlacementDraft>[];
  var seen = 0;
  final keyIdx = s.indexOf('"placements"');
  if (keyIdx >= 0) {
    final arrStart = s.indexOf('[', keyIdx);
    if (arrStart >= 0) {
      var i = arrStart + 1;
      while (i < s.length) {
        // 次の要素の開始（{）まで読み飛ばす。
        while (i < s.length && s[i] != '{' && s[i] != ']') {
          i++;
        }
        if (i >= s.length || s[i] == ']') break;
        final end = _matchingBrace(s, i);
        if (end < 0) break; // この要素自体が途中で切れている。
        seen++;
        try {
          final decoded = jsonDecode(s.substring(i, end + 1));
          final d = _draftFromJson(decoded);
          if (d != null) placements.add(d);
        } catch (_) {
          // この1件は救えない。次へ。
        }
        i = end + 1;
      }
    }
  }
  GoalProposalDraft? goalProposal;
  final gpIdx = s.indexOf('"goalProposal"');
  if (gpIdx >= 0) {
    final objStart = s.indexOf('{', gpIdx);
    if (objStart >= 0) {
      final end = _matchingBrace(s, objStart);
      if (end > objStart) {
        try {
          goalProposal =
              _goalProposalFromJson(jsonDecode(s.substring(objStart, end + 1)));
        } catch (_) {
          goalProposal = null;
        }
      }
    }
  }
  return (placements: placements, goalProposal: goalProposal, seen: seen);
}

/// 端末AIの返答テキストを読み取る（v0.5.3 で全面改訂）。
/// - コードフェンス（```json 等）を外す。
/// - 最初の `{` から波括弧の対応で JSON オブジェクトを切り出す。
/// - 丸ごと読めなければ、完成している配置案だけを救う（サルベージ）。
/// - 要素が1件崩れても、その1件だけを除いて残りを使う。
AiParseResult parseAiResponse(String raw) {
  if (raw.trim().isEmpty) return AiParseResult(outcome: 'empty');
  // コードフェンスの行を外す（中身自体は残す）。
  var s = raw
      .split('\n')
      .where((line) => !line.trimLeft().startsWith('```'))
      .join('\n');
  final start = s.indexOf('{');
  if (start < 0) return AiParseResult(outcome: 'no-json');
  s = s.substring(start);
  final end = _matchingBrace(s, 0);
  if (end > 0) {
    try {
      final decoded = jsonDecode(s.substring(0, end + 1));
      if (decoded is Map) {
        final built = _outputFromDecoded(decoded);
        return AiParseResult(
          output: built.output,
          outcome: 'ok',
          entriesSeen: built.seen,
          entriesDropped: built.dropped,
        );
      }
    } catch (_) {
      // 丸ごと読めなかった。サルベージへ。
    }
  }
  final salvaged = _salvage(s);
  if (salvaged.placements.isNotEmpty || salvaged.goalProposal != null) {
    return AiParseResult(
      output: EngineOutput(
        placements: salvaged.placements,
        goalProposal: salvaged.goalProposal,
      ),
      outcome: 'salvaged',
      entriesSeen: salvaged.seen,
      entriesDropped: salvaged.seen - salvaged.placements.length,
    );
  }
  return AiParseResult(outcome: 'decode-failed', entriesSeen: salvaged.seen);
}

/// 端末AIエンジン（v0.6.0〜: flutter_device_ai プラグイン経路）。
///
/// 実生成は [OnDeviceBackend]（アイデアホリホリから移植した状態機械＋
/// リトライ）に任せ、ここではカオスの「タスク整理」用のプロンプトと
/// パーサを差し込むだけにする。失敗はすべて null に落とし、呼び出し側が
/// ルールベースへフォールバックする（生成元ラベルで正直に表示）。
/// 診断（AiAttemptLog）へは、状態・生成・読み取りの各段階の事実を
/// ここで書き込む。
class OnDeviceAiEngine implements PlacementEngine {
  OnDeviceAiEngine({OnDeviceBackend? backend})
      : _backend = backend ?? sharedBackend;

  /// アプリ全体で共有するバックエンド。
  /// 状態キャッシュ・キャンセル・診断を一本化するため、既定では
  /// この共有インスタンスを使う。
  static final OnDeviceBackend sharedBackend = OnDeviceBackend();

  final OnDeviceBackend _backend;

  /// このエンジンが使うバックエンド（設定画面の3点セットと共有する）。
  OnDeviceBackend get backend => _backend;

  /// 進行中の生成・準備を取り消す（GraphStore のキャンセルから）。
  void cancelPending() => _backend.cancelPending();

  /// バックエンドの状態を GraphStore の [AiAvailability] へ写す。
  static AiAvailability mapAvailability(OnDeviceStatus status) =>
      switch (status) {
        OnDeviceStatus.available => AiAvailability.available,
        OnDeviceStatus.needsDownload => AiAvailability.downloadable,
        OnDeviceStatus.unavailable => AiAvailability.unavailable,
        OnDeviceStatus.checkFailed => AiAvailability.unknown,
      };

  /// 共有バックエンドで状態確認し、GraphStore 用に写して返す。
  static Future<AiAvailability> availability() =>
      OnDeviceAiEngine().checkAvailability();

  /// このエンジンのバックエンドで状態確認し、GraphStore 用に写す。
  /// 試行中なら診断メモにも状態の生値を残す。
  Future<AiAvailability> checkAvailability() async {
    final check = await _backend.diagnose();
    final mapped = mapAvailability(check.status);
    final log = AiAttemptLog.current;
    if (log != null) {
      log.statusRaw = check.message.isEmpty
          ? check.status.name
          : '${check.status.name}: ${check.message}';
      log.statusMapped = mapped.name;
    }
    return mapped;
  }

  @override
  Future<EngineOutput?> generate(GraphData data, DateTime today,
      [Set<String>? onlyIds]) async {
    final targets = proposalTargets(data, today, onlyIds: onlyIds);
    // 対象が0件なら、ゴール提案も含めて生成しない。
    if (targets.isEmpty) return null;
    final log = AiAttemptLog.current;
    log?.generateCalled = true;

    var promptCalls = 0;
    var parseCalls = 0;
    String promptFor(int budget) {
      promptCalls++;
      // 1回目は通常プロンプト。再試行（パース失敗の2周目・入力が
      // 長すぎて予算が縮んだ時）は、要求を小さくした簡易プロンプトに
      // 切り替える（v0.5.3 までの実績のある挙動を、状態機械の
      // リトライ骨格の上で再現する）。
      final simplified = budget < kAiFullBudget || promptCalls > 1;
      if (promptCalls > 1) log?.retried = true;
      final prompt = simplified
          ? buildRetryPrompt(data, targets)
          : buildPrompt(data, targets, today);
      log?.promptChars = prompt.length;
      return prompt;
    }

    EngineOutput? parse(String text, int budget) {
      parseCalls++;
      log?.noteRaw(text);
      final parsed = parseAiResponse(text);
      if (parseCalls == 1) {
        log?.parseOutcome = parsed.outcome;
        log?.parseEntriesSeen = parsed.entriesSeen;
        log?.parseEntriesDropped = parsed.entriesDropped;
      } else {
        log?.retryParseOutcome = parsed.outcome;
        if (parsed.hasUsable) {
          log?.parseOutcome = parsed.outcome;
          log?.parseEntriesSeen = parsed.entriesSeen;
          log?.parseEntriesDropped = parsed.entriesDropped;
        }
      }
      return parsed.hasUsable ? parsed.output : null;
    }

    try {
      final output = await _backend.runGeneration<EngineOutput>(
        promptFor,
        parse,
      );
      log?.generateKind = 'text';
      return output;
    } on AiCancelled {
      log?.generateKind = 'cancelled';
      return null;
    } on OnDeviceException {
      // 診断用に、状態と理由（ネイティブ詳細を含む）を残す。
      final status = _backend.lastStatus;
      final check = _backend.lastCheck;
      if (log != null && check != null && log.statusRaw == null) {
        log.statusRaw = check.message.isEmpty
            ? check.status.name
            : '${check.status.name}: ${check.message}';
      }
      log?.generateKind =
          (status == OnDeviceStatus.unavailable ||
                  status == OnDeviceStatus.needsDownload)
              ? 'unavailable'
              : 'error';
      log?.nativeMessage =
          _backend.lastGenerationErrorDetail ?? _backend.lastError;
      return null;
    }
  }

  /// 設定画面の「生成を試す」: 見本のタスクで実際に1回生成してみて、
  /// 成否と理由を返す。試行は診断記録（AiAttemptRecord）にも残す。
  Future<({bool ok, String message, String? detail})> verifyGeneration() async {
    final now = DateTime.now();
    final sample = GraphData(tasks: [
      TaskNode(
        id: 'sample-1',
        text: '引っ越しの見積もりを取る',
        createdAt: now.subtract(const Duration(days: 2)),
      ),
      TaskNode(
        id: 'sample-2',
        text: '段ボールをホームセンターでもらう',
        createdAt: now.subtract(const Duration(days: 1)),
      ),
      TaskNode(
        id: 'sample-3',
        text: '転出届を出す',
        createdAt: now,
      ),
    ]);
    final ids = sample.tasks.map((t) => t.id).toSet();
    final log = AiAttemptLog.begin();
    try {
      final output = await generate(sample, now, ids);
      final ok = output != null && output.placements.isNotEmpty;
      final detail =
          _backend.lastGenerationErrorDetail ?? _backend.lastError;
      await AiDiagnosticsStore.save(AiAttemptRecord(
        at: now,
        platform: AiAttemptRecord.platformName,
        selectedCount: ids.length,
        targetCount: ids.length,
        statusRaw: log.statusRaw,
        statusMapped: log.statusMapped,
        generateCalled: log.generateCalled,
        generateKind: log.generateKind,
        nativeMessage: log.nativeMessage,
        rawLength: log.rawLength,
        rawHead: log.rawHead,
        parseOutcome: log.parseOutcome,
        parseEntriesSeen: log.parseEntriesSeen,
        parseEntriesDropped: log.parseEntriesDropped,
        retried: log.retried,
        retryParseOutcome: log.retryParseOutcome,
        finalSource: ok ? 'ai' : 'rule',
        fallbackReason: ok
            ? '端末AIで生成できた（設定の「生成を試す」）'
            : '設定の「生成を試す」で生成できなかった'
                '${detail != null ? '（$detail）' : ''}',
      ));
      return (
        ok: ok,
        message: ok
            ? '端末AIで生成できました。'
            : '端末AIでは生成できませんでした。',
        detail: detail,
      );
    } finally {
      AiAttemptLog.end();
    }
  }

  /// 再試行用の簡易プロンプト。出力が短くなるよう、配置案だけを
  /// 求め、理由とゴール提案は求めない。
  static String buildRetryPrompt(GraphData data, List<TaskNode> targets) {
    final buf = StringBuffer();
    buf.writeln('タスクを順番に並べて、JSONだけを短く返してください。説明は書かないでください。');
    buf.writeln('IDは一覧の文字列をそのまま正確に写してください。');
    buf.writeln('未配置タスク:');
    for (final t in targets) {
      buf.writeln('- id=${t.id} 本文「${t.text}」');
    }
    buf.writeln('配置済みタスク（after の目印としてだけ使う）:');
    for (final t in data.tasks) {
      if (t.status == TaskStatus.unplaced) continue;
      buf.writeln('- id=${t.id} 本文「${t.text}」');
    }
    buf.writeln('出力の形: {"placements":[{"taskId":"...","after":["前のタスクのid"],"before":[]}]}');
    return buf.toString();
  }

  /// 端末AIへ渡すプロンプト（構造化データ＋出力スキーマ）。
  static String buildPrompt(GraphData data, List<TaskNode> targets, DateTime today) {
    final buf = StringBuffer();
    buf.writeln('あなたはタスク整理の助手です。未配置のタスクを時系列と段取りで並べ、JSONだけを返してください。説明文は返さないでください。');
    buf.writeln('手直し済み（固定）のタスクは動かさないでください。');
    // 中-1: 小さな端末モデルが ID を幻覚・改変すると、その配置案は
    // 検証で落ちる。一覧の ID をそのまま写すよう強く指示する。
    buf.writeln('IDは、下の一覧に書かれた文字列をそのまま一字一句正確に写してください。IDを新しく作ったり、書き換えたりしないでください。一覧に無いIDは使わないでください。');
    buf.writeln('今日: ${today.year}年${today.month}月${today.day}日');
    buf.writeln('未配置タスク:');
    for (final t in targets) {
      buf.writeln('- id=${t.id} 本文「${t.text}」 作成=${t.createdAt.toIso8601String()} 日付ヒント=${t.dateHint?.toIso8601String() ?? 'なし'}');
    }
    // 配置済みタスクの ID は列挙し続ける（中-1 で削減も検討したが、
    // after の置き場所の目印としてモデルに必要。幻覚対策は
    // 「正確に写す」指示＋1件ごとの検証で担保する）。
    buf.writeln('配置済みタスク（動かさない。after の目印としてだけ使う）:');
    for (final t in data.tasks) {
      if (t.status == TaskStatus.unplaced) continue;
      buf.writeln('- id=${t.id} 本文「${t.text}」 状態=${t.status.name} 固定=${t.manual}');
    }
    buf.writeln('つながり（from→to）:');
    for (final e in data.edges) {
      buf.writeln('- ${e.from}→${e.to}');
    }
    buf.writeln('ゴール:');
    for (final g in data.goals) {
      if (g.status == GoalStatus.adopted) {
        buf.writeln('- id=${g.id} 名前「${g.name}」');
      }
    }
    buf.writeln('出力JSONの形: {"placements":[{"taskId":"...","goalId":null,"after":["前のタスクid"],"before":[],"reason":"一言（30字まで）"}],"goalProposal":{"name":"...","taskIds":["..."],"reason":"一言"}}');
    buf.writeln('goalProposalは、まとまりがある時だけ出してください。なければ null にしてください。');
    return buf.toString();
  }
}

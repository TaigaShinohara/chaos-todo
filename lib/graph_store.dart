import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ai_diagnostics.dart';
import 'date_parser.dart';
import 'dummy_data.dart';
import 'engine.dart';
import 'graph_models.dart';
import 'migration.dart';
import 'models.dart';
import 'on_device_backend.dart';
import 'trees.dart';

/// 提案生成の進み具合（図の画面の生成中表示に使う）。
/// aiPreparing = 端末AIの状態確認中／モデルのダウンロード待ち。
enum GenerationPhase { idle, aiPreparing, aiGenerating, ruleGenerating }

/// v2 の保存係。端末内のみ（SharedPreferences に JSON）。
/// 旧キー chaos_todo_items_v1 は移行後も消さずに残す。
class GraphStore extends ChangeNotifier {
  GraphStore({
    DateTime Function()? clock,
    PlacementEngine? aiEngine,
    PlacementEngine? ruleEngine,
    Future<AiAvailability> Function()? aiAvailability,
  })  : _clock = clock ?? DateTime.now,
        _aiEngine = aiEngine ?? OnDeviceAiEngine(),
        _ruleEngine = ruleEngine ?? const RuleBasedEngine(),
        _aiAvailability = aiAvailability ?? OnDeviceAiEngine.availability;

  static const graphKey = 'chaos_todo_graph_v2';
  static const legacyKey = 'chaos_todo_items_v1';

  final DateTime Function() _clock;
  final PlacementEngine _aiEngine;
  final PlacementEngine _ruleEngine;
  final Future<AiAvailability> Function() _aiAvailability;

  GraphData _data = GraphData();
  bool _loaded = false;
  int _counter = 0;
  bool _generating = false;
  GenerationPhase _phase = GenerationPhase.idle;
  bool _aiUnavailable = false;
  double? _downloadProgress;

  /// 提案を生成中か（生成中表示の出し分けに使う）。
  bool get generating => _generating;

  /// 生成のどの段階か（AI準備中／AI生成中／ルール生成中）。
  GenerationPhase get generationPhase => _phase;

  /// 端末AIモデルのダウンロード進捗（0.0〜1.0）。
  /// 総量が取れない環境・ダウンロード中でない時は null
  /// （その間は「準備中」を不確定表示にする。中-3）。
  double? get downloadProgress => _downloadProgress;

  Completer<void>? _stop;
  Set<String> _skippedIds = {};
  int get skipped => _data.tasks
      .where(
        (t) =>
            _skippedIds.contains(t.id) &&
            t.status == TaskStatus.unplaced &&
            !t.memo &&
            pendingProposalFor(t.id) == null,
      )
      .length;

  /// 状態確認・生成・ルールのどこにいても、その回の結果を破棄する。
  void cancelGeneration() {
    if (!_generating || _stop == null || _stop!.isCompleted) return;
    _stop!.complete();
    final engine = _aiEngine;
    if (engine is OnDeviceAiEngine) engine.cancelPending();
  }

  void refreshDate() => notifyListeners();

  /// 直近の状態確認で「この端末では端末AIが使えない」と分かったか。
  /// ルール生成のラベルに添える正直な一言の出し分けに使う。
  bool get aiUnavailable => _aiUnavailable;

  /// 入れる画面で出す「直近1件」の合図。
  String? lastAddedText;

  GraphData get data => _data;
  List<TaskNode> get tasks => List.unmodifiable(_data.tasks);
  bool get loaded => _loaded;
  DateTime now() => _clock();
  DateTime today() => dateOnly(_clock());

  String _newId(String prefix) =>
      '${prefix}_${_clock().microsecondsSinceEpoch}-${_counter++}';

  bool readFailed = false;
  bool writeFailed = false;
  bool _reading = false;

  Future<void> load() async {
    if (_reading || _loaded) return;
    _reading = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (readFailed) await prefs.reload();
      final raw = prefs.getString(graphKey);
      if (raw != null) {
        final json = jsonDecode(raw) as Map<String, dynamic>;
        if (json['tasks'] is! List) throw const FormatException();
        _data = GraphData.fromJson(json);
      } else if (prefs.containsKey(legacyKey)) {
        final legacy = prefs.getString(legacyKey);
        _data = migrateFromV1Json(jsonDecode(legacy!) as List<dynamic>, _clock());
        if (!await prefs.setString(graphKey, jsonEncode(_data.toJson()))) {
          throw StateError('移行を保存できません');
        }
      }
      _loaded = true;
      readFailed = false;
      _cleanGoals();
      await _normalizeProposals();
      for (final goal in _data.goals) {
        _refreshGoalAchievement(goal.id);
      }
    } catch (_) {
      _loaded = false;
      readFailed = true;
    } finally {
      _reading = false;
      notifyListeners();
    }
  }

  /// 保存データの提案を、読み込み時に「いま確認できるものだけ」へ正規化する
  /// （v0.5.1〜。FIX_v0.5.1 参照）。
  ///
  /// - 終了済み（採用／却下／保留）の古い提案レコードを掃除する。
  ///   却下済みゴールの記録は再提案抑制に要るので、提案だけが対象。
  /// - 未確認（pending）の提案は、対象タスクが無い／未配置でないものは
  ///   もう確認のしようがない「幽霊提案」なので落とす。存在しないゴールを
  ///   指すものも同じ。
  /// - 同じタスクに未確認の提案が複数ぶら下がっていたら、最新の1件だけを
  ///   残す。v0.3.x 時代の検証漏れ（REVIEW_STRICT_v1 M13）で重複が保存
  ///   データに残り、1件却下しても印が「提案を確認中」のままになる事故が
  ///   実機で起きたため、ここでまとめて畳む。
  /// 変更があったら保存し直す（次回起動でも綺麗な状態から始める）。
  Future<void> _normalizeProposals() async {
    var changed = false;
    final cutoff = _clock().subtract(const Duration(days: 90));
    final beforePrune = _data.proposals.length;
    _data.proposals.removeWhere((p) =>
        p.status != ProposalStatus.pending && p.createdAt.isBefore(cutoff));
    changed = _data.proposals.length != beforePrune;

    final beforeClean = _data.proposals.length;
    // まず幽霊（対象が無い／未配置でない／消えたゴールを指す）を落とす。
    _data.proposals.removeWhere((p) {
      if (p.status != ProposalStatus.pending) return false;
      final task = _data.taskById(p.taskId);
      // 対象が無い／未配置でない提案は、画面のどこからも確認できない。
      if (task == null || task.memo || task.status != TaskStatus.unplaced) return true;
      // 消えたゴールを指す提案も、もう形にできない。
      if (p.goalId != null && _data.goalById(p.goalId!) == null) return true;
      return false;
    });
    // 残ったものの中で、タスクごとに最新の未確認提案を1件だけ残す。
    final newestByTask = <String, Proposal>{};
    for (final p in _data.proposals) {
      if (p.status != ProposalStatus.pending) continue;
      final cur = newestByTask[p.taskId];
      if (cur == null || p.createdAt.isAfter(cur.createdAt)) {
        newestByTask[p.taskId] = p;
      }
    }
    _data.proposals.removeWhere((p) =>
        p.status == ProposalStatus.pending && newestByTask[p.taskId] != p);
    changed = changed || _data.proposals.length != beforeClean;
    if (changed) await _save();
  }

  /// そのタスクの未確認提案を全部まとめて畳む。
  /// 重複が残っていても、採用／却下が1回の操作で印まで解消するように。
  void _foldPendingFor(String taskId, ProposalStatus status) {
    for (final p in _data.proposals) {
      if (p.taskId == taskId && p.status == ProposalStatus.pending) {
        p.status = status;
      }
    }
  }

  /// テスト用: 中身を丸ごと差し替える。
  void seedData(GraphData data) {
    _data = data;
    _loaded = true;
    notifyListeners();
  }

  // 同時操作を順番に保存する。未確定の入力は他の変更の保存に混ぜない。
  Future<void> _writes = Future.value();
  Future<bool> _save({List<TaskNode>? additions}) {
    final result = _writes.then((_) async {
      if (!_loaded || readFailed) return false;
      var ok = false;
      try {
        final prefs = await SharedPreferences.getInstance();
        final snapshot = _data.toJson();
        if (additions != null) {
          snapshot['tasks'] = [
            ...(snapshot['tasks'] as List),
            for (final t in additions) t.toJson(),
          ];
        }
        ok = await prefs.setString(graphKey, jsonEncode(snapshot));
      } catch (_) {
        ok = false;
      }
      if (!ok) {
        // setString は書込失敗時にもメモリ上の値を更新する。
        try {
          await (await SharedPreferences.getInstance()).reload();
        } catch (_) {}
      }
      if (ok && additions != null) {
        _data.tasks.addAll(additions);
        lastAddedText = additions.last.text;
      }
      final failed = !ok && (additions == null || writeFailed);
      final refresh = failed != writeFailed || (ok && additions != null);
      writeFailed = failed;
      if (refresh) notifyListeners();
      return ok;
    });
    _writes = result.then<void>((_) {});
    return result;
  }

  Future<bool> retrySave() => _save();

  Future<bool> capture(List<String> texts, {bool memo = false, DateTime? sent}) {
    if (texts.isEmpty || !_loaded) return Future.value(false);
    final now = sent ?? _clock();
    final additions = texts.map((text) {
      return TaskNode(
        id: _newId('t'),
        text: text,
        createdAt: now,
        memo: memo,
        dateHint: parseDateWord(text, now),
      );
    }).toList();
    return _save(additions: additions);
  }

  void setMemo(TaskNode task, bool value) {
    if (task.status != TaskStatus.unplaced) return;
    cancelGeneration();
    task.memo = value;
    task.proposalRejectedAt = null;
    if (value) {
      _foldPendingFor(task.id, ProposalStatus.rejected);
    }
    _changed();
  }

  // 編集・削除・メモへの変更後に古い名前でまとめない。
  void _cleanGoals({String? edited}) {
    GoalProposal? clean(GoalProposal? p) {
      if (p == null) return null;
      final ids = p.taskIds.where((id) {
        final t = _data.taskById(id);
        return id != edited && t != null && !t.memo && t.goalId == null;
      }).toList();
      if (ids.length == p.taskIds.length) return p;
      if (ids.length < 2) return null;
      return GoalProposal.fromJson({...p.toJson(), 'taskIds': ids});
    }

    _data.goalProposal = clean(_data.goalProposal);
    final kept = _data.laterGoals.map(clean).whereType<GoalProposal>().toList();
    _data.laterGoals
      ..clear()
      ..addAll(kept);
  }

  void _changed() {
    _cleanGoals();
    notifyListeners();
    _save();
  }

  // --- 入れる ---------------------------------------------------------------

  /// 1件放り込む。未配置のタスクとして保存される（日付の判定はこの瞬間に1回）。
  TaskNode add(String text) => addBatch([text]).single;

  /// まとめて落とすときも、変更通知と保存は一度だけ。
  List<TaskNode> addBatch(List<String> texts) {
    final added = texts.map(_appendTask).toList();
    if (added.isNotEmpty) _changed();
    return added;
  }

  TaskNode _appendTask(String text) {
    final now = _clock();
    final task = TaskNode(
      id: _newId('t'),
      text: text,
      createdAt: now,
      dateHint: parseDateWord(text, now),
    );
    _data.tasks.add(task);
    lastAddedText = text;
    return task;
  }

  // --- AI提案の生成 ----------------------------------------------------------

  /// 「ワークフローに整理」ボタンから、選んだタスクだけを対象に生成する
  /// （v0.4.0〜。画面を開いた時の全件自動生成は廃止）。
  /// 端末AI（第一）→ 検証 → 駄目ならルールベース。手直し分は提案対象に含めない。
  /// 生成元は提案の source に記録し、画面にラベルで正直に表示する（v0.3.2〜）。
  /// 対象が実質0件（全て配置済み・提案あり等）なら、ゴール提案も含めて
  /// 生成自体を行わない。
  Future<void> organizeTasks(Set<String> selectedIds) async {
    if (_generating || !_loaded) return;
    final targets = proposalTargets(_data, today(), onlyIds: selectedIds);
    if (targets.isEmpty) {
      // 対象が0件で何も起きなかった回も、診断には残す（v0.5.3）。
      // 「選んだのに何も起きない」が無言だと、AI以前の問題か
      // AIの問題か切り分けられなかった（ROOTCAUSE_AI_v1 §5）。
      AiDiagnosticsStore.save(
        AiAttemptRecord(
          at: _clock(),
          platform: AiAttemptRecord.platformName,
          selectedCount: selectedIds.length,
          targetCount: 0,
          finalSource: 'none',
          fallbackReason: '選んだタスクに、今回提案できるものが無かった（配置済み・確認待ち・今日「まだ置いとく」を選んだタスクは対象外）',
        ),
      );
      return;
    }
    final targetIds = targets.map((t) => t.id).toSet();
    // 試行メモを開始する（この回の各段階の事実がここに集まる）。
    final attemptLog = AiAttemptLog.begin();
    final stop = _stop = Completer<void>();
    Future<T?> waitFor<T>(Future<T> operation) =>
        Future.any<T?>([operation, stop.future.then<T?>((_) => null)]);
    _skippedIds.clear();
    _generating = true;
    _phase = GenerationPhase.aiPreparing;
    _downloadProgress = null;
    // v0.6.0〜: 通常フローではモデルをダウンロードしない（ガイドの
    // 必須要件）ため、整理中のDL進捗は無い。DLは設定の「モデルを
    // 準備」からだけ行い、進捗はそちらの画面で出す。
    notifyListeners();
    // 診断記録用の集計（検証で残った／落とした件数）。
    int? diagKept;
    int? diagDropped;
    bool? diagGoalKept;
    var diagAvailability = AiAvailability.unknown;
    var diagSource = 'rule';
    try {
      EngineOutput? output;
      var source = 'rule';

      // まず端末AIの状態を確認する。使えないと分かっている端末では
      // AIを試さずルールベースへ進む（ラベルにも正直に出す）。
      var availability = AiAvailability.unknown;
      try {
        availability = await waitFor(_aiAvailability()) ?? AiAvailability.unknown;
      } catch (_) {
        availability = AiAvailability.unknown;
      }
      if (stop.isCompleted) return;
      diagAvailability = availability;
      _aiUnavailable = availability == AiAvailability.unavailable;
      // この回の生成時点で「AIが使えない端末」と分かっていたか。
      // 提案ごとに記録し、ラベルの注記は提案自身の記録だけを見る（軽-1）。
      final aiWasUnavailable = _aiUnavailable;

      if (availability != AiAvailability.unavailable) {
        // downloadable の間は「準備中」として見せる。v0.6.0〜は通常
        // フローでDLしないため、バックエンドは未準備を理由に例外に
        // なり、生成はルールベースへ進む（DLは設定からのみ）。
        _phase = availability == AiAvailability.downloadable
            ? GenerationPhase.aiPreparing
            : GenerationPhase.aiGenerating;
        notifyListeners();
        try {
          output = await waitFor<EngineOutput?>(
            _aiEngine.generate(_data, today(), targetIds),
          );
        } catch (_) {
          output = null;
        }
        if (stop.isCompleted) return;
        if (output != null) {
          // 検証は try/catch の内側で（中-2）。壊れた出力が検証で
          // 例外になっても、未処理エラーで無言で死なずルールへ進む。
          ({List<PlacementDraft> placements, GoalProposalDraft? goalProposal})? validated;
          try {
            validated = validateOutput(
              _data,
              output,
              allowedTaskIds: targetIds,
              today: today(),
            );
          } catch (_) {
            validated = null;
          }
          if (validated != null) {
            // 診断用: AIの返答のうち検証で残った／落とした件数。
            diagKept = validated.placements.length;
            diagDropped = output.placements.length - validated.placements.length;
            diagGoalKept = validated.goalProposal != null;
          }
          if (validated != null &&
              (validated.placements.isNotEmpty || validated.goalProposal != null)) {
            output = EngineOutput(
              placements: validated.placements,
              goalProposal: validated.goalProposal,
            );
            source = 'ai';
          } else {
            output = null;
          }
        }
      }
      if (output == null) {
        _phase = GenerationPhase.ruleGenerating;
        notifyListeners();
        final ruleOutput = await waitFor(_ruleEngine.generate(_data, today(), targetIds));
        if (stop.isCompleted) return;
        if (ruleOutput != null) {
          ({List<PlacementDraft> placements, GoalProposalDraft? goalProposal})? validated;
          try {
            validated = validateOutput(
              _data,
              ruleOutput,
              allowedTaskIds: targetIds,
              today: today(),
            );
          } catch (_) {
            validated = null;
          }
          if (validated != null) {
            output = EngineOutput(
              placements: validated.placements,
              goalProposal: validated.goalProposal,
            );
            source = 'rule';
          }
        }
      }
      if (stop.isCompleted) return;
      _skippedIds = targetIds.difference({
        for (final p in output?.placements ?? <PlacementDraft>[]) p.taskId,
      });
      if (output == null) return;
      diagSource = source;
      final now = _clock();
      for (final d in output.placements) {
        _data.proposals.add(
          Proposal(
            id: _newId('p'),
            taskId: d.taskId,
            goalId: d.goalId,
            after: d.after,
            before: d.before,
            reason: d.reason,
            createdAt: now,
            source: source,
            aiUnavailable: source == 'rule' && aiWasUnavailable,
          ),
        );
      }
      if (output.goalProposal != null &&
          _data.goalProposal == null &&
          !_data.laterGoals.any(
            (g) => g.taskIds.any(output!.goalProposal!.taskIds.contains),
          )) {
        _data.goalProposal = GoalProposal(
          id: _newId('gp'),
          name: output.goalProposal!.name,
          taskIds: output.goalProposal!.taskIds,
          reason: output.goalProposal!.reason,
          createdAt: now,
          source: source,
          aiUnavailable: source == 'rule' && aiWasUnavailable,
        );
      }
      if (output.placements.isNotEmpty || output.goalProposal != null) {
        _changed();
      }
    } finally {
      _stop = null;
      if (stop.isCompleted) attemptLog.generateKind = 'cancelled';
      _generating = false;
      _phase = GenerationPhase.idle;
      _downloadProgress = null;
      notifyListeners();
      // 試行の記録を固めて保存する（v0.5.3）。次に設定の「AIの診断」を
      // 開けば、この回に何が起きたかが文章で読める。
      AiDiagnosticsStore.save(
        AiAttemptRecord(
          at: _clock(),
          platform: AiAttemptRecord.platformName,
          selectedCount: selectedIds.length,
          targetCount: targets.length,
          statusRaw: attemptLog.statusRaw,
          statusMapped: attemptLog.statusMapped ?? diagAvailability.name,
          generateCalled: attemptLog.generateCalled,
          generateKind: attemptLog.generateKind,
          nativeStage: attemptLog.nativeStage,
          nativeErrorCode: attemptLog.nativeErrorCode,
          nativeAiCoreErrorCode: attemptLog.nativeAiCoreErrorCode,
          nativeMessage: attemptLog.nativeMessage,
          nativeStatusRaw: attemptLog.nativeStatusRaw,
          downloadEvents: List.of(attemptLog.downloadEvents),
          rawLength: attemptLog.rawLength,
          rawHead: attemptLog.rawHead,
          parseOutcome: attemptLog.parseOutcome,
          parseEntriesSeen: attemptLog.parseEntriesSeen,
          parseEntriesDropped: attemptLog.parseEntriesDropped,
          retried: attemptLog.retried,
          retryParseOutcome: attemptLog.retryParseOutcome,
          keptPlacements: diagKept,
          droppedPlacements: diagDropped,
          goalProposalKept: diagGoalKept,
          finalSource: diagSource,
          fallbackReason: _aiFallbackReason(
            diagSource,
            diagAvailability,
            attemptLog,
            diagKept,
          ),
        ),
      );
      AiAttemptLog.end();
    }
  }

  /// ルールになった理由を、普通の言葉で1文にする（診断表示用）。

  String _aiFallbackReason(String source, AiAvailability availability,
      AiAttemptLog log, int? kept) {
    if (source == 'ai') return '端末AIで生成できた';
    if (availability == AiAvailability.unavailable) {
      return '端末AIの状態確認が「この端末では使えない」だった';
    }
    switch (log.generateKind) {
      case 'error':
        final code = log.nativeErrorCode;
        return '端末AIの生成でエラーが出た${code != null ? '（コード $code）' : ''}';
      case 'unavailable':
        return '生成の直前で、端末AIが使えない状態だった';
      case 'cancelled':
        return '「やめる」で生成を止めた';
      case 'timeout':
        return '端末AIの返事が時間内に返らなかった';
      case 'missing':
        return '端末AIの受け口（チャンネル）が応答しなかった';
      case 'empty':
        return '端末AIから返事が返らなかった';
    }
    if (!log.generateCalled) return '端末AIの生成が呼ばれなかった';
    if (log.parseOutcome != null &&
        log.parseOutcome != 'ok' &&
        log.parseOutcome != 'salvaged') {
      return '端末AIの返答を読み取れなかった';
    }
    if (kept != null && kept == 0) {
      return '端末AIの返答が、並べ方の形に合わなかった';
    }
    return '端末AIの返答が、並べ方の形に合わなかった';
  }

  List<Proposal> get pendingProposals => _data.proposals
      .where((p) => p.status == ProposalStatus.pending)
      .toList();

  Proposal? pendingProposalFor(String taskId) {
    for (final p in _data.proposals) {
      if (p.taskId == taskId && p.status == ProposalStatus.pending) return p;
    }
    return null;
  }

  // --- 提案の3択 ---------------------------------------------------------------

  /// 「その場所でいい」: ノードと線が実線に確定する。
  /// 同じタスクに重複した未確認提案が残っていても、全部畳んで印を解消する。
  void acceptProposal(Proposal proposal) {
    _accept(proposal);
    _changed();
  }

  void _accept(Proposal proposal) {
    if (proposal.status != ProposalStatus.pending) return;
    final task = _data.taskById(proposal.taskId);
    if (task == null || task.memo || task.status != TaskStatus.unplaced) return;
    _foldPendingFor(proposal.taskId, ProposalStatus.accepted);
    _placeTask(
      task,
      goalId: proposal.goalId,
      after: proposal.after,
      before: proposal.before,
      reason: proposal.reason,
      origin: proposal.source,
      manual: false,
      aiUnavailable: proposal.aiUnavailable,
    );
  }

  /// 「○件を道に置く」: 未確認の提案を古い順にまとめて採用する。
  void acceptAllProposals() {
    final pending = pendingProposals
      ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
    for (final p in pending) {
      _accept(p);
    }
    if (pending.isNotEmpty) _changed();
  }

  /// 「まだ置いとく」: 未配置に戻る。ペナルティなし（同日は出し直さない）。
  /// 重複した未確認提案も全部まとめて却下する（1件だけ畳んでも印が
  /// 「提案を確認中」のまま残る、という事故を防ぐ）。
  void rejectProposal(Proposal proposal) {
    _foldPendingFor(proposal.taskId, ProposalStatus.rejected);
    final task = _data.taskById(proposal.taskId);
    if (task != null) task.proposalRejectedAt = _clock();
    _changed();
  }

  /// 「全部まだ置いとく」: 未確認の提案をまとめて畳む。
  /// 1件ずつ「まだ置いとく」を選ぶのと同じ扱い（同日は出し直さない）。
  /// 提案は無視しても何も起きない、が一括でもできるように（v0.5.1〜）。
  void dismissAllProposals() {
    final pending = pendingProposals;
    if (pending.isEmpty) return;
    final now = _clock();
    for (final p in pending) {
      p.status = ProposalStatus.rejected;
      final task = _data.taskById(p.taskId);
      if (task != null) task.proposalRejectedAt = now;
    }
    _changed();
  }

  /// ドラッグで自分で置く／「直す」で置き直す: 手直しフラグが立つ。
  void manualPlace(String taskId, {String? afterId, int? depth, double? order}) {
    final task = _data.taskById(taskId);
    if (task == null) return;
    _foldPendingFor(taskId, ProposalStatus.accepted);
    if (afterId != null && afterId != taskId) {
      // 既存の入線のうち、手直しでないものは付け替える。
      _data.edges.removeWhere((e) => e.to == taskId && !e.manual);
      _addEdge(afterId, taskId, manual: true, origin: 'user');
    }
    _placeTask(
      task,
      after: const [],
      before: const [],
      reason: task.reason,
      origin: 'user',
      manual: true,
    );
    if (depth != null) task.manualDepth = depth;
    if (order != null) task.manualOrder = order;
    _changed();
  }

  /// ドラッグでの並び替え（位置だけの手直し）。
  void dragMove(String taskId, {required int depth, required double order}) {
    final task = _data.taskById(taskId);
    if (task == null) return;
    task.manual = true;
    task.manualDepth = depth;
    task.manualOrder = order;
    _changed();
  }

  void _placeTask(
    TaskNode task, {
    String? goalId,
    required List<String> after,
    required List<String> before,
    required String? reason,
    required String origin,
    required bool manual,
    bool aiUnavailable = false,
  }) {
    if (task.status == TaskStatus.unplaced) {
      task.status = TaskStatus.placed;
    }
    if (goalId != null) task.goalId = goalId;
    if (reason != null) task.reason = reason;
    // 配置の由来はタスク側にも写す（入線のない配置でも生成元を出せるように）。
    task.placementSource = origin;
    // 生成時点の「AIが使えない端末だったか」も写す（軽-1: ラベルの
    // 注記は、その配置が作られた時点の事実だけで出す）。
    task.placementAiUnavailable = aiUnavailable;
    if (manual) task.manual = true;
    for (final a in after) {
      _addEdge(a, task.id, manual: manual, origin: origin);
    }
    for (final b in before) {
      _addEdge(task.id, b, manual: manual, origin: origin);
    }
    _refreshGoalAchievement(task.goalId);
  }

  /// 線を足す。重複・循環・自己線は作らない。追加できたら true。
  bool _addEdge(String from, String to, {required bool manual, required String origin}) {
    if (from == to) return false;
    if (_data.edges.any((e) => e.from == from && e.to == to)) return false;
    if (!isGoalRef(from) && _data.taskById(from) == null) return false;
    if (_data.taskById(to) == null) return false;
    if (_createsCycle(from, to)) return false;
    _data.edges.add(GraphEdge(
      id: _newId('e'),
      from: from,
      to: to,
      manual: manual,
      origin: origin,
    ));
    return true;
  }

  bool _createsCycle(String from, String to) {
    final adj = <String, List<String>>{};
    for (final e in _data.edges) {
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

  /// つなぎ直し: 付け替え対象の線「1本だけ」を外し、to へ手直しの線を引く。
  /// [replaceToId] が指定されればその線を外す。指定が無く、from の
  /// 手直しでない出線がちょうど1本ならそれを外す。それ以外（0本、または
  /// 複数本あって対象が決められない時）は既存の線を外さずに足すだけにする
  /// （分岐の他の線まで消さない）。
  void relink(String fromId, String toId, {String? replaceToId}) {
    if (fromId == toId) return;
    String? victim = replaceToId;
    if (victim == null) {
      final out = _data.edges
          .where((e) => e.from == fromId && !e.manual)
          .toList();
      if (out.length == 1) victim = out.single.to;
    }
    if (victim != null) {
      _data.edges
          .removeWhere((e) => e.from == fromId && e.to == victim);
    }
    if (_addEdge(fromId, toId, manual: true, origin: 'user')) {
      final from = _data.taskById(fromId);
      if (from != null) from.manual = true;
      _changed();
    } else if (victim != null) {
      // 線は引けなかったが付け替え元の線は外した、という変更は残す。
      _changed();
    }
  }

  // --- つながりの見直し（v0.7.0〜） -------------------------------------------

  /// from→to の線を今足せるか（見直し画面の候補の絞り込みに使う）。
  /// 自己線・行き先なし・重複・循環は足せない。[ignoreEdgeId] は
  /// 「その線は付け替え中なので無いものとして数える」ための指定。
  bool canConnect(String from, String to, {String? ignoreEdgeId}) {
    if (from == to) return false;
    final fromOk = isGoalRef(from)
        ? _data.goalById(goalIdOfRef(from)) != null
        : _data.taskById(from) != null;
    if (!fromOk || _data.taskById(to) == null) return false;
    if (_data.edges
        .any((e) => e.id != ignoreEdgeId && e.from == from && e.to == to)) {
      return false;
    }
    return !edgeCreatesCycle(_data, from, to, ignoreEdgeId: ignoreEdgeId);
  }

  /// 線を1本外す。外した線を返す（「戻す」用）。タスク自体は配置済みの
  /// まま残る（線が無くなれば見直し画面の「まだつながっていない」に
  /// 静かに移るだけ。責める表示はしない）。
  GraphEdge? removeEdgeById(String edgeId) {
    final idx = _data.edges.indexWhere((e) => e.id == edgeId);
    if (idx < 0) return null;
    final removed = _data.edges.removeAt(idx);
    _refreshGoalAchievement(_data.taskById(removed.to)?.goalId);
    _changed();
    return removed;
  }

  /// removeEdgeById の取り消し。両端が今もあり、足しても問題ない時だけ戻す。
  void restoreEdge(GraphEdge edge) {
    if (_data.edges.any((e) => e.id == edge.id)) return;
    if (!canConnect(edge.from, edge.to)) return;
    _data.edges.add(edge);
    _refreshGoalAchievement(_data.taskById(edge.to)?.goalId);
    _changed();
  }

  /// つなぎ先を変える: 線の前（from）か後（to）を付け替える。
  /// 付け替え前の (from, to) を返す（「戻す」用）。付け替えられない時は null。
  /// 付け替えた線は手直しフラグが立ち、AIが以後上書きしない。
  ({String from, String to, bool manual})? reconnectEdge(
    String edgeId, {
    String? newFrom,
    String? newTo,
  }) {
    final edge = _data.edges.where((e) => e.id == edgeId).firstOrNull;
    if (edge == null) return null;
    final from = newFrom ?? edge.from;
    final to = newTo ?? edge.to;
    if (from == edge.from && to == edge.to) return null;
    if (!canConnect(from, to, ignoreEdgeId: edgeId)) return null;
    final old = (from: edge.from, to: edge.to, manual: edge.manual);
    edge.from = from;
    edge.to = to;
    edge.manual = true;
    _refreshGoalAchievement(_data.taskById(to)?.goalId);
    _changed();
    return old;
  }

  /// reconnectEdge の取り消し（付け替え前の前後をそのまま戻す）。
  void restoreEdgeEndpoints(String edgeId, String from, String to, {bool manual = false}) {
    final edge = _data.edges.where((e) => e.id == edgeId).firstOrNull;
    if (edge == null) return;
    if (!canConnect(from,to,ignoreEdgeId:edgeId)) return;
    edge.from = from;
    edge.to = to;
    edge.manual = manual;
    _changed();
  }

  /// まだつながっていないタスクを、前のタスクの後ろにつなぐ。
  /// 引いた線を返す（「戻す」用）。引けない時は null。
  GraphEdge? connectTaskAfter(String taskId, String fromTaskId) {
    if (!canConnect(fromTaskId, taskId)) return null;
    final before = _data.edges.length;
    if (!_addEdge(fromTaskId, taskId, manual: true, origin: 'user')) {
      return null;
    }
    final fromTask = _data.taskById(fromTaskId);
    if (fromTask != null) fromTask.manual = true;
    _changed();
    return _data.edges.length > before ? _data.edges.last : null;
  }

  /// ゴールへの所属だけを付ける（暗黙の線が生える）。付け替え前の
  /// ゴール id を返す（「戻す」用）。付けられない時は null で、
  /// その場合は何も変えない。
  String? attachGoalLink(String taskId, String goalId) {
    final task = _data.taskById(taskId);
    final goal = _data.goalById(goalId);
    if (task == null || goal == null) return null;
    if (goal.status != GoalStatus.adopted &&
        goal.status != GoalStatus.achieved) {
      return null;
    }
    final prev = task.goalId;
    if (prev == goalId) return prev;
    task.goalId = goalId;
    _refreshGoalAchievement(goalId);
    _refreshGoalAchievement(prev);
    _changed();
    return prev;
  }

  /// ゴールへの所属を外す（暗黙の線を外す）。外す前のゴール id を返す。
  String? detachGoalLink(String taskId) {
    final task = _data.taskById(taskId);
    if (task == null || task.goalId == null) return null;
    final prev = task.goalId;
    task.goalId = null;
    _refreshGoalAchievement(prev);
    _changed();
    return prev;
  }

  /// attachGoalLink / detachGoalLink の取り消し。
  void restoreGoalLink(String taskId, String? goalId) {
    final task = _data.taskById(taskId);
    if (task == null) return;
    final prev = task.goalId;
    task.goalId = goalId;
    _refreshGoalAchievement(goalId);
    _refreshGoalAchievement(prev);
    _changed();
  }

  // --- タスクの操作 -----------------------------------------------------------

  void toggleDone(TaskNode task) {
    if (task.status == TaskStatus.done) {
      task.status = TaskStatus.placed;
      task.doneDate = null;
    } else {
      task.status = TaskStatus.done;
      task.doneDate = today();
    }
    _refreshGoalAchievement(task.goalId);
    _changed();
  }

  void updateText(TaskNode task, String text) {
    cancelGeneration();
    if (dateWord(text) != dateWord(task.text)) {
      task.dateHint = parseDateWord(text, _clock());
    }
    if (text!=task.text) {
      _foldPendingFor(task.id,ProposalStatus.rejected);
      _cleanGoals(edited:task.id);
      task.proposalRejectedAt=null;
    }
    task.text = text;
    _changed();
  }

  /// 消す（戻す用に消した分の束を返す）。
  ({TaskNode task, List<GraphEdge> edges, List<Proposal> proposals})? deleteTask(
      TaskNode task) {
    final idx = _data.tasks.indexWhere((e) => e.id == task.id);
    if (idx < 0) return null;
    cancelGeneration();
    final removedTask = _data.tasks.removeAt(idx);
    final removedEdges =
        _data.edges.where((e) => e.from == task.id || e.to == task.id).toList();
    _data.edges.removeWhere((e) => e.from == task.id || e.to == task.id);
    final removedProposals =
        _data.proposals.where((p) => p.taskId == task.id).toList();
    _data.proposals.removeWhere((p) => p.taskId == task.id);
    _refreshGoalAchievement(removedTask.goalId);
    _changed();
    return (task: removedTask, edges: removedEdges, proposals: removedProposals);
  }

  void restoreTask(
      ({TaskNode task, List<GraphEdge> edges, List<Proposal> proposals}) bundle) {
    if (_data.tasks.any((e) => e.id == bundle.task.id)) return;
    _data.tasks.add(bundle.task);
    _data.tasks.sort((a, b) => a.createdAt.compareTo(b.createdAt));
    _data.edges.addAll(bundle.edges);
    _data.proposals.addAll(bundle.proposals);
    _refreshGoalAchievement(bundle.task.goalId);
    _changed();
  }

  // --- ゴール -----------------------------------------------------------------

  void acceptGoalProposal({String? name}) {
    final gp = _data.goalProposal;
    if (gp == null) return;
    final goal = Goal(
      id: _newId('g'),
      name: name?.trim().isNotEmpty == true ? name!.trim() : gp.name,
      status: GoalStatus.adopted,
      createdAt: _clock(),
      taskIds: gp.taskIds,
    );
    _data.goals.add(goal);
    for (final id in gp.taskIds) {
      final t = _data.taskById(id);
      if (t != null && !t.memo && t.goalId == null) t.goalId = goal.id;
    }
    _data.goalProposal = null;
    _refreshGoalAchievement(goal.id);
    _changed();
  }

  void rejectGoalProposal() {
    final gp = _data.goalProposal;
    if (gp == null) return;
    _data.goals.add(Goal(
      id: _newId('g'),
      name: gp.name,
      status: GoalStatus.rejected,
      createdAt: _clock(),
      taskIds: gp.taskIds,
    ));
    _data.goalProposal = null;
    _changed();
  }

  void laterGoalProposal() {
    final current = _data.goalProposal;
    if (current == null) return;
    _data.laterGoals.add(current);
    _data.goalProposal = null;
    _changed();
  }

  void revisitGoal(GoalProposal saved) {
    if (!_data.laterGoals.remove(saved)) return;
    if (_data.goalProposal case final active?) _data.laterGoals.add(active);
    _data.goalProposal = saved;
    _changed();
  }

  void renameGoal(String goalId, String name) {
    final g = _data.goalById(goalId);
    if (g == null || name.trim().isEmpty) return;
    g.name = name.trim();
    _changed();
  }

  /// ゴールへの引き込み候補: 未配置で、ゴール名のキーワードを含むもの。
  List<TaskNode> candidatesForGoal(Goal goal) {
    return _data.tasks
        .where(
          (t) =>
              t.status == TaskStatus.unplaced &&
              !t.memo &&
              t.goalId != goal.id &&
              (t.proposalRejectedAt == null ||
                  !isSameDay(t.proposalRejectedAt!, today())) &&
              matchesGoal(goal.name, t.text),
        )
        .toList();
  }

  /// 目的への所属だけを決める。作業の前後は決めない。
  void attachToGoal(String taskId, String goalId) {
    final task = _data.taskById(taskId);
    if (task == null) return;
    // 引き込みで配置済みになるので、古い未確認提案は全部畳む
    // （後から採用されて二重配置になるのを防ぐ）。
    _foldPendingFor(taskId, ProposalStatus.accepted);
    task.goalId = goalId;
    _placeTask(
      task,
      goalId: goalId,
      after: const [],
      before: const [],
      reason: '「${_data.goalById(goalId)?.name ?? ''}」に入れたよ',
      origin: 'user',
      manual: false,
    );
    _changed();
  }

  // --- ダミーデータ（見た目確認用） -------------------------------------------

  /// ダミーデータが1件でも入っているか。
  bool get hasDummyData =>
      _data.tasks.any((t) => t.isDummy) || _data.goals.any((g) => g.isDummy);

  /// 見本データを入れる。既に入っていれば、まず消してから入れ直す
  /// （二重に入らない）。本物のデータには触らない。
  void insertDummyData() {
    if (hasDummyData) _removeDummyData();
    final dummy = buildDummyData(_clock());
    _data.tasks.addAll(dummy.tasks);
    _data.edges.addAll(dummy.edges);
    _data.goals.addAll(dummy.goals);
    _changed();
  }

  /// 見本データだけを消す。ダミーのタスク／ゴールと、それに付く線・提案が
  /// 対象で、本物のデータは消えない。
  void removeDummyData() {
    if (!hasDummyData) return;
    _removeDummyData();
    _changed();
  }

  void _removeDummyData() {
    final dummyTaskIds =
        _data.tasks.where((t) => t.isDummy).map((t) => t.id).toSet();
    final dummyGoalIds =
        _data.goals.where((g) => g.isDummy).map((g) => g.id).toSet();
    final dummyRefs = {
      ...dummyTaskIds,
      for (final id in dummyGoalIds) goalRef(id),
    };
    _data.tasks.removeWhere((t) => t.isDummy);
    _data.goals.removeWhere((g) => g.isDummy);
    _data.edges
        .removeWhere((e) => dummyRefs.contains(e.from) || dummyRefs.contains(e.to));
    _data.proposals.removeWhere((p) => dummyTaskIds.contains(p.taskId));
    _data.laterGoals.removeWhere((p)=>p.taskIds.any(dummyTaskIds.contains));
    final gp = _data.goalProposal;
    if (gp != null && gp.taskIds.any(dummyTaskIds.contains)) {
      _data.goalProposal = null;
    }
    // 本物のタスクがダミーのゴールを指していたら、指す先だけ外す。
    for (final t in _data.tasks) {
      if (t.goalId != null && dummyGoalIds.contains(t.goalId)) {
        t.goalId = null;
      }
    }
  }

  /// ゴールの達成を双方向に再判定する（全員完了→達成、崩れたら採用中に戻す）。
  void _refreshGoalAchievement(String? goalId) {
    if (goalId == null) return;
    final g = _data.goalById(goalId);
    if (g == null ||
        (g.status != GoalStatus.adopted && g.status != GoalStatus.achieved)) {
      return;
    }
    final members = _data.members(goalId);
    final allDone = members.isNotEmpty &&
        members.every((t) => t.status == TaskStatus.done);
    if (allDone) {
      g.status = GoalStatus.achieved;
    } else if (g.status == GoalStatus.achieved) {
      g.status = GoalStatus.adopted;
    }
  }

  // --- ワークフローから外す（B-6） ---------------------------------------------

  /// 配置済みタスクをワークフローから外した記録（「戻す」用）。
  /// 付いていた線と、外す前の状態をそのまま持つ。
  ({String taskId, TaskStatus status, String? goalId, bool manual,
    int? manualDepth, double? manualOrder, String? reason,
    String? placementSource, bool placementAiUnavailable,
    DateTime? doneDate, List<GraphEdge> edges})? removeFromWorkflow(
      String taskId) {
    final task = _data.taskById(taskId);
    if (task == null || task.status == TaskStatus.unplaced) return null;
    final bundle = (
      taskId: taskId,
      status: task.status,
      goalId: task.goalId,
      manual: task.manual,
      manualDepth: task.manualDepth,
      manualOrder: task.manualOrder,
      reason: task.reason,
      placementSource: task.placementSource,
      placementAiUnavailable: task.placementAiUnavailable,
      doneDate: task.doneDate,
      edges: _data.edges
          .where((e) => e.from == taskId || e.to == taskId)
          .toList(),
    );
    // 外す: 状態は未配置へ、線は全部外し、手直しとゴール所属もクリアする。
    // 橋渡しノードを外しても前後は自動ではつながない。
    _data.edges.removeWhere((e) => e.from == taskId || e.to == taskId);
    task.status = TaskStatus.unplaced;
    task.goalId = null;
    task.manual = false;
    task.manualDepth = null;
    task.manualOrder = null;
    task.reason = null;
    task.placementSource = null;
    task.placementAiUnavailable = false;
    task.doneDate = null;
    _refreshGoalAchievement(bundle.goalId);
    _changed();
    return bundle;
  }

  /// removeFromWorkflow の取り消し（外す前の状態と線をそのまま戻す）。
  void restoreToWorkflow(
      ({String taskId, TaskStatus status, String? goalId, bool manual,
        int? manualDepth, double? manualOrder, String? reason,
        String? placementSource, bool placementAiUnavailable,
        DateTime? doneDate, List<GraphEdge> edges}) bundle) {
    final task = _data.taskById(bundle.taskId);
    if (task == null) return;
    task.status = bundle.status;
    task.goalId = bundle.goalId;
    task.manual = bundle.manual;
    task.manualDepth = bundle.manualDepth;
    task.manualOrder = bundle.manualOrder;
    task.reason = bundle.reason;
    task.placementSource = bundle.placementSource;
    task.placementAiUnavailable = bundle.placementAiUnavailable;
    task.doneDate = bundle.doneDate;
    // 外していた間に同じタスクへ付いた未確認提案は全部畳む（配置済みの
    // タスクにゴースト提案が残らないように。N4）。
    _foldPendingFor(bundle.taskId, ProposalStatus.accepted);
    for (final e in bundle.edges) {
      if (_data.edges.any((x) => x.id == e.id)) continue;
      // 両端が今も存在する線だけを戻す（相手が消えていたら、
      // 行き先のない線をデータに残さない。N4）。
      final fromOk = isGoalRef(e.from)
          ? _data.goalById(goalIdOfRef(e.from)) != null
          : _data.taskById(e.from) != null;
      final toOk = _data.taskById(e.to) != null;
      if (fromOk && toOk) _data.edges.add(e);
    }
    _refreshGoalAchievement(bundle.goalId);
    _changed();
  }

  // --- ゴールをしまう（M10） ---------------------------------------------------

  /// ゴールを削除する。所属タスクは図に残したままゴール未所属にする。
  void deleteGoal(String goalId) {
    final idx = _data.goals.indexWhere((g) => g.id == goalId);
    if (idx < 0) return;
    _data.goals.removeAt(idx);
    for (final t in _data.tasks) {
      if (t.goalId == goalId) t.goalId = null;
    }
    _data.edges.removeWhere((e) => e.from == goalRef(goalId));
    _data.proposals
        .removeWhere((p) => p.goalId == goalId && p.status == ProposalStatus.pending);
    _changed();
  }
}

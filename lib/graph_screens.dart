import 'dart:math' as math;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';

import 'ai_diagnostics.dart';
import 'engine.dart';
import 'graph_models.dart';
import 'graph_store.dart';
import 'layout.dart';
import 'models.dart';
import 'on_device_backend.dart';
import 'theme.dart';
import 'trees.dart';

export 'theme.dart'
    show kBg, kInk, kMuted, kAccent, kCardBg, kDoneFill, kWaitFill, kGhostFill;

// ---------------------------------------------------------------------------
// ---------------------------------------------------------------------------
part 'journey_panels.dart';

// 共通: 図のキャンバス（画面②と画面③のゴール詳細で共用）
// v0.7.0〜: ツリーごとに縦のセクションへ分け、各ツリーは
// 「上から下」のツリーレイアウトで描く。横スクロールはしない
// （深さは字下げで表し、ラベルは右側で折り返す）。
// ---------------------------------------------------------------------------

class GraphCanvas extends StatelessWidget {
  const GraphCanvas({
    super.key,
    required this.store,
    this.reveal,
    this.embedded = false,
    required this.scopeTaskIds,
    required this.ghostTaskIds,
    required this.onTapTask,
    required this.onTapGhost,
    this.relinkFromId,
    this.onRelinkTarget,
    this.fixTaskId,
  });

  final GraphStore store;

  final Animation<double>? reveal;
  final bool embedded;

  /// 実体で描くタスク。
  final Set<String> scopeTaskIds;

  /// AI提案の仮の姿で重ねるタスク（未配置）。
  final Set<String> ghostTaskIds;

  final void Function(TaskNode task) onTapTask;
  final void Function(TaskNode task, Proposal proposal) onTapGhost;

  /// つなぎ直しモード中の起点ノード。
  final String? relinkFromId;
  final void Function(TaskNode target)? onRelinkTarget;

  /// 「直す」でドラッグ待ちになっているタスク。
  final String? fixTaskId;

  @override
  Widget build(BuildContext context) {
    final data = store.data;
    final displayIds = {...scopeTaskIds, ...ghostTaskIds};

    // 提案の線（仮）も含めてツリーに分ける。
    final extraEdges = <(String, String)>[];
    final ghostEdgeKeys = <String>{};
    for (final p in store.pendingProposals) {
      if (!ghostTaskIds.contains(p.taskId)) continue;
      for (final a in p.after) {
        extraEdges.add((a, p.taskId));
        ghostEdgeKeys.add('$a>${p.taskId}');
      }
      for (final b in p.before) {
        extraEdges.add((p.taskId, b));
        ghostEdgeKeys.add('${p.taskId}>$b');
      }
      if (p.goalId != null) {
        extraEdges.add((goalRef(p.goalId!), p.taskId));
        ghostEdgeKeys.add('${goalRef(p.goalId!)}>${p.taskId}');
      }
    }
    final trees = partitionTrees(data, displayIds, extraEdges: extraEdges);
    final next = nextTaskIds(data, scopeTaskIds, today: store.today());

    // 縦スクロールだけ（ツリーが縦に積み上がる）。
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < trees.length; i++) ...[
          if (i > 0)
            const Divider(
              height: 1,
              thickness: 1,
              color: Color(0xFFE5DFD2),
              indent: 20,
              endIndent: 20,
            ),
          _TreeSection(
            key: ValueKey('tree-${trees[i].key}'),
            store: store,
            reveal: reveal,
            tree: trees[i],
            ghostTaskIds: ghostTaskIds,
            ghostEdgeKeys: ghostEdgeKeys,
            nextTaskIds: next,
            onTapTask: onTapTask,
            onTapGhost: onTapGhost,
            relinkFromId: relinkFromId,
            onRelinkTarget: onRelinkTarget,
            fixTaskId: fixTaskId,
          ),
        ],
        const SizedBox(height: 12),
      ],
    );
    return embedded ? content : SingleChildScrollView(child: content);
  }
}

/// 1ツリー分のセクション。ゴールの印（または見出し）を先頭に、
/// ノードが上から下へ伸びる。線は「親の下端→子の左」という
/// 肘型のつなぎで描く。
class _TreeSection extends StatefulWidget {
  const _TreeSection({
    super.key,
    required this.store,
    required this.tree,
    required this.ghostTaskIds,
    required this.ghostEdgeKeys,
    required this.reveal,
    required this.nextTaskIds,
    required this.onTapTask,
    required this.onTapGhost,
    this.relinkFromId,
    this.onRelinkTarget,
    this.fixTaskId,
  });

  final GraphStore store;
  final WorkflowTree tree;
  final Set<String> ghostTaskIds;
  final Set<String> ghostEdgeKeys;
  final Animation<double>? reveal;
  final Set<String> nextTaskIds;
  final void Function(TaskNode task) onTapTask;
  final void Function(TaskNode task, Proposal proposal) onTapGhost;
  final String? relinkFromId;
  final void Function(TaskNode target)? onRelinkTarget;
  final String? fixTaskId;

  @override
  State<_TreeSection> createState() => _TreeSectionState();
}

class _TreeSectionState extends State<_TreeSection> {
  final Map<String, Offset> _dragOffsets = {};
  String? _draggingId;

  /// ノード中心（ドラッグ分を含まない）。ドロップ先の判定に使う。
  Map<String, Offset> _lastCenters = {};
  Map<String, TreeNodePos> _lastPositions = {};

  @override
  Widget build(BuildContext context) {
    final data = widget.store.data;
    final tree = widget.tree;
    // 文字を大きくしたとき、玉が上下に重ならないよう行を広げる。
    final textScale = MediaQuery.textScalerOf(context).scale(1);
    final rowHeight = 68.0 * textScale.clamp(1.0, 2.2);
    // 深いツリーが画面幅にあふれないよう、字下げを画面幅に合わせて縮める。
    final fitted = computeTreeLayout(
      data: data,
      tree: tree,
      rowHeight: rowHeight,
    );
    final indent = fitTreeIndent(
      screenWidth: MediaQuery.sizeOf(context).width,
      maxDepth: fitted.maxDepth,
    );
    final layout = indent < 30
        ? computeTreeLayout(
            data: data,
            tree: tree,
            indent: indent,
            rowHeight: rowHeight,
          )
        : fitted;
    _lastPositions = layout.positions;
    _lastCenters = {
      for (final e in layout.positions.entries)
        e.key: Offset(e.value.x, e.value.y),
    };
    Offset centerOf(String id) {
      final base = _lastCenters[id];
      if (base == null) return Offset.zero;
      final drag = _draggingId == id ? _dragOffsets[id] : null;
      return base + (drag ?? Offset.zero);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // ゴールの玉が見出しを兼ねる。線のない言葉は玉だけにする。

        SizedBox(
          height: layout.height,
          child: Stack(
            children: [
              Positioned.fill(
                child: CustomPaint(
                  painter: _TreeEdgePainter(
                    references: {for(final e in tree.edges)
                      if(!isGoalRef(e.from) && !data.requiresCompletion(e)) '${e.from}>${e.to}'},
                    rowHeight: rowHeight,
                    reveal: widget.reveal,
                    tree: tree,
                    ghostTaskIds: widget.ghostTaskIds,
                    ghostEdgeKeys: widget.ghostEdgeKeys,
                    centerOf: centerOf,
                  ),
                ),
              ),
              for (final entry in layout.positions.entries)
                _buildNodeRow(
              context,
              entry.key,
              entry.value,
              data,
              centerOf,
              rowHeight,
            ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildNodeRow(
    BuildContext context,
    String key,
    TreeNodePos pos,
    GraphData data,
    Offset Function(String) centerOf,
    double rowHeight,
  ) {
    final center = centerOf(key);
    if (isGoalRef(key)) {
      final goal = data.goalById(goalIdOfRef(key));
      if (goal == null) return const SizedBox.shrink();
      // 道の始まり。糸色では塗らない（糸色は次の玉だけ）。次の玉より大きくしない。
      return Positioned(
        left: 0,
        right: 0,
        top: center.dy - rowHeight / 2,
        height: rowHeight,
        child: Semantics(
          button: true,
          label: '道の始まり、${goal.name}',
          child: InkWell(
            onTap: () {
              Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => GoalDetailScreen(
                    store: widget.store,
                    goalId: goal.id,
                  ),
                ),
              );
            },
            child: Row(
              children: [
                SizedBox(width: center.dx - 20),
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: kWaitFill,
                    border: Border.all(color: kMuted, width: 1.5),
                  ),
                  child: const Icon(Icons.flag_outlined, size: 20, color: kAccent),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    goal.name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                      color: kInk,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
              ],
            ),
          ),
        ),
      );
    }

    final task = data.taskById(key);
    if (task == null) return const SizedBox.shrink();
    final isGhost = widget.ghostTaskIds.contains(key);
    final isNext = widget.nextTaskIds.contains(key);
    final isDone = task.status == TaskStatus.done;
    final isFixTarget = widget.fixTaskId == key;
    final isRelinkSource = widget.relinkFromId == key;

    final double size = isNext ? 46 : 40;
    final Color fill = isGhost
        ? kGhostFill
        : isDone
            ? kDoneFill
            : isNext
                ? kAccent
                : kWaitFill;
    final Color borderColor = isFixTarget || isRelinkSource
        ? kAccent
        : isGhost
            ? kMuted
            : isNext
                ? kAccent
                : kMuted.withValues(alpha: 0.6);

    // 高さは固定しない（大きい文字でも切れないよう、最低68pxだけ確保する）。
    return Positioned(
      left: 0,
      right: 0,
      top: center.dy - rowHeight / 2,
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: rowHeight - 8),
        child: Semantics(
          button: true,
          selected: isNext,
          label: _nodeSemanticsLabel(task,
              isGhost: isGhost, isDone: isDone, isNext: isNext),
          customSemanticsActions: {
            const CustomSemanticsAction(label: '置き直す'): () =>
                widget.onTapTask(task),
          },
          child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          if (widget.relinkFromId != null &&
              widget.relinkFromId != key &&
              widget.onRelinkTarget != null) {
            widget.onRelinkTarget!(task);
            return;
          }
          if (isGhost) {
            final p = widget.store.pendingProposalFor(key);
            if (p != null) widget.onTapGhost(task, p);
          } else {
            widget.onTapTask(task);
          }
        },
        // 手直しのドラッグは長押し開始にする（通常のドラッグ＝スクロールと
        // ジェスチャが競合しないように分離する）。
        onLongPressStart: (_) => setState(() {
          _draggingId = key;
          _dragOffsets[key] = Offset.zero;
        }),
        onLongPressMoveUpdate: (details) {
          setState(() {
            _dragOffsets[key] = details.offsetFromOrigin;
          });
        },
        onLongPressEnd: (_) {
          final drop = centerOf(key);
          setState(() {
            _draggingId = null;
            _dragOffsets.remove(key);
          });
          _handleDrop(task, drop);
        },
        child: Row(
          children: [
            SizedBox(width: center.dx - size / 2),
            CustomPaint(
              painter: isGhost
                  ? _DashedCirclePainter(
                      fill: fill, border: borderColor, size: size)
                  : null,
              child: Container(
                width: size,
                height: size,
                decoration: isGhost
                    ? null
                    : BoxDecoration(
                        shape: BoxShape.circle,
                        color: fill,
                        border: Border.all(
                          color: borderColor,
                          width: isFixTarget || isRelinkSource ? 3 : 1.5,
                        ),
                      ),
                child: isDone
                    ? const Icon(Icons.check_rounded, color: kAccent)
                    : isNext ? const Icon(Icons.play_arrow_rounded, color: Colors.white)
                    : null,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                task.text,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 15,
                  color: isDone ? kMuted : kInk,
                  fontWeight: isNext ? FontWeight.w600 : FontWeight.normal,
                ),
              ),
            ),
            const SizedBox(width: 12),
          ],
        ),
      ),
          ),
        ),
    );
  }

  void _handleDrop(TaskNode task, Offset drop) {
    // 一番近いノードを探す（しきい値 90px）。その後ろにつなぐ。
    String? nearest;
    var best = 90.0;
    _lastCenters.forEach((id, c) {
      if (id == task.id) return;
      final d = (c - drop).distance;
      if (d < best) {
        best = d;
        nearest = id;
      }
    });
    if (nearest != null && !isGoalRef(nearest!)) {
      widget.store.manualPlace(task.id, afterId: nearest);
      return;
    }
    // 空き場所に置いた: 一番近い行のノードの深さ・行を借りて記録する。
    TreeNodePos? closest;
    var bestDy = double.infinity;
    _lastPositions.forEach((id, p) {
      if (id == task.id || isGoalRef(id)) return;
      final dy = (p.y - drop.dy).abs();
      if (dy < bestDy) {
        bestDy = dy;
        closest = p;
      }
    });
    final c = closest;
    widget.store.manualPlace(
      task.id,
      depth: c?.depth ?? 0,
      order: (c?.row ?? 0).toDouble(),
    );
  }
}

/// ツリーの線を描く。親の下から縦に降りて、子の左へ入る肘型。
/// 子が親より字下げされていない異常な配置では直線に倒す。
class _TreeEdgePainter extends CustomPainter {
  _TreeEdgePainter({
    required this.tree,
    required this.ghostTaskIds,
    required this.ghostEdgeKeys,
    required this.rowHeight,
    required this.references,
    required this.centerOf,
    required this.reveal,
  }) : super(repaint: reveal);

  final Animation<double>? reveal;

  final WorkflowTree tree;
  final Set<String> ghostTaskIds;
  final Set<String> ghostEdgeKeys;
  final double rowHeight;
  final Set<String> references;
  final Offset Function(String) centerOf;

  @override
  void paint(Canvas canvas, Size size) {
    final solid = Paint()
      ..color = kMuted.withValues(alpha: 0.75)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.6;
    final faint = Paint()
      ..color = kMuted.withValues(alpha: 0.8)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    // 非隣接の行をつなぐ糸が途中の玉を通ると、並行作業が直列に見える。
    // 左余白の3列を使い、区間が重ならないものから再利用する。
    final laneEnds = [
      double.negativeInfinity,
      double.negativeInfinity,
      double.negativeInfinity,
    ];
    for (final (from, to) in tree.links) {
      final a = centerOf(from);
      final b = centerOf(to);
      if (a == Offset.zero || b == Offset.zero) continue;
      final dashed =
          references.contains('$from>$to') || ghostEdgeKeys.contains('$from>$to') ||
          ghostTaskIds.contains(from) ||
          ghostTaskIds.contains(to);
      final paint = dashed ? faint : solid;
      final List<Offset> path;
      if ((b.dy - a.dy).abs() > rowHeight * 1.5) {
        final top = math.min(a.dy, b.dy);
        var lane = laneEnds.indexWhere((end) => end < top);
        if (lane == -1) lane = laneEnds.indexOf(laneEnds.reduce(math.min));
        laneEnds[lane] = math.max(a.dy, b.dy);
        final x = 21.0 - 8 * lane;
        final direction = (b.dy - a.dy).sign;
        final dy = dashed ? 0.0 : direction * 12;
        path = [
          a,
          Offset(a.dx - 25, a.dy + dy),
          Offset(x + 5, a.dy + dy),
          Offset(x, a.dy + dy + direction * 5),
          Offset(x, b.dy - dy - direction * 5),
          Offset(x + 5, b.dy - dy),
          Offset(b.dx - 25, b.dy - dy),
          b,
        ];
      } else {
        path = [a, b];
      }
      if (dashed) {
        _dashedPath(canvas, path, paint);
      } else {
        final p = Path()..moveTo(path.first.dx, path.first.dy);
        for (final pt in path.skip(1)) {
          p.lineTo(pt.dx, pt.dy);
        }
        canvas.drawPath(p, paint);
      }
    }
  }

  void _dashedPath(Canvas canvas, List<Offset> points, Paint paint) {
    const dash = 5.0;
    const gap = 4.0;
    var remaining = 0.0;
    for (var i = 1; i < points.length; i++) {
      remaining += (points[i] - points[i - 1]).distance;
    }
    remaining *= reveal?.value ?? 1;
    var rest = dash;
    var drawing = true;
    for (var i = 0; i + 1 < points.length; i++) {
      var from = points[i];
      final to = points[i + 1];
      final total = (to - from).distance;
      if (total == 0) continue;
      var walked = 0.0;
      while (walked < total && remaining > 0) {
        final step = math.min(remaining, math.min(rest, total - walked));
        remaining -= step;
        final t1 = walked / total;
        final t2 = (walked + step) / total;
        if (drawing) {
          canvas.drawLine(
            Offset(from.dx + (to.dx - from.dx) * t1, from.dy + (to.dy - from.dy) * t1),
            Offset(from.dx + (to.dx - from.dx) * t2, from.dy + (to.dy - from.dy) * t2),
            paint,
          );
        }
        walked += step;
        rest -= step;
        if (rest <= 0) {
          drawing = !drawing;
          rest = drawing ? dash : gap;
        }
      }
    }
  }

  @override
  bool shouldRepaint(covariant _TreeEdgePainter old) => true;
}

class _DashedCirclePainter extends CustomPainter {
  _DashedCirclePainter({required this.fill, required this.border, required this.size});
  final Color fill;
  final Color border;
  final double size;

  @override
  void paint(Canvas canvas, Size _) {
    final center = Offset(size / 2, size / 2);
    canvas.drawCircle(center, size / 2, Paint()..color = fill);
    final paint = Paint()
      ..color = border
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.6;
    const dashAngle = 0.32;
    const gapAngle = 0.22;
    var a = 0.0;
    while (a < math.pi * 2) {
      canvas.drawArc(
        Rect.fromCircle(center: center, radius: size / 2 - 1),
        a,
        dashAngle,
        false,
        paint,
      );
      a += dashAngle + gapAngle;
    }
  }

  @override
  bool shouldRepaint(covariant _DashedCirclePainter old) =>
      old.fill != fill || old.border != border || old.size != size;
}

// ---------------------------------------------------------------------------
// 生成元ラベル（v0.3.2〜）
// ---------------------------------------------------------------------------

/// 提案の生成元を正直に・控えめに出す小さいラベル。
/// AIでないものをAI生成とは言わない（source が 'ai' の時だけAIと言う）。
class SourceLabel extends StatelessWidget {
  const SourceLabel({super.key, required this.source, this.aiUnavailable = false});

  /// 'ai' | 'rule'
  final String source;

  /// 端末AIがこの端末で使えないと分かっているか（ルール時の添え言に使う）。
  final bool aiUnavailable;

  @override
  Widget build(BuildContext context) {
    final isAi = source == 'ai';
    final text = isAi
        ? '端末AIが並べたよ'
        : aiUnavailable
            ? 'ルールで並べたよ（この端末ではAIが使えなかった）'
            : 'ルールで並べたよ';
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: kCardBg,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            isAi ? Icons.auto_awesome : Icons.rule,
            size: 13,
            color: kMuted,
          ),
          const SizedBox(width: 4),
          Text(text, style: const TextStyle(fontSize: 12, color: kMuted)),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// シート類（詳細／提案の確認）
// ---------------------------------------------------------------------------

/// 配置の出どころ（詳細シートの生成元表示用）。
/// 'ai' | 'rule' | 'user' のいずれか。由来が無ければ null。
/// タスク側に記録された由来を正とし（入線のない配置でも出る。N6）、
/// 旧データで記録が無い時だけ入線の origin から推定する。
String? placementSourceOf(GraphStore store, TaskNode task) {
  final stored = task.placementSource;
  if (stored != null) return stored;
  for (final e in store.data.edges) {
    if (e.to == task.id && !isGoalRef(e.from)) return e.origin;
  }
  return null;
}

/// ノードの読み上げ名（色だけに頼らず、状態を言葉で伝える）。
String _nodeSemanticsLabel(TaskNode task,
    {required bool isGhost, required bool isDone, required bool isNext}) {
  final state = isGhost
      ? '提案'
      : isDone
          ? '完了'
          : isNext
              ? '次にやること'
              : '未完了';
  return '${task.text}、$state';
}

/// シートの下端を、端末の手の置き場とキーボードのぶんだけ空ける。
EdgeInsets _sheetPadding(BuildContext context) {
  final mq = MediaQuery.of(context);
  return EdgeInsets.fromLTRB(
    20,
    20,
    20,
    28 + mq.padding.bottom + mq.viewInsets.bottom,
  );
}

/// ノードの詳細シート。本文／所属ゴール／理由／生成元／完了／置き直す／
/// 編集／ワークフローから外す／消す。
/// 未配置のタスクには完了ボタンと「外す」を出さない。
Future<String?> showTaskSheet(
  BuildContext context,
  GraphStore store,
  TaskNode task, {
  bool allowRelink = true,
}) {
  final isUnplaced = task.status == TaskStatus.unplaced;
  final goal = task.goalId == null ? null : store.data.goalById(task.goalId!);
  final source = isUnplaced ? null : placementSourceOf(store, task);
  return showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    builder: (sheetContext) => SingleChildScrollView(
      child: Padding(
        padding: _sheetPadding(sheetContext),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(task.text, style: const TextStyle(fontSize: 20, color: kInk)),
            if (goal != null) ...[
              const SizedBox(height: 6),
              Text(goal.name, style: const TextStyle(fontSize: 14, color: kMuted)),
            ],
            for (final edge in store.data.edges)
              if (edge.to == task.id && !isGoalRef(edge.from))
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(_relationship(store.data, edge)),
                ),
            if (task.reason != null) ...[
              const SizedBox(height: 6),
              Text(task.reason!, style: const TextStyle(fontSize: 14, color: kMuted)),
            ],
            if (source != null) ...[
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerLeft,
                child: source == 'user'
                    ? const _PlacedByLabel(text: '自分で置いたよ', icon: Icons.pan_tool_outlined)
                    : SourceLabel(
                        source: source,
                        // 注記は「この配置が作られた時点」の記録で出す
                        // （軽-1。セッションの現在値で過去分まで塗り替えない）。
                        aiUnavailable: task.placementAiUnavailable,
                      ),
              ),
            ],
            const SizedBox(height: 16),
            if (!isUnplaced)
              FilledButton(
                onPressed: () {
                  store.toggleDone(task);
                  Navigator.of(sheetContext).pop();
                },
                child: Text(task.status == TaskStatus.done ? '戻す' : '終わった'),
              ),
            if (isUnplaced)
              _quietSheetButton(task.memo ? '整理する言葉に戻す' : 'メモとして残す', () {
                store.setMemo(task, !task.memo);
                Navigator.of(sheetContext).pop();
              }),
            if (!isUnplaced && allowRelink)
              _quietSheetButton('置き直す', () => Navigator.of(sheetContext).pop('relink')),
            _quietSheetButton('編集', () async {
              final nav = Navigator.of(sheetContext);
              final text = await showEditTextDialog(context, task.text);
              if (text != null && text.trim().isNotEmpty) {
                store.updateText(task, text.trim());
              }
              nav.pop();
            }),
            const SizedBox(height: 20),
            if (!isUnplaced)
              _quietSheetButton('道から外す', () {
                Navigator.of(sheetContext).pop();
                removeFromWorkflowWithUndo(context, store, task);
              }),
            _quietSheetButton('消す', () {
              Navigator.of(sheetContext).pop();
              deleteTaskWithUndo(context, store, task);
            }),
          ],
        ),
      ),
    ),
  );
}

/// シートの中の、主操作ではないボタン。高さは指で押せる大きさ。
Widget _quietSheetButton(String label, VoidCallback onPressed) {
  return TextButton(
    style: TextButton.styleFrom(minimumSize: const Size(64, 48)),
    onPressed: onPressed,
    child: Text(label),
  );
}

/// 「自分で置いたよ」の小さいラベル（生成元表示の user 版）。

class _PlacedByLabel extends StatelessWidget {
  const _PlacedByLabel({required this.text, required this.icon});
  final String text;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: kCardBg,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: kMuted),
          const SizedBox(width: 4),
          Text(text, style: const TextStyle(fontSize: 12, color: kMuted)),
        ],
      ),
    );
  }
}

/// ワークフローから外す＋5秒だけ「戻す」を出す。
void removeFromWorkflowWithUndo(
    BuildContext context, GraphStore store, TaskNode task) {
  final removed = store.removeFromWorkflow(task.id);
  if (removed == null) return;
  final messenger = ScaffoldMessenger.of(context);
  messenger.hideCurrentSnackBar();
  messenger.showSnackBar(
    SnackBar(
      content: const Text('道から外したよ'),
      duration: const Duration(seconds: 5),
      action: SnackBarAction(
        label: '戻す',
        onPressed: () => store.restoreToWorkflow(removed),
      ),
    ),
  );
}

/// 提案の「どこに置くか」を、つなぎ先のタスク名で言う（例:「○○の後ろに置いたよ」）。
String _placementSentence(GraphStore store, TaskNode task, Proposal proposal) {
  String nameOf(String id) => store.data.taskById(id)?.text ?? '';
  if (proposal.after.isNotEmpty) {
    final prev = nameOf(proposal.after.first);
    if (prev.isNotEmpty) return '「$prev」の後ろに置いたよ';
  }
  if (proposal.before.isNotEmpty) {
    final next = nameOf(proposal.before.first);
    if (next.isNotEmpty) return '「$next」の前に置いたよ';
  }
  final goal = store.data.goalById(proposal.goalId ?? '');
  if (goal != null) return '「${goal.name}」にまとめます';
  final date = task.dateHint;
  if (date != null) return '${date.month}月${date.day}日から、ひとつの候補にします';
  return 'ほかの言葉とはつながず、一歩の候補にします';
}

/// AI提案の確認シート（3択）。
Future<void> showProposalSheet(
  BuildContext context,
  GraphStore store,
  TaskNode task,
  Proposal proposal, {
  required VoidCallback onFix,
  VoidCallback? onShowGraph,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (context) => SingleChildScrollView(
      child: Padding(
        padding: _sheetPadding(context),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              task.text,
              style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 20),
            ),
            const Text('こう並べてみたよ', style: TextStyle(fontSize: 16, color: kMuted)),
            const SizedBox(height: 6),
            Text(
              _placementSentence(store, task, proposal),
              style: const TextStyle(fontSize: 18, color: kInk),
            ),
            if (proposal.reason.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(proposal.reason, style: const TextStyle(fontSize: 14, color: kMuted)),
            ],
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: SourceLabel(
                source: proposal.source,
                aiUnavailable: proposal.aiUnavailable,
              ),
            ),
            const SizedBox(height: 16),
            FilledButton(
              onPressed: () {
                store.acceptProposal(proposal);
                Navigator.of(context).pop();
              },
              child: const Text('その場所でいい'),
            ),
            if (onShowGraph != null)
              _quietSheetButton('道で見る', () {
                Navigator.of(context).pop();
                onShowGraph();
              }),
            _quietSheetButton('直す', () {
              Navigator.of(context).pop();
              onFix();
            }),
            _quietSheetButton('今日は置かない', () {
              store.rejectProposal(proposal);
              Navigator.of(context).pop();
            }),
          ],
        ),
      ),
    ),
  );
}

Future<String?> showEditTextDialog(BuildContext context, String initial) {
  final controller = TextEditingController(text: initial);
  return showDialog<String>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('編集'),
      content: TextField(
        controller: controller,
        autofocus: true,
        minLines: 1,
        maxLines: 4,
        style: const TextStyle(fontSize: 18, color: kInk),
        decoration: InputDecoration(
          filled: true,
          fillColor: kCardBg,
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(kScrapRadius),
            borderSide: BorderSide.none,
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('やめる')),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(controller.text),
          child: const Text('保存'),
        ),
      ],
    ),
  );
}

/// 消す＋5秒だけ「戻す」を出す（v1から継続）。
void deleteTaskWithUndo(BuildContext context, GraphStore store, TaskNode task) {
  final removed = store.deleteTask(task);
  if (removed == null) return;
  final messenger = ScaffoldMessenger.of(context);
  messenger.hideCurrentSnackBar();
  messenger.showSnackBar(
    SnackBar(
      content: const Text('消したよ'),
      duration: const Duration(seconds: 5),
      action: SnackBarAction(label: '戻す', onPressed: () => store.restoreTask(removed)),
    ),
  );
}

// ---------------------------------------------------------------------------
// 画面2 図（作業名「星座」）
// ---------------------------------------------------------------------------

class GraphScreen extends StatefulWidget {
  const GraphScreen({super.key, required this.store, this.onCapture});
  final VoidCallback? onCapture;

  final GraphStore store;

  @override
  State<GraphScreen> createState() => _GraphScreenState();
}

class _GraphScreenState extends State<GraphScreen> with SingleTickerProviderStateMixin {
  String? _choice;
  final _scroll = ScrollController();
  late final _reveal = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 380),
    value: 1,
  );
  bool _wasGenerating = false;

  @override
  void initState() {
    super.initState();
    _wasGenerating = widget.store.generating;
    widget.store.addListener(_onGeneration);
  }

  @override
  void didUpdateWidget(GraphScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.store != widget.store) {
      oldWidget.store.removeListener(_onGeneration);
      widget.store.addListener(_onGeneration);
      _wasGenerating = widget.store.generating;
      _choice = _fixTaskId = _relinkFromId = null;
    }
  }

  void _onGeneration() {
    if (_fixTaskId != null && widget.store.pendingProposalFor(_fixTaskId!) == null) {
      _fixTaskId = null;
    }
    if (_relinkFromId != null && widget.store.data.taskById(_relinkFromId!) == null) {
      _relinkFromId = null;
    }
    final busy = widget.store.generating;
    if (busy && !_wasGenerating && _scroll.hasClients) _scroll.jumpTo(0);
    if (!busy &&
        _wasGenerating &&
        widget.store.pendingProposals.isNotEmpty &&
        !MediaQuery.of(context).disableAnimations) {
      _reveal.forward(from: 0);
    }
    _wasGenerating = busy;
  }

  @override
  void dispose() {
    widget.store.removeListener(_onGeneration);
    _reveal.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _openTask(TaskNode task) async {
    final action = await showTaskSheet(context, widget.store, task);
    if (action == 'relink' && mounted) {
      setState(() => _relinkFromId = task.id);
    }
  }

  String? _relinkFromId;
  String? _fixTaskId;
  bool _earlierOpen = false;

  // 生成は「①のリストで選んで整理ボタン」からだけ起きる（自動生成は廃止）。

  static const _weekdays = ['月', '火', '水', '木', '金', '土', '日'];

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.store,
      builder: (context, _) {
        final store = widget.store;
        final data = store.data;
        final today = store.today();
        final scopeInfo = todayScope(data, today);
        // ゴーストは未配置のタスクだけ（配置済みに未確認提案が残る
        // 競合状態でも、実体ノードを破線で描かない。N4）。
        final ghostIds = <String>{
          for (final p in store.pendingProposals)
            if (data.taskById(p.taskId)?.status == TaskStatus.unplaced) p.taskId,
        };
        final hasUnplaced = data.tasks.any(
          (t) => !t.memo && t.status == TaskStatus.unplaced,
        );
        final doneToday = data.tasks
            .where(
              (t) =>
                  t.status == TaskStatus.done &&
                  t.doneDate != null &&
                  isSameDay(t.doneDate!, today),
            )
            .length;
        final choices = nextTaskIds(data, scopeInfo.scope, today: today).toList();
        final active = data.tasks.where((t) => t.status == TaskStatus.placed);
        final due = active.any(
          (t) => t.dateHint == null || !dateOnly(t.dateHint!).isAfter(today),
        );
        final resting =
            hasUnplaced &&
            data.tasks
                .where((t) => !t.memo && t.status == TaskStatus.unplaced)
                .every(
                  (t) =>
                      t.proposalRejectedAt != null &&
                      isSameDay(t.proposalRejectedAt!, today),
                );
        final editing = _relinkFromId != null || _fixTaskId != null;
        final normal = store.loaded && !editing && !store.generating && ghostIds.isEmpty;

        return SingleChildScrollView(
          controller: _scroll,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 8, 8, 0),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '${today.month}月${today.day}日（${_weekdays[today.weekday - 1]}）',
                        style: const TextStyle(fontSize: 14, color: kMuted),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.settings_outlined, color: kMuted),
                      tooltip: '設定',
                      onPressed: () => showAboutChaos(context, store),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    TextButton(
                      onPressed: () => Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => Scaffold(
                            body: SafeArea(child: GoalScreen(store: store)),
                          ),
                        ),
                      ),
                      child: const Text('歩みと道の名前'),
                    ),
                    if (data.tasks.any(
                      (t) => t.status == TaskStatus.placed || t.status == TaskStatus.done,
                    ))
                      TextButton(
                        onPressed: () => Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => ConnectionReviewScreen(store: store),
                          ),
                        ),
                        child: const Text('つながりを見直す'),
                      ),
                  ],
                ),
              ),
              if (normal && choices.isNotEmpty)
                _step(data, choices, doneToday)
              else if (normal)
                _pause(
                  due: due,
                  future: active.isNotEmpty,
                  resting: resting,
                  loose: hasUnplaced,
                  done: doneToday,
                  history: data.tasks.any((t) => t.status == TaskStatus.done),
                ),
              if (normal) ...[
                for (final edge in data.edges)
                  if (data.requiresCompletion(edge) &&
                      data.taskById(edge.to)?.status == TaskStatus.placed &&
                      data.taskById(edge.from) != null &&
                      (data.taskById(edge.from)!.status == TaskStatus.unplaced ||
                          (choices.isEmpty &&
                              data.taskById(edge.from)!.status != TaskStatus.done &&
                              data.taskById(edge.from)!.dateHint?.isAfter(today) == true)))
                    _Waiting(store, edge, widget.onCapture),
                if (data.edges.any(
                  (e) =>
                      !isGoalRef(e.from) &&
                      !data.requiresCompletion(e) &&
                      scopeInfo.scope.contains(e.to),
                ))
                  const Padding(
                    padding: EdgeInsets.fromLTRB(20, 6, 20, 8),
                    child: Text(
                      '点線は参考の順番。実線で結んだ作業は前から順に。',
                      style: TextStyle(fontSize: 14, color: kMuted),
                    ),
                  ),
              ],
              if (!store.generating && store.skipped > 0)
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text('提案のなかった${store.skipped}件は「落とす」に残しました。'),
                ),
              if (data.goalProposal != null && !editing)
                _GoalNameKnot(store: store, proposal: data.goalProposal!),
              if (store.generating) _generatingRow(store.generationPhase),
              if (!store.generating &&
                  store.pendingProposals.any((p) => p.source == 'rule' && p.aiUnavailable))
                const Padding(
                  padding: EdgeInsets.fromLTRB(20, 0, 20, 4),
                  child: Text(
                    'この端末ではAIが使えなかったよ',
                    style: TextStyle(fontSize: 13, color: kMuted),
                  ),
                ),
              if (!store.generating && ghostIds.isNotEmpty && !editing)
                _ProposalReview(
                  store,
                  ghostIds,
                  (id) => setState(() => _fixTaskId = id),
                  _reveal,
                ),
              if (_relinkFromId != null)
                _banner('次に触った玉へつなぐ', () {
                  setState(() => _relinkFromId = null);
                }),
              if (_fixTaskId != null)
                _banner('玉を長押しして、置き直してね', () {
                  setState(() => _fixTaskId = null);
                }),
              if (store.loaded && (scopeInfo.scope.isNotEmpty || ghostIds.isNotEmpty))
                GraphCanvas(
                  embedded: true,
                  reveal: MediaQuery.disableAnimationsOf(context) ? null : _reveal,
                  store: store,
                  scopeTaskIds: scopeInfo.scope,
                  ghostTaskIds: ghostIds,
                  relinkFromId: _relinkFromId,
                  fixTaskId: _fixTaskId,
                  onRelinkTarget: (target) {
                    final from = _relinkFromId;
                    setState(() => _relinkFromId = null);
                    if (from != null) _doRelink(from, target);
                  },
                  onTapTask: _openTask,
                  onTapGhost: (task, proposal) {
                    showProposalSheet(
                      context,
                      store,
                      task,
                      proposal,
                      onFix: () => setState(() => _fixTaskId = task.id),
                    );
                  },
                ),
              if (scopeInfo.faint.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('この先', style: TextStyle(color: kMuted)),
                      for (final task in active.where(
                        (t) => scopeInfo.faint.contains(t.id),
                      ))
                        TextButton.icon(
                          onPressed: () => _openTask(task),
                          icon: const Icon(Icons.event_outlined),
                          label: Text(
                            '${task.dateHint!.month}/${task.dateHint!.day}  ${task.text}',
                          ),
                        ),
                    ],
                  ),
                ),
              _earlierDone(store, today),
            ],
          ),
        );
      },
    );
  }

  Widget _step(GraphData data, List<String> choices, int done) {
    final index = math.max(0, choices.indexOf(_choice ?? ''));
    final task = data.taskById(choices[index])!;
    final children = {
      for (final edge in data.edges)
        if (edge.from == task.id && data.requiresCompletion(edge)) edge.to,
    };
    final next = data.tasks
        .where((t) => children.contains(t.id) && t.status == TaskStatus.placed)
        .firstOrNull;
    final otherParents = next == null
        ? 0
        : data.edges
              .where(
                (edge) =>
                    edge.to == next.id &&
                    edge.from != task.id &&
                    data.requiresCompletion(edge) &&
                    data.taskById(edge.from)?.status != TaskStatus.done,
              )
              .length;
    final goal = data.goalById(task.goalId ?? '');
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
      child: Material(
        color: kAccent,
        borderRadius: BorderRadius.circular(24),
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            InkWell(
              key: const ValueKey('first-step'),
              onTap: () => _openTask(task),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(18, 16, 12, 16),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            done == 0 ? 'まずは、ここから' : '今日は$done件完了。次の一歩',
                            style: const TextStyle(color: Color(0xFFBFE6D8), fontSize: 14),
                          ),
                          const SizedBox(height: 5),
                          Text(
                            task.text,
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 21,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          if (next != null || goal != null) ...[
                            const SizedBox(height: 8),
                            Text(
                              next != null
                                  ? (otherParents > 0
                                        ? 'ほか$otherParents件も終えると「${next.text}」'
                                        : 'この先に「${next.text}」')
                                  : '「${goal!.name}」へ',
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(color: Colors.white, fontSize: 14),
                            ),
                          ],
                        ],
                      ),
                    ),
                    const Icon(Icons.chevron_right, color: Colors.white),
                  ],
                ),
              ),
            ),
            if (choices.length > 1)
              TextButton.icon(
                style: TextButton.styleFrom(foregroundColor: Colors.white),
                onPressed: () =>
                    setState(() => _choice = choices[(index + 1) % choices.length]),
                icon: const Icon(Icons.swap_horiz),
                label: Text('別の一歩を見る  ${index + 1}/${choices.length}'),
              ),
          ],
        ),
      ),
    );
  }

  Widget _pause({
    required bool due,
    required bool future,
    required bool resting,
    required bool loose,
    required int done,
    required bool history,
  }) {
    final title = due
        ? '先に終える作業があります'
        : done > 0
        ? (loose && !resting ? '今日の道はここまで' : '今日はもう終わり')
        : future
        ? 'この先の予定があります'
        : resting
        ? '今日はひと休み'
        : loose
        ? '落とした言葉をつないでみよう'
        : widget.store.tasks.any((t) => t.memo) && !history
        ? 'メモは「落とす」に残しています'
        : history
        ? 'ここまでの道を振り返れます'
        : '言葉をつなぐと、ここに道ができます';
    return Padding(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: const TextStyle(fontSize: 21, fontWeight: FontWeight.w600)),
          if (done > 0) Text('今日、$done件を終えました。'),
          if (resting) const Text('保留した言葉は明日また選べます。'),
          if (widget.onCapture != null &&
              !future &&
              !resting &&
              (loose || (!history && widget.store.tasks.isEmpty)))
            TextButton.icon(
              onPressed: widget.onCapture,
              icon: const Icon(Icons.arrow_downward),
              label: Text(loose ? '落とした言葉を見る' : '最初の言葉を落とす'),
            ),
        ],
      ),
    );
  }

  /// つなぎ直しの実行（共通処理は [relinkWithChooser]）。
  Future<void> _doRelink(String fromId, TaskNode target) =>
      relinkWithChooser(context, widget.store, fromId, target);

  /// 生成中表示。軽いスピナー＋今どの段階かを一言で（過剰な演出はしない）。
  /// 準備中（モデルのダウンロード待ち）は進捗を正直に出し、「やめる」で
  /// 今回の整理を終了し、遅れて届いた結果も破棄する。
  Widget _generatingRow(GenerationPhase phase) {
    final store = widget.store;
    final progress = phase == GenerationPhase.aiPreparing ? store.downloadProgress : null;
    final percent = progress != null ? '（${(progress * 100).round()}%）' : '';
    // 由来が分かる前は AI と言わない。AI でつないでいるときだけ AI と言う。
    final text = switch (phase) {
      GenerationPhase.aiPreparing => progress != null ? '準備しているよ$percent' : 'つないでいるよ',
      GenerationPhase.aiGenerating => 'AIがつないでいるよ',
      GenerationPhase.ruleGenerating => '並べているよ',
      GenerationPhase.idle => 'つないでいるよ',
    };
    final canCancel = phase != GenerationPhase.idle;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 2, 20, 6),
      child: Row(
        children: [
          SizedBox(
            width: 14,
            height: 14,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: kMuted,
              // 進捗が分かる時は円グラフとして進み具合を見せる。
              value: progress,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(text, style: const TextStyle(fontSize: 13.5, color: kMuted)),
          ),
          if (canCancel)
            TextButton(
              onPressed: () {
                store.cancelGeneration();
                ScaffoldMessenger.of(
                  context,
                ).showSnackBar(const SnackBar(content: Text('整理をやめました。言葉は「落とす」に残っています。')));
              },
              child: const Text('やめる', style: TextStyle(fontSize: 13)),
            ),
        ],
      ),
    );
  }

  /// 今日より前に終わった言葉。道の玉には出ないので、ここから見つけて戻せる。
  Widget _earlierDone(GraphStore store, DateTime today) {
    final todayDate = DateTime(today.year, today.month, today.day);
    final earlier = [
      for (final task in store.data.tasks)
        if (task.status == TaskStatus.done &&
            task.doneDate != null &&
            DateTime(
              task.doneDate!.year,
              task.doneDate!.month,
              task.doneDate!.day,
            ).isBefore(todayDate))
          task,
    ]..sort((a, b) => b.doneDate!.compareTo(a.doneDate!));
    if (earlier.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextButton(
            onPressed: () => setState(() => _earlierOpen = !_earlierOpen),
            child: Text(_earlierOpen ? 'これまでの歩みを閉じる' : '前に終わった ${earlier.length}'),
          ),
          if (_earlierOpen)
            for (final task in earlier)
              TextButton(
                style: TextButton.styleFrom(
                  minimumSize: const Size(64, 48),
                  alignment: Alignment.centerLeft,
                ),
                onPressed: () => showTaskSheet(context, store, task),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${task.doneDate!.month}月${task.doneDate!.day}日',
                      style: const TextStyle(color: kMuted, fontSize: 13),
                    ),
                    Text(task.text, style: const TextStyle(color: kInk, fontSize: 16)),
                  ],
                ),
              ),
        ],
      ),
    );
  }

  Widget _banner(String text, VoidCallback onClose) {
    return Container(
      width: double.infinity,
      color: kCardBg,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: Row(
        children: [
          Expanded(
            child: Text(text, style: const TextStyle(fontSize: 14, color: kInk)),
          ),
          IconButton(icon: const Icon(Icons.close, size: 18), onPressed: onClose),
        ],
      ),
    );
  }
}

/// つなぎ直しの実行。from の出線（手直しでないもの）が複数ある時は、
/// 付け替える線を1本だけ選んでもらう（分岐の他の線は消さない）。
Future<void> relinkWithChooser(
  BuildContext context,
  GraphStore store,
  String fromId,
  TaskNode target,
) async {
  final out = store.data.edges.where((e) => e.from == fromId && !e.manual).toList();
  if (out.length <= 1) {
    store.relink(fromId, target.id);
    return;
  }
  final fromTask = store.data.taskById(fromId);
  final picked = await showModalBottomSheet<String>(
    context: context,
    builder: (context) => Padding(
      padding: const EdgeInsets.fromLTRB(20, 20, 20, 28),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '「${fromTask?.text ?? ''}」から出ている線が ${out.length} 本あるよ。\nどの線を「${target.text}」へ付け替える？',
            style: const TextStyle(fontSize: 15.5, color: kInk),
          ),
          const SizedBox(height: 12),
          for (final e in out)
            ListTile(
              title: Text(
                '→ ${store.data.taskById(e.to)?.text ?? ''}',
                style: const TextStyle(fontSize: 16, color: kInk),
              ),
              onTap: () => Navigator.of(context).pop(e.to),
            ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('やめる'),
          ),
        ],
      ),
    ),
  );
  if (picked != null) {
    store.relink(fromId, target.id, replaceToId: picked);
  }
}

/// 設定画面の「端末AIの準備」3点セット（v0.6.0〜、ガイド Step 7）。
/// 状態確認（diagnose）／モデルを準備（prepareModel、進捗つき）／
/// 生成を試す（verifyGeneration）。モデルのダウンロードは通常フロー
/// では行わず、ここの「モデルを準備」からだけ行う。

class _AiSettingsSection extends StatefulWidget {
  const _AiSettingsSection();

  @override
  State<_AiSettingsSection> createState() => _AiSettingsSectionState();
}

class _AiSettingsSectionState extends State<_AiSettingsSection> {
  OnDeviceBackend get _backend => OnDeviceAiEngine.sharedBackend;

  bool _busy = false;
  String? _statusLine;
  String? _actionLine;

  static String _statusText(OnDeviceCheck check) => switch (check.status) {
        OnDeviceStatus.available => 'いま使えます',
        OnDeviceStatus.needsDownload => 'モデルの準備が必要です（下の「モデルを準備」から）',
        OnDeviceStatus.unavailable => 'この端末では使えません',
        OnDeviceStatus.checkFailed => '状態を確認できませんでした',
      };

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _diagnose() => _run(() async {
        final check = await _backend.diagnose();
        if (!mounted) return;
        setState(() {
          _statusLine = '状態: ${_statusText(check)}'
              '${check.message.isEmpty ? '' : '\n${check.message}'}';
          _actionLine = null;
        });
      });

  Future<void> _prepare() => _run(() async {
        try {
          final check = await _backend.prepareModel();
          if (!mounted) return;
          setState(() {
            _statusLine = '状態: ${_statusText(check)}';
            _actionLine = 'モデルの準備ができました。';
          });
        } on OnDeviceException catch (e) {
          if (!mounted) return;
          setState(() => _actionLine = e.message);
        } on AiCancelled {
          if (!mounted) return;
          setState(() => _actionLine = 'モデルの準備を中断しました。');
        }
      });

  Future<void> _verify() => _run(() async {
        final result = await OnDeviceAiEngine().verifyGeneration();
        if (!mounted) return;
        setState(() {
          _actionLine = result.message;
          final check = _backend.lastCheck;
          if (check != null) {
            _statusLine = '状態: ${_statusText(check)}';
          }
        });
      });

  @override
  Widget build(BuildContext context) {
    final detail = _backend.lastGenerationErrorDetail;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          '端末AIの準備',
          style: TextStyle(fontWeight: FontWeight.w600, color: kInk),
        ),
        const SizedBox(height: 4),
        const Text(
          'タスク整理で端末AI（端末の中のAI）を使うための確認と準備です。'
          'モデルのダウンロードは、ここからだけ行います。',
          style: TextStyle(fontSize: 13.5, color: kMuted),
        ),
        if (_statusLine != null) ...[
          const SizedBox(height: 8),
          Text(_statusLine!,
              style: const TextStyle(fontSize: 13.5, color: kInk)),
        ],
        const SizedBox(height: 8),
        ValueListenableBuilder<double?>(
          valueListenable: _backend.downloadProgress,
          builder: (context, progress, _) {
            if (!_busy) return const SizedBox.shrink();
            return Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: LinearProgressIndicator(value: progress),
            );
          },
        ),
        Wrap(
          spacing: 4,
          children: [
            TextButton(
              onPressed: _busy ? null : _diagnose,
              child: const Text('状態を確認'),
            ),
            TextButton(
              onPressed: _busy ? null : _prepare,
              child: const Text('モデルを準備'),
            ),
            TextButton(
              onPressed: _busy ? null : _verify,
              child: const Text('生成を試す'),
            ),
          ],
        ),
        if (_actionLine != null)
          Text(_actionLine!,
              style: const TextStyle(fontSize: 13.5, color: kInk)),
        if (detail != null && detail.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text(
            '直近のエラーの詳細（診断用）: $detail',
            style: const TextStyle(fontSize: 12, color: kMuted),
          ),
        ],
      ],
    );
  }
}

void showAboutChaos(BuildContext context, GraphStore store) {
  showDialog<void>(
    context: context,
    builder: (dialogContext) => ListenableBuilder(
      listenable: store,
      builder: (dialogInnerContext, _) => AlertDialog(
        title: const Text('設定'),
        content: SingleChildScrollView(
          child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'カオスtodo バージョン 0.7.0\n'
              'データは端末の中だけに保存されます。\n'
              'ホーム画面ウィジェットは、ホーム画面の長押しメニューから置けます。',
            ),
            const SizedBox(height: 16),
            const Text(
              '見た目の確認用に、見本のデータ（ダミーデータ）を入れられます。'
              '消すときも見本だけが消えて、自分のデータは残ります。',
              style: TextStyle(fontSize: 13.5, color: kMuted),
            ),
            const SizedBox(height: 16),
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              childrenPadding: const EdgeInsets.only(bottom: 8),
              title: const Text(
                '端末AIの詳しい記録と準備（うまく動かないときに）',
                style: TextStyle(fontSize: 15, color: kInk),
              ),
              children: [
            const Text(
              '最後に「つないで」を押したとき、端末AIに何が起きたかの記録です。',
              style: TextStyle(fontSize: 13.5, color: kMuted),
            ),
            const SizedBox(height: 8),
            FutureBuilder<AiAttemptRecord?>(
              future: AiDiagnosticsStore.load(),
              builder: (context, snapshot) {
                if (snapshot.connectionState != ConnectionState.done) {
                  return const Text('読み込み中…',
                      style: TextStyle(fontSize: 13.5, color: kMuted));
                }
                final record = snapshot.data;
                if (record == null) {
                  return const Text(
                    'まだ記録がありません。「つないで」を押すと、ここに残ります。',
                    style: TextStyle(fontSize: 13.5, color: kMuted),
                  );
                }
                return SelectableText(
                  record.summaryText(),
                  style: const TextStyle(fontSize: 13.5, color: kInk),
                );
              },
            ),
            const SizedBox(height: 20),
            const _AiSettingsSection(),
              ],
            ),
          ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              store.insertDummyData();
              Navigator.of(dialogContext).pop();
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(
                  content: Text('見本を入れたよ。道の画面で見てみてね'),
                ),
              );
            },
            child: const Text('ダミーデータを入れる'),
          ),
          if (store.hasDummyData)
            TextButton(
              onPressed: () {
                store.removeDummyData();
                Navigator.of(dialogContext).pop();
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('ダミーデータを消したよ')),
                );
              },
              child: const Text('ダミーデータを消す'),
            ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('閉じる'),
          ),
        ],
      ),
    ),
  );
}

// ---------------------------------------------------------------------------
// 画面3 ゴール
// ---------------------------------------------------------------------------

/// 道の上に出す、名前の提案。タスクの列は出さない。押すと決断のシート。
class _GoalNameKnot extends StatelessWidget {
  const _GoalNameKnot({required this.store, required this.proposal});

  final GraphStore store;
  final GoalProposal proposal;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
      child: Semantics(
        button: true,
        label: '目的の提案を開く',
        child: InkWell(
          onTap: () => _open(context),
          borderRadius: BorderRadius.circular(kScrapRadius),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Row(
              children: [
                const Icon(Icons.label_outline, color: kAccent),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'この${proposal.taskIds.length}件、同じ目的かも',
                        style: const TextStyle(color: kMuted, fontSize: 14),
                      ),
                      Text(
                        proposal.name,
                        style: const TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.bold,
                          color: kAccent,
                        ),
                      ),
                      const Text(
                        '名前を確認・変更  ›',
                        style: TextStyle(
                          color: kAccent,
                          decoration: TextDecoration.underline,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _open(BuildContext context) {
    final names = [
      for (final id in proposal.taskIds)
        if (store.data.taskById(id) != null) store.data.taskById(id)!.text,
    ];
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => SingleChildScrollView(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 20, 20, 28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text('新しいゴールかも', style: TextStyle(fontSize: 14, color: kMuted)),
              const SizedBox(height: 6),
              Text('「${proposal.name}」', style: const TextStyle(fontSize: 20, color: kInk)),
              if (names.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(names.join('、'), style: const TextStyle(fontSize: 15, color: kInk)),
              ],
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerLeft,
                child: SourceLabel(
                  source: proposal.source,
                  aiUnavailable: proposal.aiUnavailable,
                ),
              ),
              const SizedBox(height: 12),
              FilledButton(
                onPressed: () {
                  store.acceptGoalProposal();
                  Navigator.of(sheetContext).pop();
                },
                child: const Text('採用'),
              ),
              _quietSheetButton('名前を変えて採用', () async {
                final name = await showEditTextDialog(sheetContext, proposal.name);
                if (!sheetContext.mounted || name == null || name.trim().isEmpty) return;
                store.acceptGoalProposal(name: name);
                Navigator.of(sheetContext).pop();
              }),
              _quietSheetButton('今回はやめる', () {
                store.rejectGoalProposal();
                Navigator.of(sheetContext).pop();
              }),
              _quietSheetButton('後で', () {
                store.laterGoalProposal();
                Navigator.of(sheetContext).pop();
              }),
            ],
          ),
        ),
      ),
    );
  }
}

class GoalScreen extends StatelessWidget {
  const GoalScreen({super.key, required this.store});

  final GraphStore store;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        final data = store.data;
        final goals =
            data.goals
                .where(
                  (g) => g.status == GoalStatus.adopted || g.status == GoalStatus.achieved,
                )
                .toList()
              ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
        final done = data.tasks.where((t) => t.status == TaskStatus.done);
        final today = done
            .where((t) => t.doneDate != null && isSameDay(t.doneDate!, store.today()))
            .length;
        return ListView(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
          children: [
            Row(
              children: [
                if (Navigator.canPop(context)) const BackButton(),
                const Expanded(
                  child: Text(
                    '歩みと道の名前',
                    style: TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w600,
                      color: kInk,
                    ),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.settings_outlined, color: kMuted),
                  tooltip: '設定',
                  onPressed: () => showAboutChaos(context, store),
                ),
              ],
            ),
            const SizedBox(height: 4),
            if (done.isNotEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Text(
                  'すべての道で、これまでに${done.length}件完了。今日は$today件。',
                  style: const TextStyle(color: kAccent, fontWeight: FontWeight.w600),
                ),
              ),
            if (data.goalProposal != null)
              _GoalProposalCard(store: store, proposal: data.goalProposal!),
            if (data.laterGoals.isNotEmpty) ...[
              const Text('あとで考える目的', style: TextStyle(fontWeight: FontWeight.bold)),
              for (final saved in data.laterGoals)
                ListTile(
                  title: Text(saved.name),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => store.revisitGoal(saved),
                ),
            ],
            if (goals.isEmpty && data.goalProposal == null && data.laterGoals.isEmpty)
              const Padding(
                padding: EdgeInsets.only(top: 32),
                child: Center(
                  child: Text(
                    '道の名前は、まだないよ',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 15, color: kMuted),
                  ),
                ),
              ),
            for (final goal in goals) _GoalRow(store: store, goal: goal),
            _Footprints(store),
          ],
        );
      },
    );
  }
}

class _GoalProposalCard extends StatelessWidget {
  const _GoalProposalCard({required this.store, required this.proposal});

  final GraphStore store;
  final GoalProposal proposal;

  @override
  Widget build(BuildContext context) {
    final data = store.data;
    final names = [
      for (final id in proposal.taskIds)
        if (data.taskById(id) != null) data.taskById(id)!.text,
    ];
    return Container(
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
      decoration: BoxDecoration(color: kCardBg, borderRadius: BorderRadius.circular(14)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('新しいゴールかも', style: TextStyle(fontSize: 13, color: kMuted)),
          const SizedBox(height: 4),
          Text(
            '「${proposal.name}」で まとめてみたよ',
            style: const TextStyle(fontSize: 17, color: kInk),
          ),
          if (names.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(names.join('、'), style: const TextStyle(fontSize: 15, color: kInk)),
          ],
          const SizedBox(height: 8),
          SourceLabel(source: proposal.source, aiUnavailable: proposal.aiUnavailable),
          const SizedBox(height: 8),
          SizedBox(
            width: double.infinity,
            child: FilledButton(
              onPressed: () => store.acceptGoalProposal(),
              child: const Text('採用'),
            ),
          ),
          _quietSheetButton('名前を変えて採用', () async {
            final name = await showEditTextDialog(context, proposal.name);
            if (context.mounted && name != null && name.trim().isNotEmpty) {
              store.acceptGoalProposal(name: name);
            }
          }),
          _quietSheetButton('今回はやめる', () => store.rejectGoalProposal()),
          _quietSheetButton('後で', () => store.laterGoalProposal()),
        ],
      ),
    );
  }
}

class _GoalRow extends StatelessWidget {
  const _GoalRow({required this.store, required this.goal});

  final GraphStore store;
  final Goal goal;

  @override
  Widget build(BuildContext context) {
    final data = store.data;
    final memberIds = data.members(goal.id).map((t) => t.id).toSet();
    final completed = data.tasks
        .where((t) => memberIds.contains(t.id) && t.status == TaskStatus.done)
        .length;
    return InkWell(
      onTap: () {
        Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => GoalDetailScreen(store: store, goalId: goal.id),
          ),
        );
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: 44,
              height: 44,
              decoration: const BoxDecoration(shape: BoxShape.circle, color: kAccent),
              child: Icon(
                memberIds.isNotEmpty && completed == memberIds.length
                    ? Icons.done_all
                    : Icons.flag_outlined,
                color: Colors.white,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          goal.name,
                          style: const TextStyle(fontSize: 17, color: kInk),
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.edit_outlined, size: 19, color: kMuted),
                        tooltip: '道の名前を編集',
                        onPressed: () async {
                          final name = await showEditTextDialog(context, goal.name);
                          if (name != null) store.renameGoal(goal.id, name);
                        },
                      ),
                    ],
                  ),
                  if (memberIds.isNotEmpty)
                    LinearProgressIndicator(
                      value: completed / memberIds.length,
                      backgroundColor: kCardBg,
                      color: kAccent,
                      semanticsLabel: '完了した割合',
                    ),
                  const SizedBox(height: 4),
                  Text(
                    memberIds.isEmpty ? 'まだ言葉はないよ' : '${memberIds.length}件のうち$completed件完了',
                    style: const TextStyle(fontSize: 13, color: kMuted),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 画面3 ゴール1つの図
// ---------------------------------------------------------------------------

class GoalDetailScreen extends StatefulWidget {
  const GoalDetailScreen({super.key, required this.store, required this.goalId});

  final GraphStore store;
  final String goalId;

  @override
  State<GoalDetailScreen> createState() => _GoalDetailScreenState();
}

class _GoalDetailScreenState extends State<GoalDetailScreen> {
  String? _relinkFromId;
  String? _fixTaskId;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: kBg,
      body: SafeArea(
        child: ListenableBuilder(
          listenable: widget.store,
          builder: (context, _) {
            final store = widget.store;
            final goal = store.data.goalById(widget.goalId);
            if (goal == null) {
              return const Center(child: Text('ゴールが見つかりません'));
            }
            final scope = store.data.tasks
                .where((t) =>
                    t.goalId == goal.id && t.status != TaskStatus.unplaced)
                .map((t) => t.id)
                .toSet();
            final ghostIds = <String>{
              for (final p in store.pendingProposals)
                if ((p.goalId == goal.id ||
                        store.data.taskById(p.taskId)?.goalId == goal.id) &&
                    store.data.taskById(p.taskId)?.status ==
                        TaskStatus.unplaced)
                  p.taskId,
            };
            final candidates = store.candidatesForGoal(goal);
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    IconButton(
                      icon: const Icon(Icons.arrow_back, color: kInk),
                      onPressed: () => Navigator.of(context).pop(),
                    ),
                    Expanded(
                      child: Text(
                        goal.name,
                        style: const TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w600,
                          color: kInk,
                        ),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.edit_outlined, color: kMuted),
                      tooltip: '編集',
                      onPressed: () async {
                        final name =
                            await showEditTextDialog(context, goal.name);
                        if (name != null) store.renameGoal(goal.id, name);
                      },
                    ),
                    IconButton(
                      icon: const Icon(Icons.archive_outlined, color: kMuted),
                      tooltip: 'ゴールをしまう',
                      onPressed: () => _confirmDeleteGoal(context, goal),
                    ),
                  ],
                ),
                Expanded(
                  child: scope.isEmpty && ghostIds.isEmpty
                      ? const Center(
                          child: Text(
                            'まだ道はないよ',
                            style: TextStyle(fontSize: 16, color: kMuted),
                          ),
                        )
                      : GraphCanvas(
                          store: store,
                          scopeTaskIds: scope,
                          ghostTaskIds: ghostIds,
                          relinkFromId: _relinkFromId,
                          fixTaskId: _fixTaskId,
                          onRelinkTarget: (target) {
                            final from = _relinkFromId;
                            setState(() => _relinkFromId = null);
                            if (from != null) {
                              relinkWithChooser(context, store, from, target);
                            }
                          },
                          onTapTask: (task) async {
                            final action =
                                await showTaskSheet(context, store, task);
                            if (action == 'relink' && mounted) {
                              setState(() => _relinkFromId = task.id);
                            }
                          },
                          onTapGhost: (task, proposal) {
                            showProposalSheet(
                              context,
                              store,
                              task,
                              proposal,
                              onFix: () =>
                                  setState(() => _fixTaskId = task.id),
                            );
                          },
                        ),
                ),
                if (candidates.isNotEmpty)
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                    decoration: const BoxDecoration(
                      border: Border(top: BorderSide(color: Color(0xFFE5DFD2))),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('このゴールに入りそう',
                            style: TextStyle(fontSize: 13, color: kMuted)),
                        const SizedBox(height: 6),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            for (final task in candidates)
                              GestureDetector(
                                onTap: () => _confirmAttach(context, goal, task),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 12, vertical: 7),
                                  decoration: BoxDecoration(
                                    color: kGhostFill,
                                    borderRadius: BorderRadius.circular(999),
                                  ),
                                  child: Text(task.text,
                                      style: const TextStyle(
                                          fontSize: 13.5, color: kInk)),
                                ),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }

  /// ゴールをしまう（削除）の確認。脅す文言は使わず、残るものを静かに伝える。
  void _confirmDeleteGoal(BuildContext context, Goal goal) {
    final nav = Navigator.of(context);
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('「${goal.name}」をしまう'),
        content: const Text(
          '「しまう」はゴールを削除することです。ゴールに入っていたタスクと並びは、そのまま図に残ります。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('やめる'),
          ),
          FilledButton(
            onPressed: () {
              widget.store.deleteGoal(goal.id);
              Navigator.of(dialogContext).pop();
              nav.pop();
            },
            child: const Text('しまう'),
          ),
        ],
      ),
    );
  }

  void _confirmAttach(BuildContext context, Goal goal, TaskNode task) {
    showModalBottomSheet<void>(
      context: context,
      builder: (context) => Padding(
        padding: const EdgeInsets.fromLTRB(20, 20, 20, 28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('「${task.text}」を 「${goal.name}」に入れる？',
                style: const TextStyle(fontSize: 17, color: kInk)),
            const SizedBox(height: 16),
            FilledButton(
              onPressed: () {
                widget.store.attachToGoal(task.id, goal.id);
                Navigator.of(context).pop();
              },
              child: const Text('入れる'),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('閉じる'),
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// つながりの見直し（v0.7.0〜）
// ---------------------------------------------------------------------------

/// 全タスクのつながりを、ツリーごとにリストで見直す画面。
/// 図ではなくリスト形式（スマホで読みやすい形）。線を外す／
/// つなぎ先を変える／まだつながっていないタスクをつなぐ、ができる。
/// 整理の提案を確定した直後にも、図の画面の入口からも来られる。
/// 責めない原則どおり、未接続は「まだつながっていない」とだけ
/// 中立に書き、急かす・赤くする等の出し方はしない。
class ConnectionReviewScreen extends StatelessWidget {
  const ConnectionReviewScreen({super.key, required this.store});

  final GraphStore store;

  String _labelOf(GraphData data, String ref) {
    if (isGoalRef(ref)) {
      final g = data.goalById(goalIdOfRef(ref));
      return 'ゴール：${g?.name ?? ''}';
    }
    return data.taskById(ref)?.text ?? '';
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: kBg,
      body: SafeArea(
        child: ListenableBuilder(
          listenable: store,
          builder: (context, _) {
            final data = store.data;
            final review = buildConnectionReview(data);
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    IconButton(
                      icon: const Icon(Icons.arrow_back, color: kInk),
                      onPressed: () => Navigator.of(context).pop(),
                    ),
                    const Expanded(
                      child: Text(
                        'つながりを見直す',
                        style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w600,
                          color: kInk,
                        ),
                      ),
                    ),
                  ],
                ),
                Expanded(
                  child: review.groups.isEmpty && review.unconnected.isEmpty
                      ? const Center(
                          child: Text(
                            'つながりはまだないよ。つないだあと、ここで直せる',
                            textAlign: TextAlign.center,
                            style: TextStyle(fontSize: 15, color: kMuted),
                          ),
                        )
                      : ListView(
                          padding: const EdgeInsets.fromLTRB(20, 4, 20, 28),
                          children: [
                            for (final group in review.groups) ...[
                              _groupHeader(group.tree),
                              for (final conn in group.connections)
                                _connectionRow(context, data, conn),
                              const SizedBox(height: 18),
                            ],
                            if (review.unconnected.isNotEmpty) ...[
                              _groupHeader(null),
                              const Text(
                                'そのままでも大丈夫。つなぎたくなったら「つなぐ」から、前のタスクやゴールを選んでね。',
                                style: TextStyle(fontSize: 13, color: kMuted),
                              ),
                              const SizedBox(height: 4),
                              for (final task in review.unconnected)
                                _unconnectedRow(context, data, task),
                            ],
                          ],
                        ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  /// グループの見出し。tree が null の時は「まだつながっていない」側。
  Widget _groupHeader(WorkflowTree? tree) {
    final isUnconnected = tree == null;
    return Padding(
      padding: const EdgeInsets.only(top: 6, bottom: 4),
      child: Row(
        children: [
          if (!isUnconnected && tree.hasGoal)
            Container(
              width: 18,
              height: 18,
              decoration: const BoxDecoration(
                shape: BoxShape.circle,
                color: kAccent,
              ),
            )
          else
            Icon(
              Icons.circle_outlined,
              size: 16,
              color: kMuted,
            ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              isUnconnected ? 'まだつながっていない' : tree.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w600,
                color: kInk,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _connectionRow(BuildContext context, GraphData data, ReviewConnection conn) {
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(14, 12, 8, 2),
      decoration: BoxDecoration(color: kWaitFill, borderRadius: BorderRadius.circular(18)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '${_labelOf(data, conn.fromRef)} → ${_labelOf(data, conn.toRef)}',
            style: const TextStyle(fontSize: 16, color: kInk),
          ),
          Wrap(
            alignment: WrapAlignment.end,
            children: [
              if (!conn.implicit)
                TextButton(
                  onPressed: () => _changeTarget(context, conn),
                  child: const Text('つなぎ先を変える'),
                ),
              TextButton(
                onPressed: () => _removeConnection(context, conn),
                child: const Text('外す'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _unconnectedRow(
    BuildContext context,
    GraphData data,
    TaskNode task,
  ) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        children: [
          Expanded(
            child: Text(
              task.text,
              style: const TextStyle(fontSize: 15, color: kInk),
            ),
          ),
          TextButton(
            onPressed: () => _connectTask(context, task),
            child: const Text('つなぐ'),
          ),
        ],
      ),
    );
  }

  void _showUndoSnackBar(
    BuildContext context,
    String message,
    VoidCallback onUndo,
  ) {
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text(message),
        duration: const Duration(seconds: 5),
        action: SnackBarAction(label: '戻す', onPressed: onUndo),
      ),
    );
  }

  /// 線を外す（実線／ゴールからの暗黙の線の両方）。5秒だけ「戻す」。
  void _removeConnection(BuildContext context, ReviewConnection conn) {
    if (conn.implicit) {
      final prev = store.detachGoalLink(conn.toRef);
      if (prev == null) return;
      _showUndoSnackBar(
        context,
        'ゴールのつながりを外しました',
        () => store.restoreGoalLink(conn.toRef, prev),
      );
      return;
    }
    final removed = store.removeEdgeById(conn.edgeId!);
    if (removed == null) return;
    _showUndoSnackBar(
      context,
      'つながりを外しました',
      () => store.restoreEdge(removed),
    );
  }

  /// つなぎ先を変える: まず前を変えるか後を変えるか選び、次に候補から選ぶ。
  Future<void> _changeTarget(
    BuildContext context,
    ReviewConnection conn,
  ) async {
    final edgeId = conn.edgeId;
    if (edgeId == null) return;
    final side = await showModalBottomSheet<String>(
      context: context,
      builder: (sheetContext) => Padding(
        padding: const EdgeInsets.fromLTRB(20, 20, 20, 28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'どちらを変える？',
              style: TextStyle(fontSize: 16, color: kInk),
            ),
            const SizedBox(height: 8),
            ListTile(
              title: const Text('前のタスクを変える'),
              onTap: () => Navigator.of(sheetContext).pop('from'),
            ),
            ListTile(
              title: const Text('次のタスクを変える'),
              onTap: () => Navigator.of(sheetContext).pop('to'),
            ),
            TextButton(
              onPressed: () => Navigator.of(sheetContext).pop(),
              child: const Text('やめる'),
            ),
          ],
        ),
      ),
    );
    if (side == null || !context.mounted) return;
    final data = store.data;
    final placedIds = [
      for (final t in data.tasks)
        if (t.status == TaskStatus.placed || t.status == TaskStatus.done)
          t.id,
    ];
    final List<String> candidates;
    final String title;
    if (side == 'from') {
      title = '前に置くもの';
      candidates = [
        for (final g in data.goals)
          if (g.status == GoalStatus.adopted ||
              g.status == GoalStatus.achieved)
            goalRef(g.id),
        ...placedIds,
      ]
          .where((ref) =>
              ref != conn.toRef &&
              store.canConnect(ref, conn.toRef, ignoreEdgeId: edgeId))
          .toList();
    } else {
      title = '次に置くもの';
      candidates = placedIds
          .where((ref) =>
              ref != conn.fromRef &&
              store.canConnect(conn.fromRef, ref, ignoreEdgeId: edgeId))
          .toList();
    }
    if (!context.mounted) return;
    final picked = await _pickRef(context, title, candidates);
    if (picked == null || !context.mounted) return;
    final old = side == 'from'
        ? store.reconnectEdge(edgeId, newFrom: picked)
        : store.reconnectEdge(edgeId, newTo: picked);
    if (old == null) return;
    _showUndoSnackBar(
      context,
      'つなぎ先を変えました',
      () => store.restoreEdgeEndpoints(edgeId, old.from, old.to, manual:old.manual),
    );
  }

  /// まだつながっていないタスクを、選んだタスク／ゴールの後ろにつなぐ。
  Future<void> _connectTask(BuildContext context, TaskNode task) async {
    final data = store.data;
    final candidates = [
      for (final g in data.goals)
        if (g.status == GoalStatus.adopted ||
            g.status == GoalStatus.achieved)
          goalRef(g.id),
      for (final t in data.tasks)
        if ((t.status == TaskStatus.placed || t.status == TaskStatus.done) &&
            t.id != task.id)
          t.id,
    ].where((ref) => store.canConnect(ref, task.id)).toList();
    final picked = await _pickRef(context, '「${task.text}」の前に置くもの', candidates);
    if (picked == null || !context.mounted) return;
    if (isGoalRef(picked)) {
      final goalId = goalIdOfRef(picked);
      final prev = store.attachGoalLink(task.id, goalId);
      if (store.data.taskById(task.id)?.goalId != goalId) return;
      _showUndoSnackBar(
        context,
        'ゴールにつなぎました',
        () => store.restoreGoalLink(task.id, prev),
      );
      return;
    }
    final edge = store.connectTaskAfter(task.id, picked);
    if (edge == null) return;
    _showUndoSnackBar(
      context,
      'つなぎました',
      () => store.removeEdgeById(edge.id),
    );
  }

  /// 候補から1つ選ぶシート。候補が無ければその旨だけ静かに出す。
  Future<String?> _pickRef(
    BuildContext context,
    String title,
    List<String> candidates,
  ) {
    final data = store.data;
    return showModalBottomSheet<String>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
              child: Text(
                title,
                style: const TextStyle(fontSize: 16, color: kInk),
              ),
            ),
            if (candidates.isEmpty)
              const Padding(
                padding: EdgeInsets.fromLTRB(20, 8, 20, 20),
                child: Text(
                  '選べるものが今はないよ',
                  style: TextStyle(fontSize: 14, color: kMuted),
                ),
              )
            else
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    for (final ref in candidates)
                      ListTile(
                        leading: Icon(
                          isGoalRef(ref)
                              ? Icons.circle
                              : Icons.circle_outlined,
                          size: 18,
                          color: isGoalRef(ref) ? kAccent : kMuted,
                        ),
                        title: Text(
                          _labelOf(data, ref),
                          style: const TextStyle(fontSize: 15.5, color: kInk),
                        ),
                        onTap: () => Navigator.of(sheetContext).pop(ref),
                      ),
                  ],
                ),
              ),
            TextButton(
              onPressed: () => Navigator.of(sheetContext).pop(),
              child: const Text('やめる'),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }
}

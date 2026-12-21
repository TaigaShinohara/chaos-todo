part of 'graph_screens.dart';

/// 予想した順番と、本人が決めた前提条件を分けて説明する。
String _relationship(GraphData data, GraphEdge edge) {
  final parent = data.taskById(edge.from);
  final name = parent?.text ?? '前の言葉';
  if (!data.requiresCompletion(edge)) return '参考の順番。「$name」を待たずに進めます。';
  if (parent?.status == TaskStatus.done) return '「$name」は完了しました。';
  if (parent?.memo == true) return '「$name」はメモとして残っています。';
  if (parent?.status == TaskStatus.unplaced) return '「$name」はまだ道に置いていません。';
  return '「$name」が終わったら始められます。';
}

class _Waiting extends StatelessWidget {
  const _Waiting(this.store, this.edge, this.onCapture);
  final GraphStore store;
  final GraphEdge edge;
  final VoidCallback? onCapture;

  @override
  Widget build(BuildContext context) {
    final parent = store.data.taskById(edge.from)!;
    final child = store.data.taskById(edge.to)!;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '「${child.text}」を始めるには',
            style: const TextStyle(fontWeight: FontWeight.bold),
          ),
          Text(_relationship(store.data, edge)),
          Wrap(
            children: [
              if (parent.status == TaskStatus.unplaced && onCapture != null)
                TextButton(onPressed: onCapture, child: const Text('落とした言葉を見る')),
              TextButton(
                onPressed: () {
                  final removed = store.removeEdgeById(edge.id);
                  if (removed == null) return;
                  ScaffoldMessenger.of(context)
                    ..hideCurrentSnackBar()
                    ..showSnackBar(
                      SnackBar(
                        content: const Text('この順番を外しました'),
                        action: SnackBarAction(
                          label: '戻す',
                          onPressed: () => store.restoreEdge(removed),
                        ),
                      ),
                    );
                },
                child: const Text('この順番を外す'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _ProposalReview extends StatelessWidget {
  const _ProposalReview(this.store, this.ids, this.onFix, this.reveal);
  final GraphStore store;
  final Set<String> ids;
  final ValueChanged<String> onFix;
  final Animation<double> reveal;

  @override
  Widget build(BuildContext context) {
    final data = store.data;
    final proposals = store.pendingProposals.where((p) => ids.contains(p.taskId)).toList();
    // 表示と個別確認を同じ順にする。保存順や作業の前提は変えない。
    final today = store.today();
    DateTime? futureDate(Proposal p) {
      final date = data.taskById(p.taskId)!.dateHint;
      return date != null && date.isAfter(today) ? date : null;
    }

    final later = proposals.where((p) => futureDate(p) != null).toList();
    final current = proposals.where((p) => futureDate(p) == null).toList();
    final first = current.isNotEmpty ? current.first : later.first;
    final task = data.taskById(first.taskId)!;
    final groups = <(DateTime?, String?), List<String>>{};
    for (final p in [...current, ...later]) {
      final node = data.taskById(p.taskId)!;
      final goal = data.goalById(p.goalId ?? node.goalId ?? '');
      (groups[(futureDate(p), goal?.name)] ??= []).add(node.text);
    }
    void inspect() =>
        showProposalSheet(context, store, task, first, onFix: () => onFix(task.id));
    final single = ids.length == 1;
    final animated = !MediaQuery.disableAnimationsOf(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: kWaitFill,
          borderRadius: BorderRadius.circular(22),
        ),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    '仮置き ${ids.length}件',
                    style: const TextStyle(fontSize: 19, fontWeight: FontWeight.bold),
                  ),
                  for (final source in proposals.map((p) => p.source).toSet())
                    SourceLabel(source: source),
                ],
              ),
              const SizedBox(height: 8),
              AnimatedBuilder(
                animation: reveal,
                builder: (context, child) => Transform.translate(
                  offset: Offset(0, animated ? (1 - reveal.value) * 10 : 0),
                  child: child,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (single) ...[
                      Text(
                        '「${task.text}」',
                        style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
                      ),
                      Text(_placementSentence(store, task, first)),
                    ] else ...[
                      for (final g in groups.entries)
                        _GroupPreview(g.key.$1, g.key.$2, g.value),
                    ],
                  ],
                ),
              ),
              if (proposals.any((p) => p.after.isNotEmpty || p.before.isNotEmpty))
                const Text('点線は順番のヒントです。', style: TextStyle(fontSize: 14, color: kMuted)),
              const SizedBox(height: 8),
              FilledButton(onPressed: inspect, child: Text(single ? '確認・置き直し' : 'ひとつずつ見る')),
              if (!single)
                Wrap(
                  alignment: WrapAlignment.spaceAround,
                  children: [
                    TextButton(
                      onPressed: store.acceptAllProposals,
                      child: Text('${ids.length}件を道に置く'),
                    ),
                    TextButton(
                      onPressed: store.dismissAllProposals,
                      child: const Text('全部今日は置かない'),
                    ),
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _GroupPreview extends StatelessWidget {
  const _GroupPreview(this.date, this.goal, this.words);
  final DateTime? date;
  final String? goal;
  final List<String> words;

  @override
  Widget build(BuildContext context) {
    final day = date;
    final when = day == null ? '今日の候補' : '${day.month}月${day.day}日から';
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            [when, ?goal, '${words.length}件'].join(' · '),
            style: TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.bold,
              color: day == null ? kAccent : kMuted,
            ),
          ),
          Text(
            '${words.take(2).join("、")}${words.length > 2 ? " ほか" : ""}',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ),
    );
  }
}

class _Footprints extends StatelessWidget {
  const _Footprints(this.store);
  final GraphStore store;
  @override
  Widget build(BuildContext context) {
    final done = store.tasks.where((t) => t.status == TaskStatus.done).toList()
      ..sort((a, b) => (b.doneDate ?? b.createdAt).compareTo(a.doneDate ?? a.createdAt));
    if (done.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 18),
        const Text('歩いてきた道', style: TextStyle(fontSize: 19, fontWeight: FontWeight.bold)),
        for (final t in done)
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.check_circle_outline, color: kAccent),
            title: Text(t.text),
            subtitle: Text(
              [
                if (t.doneDate case final day?) '${day.year}年${day.month}月${day.day}日',
                if (store.data.goalById(t.goalId ?? '') case final goal?) goal.name,
              ].join(' ・ '),
            ),
            onTap: () => showTaskSheet(context, store, t, allowRelink: false),
          ),
      ],
    );
  }
}

import 'package:flutter/material.dart';

import 'graph_models.dart';
import 'graph_screens.dart';
import 'graph_store.dart';
import 'native_bridge.dart';

// 静かな単色ベタ＋アクセント1色。赤は使わない（全体原則「責めない」）。
const _bg = Color(0xFFFAF6EF);
const _ink = Color(0xFF33302B);
const _muted = Color(0xFF6F6558); // 白地で約5.3:1
const _accent = Color(0xFF4E6E5D);
const _cardBg = Color(0xFFEFF3EE);

void main() {
  runApp(const ChaosTodoApp());
}

class ChaosTodoApp extends StatefulWidget {
  const ChaosTodoApp({super.key, this.store});

  /// テスト用に差し替えられる保存係。
  final GraphStore? store;

  @override
  State<ChaosTodoApp> createState() => _ChaosTodoAppState();
}

class _ChaosTodoAppState extends State<ChaosTodoApp> {
  late final GraphStore _store = widget.store ?? GraphStore();

  @override
  void initState() {
    super.initState();
    _store.load();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'カオスtodo',
      // ダークモードは未対応（darkTheme を置かず、端末の設定によらずライト表示）。
      theme: ThemeData(
        useMaterial3: true,
        scaffoldBackgroundColor: _bg,
        colorScheme: ColorScheme.fromSeed(
          seedColor: _accent,
          surface: _bg,
        ),
        textTheme: const TextTheme(
          bodyLarge: TextStyle(color: _ink, fontSize: 17),
          bodyMedium: TextStyle(color: _ink, fontSize: 15),
        ),
        navigationBarTheme: const NavigationBarThemeData(
          backgroundColor: _bg,
          indicatorColor: _cardBg,
          labelTextStyle: WidgetStatePropertyAll(
            TextStyle(fontSize: 12, color: _ink),
          ),
        ),
      ),
      home: HomeShell(store: _store),
    );
  }
}

class HomeShell extends StatefulWidget {
  const HomeShell({super.key, required this.store});

  final GraphStore store;

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  int _tab = 0;
  final ValueNotifier<String?> _sharedText = ValueNotifier(null);

  @override
  void initState() {
    super.initState();
    NativeBridge.initialSharedText().then((text) {
      if (text != null && mounted) {
        _sharedText.value = text;
        setState(() => _tab = 0);
      }
    });
    NativeBridge.setSharedTextHandler((text) {
      if (!mounted) return;
      _sharedText.value = text;
      setState(() => _tab = 0);
    });
    // ウィジェットのタップ（起動済みアプリ）でも①を開く。
    NativeBridge.setOpenCaptureHandler(() {
      if (!mounted) return;
      setState(() => _tab = 0);
    });
  }

  @override
  void dispose() {
    _sharedText.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: IndexedStack(
          index: _tab,
          children: [
            CaptureScreen(
              store: widget.store,
              isActive: _tab == 0,
              sharedText: _sharedText,
              onGoToGraph: () => setState(() => _tab = 1),
            ),
            GraphScreen(store: widget.store),
            GoalScreen(store: widget.store),
          ],
        ),
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: (i) => setState(() => _tab = i),
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.edit_note_outlined),
            selectedIcon: Icon(Icons.edit_note),
            label: '入れる',
          ),
          NavigationDestination(
            icon: Icon(Icons.hub_outlined),
            selectedIcon: Icon(Icons.hub),
            label: '図',
          ),
          NavigationDestination(
            icon: Icon(Icons.flag_outlined),
            selectedIcon: Icon(Icons.flag),
            label: 'ゴール',
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// ① 入れる＋タスクリスト（v0.4.0〜: 入力欄は上部固定、下半分がタスクリスト）
// ---------------------------------------------------------------------------

class CaptureScreen extends StatefulWidget {
  const CaptureScreen({
    super.key,
    required this.store,
    required this.isActive,
    required this.sharedText,
    required this.onGoToGraph,
  });

  final GraphStore store;
  final bool isActive;
  final ValueNotifier<String?> sharedText;

  /// 整理ボタンを押した後に②図タブへ移るための合図。
  final VoidCallback onGoToGraph;

  @override
  State<CaptureScreen> createState() => _CaptureScreenState();
}

class _CaptureScreenState extends State<CaptureScreen> {
  final _controller = TextEditingController();
  final _focusNode = FocusNode();

  /// 選択モードかどうかと、選択中のタスク id（画面ローカルの状態。
  /// 永続化しない — B-7）。
  bool _selecting = false;
  final Set<String> _selected = {};

  @override
  void initState() {
    super.initState();
    widget.sharedText.addListener(_applySharedText);
    _applySharedText();
  }

  @override
  void didUpdateWidget(CaptureScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isActive && !oldWidget.isActive) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _focusNode.requestFocus();
      });
    }
  }

  @override
  void dispose() {
    widget.sharedText.removeListener(_applySharedText);
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  void _applySharedText() {
    final text = widget.sharedText.value;
    if (text == null || text.isEmpty) return;
    // 消費したら合図を消す（再適用で重ならないように）。
    widget.sharedText.value = null;
    // 下書きがある時は黙って捨てず、後ろに改行で足す。
    final current = _controller.text;
    _controller.text = current.isEmpty ? text : '$current\n$text';
    _controller.selection =
        TextSelection.collapsed(offset: _controller.text.length);
  }

  void _save() {
    final text = _controller.text.trim();
    if (text.isEmpty) return;
    widget.store.add(text);
    _controller.clear();
    _focusNode.requestFocus();
  }

  Future<void> _voice() async {
    final outcome = await NativeBridge.startVoiceInput();
    if (!mounted) return;
    switch (outcome.kind) {
      case VoiceOutcomeKind.text:
        // 認識結果は入力欄に入れるだけ。保存は本人がEnterで確定する。
        // 下書きがある時は黙って捨てず、末尾に足す。
        final current = _controller.text;
        if (current.isEmpty) {
          _controller.text = outcome.text;
        } else if (outcome.text.isNotEmpty) {
          _controller.text =
              current.endsWith(' ') ? '$current${outcome.text}' : '$current ${outcome.text}';
        }
        _controller.selection =
            TextSelection.collapsed(offset: _controller.text.length);
        _focusNode.requestFocus();
      case VoiceOutcomeKind.unavailable:
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('音声入力を使えませんでした。マイクと音声認識を許可すると使えます（許可は端末の設定アプリから変えられます）'),
            duration: Duration(seconds: 6),
          ),
        );
      case VoiceOutcomeKind.cancelled:
        break;
    }
  }

  // --- 選択と整理 -------------------------------------------------------------

  /// 今日「まだ置いとく」を選んだタスクか。同日は再提案しない約束
  /// （L5）があるので、選んでも整理が空振りしないよう選択自体から外し、
  /// 理由はチップで見せる（N1）。
  bool _restingToday(TaskNode task) {
    final r = task.proposalRejectedAt;
    if (r == null) return false;
    final t = widget.store.today();
    return r.year == t.year && r.month == t.month && r.day == t.day;
  }

  bool _canSelect(TaskNode task) =>
      task.status == TaskStatus.unplaced &&
      widget.store.pendingProposalFor(task.id) == null &&
      !_restingToday(task);

  void _enterSelection([String? firstId]) {
    setState(() {
      _selecting = true;
      if (firstId != null) _selected.add(firstId);
    });
  }

  void _exitSelection() {
    setState(() {
      _selecting = false;
      _selected.clear();
    });
  }

  void _toggleSelected(TaskNode task) {
    if (!_canSelect(task)) return;
    setState(() {
      if (!_selected.remove(task.id)) _selected.add(task.id);
    });
  }

  void _organize() {
    final store = widget.store;
    if (_selected.isEmpty || store.generating) return;
    final ids = {..._selected};
    _exitSelection();
    // 生成は選んだ分だけ。生成中表示と提案は②図の画面で見る。
    store.organizeTasks(ids);
    widget.onGoToGraph();
  }

  void _onRowTap(TaskNode task) {
    if (_selecting) {
      _toggleSelected(task);
      return;
    }
    final proposal = widget.store.pendingProposalFor(task.id);
    if (proposal != null) {
      showProposalSheet(
        context,
        widget.store,
        task,
        proposal,
        // 「直す」は図の画面でゴーストをドラッグして行う。
        onFix: widget.onGoToGraph,
        onShowGraph: widget.onGoToGraph,
      );
    } else {
      showTaskSheet(context, widget.store, task);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            IconButton(
              tooltip: '設定',
              icon: const Icon(Icons.settings_outlined, color: _muted),
              onPressed: () => showAboutChaos(context, widget.store),
            ),
          ],
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: _controller,
                focusNode: _focusNode,
                autofocus: true,
                textInputAction: TextInputAction.done,
                onSubmitted: (_) => _save(),
                style: const TextStyle(fontSize: 19, color: _ink),
                decoration: InputDecoration(
                  hintText: '例：明日 牛乳を買う',
                  hintStyle: const TextStyle(color: _muted),
                  enabledBorder: const UnderlineInputBorder(
                    borderSide: BorderSide(color: _muted),
                  ),
                  focusedBorder: const UnderlineInputBorder(
                    borderSide: BorderSide(color: _accent, width: 2),
                  ),
                  suffixIcon: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        tooltip: '音声で入れる',
                        icon: const Icon(Icons.mic_none, color: _accent),
                        onPressed: _voice,
                      ),
                      IconButton(
                        tooltip: '入れる',
                        icon: const Icon(Icons.send, color: _accent),
                        onPressed: _save,
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 10),
              // 固定高さにせず、文字を大きくしたときも切れないよう最低の高さだけ決める。
              ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 22),
                child: ListenableBuilder(
                  listenable: widget.store,
                  builder: (context, _) {
                    final last = widget.store.lastAddedText;
                    if (last == null) return const SizedBox.shrink();
                    return Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        '✓ $last',
                        style: const TextStyle(color: _muted, fontSize: 14),
                        overflow: TextOverflow.ellipsis,
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        const Divider(height: 1, color: Color(0xFFE5DFD2)),
        // リストの見出し行（「選ぶ」ボタンは選択モードの主導線）。
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 6, 12, 2),
          child: Row(
            children: [
              const Expanded(
                child: Text(
                  'タスク',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: _muted,
                  ),
                ),
              ),
              if (_selecting)
                TextButton(
                  onPressed: _exitSelection,
                  child: const Text('やめる'),
                )
              else
                FilledButton.tonal(
                  onPressed: () => _enterSelection(),
                  child: const Text('選ぶ'),
                ),
            ],
          ),
        ),
        Expanded(
          child: ListenableBuilder(
            listenable: widget.store,
            builder: (context, _) => _buildTaskList(context),
          ),
        ),
        if (_selecting) _organizeBar(context),
      ],
    );
  }

  Widget _buildTaskList(BuildContext context) {
    final store = widget.store;
    // 新しい順。完了したものは下の方に落ち着かせる。
    final tasks = [...store.tasks]..sort((a, b) {
        final aDone = a.status == TaskStatus.done ? 1 : 0;
        final bDone = b.status == TaskStatus.done ? 1 : 0;
        if (aDone != bDone) return aDone - bDone;
        final c = b.createdAt.compareTo(a.createdAt);
        return c != 0 ? c : b.id.compareTo(a.id);
      });
    // 読み込み前は空の案内を出さない（起動直後のちらつき防止）。
    if (!store.loaded) return const SizedBox.shrink();
    if (tasks.isEmpty) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: 28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'はじめての使い方',
                style: TextStyle(
                    fontSize: 15, fontWeight: FontWeight.w600, color: _ink),
              ),
              SizedBox(height: 8),
              Text('1. 上の欄に思いついたことを入れて、Enterで保存',
                  style: TextStyle(fontSize: 14, color: _ink)),
              Text('2. 「選ぶ」で何件かまとめて「ワークフローに整理」',
                  style: TextStyle(fontSize: 14, color: _ink)),
              Text('3. 「図」タブで、つながりを見ながら直せます',
                  style: TextStyle(fontSize: 14, color: _ink)),
              SizedBox(height: 16),
              Text(
                'まだ何もないよ。思いついたら放り込んでね',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, color: _muted),
              ),
            ],
          ),
        ),
      );
    }
    final list = ListView.builder(
      padding: const EdgeInsets.only(bottom: 12),
      itemCount: tasks.length,
      itemBuilder: (context, i) => _taskRow(context, tasks[i]),
    );
    // まだ何も整理していない間だけ、選ぶ方法を一言添える。
    final needsHint = !tasks.any((t) => t.status != TaskStatus.unplaced);
    if (!needsHint) return list;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Padding(
          padding: EdgeInsets.fromLTRB(20, 0, 20, 6),
          child: Text(
            'まだ整理していません。「選ぶ」で何件かまとめて、ワークフローに整理できます。',
            style: TextStyle(fontSize: 13, color: _muted),
          ),
        ),
        Expanded(child: list),
      ],
    );
  }

  /// 選択モードで選べない行の理由（透明度ではなく文字で伝える）。
  String _unselectableReason(TaskNode task) {
    if (task.status != TaskStatus.unplaced) return 'もうワークフローに入っています';
    if (widget.store.pendingProposalFor(task.id) != null) {
      return '提案を確認中（先に決めてね）';
    }
    if (_restingToday(task)) return '今日は置かない（明日また選べます）';
    return '今は選べません';
  }

  Widget _taskRow(BuildContext context, TaskNode task) {
    final store = widget.store;
    final selectable = _canSelect(task);
    final selected = _selected.contains(task.id);
    final hasProposal = store.pendingProposalFor(task.id) != null;
    final dimmed = _selecting && !selectable;
    final hint = task.dateHint;
    return InkWell(
      onTap: () => _onRowTap(task),
      onLongPress: () {
        if (!_selecting && selectable) _enterSelection(task.id);
      },
      child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 9),
          child: Row(
            children: [
              if (_selecting) ...[
                Icon(
                  selected
                      ? Icons.check_circle
                      : Icons.radio_button_unchecked,
                  size: 22,
                  color: selected ? _accent : _muted,
                ),
                const SizedBox(width: 10),
              ],
              if (!_selecting && task.status != TaskStatus.unplaced)
                IconButton(
                  tooltip: task.status == TaskStatus.done ? '戻す' : '終わった',
                  icon: Icon(
                    task.status == TaskStatus.done
                        ? Icons.check_circle
                        : Icons.radio_button_unchecked,
                    color: task.status == TaskStatus.done ? _accent : _muted,
                  ),
                  onPressed: () => store.toggleDone(task),
                ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      task.text,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15.5,
                        color:
                            task.status == TaskStatus.done ? _muted : _ink,
                      ),
                    ),
                    if (dimmed)
                      Text(
                        _unselectableReason(task),
                        style: const TextStyle(fontSize: 12, color: _muted),
                      ),
                    if (hint != null)
                      Text(
                        '${hint.month}月${hint.day}日',
                        style: const TextStyle(fontSize: 12, color: _muted),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              TaskStatusChip(
                task: task,
                hasProposal: hasProposal,
                restingToday: _restingToday(task),
              ),
            ],
          ),
        ),
    );
  }

  /// 選択モードの間だけタブバーの上に出る整理バー。
  Widget _organizeBar(BuildContext context) {
    final store = widget.store;
    final count = _selected.length;
    final enabled = count > 0 && !store.generating;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 10),
      decoration: const BoxDecoration(
        color: _cardBg,
        border: Border(top: BorderSide(color: Color(0xFFE5DFD2))),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: double.infinity,
            child: FilledButton(
              onPressed: enabled ? _organize : null,
              child: Text('$count件をワークフローに整理'),
            ),
          ),
          const SizedBox(height: 4),
          const Text(
            '端末AIがあれば使い、なければルールで並べます',
            style: TextStyle(fontSize: 12, color: _muted),
          ),
        ],
      ),
    );
  }
}

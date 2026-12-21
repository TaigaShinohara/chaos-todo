import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';

import 'graph_models.dart';
import 'graph_screens.dart';
import 'graph_store.dart';
import 'native_bridge.dart';
import 'theme.dart';

void main() {
  runApp(const ChaosTodoApp());
}

class ChaosTodoApp extends StatefulWidget {
  const ChaosTodoApp({
    super.key,
    this.store,
    this.fontFamily,
    this.showDebugBanner = true,
  });

  /// テスト用に差し替えられる保存係。
  final GraphStore? store;

  /// 画面写真用。通常は端末の文字を使う。
  final String? fontFamily;

  /// 画面写真では、開発用の帯を出さない。
  final bool showDebugBanner;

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
      // 世界は紙のまま。端末が暗くても、地と文字は反転させない。
      debugShowCheckedModeBanner: widget.showDebugBanner,
      themeMode: ThemeMode.light,
      theme: chaosTheme(fontFamily: widget.fontFamily),
      builder: (context, child) => ListenableBuilder(
        listenable: _store,
        builder: (context, _) => Material(
          child: Column(
            children: [
              if (_store.readFailed || _store.writeFailed)
                SafeArea(
                  bottom: false,
                  child: Semantics(
                    liveRegion: true,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              _store.readFailed
                                  ? '記録を読み込めません。元のデータは上書きしません。'
                                  : '変更が未保存です。閉じる前にもう一度保存してください。',
                            ),
                          ),
                          TextButton(
                            onPressed: () async {
                              if (_store.readFailed) {
                                await _store.load();
                              } else {
                                await _store.retrySave();
                              }
                            },
                            child: Text(_store.readFailed ? '再読込' : '再保存'),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              Expanded(
                child: AbsorbPointer(absorbing: _store.readFailed, child: child),
              ),
            ],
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
  Timer? _midnight;
  late final AppLifecycleListener _life;

  void _watchDate() {
    _midnight?.cancel();
    final now = widget.store.now();
    final tomorrow = DateTime(now.year, now.month, now.day + 1);
    _midnight = Timer(tomorrow.difference(now), _refreshDate);
  }

  void _refreshDate() {
    _watchDate();
    widget.store.refreshDate();
  }

  void _switchTab(int index) {
    FocusScope.of(context).unfocus();
    setState(() => _tab = index);
  }

  final ValueNotifier<String?> _sharedText = ValueNotifier(null);

  @override
  void initState() {
    super.initState();
    _life = AppLifecycleListener(onResume: _refreshDate);
    _watchDate();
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
    NativeBridge.setOpenCaptureHandler(() {
      if (!mounted) return;
      setState(() => _tab = 0);
    });
  }

  @override
  void dispose() {
    _life.dispose();
    _midnight?.cancel();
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
              onGoToGraph: () => _switchTab(1),
            ),
            GraphScreen(store: widget.store, onCapture: () => _switchTab(0)),
          ],
        ),
      ),
      bottomNavigationBar: NavigationBar(
        height: 80 * MediaQuery.textScalerOf(context).scale(1).clamp(1.0, 1.5),
        selectedIndex: _tab,
        onDestinationSelected: _switchTab,
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.arrow_downward_outlined),
            selectedIcon: Icon(Icons.arrow_downward),
            label: '落とす',
          ),
          NavigationDestination(
            icon: Icon(Icons.timeline_outlined),
            selectedIcon: Icon(Icons.timeline),
            label: '道',
          ),
        ],
      ),
    );
  }
}

/// 落とす画面。主役は落としどころ。道に入った言葉は、ここには出さない。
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
  final VoidCallback onGoToGraph;

  @override
  State<CaptureScreen> createState() => _CaptureScreenState();
}

class _CaptureScreenState extends State<CaptureScreen> {
  final _controller = TextEditingController();
  final _focusNode = FocusNode();

  /// 選択モードと、選択中の id。保存しない。
  bool _selecting = false;
  final Set<String> _selected = {};

  /// 空のまま落としたときだけ出す注記。
  String? _note;

  @override
  void initState() {
    super.initState();
    widget.sharedText.addListener(_applySharedText);
    _controller.addListener(_clearNoteWhenTyping);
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
    _controller.removeListener(_clearNoteWhenTyping);
    _scroll.dispose();
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  void _clearNoteWhenTyping() {
    if (_note != null && _controller.text.isNotEmpty && mounted) {
      setState(() => _note = null);
    }
  }

  void _applySharedText() {
    final text = widget.sharedText.value;
    if (text == null || text.isEmpty) return;
    widget.sharedText.value = null;
    final current = _controller.text;
    _controller.text = current.isEmpty ? text : '$current\n$text';
    _controller.selection =
        TextSelection.collapsed(offset: _controller.text.length);
  }

  final _scroll = ScrollController();

  final _outbox = <({String draft, List<String> texts, bool memo, DateTime sent})>[];
  bool _saving = false;
  bool _paused = false;

  Future<void> _flush() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _paused = false;
    });
    while (_outbox.isNotEmpty) {
      final item = _outbox.first;
      final saved = await widget.store.capture(
        item.texts,
        memo: item.memo,
        sent: item.sent,
      );
      if (!mounted) return;
      if (!saved) {
        setState(() {
          _paused = true;
          _saving = false;
        });
        return;
      }
      setState(() => _outbox.removeAt(0));
      SemanticsService.sendAnnouncement(
        View.of(context),
        item.memo ? 'メモに残しました' : '${item.texts.length}件落としたよ',
        TextDirection.ltr,
      );
    }
    setState(() => _saving = false);
  }

  Future<void> _save({bool keepTyping = false, bool memo = false}) async {
    if (!widget.store.loaded) return;
    final draft = _controller.text;
    final text = _controller.text.trim();
    if (text.isEmpty) {
      setState(() => _note = '言葉を書いてから、落として');
      return;
    }
    final lines = text
        .split(RegExp(r'[\r\n]+'))
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .toList();
    var split = false;
    if (lines.length > 1) {
      final choice = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          scrollable: true,
          title: const Text('どう落とす？'),
          content: Text(text, maxLines: 5, overflow: TextOverflow.ellipsis),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context), child: const Text('書き直す')),
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('そのまま1件'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text('行ごとに${lines.length}件'),
            ),
          ],
        ),
      );
      if (!mounted || choice == null || _controller.text.trim() != text) return;
      split = choice;
    }
    setState(() {
      _outbox.add((
        draft: draft,
        sent: widget.store.now(),
        texts: split ? lines : [text],
        memo: memo,
      ));
      _controller.clear();
      _note = null;
    });
    if (!_paused) unawaited(_flush());
    if (keepTyping && widget.isActive) {
      _focusNode.requestFocus();
    } else {
      _focusNode.unfocus();
    }
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  Future<void> _voice() async {
    final outcome = await NativeBridge.startVoiceInput();
    if (!mounted) return;
    switch (outcome.kind) {
      case VoiceOutcomeKind.text:
        // 認識結果は欄に入れるだけ。紙片になるのは、本人が落としたとき。
        final current = _controller.text;
        if (current.isEmpty) {
          _controller.text = outcome.text;
        } else if (outcome.text.isNotEmpty) {
          _controller.text = current.endsWith(' ')
              ? '$current${outcome.text}'
              : '$current ${outcome.text}';
        }
        _controller.selection =
            TextSelection.collapsed(offset: _controller.text.length);
        _focusNode.requestFocus();
      case VoiceOutcomeKind.unavailable:
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              '音声入力を使えませんでした。マイクと音声認識を許可すると使えます（許可は端末の設定アプリから変えられます）',
            ),
            duration: Duration(seconds: 6),
          ),
        );
      case VoiceOutcomeKind.cancelled:
        break;
    }
  }

  bool _restingToday(TaskNode task) {
    final r = task.proposalRejectedAt;
    if (r == null) return false;
    final t = widget.store.today();
    return r.year == t.year && r.month == t.month && r.day == t.day;
  }

  bool _canSelect(TaskNode task) =>
      !task.memo && task.status == TaskStatus.unplaced &&
      widget.store.pendingProposalFor(task.id) == null &&
      !_restingToday(task);

  void _enterSelection([String? firstId]) {
    _focusNode.unfocus();
    setState(() {
      _selecting = true;
      if (firstId != null && _canSelectId(firstId)) _selected.add(firstId);
    });
  }

  bool _canSelectId(String id) {
    final task = widget.store.data.taskById(id);
    return task != null && _canSelect(task);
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

  void _connect(Set<String> ids) {
    if (ids.isEmpty || widget.store.generating) {
      setState(() => _note = '今日つなげる言葉は、ないよ');
      return;
    }
    _exitSelection();
    widget.store.organizeTasks(ids);
    widget.onGoToGraph();
  }

  void _onScrapTap(TaskNode task) {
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
        onFix: widget.onGoToGraph,
        onShowGraph: widget.onGoToGraph,
      );
    } else {
      showTaskSheet(context, widget.store, task);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.store,
      builder: (context, _) {
        final loose =
            [
              for (final task in widget.store.tasks)
                if (!task.memo && task.status == TaskStatus.unplaced) task,
            ]..sort((a, b) {
              final c = b.createdAt.compareTo(a.createdAt);
              return c != 0 ? c : b.id.compareTo(a.id);
            });
        final memos = widget.store.tasks.where((t) => t.memo).toList().reversed.toList();
        final selectable = [
          for (final task in loose)
            if (_canSelect(task)) task.id,
        ];
        final showBar = widget.store.loaded && (_selecting || selectable.isNotEmpty);

        return LayoutBuilder(
          builder: (context, constraints) {
            final compact =
                constraints.maxHeight < 420 ||
                MediaQuery.textScalerOf(context).scale(1) > 1.5;
            final list = CustomScrollView(
              controller: _scroll,
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              slivers: [
                SliverToBoxAdapter(
                  child: Column(
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(left: 22, right: 6),
                        child: Row(
                          children: [
                            const Expanded(
                              child: Text(
                                'カオスtodo',
                                style: TextStyle(
                                  fontWeight: FontWeight.w700,
                                  color: kAccent,
                                ),
                              ),
                            ),
                            IconButton(
                              tooltip: '設定',
                              icon: const Icon(Icons.settings_outlined, color: kMuted),
                              onPressed: () => showAboutChaos(context, widget.store),
                            ),
                          ],
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(20, 0, 20, 0),
                        child: _DropWell(
                          controller: _controller,
                          focusNode: _focusNode,
                          onMemo: () => _save(memo: true),
                          onDrop: () => _save(),
                          onEnter: () => _save(keepTyping: true),
                          onVoice: _voice,
                        ),
                      ),
                      if (_outbox.isNotEmpty)
                        Semantics(
                          liveRegion: true,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 20,
                              vertical: 6,
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                if (_saving)
                                  const LinearProgressIndicator(semanticsLabel: '保存中'),
                                Text(_paused ? '未保存です。閉じる前にもう一度保存してください。' : '保存中…'),
                                for (final item in _outbox)
                                  SelectableText(
                                    '${item.memo ? "メモ" : "言葉"} · ${item.draft}',
                                  ),
                                if (_paused)
                                  FilledButton(
                                    onPressed: _flush,
                                    child: const Text('もう一度保存'),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      if (_note != null)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(24, 10, 24, 0),
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: Text(
                              _note!,
                              style: const TextStyle(fontSize: 14, color: kMuted),
                            ),
                          ),
                        ),
                      const SizedBox(height: 12),
                      if (widget.store.loaded &&
                          loose.isEmpty &&
                          memos.isEmpty &&
                          _outbox.isEmpty)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(24, 12, 24, 16),
                          child: widget.store.tasks.isEmpty
                              ? const Column(
                                  children: [
                                    CustomPaint(
                                      size: Size(172, 72),
                                      painter: _ThreadSketch(),
                                    ),
                                    SizedBox(height: 8),
                                    Text(
                                      '順番は、あとでいい。',
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                        fontSize: 20,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    SizedBox(height: 8),
                                    Text(
                                      '「牛乳を買う」も「旅に出たい」も、\n思いついたままに。',
                                      textAlign: TextAlign.center,
                                      style: TextStyle(color: kMuted),
                                    ),
                                  ],
                                )
                              : TextButton.icon(
                                  onPressed: widget.onGoToGraph,
                                  icon: const Icon(Icons.timeline),
                                  label: const Text('道の続きを見る'),
                                ),
                        ),
                      if (compact && showBar) _connectBar(selectable.length),
                    ],
                  ),
                ),
                if (memos.isNotEmpty && !_selecting)
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 20),
                      child: ExpansionTile(
                        initiallyExpanded: loose.isEmpty,
                        leading: const Icon(Icons.bookmark_outline),
                        title: Text('残しておくメモ  ${memos.length}'),
                        subtitle: const Text('整理や一歩の候補に含めません'),
                        children: [
                          for (final task in memos)
                            ListTile(
                              title: Text(task.text),
                              onTap: () => _onScrapTap(task),
                              trailing: IconButton(
                                tooltip: '整理する言葉に戻す',
                                icon: const Icon(Icons.unarchive_outlined),
                                onPressed: () => widget.store.setMemo(task, false),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                if (loose.isNotEmpty)
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(22, 0, 22, 8),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          _selecting ? 'つなぎたい言葉を選ぶ' : '落とした言葉  ${loose.length}',
                          style: const TextStyle(color: kMuted, fontSize: 14),
                        ),
                      ),
                    ),
                  ),
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
                  sliver: SliverList.separated(
                    itemCount: loose.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 8),
                    itemBuilder: (context, i) => _scrap(loose[i]),
                  ),
                ),
              ],
            );
            return Column(
              children: [
                Expanded(child: list),
                if (!compact && showBar) _connectBar(selectable.length),
              ],
            );
          },
        );
      },
    );
  }

  Widget _scrap(TaskNode task) {
    final selected = _selected.contains(task.id);
    final selectable = _canSelect(task);
    final hasProposal = widget.store.pendingProposalFor(task.id) != null;
    final resting = _restingToday(task);
    final hint = task.dateHint;
    final label = _scrapLabel(
      task,
      selected: _selecting && selected,
      hasProposal: hasProposal,
      resting: resting,
    );
    return Semantics(
      button: true,
      selected: _selecting && selected,
      label: label,
      excludeSemantics: true,
      enabled: !_selecting || selectable,
      onTap: !_selecting || selectable ? () => _onScrapTap(task) : null,
      child: Material(
        color: selected ? const Color(0xFFDDD4C6) : kCardBg,
        borderRadius: BorderRadius.circular(kScrapRadius),
        child: InkWell(
          borderRadius: BorderRadius.circular(kScrapRadius),
          onTap: () => _onScrapTap(task),
          onLongPress: () {
            if (!_selecting && selectable) _enterSelection(task.id);
          },
          child: Container(
            constraints: const BoxConstraints(minHeight: 48),
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(kScrapRadius),
              border: Border.all(
                color: selected ? kAccent : Colors.transparent,
                width: 2,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  task.text,
                  style: const TextStyle(fontSize: 16, height: 1.35, color: kInk),
                ),
                if (_selecting && !selectable)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      _unselectableReason(task),
                      style: const TextStyle(fontSize: 13, color: kMuted),
                    ),
                  ),
                if (!_selecting && (hasProposal || resting))
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      hasProposal ? '提案を確認中' : '今日はお休み',
                      style: const TextStyle(fontSize: 13, color: kMuted),
                    ),
                  ),
                if (hint != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      '${hint.month}月${hint.day}日',
                      style: const TextStyle(fontSize: 13, color: kMuted),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  String _scrapLabel(
    TaskNode task, {
    required bool selected,
    required bool hasProposal,
    required bool resting,
  }) {
    final state = selected
        ? '選んでいる'
        : hasProposal
            ? '提案を確認中'
            : resting
                ? '今日はお休み'
                : 'まだ落ちている';
    return '${task.text}、$state';
  }

  String _unselectableReason(TaskNode task) {
    if (task.status != TaskStatus.unplaced) return 'もう道に入っています';
    if (widget.store.pendingProposalFor(task.id) != null) {
      return '提案を確認中（先に決めてね）';
    }
    if (_restingToday(task)) return '今日は置かない（明日また選べます）';
    return '今は選べません';
  }

  Widget _connectBar(int selectableCount) {
    final count = _selected.length;
    final enabled = _selecting
        ? count > 0 && !widget.store.generating
        : selectableCount > 0 && !widget.store.generating;
    final label = _selecting ? '$count件をつなぐ' : 'つないで';
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: double.infinity,
            child: FilledButton(
              onPressed: enabled
                  ? () {
                      if (_selecting) {
                        _connect({..._selected});
                      } else {
                        final ids = <String>{
                          for (final task in widget.store.tasks)
                            if (_canSelect(task)) task.id,
                        };
                        _connect(ids);
                      }
                    }
                  : null,
              child: Text(label),
            ),
          ),
          TextButton(
            onPressed: _selecting ? _exitSelection : () => _enterSelection(),
            child: Text(_selecting ? 'やめる' : '一部だけ'),
          ),
        ],
      ),
    );
  }
}

class _DropWell extends StatelessWidget {
  const _DropWell({
    required this.controller,
    required this.focusNode,
    required this.onDrop,
    required this.onEnter,
    required this.onMemo,
    required this.onVoice,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final VoidCallback onDrop;
  final VoidCallback onEnter;
  final VoidCallback onMemo;
  final VoidCallback onVoice;

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 168),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: kCardBg,
          borderRadius: BorderRadius.circular(kWellRadius),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(8, 8, 8, 4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                controller: controller,
                focusNode: focusNode,
                autofocus: true,
                minLines: 2,
                maxLines: 6,
                textInputAction: TextInputAction.done,
                onEditingComplete: () => controller.clearComposing(),
                onSubmitted: (_) => onEnter(),
                style: const TextStyle(fontSize: 22, height: 1.35, color: kInk),
                decoration: const InputDecoration(
                  hintText: 'ここに落とす',
                  hintStyle: TextStyle(color: kMuted, fontSize: 22),
                  border: InputBorder.none,
                  enabledBorder: InputBorder.none,
                  focusedBorder: InputBorder.none,
                  contentPadding: EdgeInsets.fromLTRB(12, 12, 12, 0),
                ),
              ),
              Row(
                children: [
                  IconButton(
                    tooltip: '音声で入れる',
                    icon: const Icon(Icons.mic_none),
                    onPressed: onVoice,
                  ),
                  Flexible(
                    child: TextButton(
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                      ),
                      onPressed: onMemo,
                      child: const Text('メモに残す', textAlign: TextAlign.center),
                    ),
                  ),
                  const Spacer(),
                  IconButton.filled(
                    style: IconButton.styleFrom(
                      backgroundColor: kAccent,
                      foregroundColor: Colors.white,
                    ),
                    tooltip: '落とす',
                    icon: const Icon(Icons.arrow_downward),
                    onPressed: onDrop,
                  ),
                ],
              ),
              const Text('Enterで続けて入力', style: TextStyle(fontSize: 13, color: kMuted)),
            ],
          ),
        ),
      ),
    );
  }
}

/// 初回だけ、絡まった糸が一本の道になる様子を描く。

class _ThreadSketch extends CustomPainter {
  const _ThreadSketch();

  @override
  void paint(Canvas canvas, Size size) {
    final thread = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2
      ..color = kAccent;
    final strand = Path()
      ..moveTo(8, 45)
      ..cubicTo(20, 65, 68, 12, 38, 11)
      ..cubicTo(8, 10, 30, 72, 61, 56)
      ..cubicTo(93, 40, 35, 15, 43, 44)
      ..cubicTo(51, 70, 72, 20, 92, 30)
      ..cubicTo(123, 45, 131, 36, 164, 36);
    canvas.drawPath(strand, thread);
    for (final point in const [
      Offset(8, 45),
      Offset(92, 30),
      Offset(128, 37),
      Offset(164, 36),
    ]) {
      canvas.drawCircle(point, 5, Paint()..color = point.dx == 164 ? kAccent : kBg);
      canvas.drawCircle(point, 5, thread);
    }
  }

  @override
  bool shouldRepaint(_ThreadSketch oldDelegate) => false;
}

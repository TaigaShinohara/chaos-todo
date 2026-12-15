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
          ],
        ),
      ),
      bottomNavigationBar: NavigationBar(
        height: 80 * MediaQuery.textScalerOf(context).scale(1).clamp(1.0, 1.5),
        selectedIndex: _tab,
        onDestinationSelected: (i) => setState(() => _tab = i),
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

  void _save() {
    final text = _controller.text.trim();
    if (text.isEmpty) {
      setState(() => _note = '言葉を書いてから、落として');
      return;
    }
    widget.store.add(text);
    _controller.clear();
    // 欄に視線を残すと、落ちた紙片と「つないで」がキーボードの下に隠れる。
    _focusNode.unfocus();
    setState(() => _note = null);
    SemanticsService.sendAnnouncement(
      View.of(context),
      '落としたよ',
      TextDirection.ltr,
    );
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
      task.status == TaskStatus.unplaced &&
      widget.store.pendingProposalFor(task.id) == null &&
      !_restingToday(task);

  void _enterSelection([String? firstId]) {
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
        final loose = [
          for (final task in widget.store.tasks)
            if (task.status == TaskStatus.unplaced) task,
        ]..sort((a, b) {
            final c = b.createdAt.compareTo(a.createdAt);
            return c != 0 ? c : b.id.compareTo(a.id);
          });
        final selectable = [
          for (final task in loose)
            if (_canSelect(task)) task.id,
        ];
        final showBar = widget.store.loaded &&
            (_selecting || selectable.isNotEmpty);

        return Column(
          children: [
            Align(
              alignment: Alignment.centerRight,
              child: IconButton(
                tooltip: '設定',
                icon: const Icon(Icons.settings_outlined, color: kMuted),
                onPressed: () => showAboutChaos(context, widget.store),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 0),
              child: _DropWell(
                controller: _controller,
                focusNode: _focusNode,
                onDrop: _save,
                onVoice: _voice,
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
            if (!widget.store.loaded)
              const Spacer()
            else if (loose.isEmpty)
              const Spacer()
            else
              Expanded(
                child: ListView.separated(
                  padding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
                  itemCount: loose.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 8),
                  itemBuilder: (context, i) => _scrap(loose[i]),
                ),
              ),
            if (showBar) _connectBar(selectable.length),
          ],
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
                if (hasProposal || resting)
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
    required this.onVoice,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final VoidCallback onDrop;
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
                onSubmitted: (_) => onDrop(),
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
                  const Spacer(),
                  IconButton(
                    tooltip: '落とす',
                    icon: const Icon(Icons.arrow_downward),
                    onPressed: onDrop,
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

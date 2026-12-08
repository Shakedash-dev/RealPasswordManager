import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rps_core/rps_core.dart';
import 'package:rps_host/rps_host.dart';
import 'package:rps_ui/rps_ui.dart';

import '../controller.dart';
import '../secret_clipboard.dart';
import 'add_dialog.dart';
import 'entry_view.dart';
import 'pair_view.dart';
import 'settings_view.dart';
import 'widgets.dart';

enum _Page { entry, settings, pair }

/// The main window: secrets on the left, the selected one on the right.
class Shell extends StatefulWidget {
  final DesktopController controller;
  final SecretClipboard clipboard;
  const Shell({super.key, required this.controller, required this.clipboard});

  @override
  State<Shell> createState() => _ShellState();
}

class _ShellState extends State<Shell> {
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  String? _selected;
  var _page = _Page.entry;
  SecretType? _filter;

  DesktopController get c => widget.controller;

  @override
  void initState() {
    super.initState();
    // Not during the first build: these notify the overlay above us.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      c.refresh();
      if (c.paired) c.ping();
    });
  }

  @override
  void dispose() {
    _search.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  List<IndexEntry> get _visible {
    final q = _search.text.trim().toLowerCase();
    return [
      for (final e in c.entries)
        if ((_filter == null || e.type == _filter) &&
            (q.isEmpty ||
                e.label.toLowerCase().contains(q) ||
                (e.url ?? '').toLowerCase().contains(q) ||
                e.tags.any((t) => t.toLowerCase().contains(q))))
          e,
    ];
  }

  Future<void> _add() async {
    final e = await showAddDialog(context, c);
    if (e != null && mounted) {
      setState(() {
        _selected = e.id;
        _page = _Page.entry;
      });
      toast(
        context,
        'Saved "${e.label}". Back up this computer when you are done adding.',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: c,
      builder: (context, _) {
        if (!c.paired || _page == _Page.pair) {
          return Scaffold(
            body: PairView(
              controller: c,
              onCancel: c.paired
                  ? () => setState(() => _page = _Page.settings)
                  : null,
            ),
          );
        }
        final visible = _visible;
        final sel = c.entries.where((e) => e.id == _selected).firstOrNull;
        return CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.keyN, control: true): _add,
            const SingleActivator(LogicalKeyboardKey.keyF, control: true): () =>
                _searchFocus.requestFocus(),
          },
          child: Focus(
            autofocus: true,
            child: Scaffold(
              body: Row(
                children: [
                  _sidebar(context, visible),
                  VerticalDivider(
                    width: 1,
                    color: Theme.of(context).colorScheme.outlineVariant,
                  ),
                  Expanded(
                    child: Column(
                      children: [
                        _topBar(context),
                        Expanded(
                          child: _page == _Page.settings
                              ? SettingsView(
                                  controller: c,
                                  onRepair: () =>
                                      setState(() => _page = _Page.pair),
                                )
                              : sel == null
                              ? _empty(context)
                              : EntryView(
                                  key: ValueKey(sel.id),
                                  controller: c,
                                  clipboard: widget.clipboard,
                                  entry: sel,
                                ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _topBar(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final warn = c.backupStale || c.uncovered > 0;
    return Container(
      height: 72,
      padding: const EdgeInsets.symmetric(horizontal: 28),
      child: Row(
        children: [
          if (warn && _page != _Page.settings)
            Expanded(
              child: InkWell(
                key: const Key('banner'),
                borderRadius: BorderRadius.circular(12),
                onTap: () => setState(() => _page = _Page.settings),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.error
                        .withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.warning_amber_rounded,
                        color: Theme.of(context).colorScheme.error,
                        size: 20,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          c.uncovered > 0
                              ? '${c.uncovered} secrets are not in your recovery phrase.'
                              : 'New changes are not backed up yet.',
                          style: t.bodyMedium?.copyWith(
                            color: Theme.of(context).colorScheme.error,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      Text(
                        'Fix',
                        style: t.labelLarge?.copyWith(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            )
          else
            const Spacer(),
          const SizedBox(width: 16),
          FilledButton.icon(
            key: const Key('new'),
            onPressed: _add,
            style: FilledButton.styleFrom(minimumSize: const Size(64, 46)),
            icon: const Icon(Icons.add_rounded),
            label: const Text('New secret'),
          ),
        ],
      ),
    );
  }

  Widget _sidebar(BuildContext context, List<IndexEntry> visible) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final types = {for (final e in c.entries) e.type}.toList()
      ..sort((a, b) => a.index.compareTo(b.index));
    return SizedBox(
      width: 320,
      child: Container(
        color: cs.surfaceContainerHighest,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(22, 24, 22, 18),
              child: RpsLockup(size: 24),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: TextField(
                key: const Key('search'),
                controller: _search,
                focusNode: _searchFocus,
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(
                  hintText: 'Search  (Ctrl+F)',
                  prefixIcon: const Icon(Icons.search_rounded),
                  filled: true,
                  fillColor: cs.surface,
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(vertical: 12),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            ),
            if (types.length > 1)
              SizedBox(
                height: 48,
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
                  children: [
                    for (final ty in [null, ...types])
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: ChoiceChip(
                          label: Text(ty == null ? 'All' : typeName(ty)),
                          selected: _filter == ty,
                          showCheckmark: false,
                          visualDensity: VisualDensity.compact,
                          onSelected: (_) => setState(() => _filter = ty),
                        ),
                      ),
                  ],
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(22, 14, 22, 6),
              child: Text(
                '${visible.length} SECRET${visible.length == 1 ? '' : 'S'}',
                style: Rps.w(
                  Rps.text,
                  11.5,
                  700,
                  spacing: 1,
                  color: t.bodySmall?.color,
                ),
              ),
            ),
            Expanded(
              child: visible.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.all(22),
                      child: Text(
                        c.entries.isEmpty ? 'Nothing here yet.' : 'No match.',
                        style: t.bodySmall,
                      ),
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      itemCount: visible.length,
                      itemBuilder: (context, i) {
                        final e = visible[i];
                        final on = e.id == _selected && _page == _Page.entry;
                        return Padding(
                          padding: const EdgeInsets.only(bottom: 2),
                          child: Material(
                            color: on ? cs.surface : Colors.transparent,
                            borderRadius: BorderRadius.circular(12),
                            child: InkWell(
                              key: Key('entry-${e.label}'),
                              borderRadius: BorderRadius.circular(12),
                              onTap: () => setState(() {
                                _selected = e.id;
                                _page = _Page.entry;
                              }),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 10,
                                ),
                                child: Row(
                                  children: [
                                    TypeBadge(e.type, selected: on),
                                    const SizedBox(width: 12),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            e.label,
                                            style: t.titleSmall,
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                          Text(
                                            e.url ??
                                                (e.tags.isNotEmpty
                                                    ? e.tags
                                                          .map((x) => '#$x')
                                                          .join(' ')
                                                    : typeName(e.type)),
                                            style: t.bodySmall,
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                        ],
                                      ),
                                    ),
                                    if (e.release == Release.phoneOnly)
                                      Icon(
                                        Icons.phone_android_rounded,
                                        size: 16,
                                        color: cs.primary,
                                      ),
                                    if (!c.covered(e))
                                      Padding(
                                        padding: const EdgeInsets.only(left: 6),
                                        child: Icon(
                                          Icons.warning_amber_rounded,
                                          size: 16,
                                          color: Theme.of(context)
                                              .colorScheme
                                              .error,
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
            ),
            _phoneCard(context),
          ],
        ),
      ),
    );
  }

  Widget _phoneCard(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final r = c.reachable;
    final dot = r == null
        ? cs.outline
        : r
        ? Rps.green
        : Theme.of(context).colorScheme.error;
    return Container(
      margin: const EdgeInsets.all(12),
      padding: const EdgeInsets.fromLTRB(14, 10, 6, 10),
      decoration: BoxDecoration(
        color: cs.surface,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        children: [
          Container(
            width: 9,
            height: 9,
            decoration: BoxDecoration(color: dot, shape: BoxShape.circle),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  c.phone?.name ?? 'No phone',
                  key: const Key('phone-name'),
                  style: t.titleSmall,
                ),
                Text(
                  r == null
                      ? 'Not checked yet'
                      : r
                      ? 'Reachable'
                      : 'Not answering',
                  style: t.bodySmall,
                ),
              ],
            ),
          ),
          IconButton(
            key: const Key('open-settings'),
            tooltip: 'Recovery & backup',
            isSelected: _page == _Page.settings,
            onPressed: () => setState(() => _page = _Page.settings),
            icon: const Icon(Icons.shield_outlined),
          ),
        ],
      ),
    );
  }

  Widget _empty(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final none = c.entries.isEmpty;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SplitKeyLogo(size: 96, color: Theme.of(context).colorScheme.outline),
          const SizedBox(height: 16),
          Text(
            none ? 'Add your first secret' : 'Pick a secret',
            style: t.titleLarge,
          ),
          const SizedBox(height: 6),
          Text(
            none
                ? 'It is encrypted here and its key is locked on ${c.phone?.name}.'
                : 'Every secret needs ${c.phone?.name} to open.',
            style: t.bodyMedium,
          ),
          if (none) ...[
            const SizedBox(height: 20),
            FilledButton.icon(
              key: const Key('new-empty'),
              onPressed: _add,
              icon: const Icon(Icons.add_rounded),
              label: const Text('New secret'),
            ),
          ],
        ],
      ),
    );
  }
}

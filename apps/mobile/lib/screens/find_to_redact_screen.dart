import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/find_backend.dart';
import '../documents/viewer_backend.dart';
import '../src/rust/api/find.dart';
import '../src/rust/api/probe.dart';
import '../theme/tokens.dart';
import '../widgets/jacket.dart';
import '../widgets/paper.dart';
import '../widgets/screens.dart';
import '../widgets/tool_layouts.dart';

const whatIsFoundMessage = 'Names and addresses are not recognised, so type '
    'them above. Check every page before you share it.';

const nothingFoundMessage = 'That is not a promise that nothing is there. '
    'Check the pages yourself before you share the copy.';

const checkFindsMessage = 'Some may be missing and some may be wrong. Check '
    'the pages yourself before you share the copy.';

const moreFindsMessage = 'There is more than fits in this list. Black these '
    'out, then search the copy again.';

/// Pages the search could not read.
String unsearchedMessage(int pages, int of) {
  final all = pages == of;
  final which = all
      ? (of == 1 ? 'This page has' : 'These pages have')
      : (pages == 1 ? '1 page has' : '$pages pages have');
  return '$which no text to search, as in a scan. Draw boxes on '
      '${pages == 1 ? 'it' : 'them'} by hand.';
}

/// A kind of find, as a heading.
String findKindName(FindKind kind) => switch (kind) {
      FindKind.email => 'Email addresses',
      FindKind.phone => 'Phone numbers',
      FindKind.card => 'Card numbers',
      FindKind.bankAccount => 'Bank accounts (IBAN)',
      FindKind.socialSecurity => 'US social security numbers',
      FindKind.ipAddress => 'IP addresses',
      FindKind.words => 'Your own words',
    };

/// Why the search did not finish, in the user's words.
String findFailureReason(BridgeErrorKind kind) => switch (kind) {
      BridgeErrorKind.timedOut => 'This took too long and was stopped.',
      BridgeErrorKind.storage =>
        "There isn't enough space on this phone to search this PDF.",
      _ => 'Something went wrong while searching this PDF. You can still '
          'draw boxes by hand.',
    };

/// The user's own words, which commas separate.
List<String> ownWords(String typed) => {
      for (final words in typed.split(','))
        if (words.trim().isNotEmpty) words.trim(),
    }.toList();

/// Searches the PDF at [path] and lets the user choose which finds to black
/// out. Closes with the chosen finds, or `null` for none.
///
/// Suggestions only: nothing is blacked out here, and the boxes can still be
/// changed on the page.
class FindToRedactScreen extends ConsumerStatefulWidget {
  const FindToRedactScreen({super.key, required this.path});

  final String path;

  @override
  ConsumerState<FindToRedactScreen> createState() => _FindToRedactScreenState();
}

/// What the searches gave together.
typedef _Findings = ({
  List<PdfFind> finds,
  int pagesWithoutText,
  int pageCount,
  bool more,
});

class _FindToRedactScreenState extends ConsumerState<FindToRedactScreen> {
  static final _known = [
    for (final kind in FindKind.values)
      if (kind != FindKind.words) kind,
  ];

  final _kinds = {..._known};
  final _words = TextEditingController();
  ViewerCancel? _searching;
  _Findings? _findings;
  BridgeErrorKind? _failed;
  final _chosen = <PdfFind>{};

  @override
  void initState() {
    super.initState();
    _words.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _searching?.cancel();
    _words.dispose();
    super.dispose();
  }

  bool get _canSearch => _kinds.isNotEmpty || ownWords(_words.text).isNotEmpty;

  Future<void> _search() async {
    if (!_canSearch) return;
    FocusScope.of(context).unfocus();
    final cancel = ViewerCancel();
    setState(() {
      _searching = cancel;
      _failed = null;
    });
    _Findings? findings;
    BridgeErrorKind? failed;
    try {
      findings = await _searchFor(cancel);
    } on BridgeError catch (error) {
      if (error.kind != BridgeErrorKind.cancelled) failed = error.kind;
    }
    if (!mounted || !identical(_searching, cancel)) return;
    setState(() {
      _searching = null;
      _findings = findings;
      _failed = failed;
      _chosen
        ..clear()
        ..addAll(findings?.finds ?? const []);
    });
  }

  /// The ticked kinds in one search, then each of the user's own words.
  Future<_Findings> _searchFor(ViewerCancel cancel) async {
    final backend = ref.read(findBackendProvider);
    final kinds = {..._kinds};
    final finds = <PdfFind>{};
    var without = 0;
    var pages = 0;
    var more = false;
    for (final words in [
      if (kinds.isNotEmpty) null,
      ...ownWords(_words.text)
    ]) {
      final found = await backend.find(widget.path, cancel, words: words);
      finds.addAll(
        found.finds.where((find) => words != null || kinds.contains(find.kind)),
      );
      without = found.pagesWithoutText;
      pages = found.pageCount;
      more |= found.more;
    }
    return (
      finds: finds.toList(),
      pagesWithoutText: without,
      pageCount: pages,
      more: more,
    );
  }

  @override
  Widget build(BuildContext context) {
    final searching = _searching;
    final findings = _findings;
    if (searching != null) {
      return ToolWorking(
        tool: 'Find private words',
        status: 'Searching…',
        note: 'Every page is read on this phone.',
        path: widget.path,
        onCancel: searching.cancel,
      );
    }
    return PopScope(
      canPop: findings == null,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) setState(() => _findings = null);
      },
      child: findings == null ? _ask(context) : _found(context, findings),
    );
  }

  Widget _ask(BuildContext context) {
    final failed = _failed;
    return SheetScreen(
      title: 'Find private words',
      jacket: JacketBar(JacketAction('Search', _canSearch ? _search : null)),
      children: [
        const ThickRule(),
        for (final kind in _known)
          TickRow(
            title: findKindName(kind),
            on: _kinds.contains(kind),
            onChanged: (on) => setState(
              () => on ? _kinds.add(kind) : _kinds.remove(kind),
            ),
          ),
        const SizedBox(height: Space.xl),
        TextField(
          controller: _words,
          maxLength: maxFindCharacters,
          textInputAction: TextInputAction.search,
          // What someone wants hidden must not be learned by the keyboard.
          autocorrect: false,
          enableSuggestions: false,
          enableIMEPersonalizedLearning: false,
          onSubmitted: (_) => _search(),
          decoration: const InputDecoration(
            labelText: 'Your own words, with commas between',
            counterText: '',
          ),
        ),
        if (failed != null) Mistake(findFailureReason(failed)),
        const Hint(whatIsFoundMessage),
      ],
    );
  }

  Widget _found(BuildContext context, _Findings findings) {
    final finds = findings.finds;
    final notes = [
      if (findings.pagesWithoutText > 0)
        Hint(unsearchedMessage(findings.pagesWithoutText, findings.pageCount)),
      if (findings.more) const Hint(moreFindsMessage),
    ];
    if (finds.isEmpty) {
      return SheetScreen(
        title: 'Nothing found',
        jacket: JacketBar(
          JacketAction('Back to the pages', () => Navigator.of(context).pop()),
        ),
        children: [
          Semantics(liveRegion: true, child: const Text(nothingFoundMessage)),
          ...notes,
          LinkButton(
            'Search again',
            onPressed: () => setState(() => _findings = null),
            alignment: Alignment.centerLeft,
          ),
        ],
      );
    }
    final all = _chosen.length == finds.length;
    final groups = [
      for (final kind in FindKind.values)
        (
          kind,
          [
            for (final find in finds)
              if (find.kind == kind) find
          ]
        ),
    ]..removeWhere((group) => group.$2.isEmpty);
    return SheetScreen(
      title: '${finds.length} found',
      actions: [
        LinkButton(
          all ? 'Select none' : 'Select all',
          onPressed: () => setState(
            () => all ? _chosen.clear() : _chosen.addAll(finds),
          ),
        ),
      ],
      jacket: JacketBar(
        JacketAction(
          _chosen.isEmpty ? 'Black out' : 'Black out ${_chosen.length}',
          _chosen.isEmpty
              ? null
              : () => Navigator.of(context).pop([
                    for (final find in finds)
                      if (_chosen.contains(find)) find,
                  ]),
        ),
      ),
      slivers: [
        for (final (index, (kind, finds)) in groups.indexed) ...[
          SliverToBoxAdapter(
            child: SectionLabel(findKindName(kind), first: index == 0),
          ),
          SliverList.builder(
            itemCount: finds.length,
            itemBuilder: (context, index) {
              final find = finds[index];
              return TickRow(
                title: find.text,
                note: 'Page ${find.page}',
                on: _chosen.contains(find),
                onChanged: (on) => setState(
                  () => on ? _chosen.add(find) : _chosen.remove(find),
                ),
              );
            },
          ),
        ],
        SliverList.list(children: [const Hint(checkFindsMessage), ...notes]),
      ],
    );
  }
}

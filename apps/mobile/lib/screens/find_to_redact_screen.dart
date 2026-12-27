import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/find_backend.dart';
import '../documents/viewer_backend.dart';
import '../src/rust/api/find.dart';
import '../src/rust/api/probe.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';
import '../widgets/tool_status.dart';

const findSensitiveLabel = 'Find sensitive data';

const whatIsFoundMessage = 'Looks for email addresses, phone numbers, card '
    'numbers, IBANs, US social security numbers and IP addresses, and lets '
    'you choose which to black out. Names and addresses are not recognized: '
    'type them above.';

const nothingFoundMessage = 'Nothing was found. That is not a promise that '
    'nothing is there: check the pages yourself.';

const checkFindsMessage = 'Some may be missing and some may be wrong. Check '
    'the pages yourself before you share the redacted copy.';

const moreFindsMessage = 'There is more than fits in this list. Redact these, '
    'then search the redacted copy again.';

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
      FindKind.words => 'Your words',
    };

/// Why the search did not finish, in the user's words.
String findFailureReason(BridgeErrorKind kind) => switch (kind) {
      BridgeErrorKind.timedOut => 'This took too long and was stopped.',
      BridgeErrorKind.storage =>
        "There isn't enough space on this device to search this PDF.",
      _ => 'Something went wrong while searching this PDF. You can still '
          'draw boxes by hand.',
    };

/// Searches the PDF at [path] and lets the user choose which finds to black
/// out. Closes with the chosen finds, or `null` for none.
///
/// Suggestions only: nothing is redacted here, and the boxes can still be
/// changed on the page.
class FindToRedactScreen extends ConsumerStatefulWidget {
  const FindToRedactScreen({super.key, required this.path});

  final String path;

  @override
  ConsumerState<FindToRedactScreen> createState() => _FindToRedactScreenState();
}

class _FindToRedactScreenState extends ConsumerState<FindToRedactScreen> {
  final _words = TextEditingController();
  ViewerCancel? _searching;
  PdfFindings? _findings;
  BridgeErrorKind? _failed;
  final _chosen = <PdfFind>{};

  @override
  void dispose() {
    _searching?.cancel();
    _words.dispose();
    super.dispose();
  }

  Future<void> _search({String? words}) async {
    if (words != null && words.trim().isEmpty) return;
    FocusScope.of(context).unfocus();
    final cancel = ViewerCancel();
    setState(() {
      _searching = cancel;
      _findings = null;
      _failed = null;
      _chosen.clear();
    });
    PdfFindings? findings;
    BridgeErrorKind? failed;
    try {
      findings = await ref
          .read(findBackendProvider)
          .find(widget.path, cancel, words: words?.trim());
    } on BridgeError catch (error) {
      if (error.kind != BridgeErrorKind.cancelled) failed = error.kind;
    }
    if (!mounted || !identical(_searching, cancel)) return;
    setState(() {
      _searching = null;
      _findings = findings;
      _failed = failed;
      _chosen.addAll(findings?.finds ?? const []);
    });
  }

  void _choose(Iterable<PdfFind> finds, bool chosen) =>
      setState(() => chosen ? _chosen.addAll(finds) : _chosen.removeAll(finds));

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final searching = _searching;
    return Scaffold(
      backgroundColor: palette.background,
      appBar: AppBar(title: const Text('Find what to redact')),
      body: SafeArea(
        child: searching != null
            ? ToolStatus(
                busy: true,
                title: 'Searching…',
                body: 'Every page is read on this device.',
                action: TextButton(
                  style: TextButton.styleFrom(foregroundColor: palette.text),
                  onPressed: searching.cancel,
                  child: const Text('Cancel'),
                ),
              )
            : _ready(context),
      ),
    );
  }

  Widget _ready(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final findings = _findings;
    final failed = _failed;
    final note = text.bodySmall?.copyWith(color: palette.textSecondary);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: CustomScrollView(
            slivers: [
              SliverPadding(
                padding: const EdgeInsets.all(Space.lg),
                sliver: SliverList.list(children: [
                  TextField(
                    controller: _words,
                    maxLength: maxFindCharacters,
                    textInputAction: TextInputAction.search,
                    // What someone wants redacted must not be learned by
                    // the keyboard.
                    autocorrect: false,
                    enableSuggestions: false,
                    enableIMEPersonalizedLearning: false,
                    onSubmitted: (words) => _search(words: words),
                    decoration: InputDecoration(
                      labelText: 'Words to find, such as a name',
                      counterText: '',
                      border: const OutlineInputBorder(),
                      suffixIcon: IconButton(
                        tooltip: 'Search',
                        icon: const Icon(Icons.search),
                        onPressed: () => _search(words: _words.text),
                      ),
                    ),
                  ),
                  const SizedBox(height: Space.md),
                  OutlinedButton.icon(
                    onPressed: _search,
                    icon: const Icon(Icons.manage_search),
                    label: const Text(findSensitiveLabel),
                  ),
                  const SizedBox(height: Space.md),
                  if (failed != null)
                    Semantics(
                      liveRegion: true,
                      child: Text(
                        findFailureReason(failed),
                        style: text.bodyMedium,
                      ),
                    )
                  else if (findings == null)
                    Text(whatIsFoundMessage, style: note)
                  else ...[
                    Semantics(
                      liveRegion: true,
                      child: Text(
                        findings.finds.isEmpty
                            ? nothingFoundMessage
                            : checkFindsMessage,
                        style: text.bodyMedium,
                      ),
                    ),
                    if (findings.pagesWithoutText > 0) ...[
                      const SizedBox(height: Space.sm),
                      Text(
                        unsearchedMessage(
                          findings.pagesWithoutText,
                          findings.pageCount,
                        ),
                        style: note,
                      ),
                    ],
                    if (findings.more) ...[
                      const SizedBox(height: Space.sm),
                      Text(moreFindsMessage, style: note),
                    ],
                  ],
                ]),
              ),
              if (findings != null)
                for (final kind in FindKind.values)
                  ..._group(
                    context,
                    kind,
                    [
                      for (final find in findings.finds)
                        if (find.kind == kind) find,
                    ],
                  ),
            ],
          ),
        ),
        if (findings != null && findings.finds.isNotEmpty)
          Padding(
            padding: const EdgeInsets.all(Space.lg),
            child: FilledButton(
              onPressed: _chosen.isEmpty
                  ? null
                  : () => Navigator.of(context).pop([
                        for (final find in findings.finds)
                          if (_chosen.contains(find)) find,
                      ]),
              child: Text('Mark ${_chosen.length} for redaction'),
            ),
          ),
      ],
    );
  }

  List<Widget> _group(
      BuildContext context, FindKind kind, List<PdfFind> finds) {
    if (finds.isEmpty) return const [];
    final text = Theme.of(context).textTheme;
    final chosen = finds.where(_chosen.contains).length;
    return [
      SliverToBoxAdapter(
        child: CheckboxListTile(
          controlAffinity: ListTileControlAffinity.leading,
          tristate: true,
          value: chosen == 0 ? false : (chosen == finds.length ? true : null),
          onChanged: (_) => _choose(finds, chosen != finds.length),
          title: Text(
            '${findKindName(kind)} (${finds.length})',
            style: text.titleMedium,
          ),
        ),
      ),
      SliverList.builder(
        itemCount: finds.length,
        itemBuilder: (context, index) {
          final find = finds[index];
          return CheckboxListTile(
            contentPadding:
                const EdgeInsets.only(left: Space.xxxl, right: Space.lg),
            controlAffinity: ListTileControlAffinity.leading,
            value: _chosen.contains(find),
            onChanged: (value) => _choose([find], value ?? false),
            title:
                Text(find.text, maxLines: 2, overflow: TextOverflow.ellipsis),
            subtitle: Text('Page ${find.page}'),
          );
        },
      ),
    ];
  }
}

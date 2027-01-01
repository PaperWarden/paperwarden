import 'package:flutter/material.dart';

import '../documents/document_copy.dart';
import '../src/rust/api/document.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';

/// What the user must be told about a document that opened: a repair, and
/// content that was not run. Shows nothing when there is nothing to tell.
///
/// Each notice is a short paragraph that a screen reader reads as a whole and
/// announces when it appears.
class DocumentNotices extends StatelessWidget {
  const DocumentNotices(this.notices, {super.key, this.color});

  final List<DocumentNotice> notices;

  /// The text colour, where the notice is not on a sheet.
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final notRun = [
      for (final notice in notices)
        if (notice != DocumentNotice.repaired) notice,
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (notices.contains(DocumentNotice.repaired))
          _Notice(title: repairedTitle, body: repairedBody, color: color),
        if (notRun.isNotEmpty)
          _Notice(
            title: notRunTitle,
            body: notRunIntro,
            items: [for (final notice in notRun) notRunItem(notice)],
            color: color,
          ),
      ],
    );
  }
}

class _Notice extends StatelessWidget {
  const _Notice({
    required this.title,
    required this.body,
    this.items = const [],
    this.color,
  });

  final String title;
  final String body;
  final List<String> items;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final ink = color ?? context.palette.text;
    final style = text.bodySmall?.copyWith(color: ink);
    return Padding(
      padding: const EdgeInsets.only(top: Space.lg),
      child: MergeSemantics(
        child: Semantics(
          liveRegion: true,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Semantics(
                header: true,
                child: Text(
                  title,
                  style: text.labelLarge?.copyWith(color: ink),
                ),
              ),
              Text(body, style: style),
              for (final item in items) Text('•  $item', style: style),
            ],
          ),
        ),
      ),
    );
  }
}

import 'package:flutter/material.dart';

import '../theme/palette.dart';
import '../theme/tokens.dart';

/// A tool's state with nothing else to show: busy, done or failed.
class ToolStatus extends StatelessWidget {
  const ToolStatus({
    super.key,
    required this.title,
    this.body,
    this.icon,
    this.busy = false,
    this.action,
  });

  final String title;
  final String? body;
  final IconData? icon;
  final bool busy;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(Space.lg),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (busy)
              const CircularProgressIndicator()
            else if (icon != null)
              ExcludeSemantics(
                child: Icon(icon, size: 40, color: palette.textSecondary),
              ),
            const SizedBox(height: Space.lg),
            Semantics(
              liveRegion: true,
              child: Text(
                title,
                textAlign: TextAlign.center,
                style: text.titleMedium?.copyWith(color: palette.text),
              ),
            ),
            if (body != null) ...[
              const SizedBox(height: Space.sm),
              Text(
                body!,
                textAlign: TextAlign.center,
                style: text.bodyMedium?.copyWith(color: palette.textSecondary),
              ),
            ],
            if (action != null) ...[
              const SizedBox(height: Space.lg),
              action!,
            ],
          ],
        ),
      ),
    );
  }
}

import 'package:flutter/material.dart';

import '../theme/palette.dart';
import '../theme/tokens.dart';

/// An icon-and-label shortcut placed on a brand-red [HeroCard].
///
/// A [comingSoon] action keeps its full-contrast label, dims its icon, adds a
/// "Coming soon" caption and cannot be opened (`PRODUCT_INVARIANTS.md` 12).
/// [notHere] does the same with its own caption, for what this platform lacks.
class QuickAction extends StatelessWidget {
  const QuickAction({
    super.key,
    required this.icon,
    required this.label,
    this.onTap,
    this.comingSoon = false,
    this.notHere,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onTap;
  final bool comingSoon;

  /// Why the action cannot be opened on this platform, or null if it can.
  final String? notHere;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final off = notHere ?? (comingSoon ? 'Coming soon' : null);
    final enabled = off == null && onTap != null;

    return MergeSemantics(
      child: Semantics(
        button: true,
        enabled: enabled,
        child: InkWell(
          onTap: enabled ? onTap : null,
          borderRadius: BorderRadius.circular(Radii.control),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: Space.sm),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Opacity(
                  opacity: off != null ? 0.6 : 1,
                  child: Icon(icon, color: palette.onBrand, size: 30),
                ),
                const SizedBox(height: Space.sm),
                Text(
                  label,
                  style: text.labelLarge?.copyWith(color: palette.onBrand),
                ),
                if (off != null)
                  Text(
                    off,
                    textAlign: TextAlign.center,
                    style: text.labelSmall?.copyWith(color: palette.onBrand),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

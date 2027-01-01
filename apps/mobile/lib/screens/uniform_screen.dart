import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../theme/app_theme.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';
import '../theme/uniform_provider.dart';
import '../widgets/jacket.dart';
import '../widgets/screens.dart';
import '../widgets/shapes.dart';

/// Six cloths for the app and its icon. The screen wears the one that is
/// tapped; nothing changes elsewhere until it is used.
class UniformScreen extends ConsumerStatefulWidget {
  const UniformScreen({super.key});

  @override
  ConsumerState<UniformScreen> createState() => _UniformScreenState();
}

class _UniformScreenState extends ConsumerState<UniformScreen> {
  late Uniform _chosen = ref.read(uniformProvider);

  Future<void> _use() async {
    final navigator = Navigator.of(context);
    await ref.read(uniformProvider.notifier).select(_chosen);
    if (mounted) navigator.pop();
  }

  @override
  Widget build(BuildContext context) {
    final night = Theme.of(context).brightness == Brightness.dark;
    return AnimatedTheme(
      data: night ? AppTheme.dark(_chosen) : AppTheme.light(_chosen),
      duration: Motion.of(context, Motion.arrive),
      child: Builder(builder: _sheet),
    );
  }

  Widget _sheet(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return SheetScreen(
      title: 'Your uniform',
      jacket: JacketBar(JacketAction('Use this uniform', _use)),
      children: [
        Container(
          height: 172,
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(color: context.palette.text, width: 2),
            ),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              const ExcludeSemantics(
                child: ClipRect(
                  child: SizedBox(
                    width: 150,
                    height: 170,
                    child: OverflowBox(
                      alignment: Alignment.topCenter,
                      maxHeight: double.infinity,
                      child: DressedPage(
                        width: 150,
                        jacket: true,
                        badge: false,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: Space.xxl),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.only(bottom: Space.lg),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      AppIconPicture(_chosen, size: 72),
                      const SizedBox(height: Space.sm),
                      Text('App icon', style: text.titleSmall),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: Space.lg),
        for (final uniform in Uniform.values)
          Padding(
            padding: const EdgeInsets.only(bottom: Space.xs),
            child: _Strip(
              uniform,
              chosen: uniform == _chosen,
              onTap: () => setState(() => _chosen = uniform),
            ),
          ),
      ],
    );
  }
}

/// A strip of cloth: the field, the lapel and the jacket, cut with pinking
/// shears.
class _Strip extends StatelessWidget {
  const _Strip(this.uniform, {required this.chosen, required this.onTap});

  final Uniform uniform;
  final bool chosen;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return MergeSemantics(
      child: Semantics(
        inMutuallyExclusiveGroup: true,
        checked: chosen,
        child: ClipPath(
          clipper: const _Pinked(),
          child: Material(
            color: uniform.jacket,
            child: InkWell(
              onTap: onTap,
              child: IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Container(
                      width: 72,
                      color: uniform.field,
                      child: chosen
                          ? Icon(Icons.check, color: uniform.jacket)
                          : null,
                    ),
                    Container(width: 12, color: uniform.lapel),
                    Expanded(
                      child: Container(
                        constraints: const BoxConstraints(minHeight: 50),
                        padding: const EdgeInsets.only(left: 28, right: 24),
                        alignment: Alignment.centerLeft,
                        // "Chosen" goes under the name in very large text.
                        child: SizedBox(
                          width: double.infinity,
                          child: Wrap(
                            alignment: WrapAlignment.spaceBetween,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Text(
                                uniform.label,
                                style: text.titleMedium
                                    ?.copyWith(color: Colors.white),
                              ),
                              if (chosen)
                                ExcludeSemantics(
                                  child: Text(
                                    'Chosen',
                                    style: text.bodySmall
                                        ?.copyWith(color: Colors.white),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// A zigzag right edge.
class _Pinked extends CustomClipper<Path> {
  const _Pinked();

  static const _depth = 6.0;
  static const _tooth = 12.0;

  @override
  Path getClip(Size size) {
    final path = Path()
      ..moveTo(0, 0)
      ..lineTo(size.width, 0);
    for (var y = 0.0; y < size.height; y += _tooth) {
      path
        ..lineTo(size.width - _depth, y + _tooth / 2)
        ..lineTo(size.width, y + _tooth);
    }
    return path
      ..lineTo(0, size.height)
      ..close();
  }

  @override
  bool shouldReclip(_Pinked old) => false;
}

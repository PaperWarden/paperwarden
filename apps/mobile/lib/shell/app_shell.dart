import 'package:flutter/material.dart';

import '../platform_support.dart';
import '../screens/papers_screen.dart';
import '../screens/scan_screen.dart';
import '../screens/tools_screen.dart';
import '../theme/tokens.dart';
import '../widgets/jacket.dart';

/// The app's two standing places, Papers and Tools, over the jacket, whose
/// badge scans.
///
/// They stand side by side, as their names do on the jacket, and the one
/// chosen slides in. Both stay mounted, so switching keeps scroll positions.
/// Back goes from Tools to Papers before it leaves the app.
class AppShell extends StatefulWidget {
  const AppShell({super.key});

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell>
    with SingleTickerProviderStateMixin {
  var _tools = false;

  /// 0 at Papers, 1 at Tools.
  late final _at = AnimationController(vsync: this);

  @override
  void dispose() {
    _at.dispose();
    super.dispose();
  }

  void _show({required bool tools}) {
    if (tools == _tools) return;
    setState(() => _tools = tools);
    _at.animateTo(
      tools ? 1 : 0,
      duration: Motion.of(context, Motion.arrive),
      curve: Curves.easeOutCubic,
    );
  }

  void _scan() => Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => const ScanScreen()),
      );

  Widget _place(double place, Widget child) => AnimatedBuilder(
        animation: _at,
        child: RepaintBoundary(child: child),
        builder: (context, child) {
          final away = place - _at.value;
          final gone = away.abs() >= 1;
          return Offstage(
            offstage: gone,
            child: TickerMode(
              enabled: !gone,
              child: FractionalTranslation(
                translation: Offset(away, 0),
                child: child,
              ),
            ),
          );
        },
      );

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: !_tools,
        onPopInvokedWithResult: (popped, _) {
          if (!popped) _show(tools: false);
        },
        child: Scaffold(
          // The sheets go on behind the jacket.
          extendBody: true,
          resizeToAvoidBottomInset: false,
          body: Stack(
            fit: StackFit.expand,
            children: [
              _place(0, const PapersScreen()),
              _place(1, const ToolsScreen()),
            ],
          ),
          bottomNavigationBar: JacketTabs(
            tools: _tools,
            onPapers: () => _show(tools: false),
            onTools: () => _show(tools: true),
            onScan: hasEngineService ? _scan : null,
            ground: Colors.transparent,
          ),
        ),
      );
}

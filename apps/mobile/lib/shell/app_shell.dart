import 'package:flutter/material.dart';

import '../platform_support.dart';
import '../screens/papers_screen.dart';
import '../screens/scan_screen.dart';
import '../screens/tools_screen.dart';
import '../widgets/jacket.dart';

/// The app's two standing places, Papers and Tools, over the jacket, whose
/// badge opens the scanner.
///
/// Both stay mounted, so switching keeps scroll positions. Back goes from
/// Tools to Papers before it leaves the app.
class AppShell extends StatefulWidget {
  const AppShell({super.key});

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  var _tools = false;

  void _show({required bool tools}) => setState(() => _tools = tools);

  void _scan() => Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => const ScanScreen()),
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
          body: IndexedStack(
            index: _tools ? 1 : 0,
            children: const [PapersScreen(), ToolsScreen()],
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

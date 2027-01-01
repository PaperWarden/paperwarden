import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'lock/lock_gate.dart';
import 'shell/app_shell.dart';
import 'theme/app_theme.dart';
import 'theme/text_size_provider.dart';
import 'theme/theme_mode_provider.dart';
import 'theme/uniform_provider.dart';

/// Root widget. Follows the system light or dark setting unless the user
/// picks one in Settings. Needs a [ProviderScope] above it (see `main.dart`).
class PaperWardenApp extends ConsumerWidget {
  const PaperWardenApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final uniform = ref.watch(uniformProvider);
    final textSize = ref.watch(textSizeProvider);
    return LockGate(
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        title: 'PaperWarden',
        theme: AppTheme.light(uniform),
        darkTheme: AppTheme.dark(uniform),
        themeMode: ref.watch(themeModeProvider),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: textSize.over(MediaQuery.textScalerOf(context)),
          ),
          child: LockCover(child: child!),
        ),
        home: const AppShell(),
      ),
    );
  }
}

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app_info.dart';
import '../documents/convert_backend.dart';
import '../history/history.dart';
import '../library/library.dart';
import '../lock/app_lock.dart';
import '../lock/pin_setup_screen.dart';
import '../platform_support.dart';
import '../settings/app_storage.dart';
import '../settings/backup_flow.dart';
import '../settings/picture_format.dart';
import '../theme/text_size_provider.dart';
import '../theme/theme_mode_provider.dart';
import '../settings/tool_pages.dart';
import '../theme/tokens.dart';
import '../theme/uniform_provider.dart';
import '../widgets/paper.dart';
import '../widgets/screens.dart';
import '../widgets/shapes.dart';
import '../widgets/tool_layouts.dart' show formatSize;
import 'history_screen.dart';
import 'privacy_policy_screen.dart';
import 'uniform_screen.dart';

/// Everything that can be set: the uniform, the look, App Lock, what is
/// remembered (ADR-0006, ADR-0009), storage and the settings backup (#64).
class SettingsScreen extends ConsumerWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final uniform = ref.watch(uniformProvider);
    final themeMode = ref.watch(themeModeProvider);
    final textSize = ref.watch(textSizeProvider);
    final format = ref.watch(pictureFormatProvider);
    void open(Widget screen) => Navigator.of(context).push(
          MaterialPageRoute<void>(builder: (_) => screen),
        );
    return SheetScreen(
      title: 'Settings',
      children: [
        const SectionLabel('Uniform', first: true),
        PaperRow(
          leading: AppIconPicture(uniform),
          title: uniform.label,
          note: 'Colours and app icon',
          link: 'Change',
          onTap: () => open(const UniformScreen()),
        ),
        const SectionLabel('Look'),
        PaperRow(
          title: 'Theme',
          link: themeMode.label,
          onTap: () => _choose(
            context,
            'Theme',
            ThemeMode.values,
            themeMode,
            (mode) => mode.label,
            ref.read(themeModeProvider.notifier).select,
          ),
        ),
        PaperRow(
          title: 'Text size',
          link: textSize.label,
          onTap: () => _choose(
            context,
            'Text size',
            TextSize.values,
            textSize,
            (size) => size.label,
            ref.read(textSizeProvider.notifier).select,
            note: 'If your phone is set to larger text, that is used.',
          ),
        ),
        const SectionLabel('Security'),
        const _LockSettings(),
        const SectionLabel('Tools'),
        TickRow(
          title: "Show each tool's page first",
          note: 'Without it, a tool asks for a file or opens the camera at '
              'once',
          on: ref.watch(toolPagesProvider),
          onChanged: ref.read(toolPagesProvider.notifier).select,
        ),
        PaperRow(
          title: 'Picture format',
          note: 'What Convert starts with',
          link: format.label,
          onTap: () => _choose(
            context,
            'Picture format',
            PictureFormat.values,
            format,
            (format) => format.label,
            ref.read(pictureFormatProvider.notifier).select,
          ),
        ),
        const SectionLabel('Files and history'),
        const _LibrarySettings(),
        const _HistorySettings(),
        const SectionLabel('Storage'),
        const _StorageSettings(),
        const SectionLabel('Backup and about'),
        _LinksRow('Settings backup', [
          ('Save', () => exportSettings(context, ref)),
          ('Restore', () => importSettings(context, ref)),
        ]),
        _LinksRow('Version $appVersion', [
          (
            'Licences',
            () => showLicensePage(
                  context: context,
                  applicationName: 'PaperWarden',
                  applicationVersion: appVersion,
                ),
          ),
          ('Privacy', () => open(const PrivacyPolicyScreen())),
        ]),
        const Hint('PaperWarden has no internet access and never uploads your '
            'documents.'),
      ],
    );
  }

  /// Offers [values] on a short sheet.
  static Future<void> _choose<T>(
    BuildContext context,
    String title,
    List<T> values,
    T current,
    String Function(T) label,
    void Function(T) select, {
    String? note,
  }) =>
      showPaperSheet<void>(
        context,
        title: title,
        note: note,
        children: (sheet) => [
          for (final value in values)
            ChoiceRow(
              title: label(value),
              chosen: value == current,
              line: value != values.last,
              onTap: () {
                Navigator.of(sheet).pop();
                select(value);
              },
            ),
        ],
      );
}

/// A row with more than one thing to do.
class _LinksRow extends StatelessWidget {
  const _LinksRow(this.title, this.links);

  final String title;
  final List<(String, VoidCallback)> links;

  @override
  Widget build(BuildContext context) {
    final large = largeText(context);
    final buttons = [
      for (final (label, onPressed) in links)
        Padding(
          padding: large
              ? const EdgeInsets.only(right: Space.xl)
              : const EdgeInsets.only(left: Space.md),
          child: LinkButton(
            label,
            onPressed: onPressed,
            alignment: large ? Alignment.centerLeft : Alignment.centerRight,
          ),
        ),
    ];
    if (!large) return PaperRow(title: title, trailing: buttons);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        PaperRow(title: title, line: false),
        Wrap(children: buttons),
        const Divider(),
      ],
    );
  }
}

/// App Lock: the PIN, and fingerprint or face unlock where the device has it.
class _LockSettings extends ConsumerWidget {
  const _LockSettings();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final lock = ref.watch(appLockProvider);
    if (!lock.available) {
      return const PaperRow(
        title: 'App Lock',
        note: 'App Lock is unavailable right now.',
      );
    }
    void open(PinTask task) => Navigator.of(context).push(
          MaterialPageRoute<bool>(builder: (_) => PinSetupScreen(task: task)),
        );
    final biometric = ref.watch(biometricAvailableProvider).value ?? false;
    final notifier = ref.read(appLockProvider.notifier);
    return Column(
      children: [
        TickRow(
          title: 'App Lock',
          // iOS has no counterpart to Android's screenshot block yet (#132).
          note: Theme.of(context).platform == TargetPlatform.iOS
              ? 'Ask for a PIN to open the app. It does not encrypt your '
                  'files.'
              : 'Ask for a PIN to open the app, and keep it out of '
                  'screenshots. It does not encrypt your files.',
          on: lock.enabled,
          onChanged: (_) => open(lock.enabled ? PinTask.remove : PinTask.set),
        ),
        if (lock.enabled) ...[
          if (biometric || lock.biometric)
            TickRow(
              title: 'Biometric Unlock',
              note: 'Anyone whose fingerprint or face this phone knows can '
                  'open the app',
              on: lock.biometric,
              onChanged: notifier.setBiometric,
            ),
          PaperRow(
            title: 'PIN',
            link: 'Change',
            onTap: () => open(PinTask.change),
          ),
        ],
      ],
    );
  }
}

/// Whether PDFs the user opens or makes are remembered (ADR-0009).
class _LibrarySettings extends ConsumerWidget {
  const _LibrarySettings();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final library = ref.watch(libraryProvider).value;
    final available =
        canListPapers && ref.watch(libraryBackendProvider) != null;
    if (library == null || !available) return const SizedBox.shrink();
    Future<void> toggle(bool on) async {
      if (!on && library.documents.isNotEmpty) {
        final forget = await askOnPaper(
          context,
          title: 'Forget your papers?',
          message: 'This empties the list of papers, folders included. The '
              'files themselves are not deleted.',
          yes: 'Forget',
          no: 'Cancel',
        );
        if (forget != true) return;
      }
      await ref.read(libraryProvider.notifier).setEnabled(on);
    }

    return TickRow(
      title: 'Remember files',
      note: 'Where they are, not copies. PaperWarden may read them again to '
          'show their first page.',
      on: library.enabled,
      onChanged: toggle,
    );
  }
}

/// The job history controls (ADR-0006). The core enforces them: with history
/// off nothing is recorded, and with names off none is stored.
class _HistorySettings extends ConsumerWidget {
  const _HistorySettings();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final history = ref.watch(historyProvider);
    final notifier = ref.read(historyProvider.notifier);
    return switch (history) {
      AsyncData(:final value) => Column(
          children: [
            TickRow(
              title: 'Keep job history',
              note: 'Which tools you used, and when',
              on: value.enabled,
              onChanged: notifier.setEnabled,
            ),
            TickRow(
              title: 'Include file names',
              note: 'In job history. Turning this off also removes names '
                  'already saved.',
              on: value.fileNames,
              onChanged: value.enabled ? notifier.setFileNames : null,
            ),
            PaperRow(
              title: 'Job history',
              link: value.count == 0 ? null : 'View',
              value: value.count == 0 ? 'No entries' : null,
              onTap: value.count == 0
                  ? null
                  : () => Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => const HistoryScreen(),
                        ),
                      ),
            ),
          ],
        ),
      AsyncError() => const PaperRow(
          title: 'Job history',
          note: 'History settings are unavailable right now.',
        ),
      _ => const PaperRow(title: 'Job history', value: 'Loading…'),
    };
  }
}

/// What the app keeps on the device, and removing its temporary files.
class _StorageSettings extends ConsumerWidget {
  const _StorageSettings();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final use = ref.watch(storageUseProvider).value;
    return Column(
      children: [
        PaperRow(
          title: 'Storage used',
          note: 'Papers you saved are not counted',
          value: use == null ? '' : formatSize(use.total),
        ),
        PaperRow(
          title: 'Temporary files',
          note: use == null ? null : formatSize(use.temporary),
          link: 'Clear',
          onTap: () => _clear(context, ref),
        ),
      ],
    );
  }

  static Future<void> _clear(BuildContext context, WidgetRef ref) async {
    await ref.read(appStorageProvider).clearTemporary();
    if (!context.mounted) return;
    ref.invalidate(storageUseProvider);
    say(context, 'Temporary files removed');
  }
}

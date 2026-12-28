import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app_info.dart';
import '../documents/convert_backend.dart';
import '../history/history.dart';
import '../library/library.dart';
import '../lock/app_lock.dart';
import '../lock/pin_setup_screen.dart';
import '../settings/app_storage.dart';
import '../settings/backup_flow.dart';
import '../settings/picture_format.dart';
import '../theme/palette.dart';
import '../theme/theme_mode_provider.dart';
import '../theme/tokens.dart';
import '../widgets/grouped_list.dart';
import '../widgets/page_scaffold.dart';
import '../widgets/section_heading.dart';
import 'history_screen.dart';
import 'merge_screen.dart' show formatSize;
import 'privacy_policy_screen.dart';

/// Settings tab.
///
/// The theme (kept in the settings database), the job history controls
/// (#63), App Lock, the settings backup (#64), Convert's picture format, the
/// storage used, the version and the privacy policy.
class SettingsScreen extends ConsumerWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final themeMode = ref.watch(themeModeProvider);
    final pictureFormat = ref.watch(pictureFormatProvider);
    return PageScaffold(
      title: 'Settings',
      showBrandBar: false,
      children: [
        const _LocalOnlyCard(),
        const SectionHeading('Security'),
        const _LockSettings(),
        const SectionHeading('History'),
        const _HistorySettings(),
        const SizedBox(height: Space.md),
        const _LibrarySettings(),
        const SectionHeading('Appearance'),
        GroupedList(children: [
          ListRow(
            title: 'Theme',
            value: themeMode.label,
            onTap: () => _choose(
              context,
              ThemeMode.values,
              themeMode,
              (mode) => mode.label,
              ref.read(themeModeProvider.notifier).select,
            ),
          ),
        ]),
        const SectionHeading('Backup'),
        GroupedList(children: [
          ListRow(
            title: exportTitle,
            subtitle: exportSubtitle,
            onTap: () => exportSettings(context, ref),
          ),
          ListRow(
            title: importTitle,
            subtitle: importSubtitle,
            onTap: () => importSettings(context, ref),
          ),
        ]),
        const SectionHeading('Export'),
        GroupedList(children: [
          ListRow(
            title: 'Default picture format',
            subtitle: 'What Convert starts with',
            value: pictureFormat.label,
            onTap: () => _choose(
              context,
              PictureFormat.values,
              pictureFormat,
              (format) => format.label,
              ref.read(pictureFormatProvider.notifier).select,
            ),
          ),
        ]),
        const SectionHeading('Storage'),
        const _StorageSettings(),
        const SectionHeading('About'),
        GroupedList(children: [
          ListRow(
            title: 'Version',
            value: appVersion,
            onTap: () => showAboutDialog(
              context: context,
              applicationName: 'PaperWarden',
              applicationVersion: appVersion,
            ),
          ),
          ListRow(
            title: 'Open-source licenses',
            onTap: () => showLicensePage(
              context: context,
              applicationName: 'PaperWarden',
              applicationVersion: appVersion,
            ),
          ),
          ListRow(
            title: 'Privacy policy',
            onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(
              builder: (_) => const PrivacyPolicyScreen(),
            )),
          ),
        ]),
      ],
    );
  }

  /// Offers [values] in a sheet.
  static Future<void> _choose<T>(
    BuildContext context,
    List<T> values,
    T current,
    String Function(T) label,
    void Function(T) select,
  ) {
    return showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: RadioGroup<T>(
          groupValue: current,
          onChanged: (value) {
            if (value != null) select(value);
            Navigator.of(sheetContext).pop();
          },
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final value in values)
                RadioListTile<T>(value: value, title: Text(label(value))),
            ],
          ),
        ),
      ),
    );
  }
}

/// Whether PDFs the user opens or makes are remembered (ADR-0009).
class _LibrarySettings extends ConsumerWidget {
  const _LibrarySettings();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final library = ref.watch(libraryProvider).value;
    final available = ref.watch(libraryBackendProvider) != null;
    if (library == null || !available) return const SizedBox.shrink();
    Future<void> toggle() async {
      if (library.enabled && library.documents.isNotEmpty) {
        final off = await showDialog<bool>(
          context: context,
          builder: (dialog) => AlertDialog(
            title: const Text('Forget your files?'),
            content: const Text(
              'This empties the list in Files, folders included. The files '
              'themselves are not deleted.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialog).pop(false),
                child: const Text('Cancel'),
              ),
              TextButton(
                onPressed: () => Navigator.of(dialog).pop(true),
                child: const Text('Forget'),
              ),
            ],
          ),
        );
        if (off != true) return;
      }
      await ref.read(libraryProvider.notifier).setEnabled(!library.enabled);
    }

    return GroupedList(children: [
      ListRow(
        title: 'Remember files',
        subtitle: 'List PDFs you open or make in Files. PaperWarden keeps '
            'their names and may read them again, but keeps no copies.',
        trailing: Switch(value: library.enabled, onChanged: (_) => toggle()),
        onTap: toggle,
      ),
    ]);
  }
}

/// App Lock: the PIN, and fingerprint or face unlock where the device has it.
class _LockSettings extends ConsumerWidget {
  const _LockSettings();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final lock = ref.watch(appLockProvider);
    if (!lock.available) {
      return const GroupedList(children: [
        ListRow(
          title: 'App Lock',
          subtitle: 'App Lock is unavailable right now.',
        ),
      ]);
    }
    void open(PinTask task) => Navigator.of(context).push(
          MaterialPageRoute<bool>(builder: (_) => PinSetupScreen(task: task)),
        );
    void toggle() => open(lock.enabled ? PinTask.remove : PinTask.set);
    final biometric = ref.watch(biometricAvailableProvider).value ?? false;
    final notifier = ref.read(appLockProvider.notifier);
    return GroupedList(children: [
      ListRow(
        title: 'App Lock',
        // iOS has no counterpart to Android's screenshot block yet (#132).
        subtitle: Theme.of(context).platform == TargetPlatform.iOS
            ? 'Ask for a PIN to open the app. It does not encrypt your files.'
            : 'Ask for a PIN to open the app, and keep it out of '
                'screenshots. It does not encrypt your files.',
        trailing: Switch(value: lock.enabled, onChanged: (_) => toggle()),
        onTap: toggle,
      ),
      if (lock.enabled) ...[
        ListRow(title: 'Change PIN', onTap: () => open(PinTask.change)),
        if (biometric || lock.biometric)
          ListRow(
            title: 'Biometric Unlock',
            subtitle: 'Anyone whose fingerprint or face this phone knows can '
                'open the app',
            trailing: Switch(
              value: lock.biometric,
              onChanged: notifier.setBiometric,
            ),
            onTap: () => notifier.setBiometric(!lock.biometric),
          ),
      ],
    ]);
  }
}

/// What the app keeps on the device, and removing its temporary files.
class _StorageSettings extends ConsumerWidget {
  const _StorageSettings();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final use = ref.watch(storageUseProvider).value;
    return GroupedList(children: [
      ListRow(
        title: 'Storage used',
        subtitle: 'Settings, history and temporary files. Documents you '
            'saved are not counted.',
        value: use == null ? '' : formatSize(use.total),
      ),
      ListRow(
        title: 'Clear cache',
        subtitle: 'Remove temporary files',
        value: use == null ? '' : formatSize(use.temporary),
        onTap: () => _clear(context, ref),
      ),
    ]);
  }

  static Future<void> _clear(BuildContext context, WidgetRef ref) async {
    await ref.read(appStorageProvider).clearTemporary();
    if (!context.mounted) return;
    ref.invalidate(storageUseProvider);
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(const SnackBar(content: Text('Temporary files removed')));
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
      AsyncData(:final value) => GroupedList(children: [
          ListRow(
            title: 'Keep job history',
            subtitle: 'Remember which tools you used and when, on this '
                'device only.',
            trailing: Switch(
              value: value.enabled,
              onChanged: notifier.setEnabled,
            ),
            onTap: () => notifier.setEnabled(!value.enabled),
          ),
          ListRow(
            title: 'Include file names',
            subtitle: 'Show which file each job used. Turning this off also '
                'removes names already saved.',
            trailing: Switch(
              value: value.fileNames,
              onChanged: value.enabled ? notifier.setFileNames : null,
            ),
            onTap: value.enabled
                ? () => notifier.setFileNames(!value.fileNames)
                : null,
          ),
          ListRow(
            title: 'View history',
            onTap: value.count == 0
                ? null
                : () => Navigator.of(context).push(MaterialPageRoute<void>(
                      builder: (_) => const HistoryScreen(),
                    )),
          ),
          ListRow(
            title: 'Clear history',
            subtitle: switch (value.count) {
              0 => 'No entries',
              1 => '1 entry',
              final count => '$count entries',
            },
            onTap: value.count == 0
                ? null
                : () => _confirmClear(context, notifier),
          ),
        ]),
      AsyncError() => const GroupedList(children: [
          ListRow(
            title: 'Job history',
            subtitle: 'History settings are unavailable right now.',
          ),
        ]),
      _ => const GroupedList(children: [
          ListRow(title: 'Job history', subtitle: 'Loading…'),
        ]),
    };
  }

  static Future<void> _confirmClear(
    BuildContext context,
    HistoryNotifier notifier,
  ) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Clear job history?'),
        content: const Text(
          'This removes every entry from this device for good.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Clear'),
          ),
        ],
      ),
    );
    if (confirmed != true) {
      return;
    }
    await notifier.clear();
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Job history cleared')),
      );
    }
  }
}

class _LocalOnlyCard extends StatelessWidget {
  const _LocalOnlyCard();

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: palette.surface,
        borderRadius: BorderRadius.circular(Radii.card),
        border: Border.all(color: palette.outline),
      ),
      child: Padding(
        padding: const EdgeInsets.all(Space.lg),
        child: MergeSemantics(
          child: Row(
            children: [
              DecoratedBox(
                decoration: BoxDecoration(
                  color: palette.brandFill,
                  borderRadius: BorderRadius.circular(Radii.control),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(Space.md),
                  child: Icon(
                    Icons.verified_user_outlined,
                    color: palette.onBrand,
                    size: 28,
                  ),
                ),
              ),
              const SizedBox(width: Space.lg),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Local-only processing', style: text.titleMedium),
                    const SizedBox(height: Space.xs),
                    Text(
                      'PaperWarden does not upload your documents.',
                      style: text.bodySmall
                          ?.copyWith(color: palette.textSecondary),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

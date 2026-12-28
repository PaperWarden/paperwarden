import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/document_copy.dart';
import '../documents/document_picker.dart';
import '../documents/ocr_backend.dart';
import '../documents/viewer_backend.dart';
import '../library/library.dart';
import '../src/rust/api/probe.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';
import '../widgets/tool_status.dart';
import 'merge_screen.dart' show saveFailedMessage, savedMessage;

/// The core the OCR screen uses. Tests override it.
final ocrBackendProvider = Provider<OcrBackend>((ref) => CoreOcrBackend());

/// Picks PNG and JPEG images. Tests override it.
final imagePickerProvider = Provider<DocumentPicker>(
  (ref) => DocumentPicker(types: imageTypes),
);

/// Below this mean confidence, the text is flagged as possibly wrong.
const lowConfidence = 60;

/// Shown while recognising.
const readingTitle = 'Reading the text…';

/// Shown when recognition found nothing.
const noTextTitle = 'No text found';

/// Shown next to text recognised with low confidence.
const lowConfidenceNotice =
    'Some of this text may be wrong. A sharper, straighter photo in good '
    'light reads better.';

/// Shown after copying.
const copiedMessage = 'Copied';

/// The name offered when saving: "receipt.txt" for "receipt.jpg".
String textFileName(String? picked) {
  var stem = picked ?? 'Text';
  final dot = stem.lastIndexOf('.');
  if (dot > 0) stem = stem.substring(0, dot);
  if (stem.trim().isEmpty) stem = 'Text';
  return '$stem.txt';
}

/// Why recognition did not finish, in the user's words.
String ocrFailureReason(BridgeErrorKind kind) => switch (kind) {
      BridgeErrorKind.refused =>
        "This file isn't a PNG or JPEG image PaperWarden can read, or it is "
            'too large.',
      BridgeErrorKind.timedOut => 'Reading took too long and was stopped.',
      BridgeErrorKind.storage =>
        "There isn't enough space on this device to read this image.",
      _ => "Something went wrong while reading this image. Try another one.",
    };

/// Recognises the printed text in a photo or scan (#116).
///
/// The picked image is a private copy (#89), released when another is
/// picked or the screen closes. Recognition runs through the job runner: the
/// file's type is checked first, and the image is decoded and read by
/// Tesseract in the isolated service, never in the app. The text stays on
/// screen until the user copies or saves it.
class OcrScreen extends ConsumerStatefulWidget {
  const OcrScreen({super.key});

  @override
  ConsumerState<OcrScreen> createState() => _OcrScreenState();
}

sealed class _Phase {
  const _Phase();
}

final class _Choosing extends _Phase {
  const _Choosing();
}

final class _Reading extends _Phase {
  const _Reading(this.cancel);
  final ViewerCancel cancel;
}

final class _Read extends _Phase {
  const _Read(this.result);
  final RecognizedText result;
}

final class _Failed extends _Phase {
  const _Failed(this.kind);
  final BridgeErrorKind kind;
}

class _OcrScreenState extends ConsumerState<OcrScreen> {
  _Phase _phase = const _Choosing();
  PickedPdf? _image;
  var _picking = false;
  var _saving = false;

  /// Read once: `dispose` still needs it, and `ref` is gone by then.
  late final OcrBackend _backend;

  @override
  void initState() {
    super.initState();
    _backend = ref.read(ocrBackendProvider);
  }

  @override
  void dispose() {
    final phase = _phase;
    if (phase is _Reading) phase.cancel.cancel();
    _image?.release();
    super.dispose();
  }

  void _show(String message) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));

  /// Picks an image and reads it at once.
  Future<void> _pick() async {
    setState(() => _picking = true);
    final result = await ref.read(imagePickerProvider).pick();
    if (!mounted) {
      if (result is PickedPdf) result.release();
      return;
    }
    setState(() => _picking = false);
    switch (result) {
      case PickedPdf():
        _image?.release();
        _image = result;
        await _read(result);
      case PickCancelled():
        break;
      case PickFailed(:final reason):
        _show(pickFailureMessage(reason));
    }
  }

  Future<void> _read(PickedPdf image) async {
    final cancel = ViewerCancel();
    setState(() => _phase = _Reading(cancel));
    _Phase next;
    try {
      next = _Read(await _backend.recognize(image.path, cancel));
    } on BridgeError catch (error) {
      next = error.kind == BridgeErrorKind.cancelled
          ? const _Choosing()
          : _Failed(error.kind);
    }
    if (!mounted) return;
    setState(() => _phase = next);
  }

  Future<void> _copy(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) _show(copiedMessage);
  }

  Future<void> _save(String text) async {
    setState(() => _saving = true);
    String? message;
    try {
      if (await _backend.saveText(text, textFileName(_image?.name))) {
        message = savedMessage;
        noteSaved(ref, 'Recognize text', textFileName(_image?.name),
            pdf: false);
      }
    } on PlatformException {
      message = saveFailedMessage;
    }
    if (!mounted) return;
    setState(() => _saving = false);
    if (message != null) _show(message);
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final phase = _phase;
    return Scaffold(
      backgroundColor: palette.background,
      appBar: AppBar(title: const Text('Recognize text')),
      body: SafeArea(
        child: switch (phase) {
          _Choosing() => _choose(context),
          _Reading(:final cancel) => ToolStatus(
              busy: true,
              title: readingTitle,
              body: 'This can take up to a minute for a large photo.',
              action: TextButton(
                style: TextButton.styleFrom(foregroundColor: palette.text),
                onPressed: cancel.cancel,
                child: const Text('Cancel'),
              ),
            ),
          _Read(:final result) => result.text.trim().isEmpty
              ? ToolStatus(
                  icon: Icons.search_off,
                  title: noTextTitle,
                  body: 'PaperWarden reads printed text. Try a sharper photo, '
                      'taken straight on, with the text filling more of it.',
                  action: OutlinedButton(
                    onPressed: _picking ? null : _pick,
                    child: const Text('Choose another image'),
                  ),
                )
              : _text(context, result),
          _Failed(:final kind) => ToolStatus(
              icon: Icons.error_outline,
              title: "Couldn't read this image",
              body: ocrFailureReason(kind),
              action: OutlinedButton(
                onPressed: _picking ? null : _pick,
                child: const Text('Choose another image'),
              ),
            ),
        },
      ),
    );
  }

  Widget _choose(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.all(Space.lg),
            children: [
              Text(
                'Choose a photo or scan (PNG or JPEG) with printed text. '
                'PaperWarden reads it on this device and shows the text to '
                'copy or save. English text reads best.',
                style: text.bodyMedium?.copyWith(color: palette.textSecondary),
              ),
              const SizedBox(height: Space.xl),
              Icon(Icons.document_scanner_outlined,
                  size: 48, color: palette.textSecondary),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.all(Space.lg),
          child: FilledButton.icon(
            onPressed: _picking ? null : _pick,
            icon: const Icon(Icons.image_outlined),
            label: const Text('Choose image'),
          ),
        ),
      ],
    );
  }

  Widget _text(BuildContext context, RecognizedText result) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final name = _image?.name;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.all(Space.lg),
            children: [
              if (name != null) ...[
                Text(
                  name,
                  overflow: TextOverflow.ellipsis,
                  style: text.titleMedium?.copyWith(color: palette.text),
                ),
                const SizedBox(height: Space.sm),
              ],
              if (result.confidence < lowConfidence) ...[
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.info_outline,
                        size: 20, color: palette.textSecondary),
                    const SizedBox(width: Space.sm),
                    Expanded(
                      child: Text(
                        lowConfidenceNotice,
                        style: text.bodyMedium
                            ?.copyWith(color: palette.textSecondary),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: Space.md),
              ],
              Card(
                color: palette.surface,
                margin: EdgeInsets.zero,
                child: Padding(
                  padding: const EdgeInsets.all(Space.lg),
                  child: SelectableText(
                    result.text.trimRight(),
                    style: text.bodyLarge?.copyWith(color: palette.text),
                  ),
                ),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(Space.lg, 0, Space.lg, Space.lg),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () => _copy(result.text.trimRight()),
                      icon: const Icon(Icons.copy),
                      label: const Text('Copy'),
                    ),
                  ),
                  const SizedBox(width: Space.md),
                  Expanded(
                    child: FilledButton.icon(
                      onPressed:
                          _saving ? null : () => _save(result.text.trimRight()),
                      icon: const Icon(Icons.save_alt),
                      label: const Text('Save as text'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: Space.sm),
              TextButton(
                style: TextButton.styleFrom(foregroundColor: palette.text),
                onPressed: _picking ? null : _pick,
                child: const Text('Choose another image'),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

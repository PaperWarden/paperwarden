import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/document_picker.dart';
import '../documents/ocr_backend.dart';
import '../documents/security_copy.dart' show nameSays;
import '../documents/viewer_backend.dart';
import '../library/library.dart';
import '../src/rust/api/probe.dart';
import '../theme/tokens.dart';
import '../widgets/file_picking.dart';
import '../widgets/jacket.dart';
import '../widgets/paper.dart';
import '../widgets/screens.dart';
import '../widgets/tool_drawing.dart';
import '../widgets/tool_layouts.dart';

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

const noTextMessage = 'The photo may be blurred or too dark. Try again in '
    'even light, close to the page.';

/// Shown under text recognised with low confidence.
const lowConfidenceLead = 'Some of this may be wrong.';
const lowConfidenceNotice = 'Check it against the picture.';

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
        "There isn't enough space on this phone to read this image.",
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

class _OcrScreenState extends ConsumerState<OcrScreen> with PicksFile {
  _Phase _phase = const _Choosing();
  PickedPdf? _image;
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

  /// Takes or picks an image and reads it at once.
  Future<void> _pick({bool camera = false}) async {
    final image =
        await pickFile(picker: ref.read(imagePickerProvider), photo: camera);
    if (image == null) return;
    _image?.release();
    _image = image;
    await _read(image);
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
    if (mounted) say(context, copiedMessage);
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
    if (message != null) say(context, message);
  }

  JacketAction get _camera => JacketAction(
        'Take photo',
        picking ? null : () => _pick(camera: true),
      );

  JacketAction get _choose =>
      JacketAction(useImageLabel, picking ? null : _pick);

  @override
  Widget build(BuildContext context) => switch (_phase) {
        _Choosing() => ToolStart(
            title: 'Read text',
            message: 'Turns the printed words in a photo into text you can '
                'copy or save. English reads best.',
            drawing: ToolDrawing.readText,
            action: _camera,
            second: _choose,
          ),
        _Reading(:final cancel) => ToolWorking(
            tool: 'Read text',
            status: readingTitle,
            note: 'This can take up to a minute for a large photo.',
            onCancel: cancel.cancel,
          ),
        _Read(:final result) => result.text.trim().isEmpty
            ? ToolStart(
                title: noTextTitle,
                message: noTextMessage,
                drawing: ToolDrawing.readText,
                failed: true,
                action: _camera,
                second: _choose,
              )
            : _text(result),
        _Failed(:final kind) => ToolStart(
            title: "Couldn't read this image",
            message: ocrFailureReason(kind),
            drawing: ToolDrawing.readText,
            failed: true,
            action: _camera,
            second: _choose,
          ),
      };

  Widget _text(RecognizedText result) {
    final image = _image;
    final words = result.text.trimRight();
    return SheetScreen(
      title: 'Read text',
      actions: [LinkButton('Copy', onPressed: () => _copy(words))],
      jacket: JacketBar(
        JacketAction('Save', _saving ? null : () => _save(words)),
      ),
      children: [
        if (image != null)
          PaperRow(
            page: true,
            leading: const PageSlot(),
            title: image.name ?? 'Photo',
            maxLines: 2,
            note: [
              if (image.name != null) nameSays(image.name),
              formatSize(image.size),
            ].join(' · '),
            link: 'Change',
            onTap: picking ? null : _pick,
          ),
        const SizedBox(height: Space.xl),
        SelectableText(words, style: Theme.of(context).textTheme.bodyLarge),
        if (result.confidence < lowConfidence)
          const Remark(lowConfidenceLead, lowConfidenceNotice),
      ],
    );
  }
}

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/convert_backend.dart';
import '../documents/document_copy.dart';
import '../documents/document_picker.dart';
import '../documents/viewer_backend.dart';
import '../library/library.dart';
import '../src/rust/api/probe.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';
import '../widgets/tool_status.dart';
import 'images_to_pdf_screen.dart';
import 'merge_screen.dart' show formatSize, saveFailedMessage, savedMessage;
import '../settings/picture_format.dart';
import 'ocr_screen.dart' show imagePickerProvider;
import 'viewer_screen.dart' show documentPickerProvider;

final convertBackendProvider =
    Provider<ConvertBackend>((ref) => CoreConvertBackend());

/// The most pages one conversion turns into pictures or text: each page is
/// its own job in the service.
const maxConvertPages = 500;

/// How much of the text the screen shows; all of it is saved.
const textPreviewLength = 4000;

/// What Convert can do (#126).
enum ConvertKind {
  pdfToPictures(
    Icons.photo_library_outlined,
    'PDF to pictures',
    'Each page as a PNG or JPEG',
  ),
  pdfToText(
    Icons.notes_outlined,
    'PDF to text',
    'The text of every page as a .txt file',
  ),
  pictureToPicture(
    Icons.image_outlined,
    'Picture to PNG or JPEG',
    'Change the format or make it smaller',
  );

  const ConvertKind(this.icon, this.title, this.subtitle);
  final IconData icon;
  final String title;
  final String subtitle;
}

/// How large PDF pages are drawn: the longest side in pixels.
enum PageSize {
  small(1200, 'Small', 'Up to 1200 pixels: for sharing and screens.'),
  medium(2000, 'Medium', 'Up to 2000 pixels: sharp on any screen.'),
  large(3500, 'Large', 'Up to 3500 pixels: about 300 dpi, for printing.');

  const PageSize(this.pixels, this.label, this.description);
  final int pixels;
  final String label;
  final String description;
}

/// How large a converted picture may be: its longest side, 0 for as it is.
enum PictureSize {
  original(0, 'Original', 'The same size as it is now.'),
  large(2048, '2048 px', 'No side longer than 2048 pixels.'),
  small(1024, '1024 px', 'No side longer than 1024 pixels: small to send.');

  const PictureSize(this.pixels, this.label, this.description);
  final int pixels;
  final String label;
  final String description;
}

const officeMessage = 'Word, Excel and PowerPoint files are not supported '
    'yet: PaperWarden has no engine for them that runs safely on this '
    'device without the Internet.';

const pictureNote = 'Location and camera details are removed, and the '
    'picture is turned the right way up. Transparent areas become white.';

const noTextMessage = 'This PDF has no text to read: its pages may be '
    'scanned pictures. Recognize text can read a photo or a scan.';

String tooManyPagesMessage(int pages) => 'This PDF has $pages pages. Convert '
    'works on up to $maxConvertPages at a time: use Extract pages to split '
    'it first.';

/// Why a conversion did not finish, in the user's words.
String convertFailureReason(BridgeErrorKind kind) => switch (kind) {
      BridgeErrorKind.refused =>
        "This file isn't one PaperWarden can open, is protected by a "
            'password, or is too large.',
      BridgeErrorKind.unreadable => "PaperWarden couldn't read this file.",
      BridgeErrorKind.timedOut => 'This took too long and was stopped.',
      BridgeErrorKind.storage =>
        "There isn't enough space on this device for the result.",
      _ => 'Something went wrong, and nothing was saved. Your file was not '
          'changed.',
    };

/// "Lease" from "Lease.pdf"; "Document" if nothing is left.
String fileStem(String? name) {
  var stem = name ?? '';
  final dot = stem.lastIndexOf('.');
  if (dot > 0) stem = stem.substring(0, dot);
  stem = stem.trim();
  return stem.isEmpty ? 'Document' : stem;
}

/// "Lease - page 07.png": pages numbered with as many digits as the last.
String pagePictureName(String stem, int page, int pages, PictureFormat format) {
  final digits = '$pages'.length.clamp(2, 4);
  final number = '$page'.padLeft(digits, '0');
  return '$stem - page $number.${extensionOf(format)}';
}

/// The text of each page, in order, a blank line between pages.
String joinPages(List<String> pages) =>
    [for (final page in pages) page.trimRight()].join('\n\n').trim();

/// The Convert tool (#126): PDF pages to pictures or text, and pictures to
/// PNG or JPEG, with the engines PaperWarden already runs in its isolated
/// service. Images to PDF has its own screen; Office formats are not
/// offered.
class ConvertScreen extends ConsumerStatefulWidget {
  const ConvertScreen({super.key});

  @override
  ConsumerState<ConvertScreen> createState() => _ConvertScreenState();
}

sealed class _Phase {
  const _Phase();
}

final class _Choosing extends _Phase {
  const _Choosing();
}

final class _Options extends _Phase {
  const _Options();
}

final class _Working extends _Phase {
  const _Working(this.cancel, this.title, this.body);
  final ViewerCancel cancel;
  final String title;
  final String body;
}

final class _PicturesDone extends _Phase {
  const _PicturesDone(this.pictures);
  final List<ResultPdf> pictures;
}

final class _TextDone extends _Phase {
  const _TextDone(this.file, this.text, this.pages);
  final ResultPdf? file;
  final String text;
  final int pages;
}

final class _PictureDone extends _Phase {
  const _PictureDone(this.picture);
  final ResultPdf picture;
}

final class _Failed extends _Phase {
  const _Failed(this.title, this.message);
  final String title;
  final String message;
}

class _ConvertScreenState extends ConsumerState<ConvertScreen> {
  _Phase _phase = const _Choosing();
  ConvertKind _kind = ConvertKind.pdfToPictures;
  PickedPdf? _file;
  var _picking = false;
  var _saving = false;

  late PictureFormat _format;
  var _pageSize = PageSize.medium;
  var _pictureSize = PictureSize.original;

  late final ConvertBackend _backend;

  @override
  void initState() {
    super.initState();
    _backend = ref.read(convertBackendProvider);
    _format = ref.read(pictureFormatProvider);
  }

  @override
  void dispose() {
    _leave(_phase);
    _file?.release();
    super.dispose();
  }

  /// Stops what [phase] runs and deletes what it made.
  void _leave(_Phase phase) {
    switch (phase) {
      case _Working(:final cancel):
        cancel.cancel();
      case _PicturesDone(:final pictures):
        pictures.forEach(_backend.discard);
      case _TextDone(:final file):
        if (file != null) _backend.discard(file);
      case _PictureDone(:final picture):
        _backend.discard(picture);
      default:
        break;
    }
  }

  void _go(_Phase phase) {
    _leave(_phase);
    setState(() => _phase = phase);
  }

  void _show(String message) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));

  String get _stem => fileStem(_file?.name);

  Future<void> _choose(ConvertKind kind) async {
    final picker = kind == ConvertKind.pictureToPicture
        ? ref.read(imagePickerProvider)
        : ref.read(documentPickerProvider);
    setState(() => _picking = true);
    final result = await picker.pick();
    if (!mounted) {
      if (result is PickedPdf) result.release();
      return;
    }
    setState(() => _picking = false);
    switch (result) {
      case PickedPdf():
        _file?.release();
        _file = result;
        _kind = kind;
        if (kind == ConvertKind.pdfToText) {
          await _readText();
        } else {
          _go(const _Options());
        }
      case PickCancelled():
        break;
      case PickFailed(:final reason):
        _show(pickFailureMessage(reason));
    }
  }

  Future<void> _convert() => switch (_kind) {
        ConvertKind.pdfToPictures => _drawPages(),
        ConvertKind.pdfToText => _readText(),
        ConvertKind.pictureToPicture => _convertPicture(),
      };

  void _progress(ViewerCancel cancel, String title, String body) {
    if (mounted && !cancel.isCancelled) {
      setState(() => _phase = _Working(cancel, title, body));
    }
  }

  /// Ends a job: shows [next], or goes back to the options if it was
  /// cancelled. What a cancelled or unmounted job made is deleted.
  void _finish(ViewerCancel cancel, _Phase next, {required _Phase back}) {
    if (!mounted || cancel.isCancelled) {
      _leave(next);
      if (mounted) setState(() => _phase = back);
      return;
    }
    setState(() => _phase = next);
  }

  _Failed _failed(String title, BridgeErrorKind kind) =>
      _Failed(title, convertFailureReason(kind));

  Future<void> _drawPages() async {
    final file = _file;
    if (file == null) return;
    final cancel = ViewerCancel();
    final format = _format;
    final size = _pageSize.pixels;
    _progress(cancel, 'Converting…', 'Page 1');
    final pictures = <ResultPdf>[];
    _Phase next;
    try {
      var pages = 1;
      for (var page = 1; page <= pages; page++) {
        if (cancel.isCancelled) break;
        final drawn =
            await _backend.pagePicture(file.path, page, size, format, cancel);
        pictures.add(drawn.picture);
        pages = drawn.pageCount;
        if (pages > maxConvertPages) {
          throw _TooManyPages(pages);
        }
        if (page < pages) {
          _progress(cancel, 'Converting…', 'Page ${page + 1} of $pages');
        }
      }
      next = _PicturesDone(pictures);
    } on _TooManyPages catch (error) {
      pictures.forEach(_backend.discard);
      next = _Failed("Couldn't convert this PDF", error.message);
    } on BridgeError catch (error) {
      pictures.forEach(_backend.discard);
      next = error.kind == BridgeErrorKind.cancelled
          ? const _Options()
          : _failed("Couldn't convert this PDF", error.kind);
    }
    _finish(cancel, next, back: const _Options());
  }

  Future<void> _readText() async {
    final file = _file;
    if (file == null) return;
    final cancel = ViewerCancel();
    _progress(cancel, 'Reading the text…', 'Page 1');
    final texts = <String>[];
    _Phase next;
    try {
      var pages = 1;
      for (var page = 1; page <= pages; page++) {
        if (cancel.isCancelled) break;
        final read = await _backend.pageText(file.path, page, cancel);
        texts.add(read.text);
        pages = read.pageCount;
        if (pages > maxConvertPages) throw _TooManyPages(pages);
        if (page < pages) {
          _progress(cancel, 'Reading the text…', 'Page ${page + 1} of $pages');
        }
      }
      final text = joinPages(texts);
      next = _TextDone(
        text.isEmpty ? null : await _backend.textFile(text),
        text,
        texts.length,
      );
    } on _TooManyPages catch (error) {
      next = _Failed("Couldn't read this PDF", error.message);
    } on BridgeError catch (error) {
      next = error.kind == BridgeErrorKind.cancelled
          ? const _Choosing()
          : _failed("Couldn't read this PDF", error.kind);
    }
    _finish(cancel, next, back: const _Choosing());
  }

  Future<void> _convertPicture() async {
    final file = _file;
    if (file == null) return;
    final cancel = ViewerCancel();
    _progress(cancel, 'Converting…', 'Decoded and written again on its own.');
    _Phase next;
    try {
      final picture = await _backend.convertImage(
        file.path,
        _format,
        _pictureSize.pixels,
        cancel,
      );
      next = _PictureDone(picture);
    } on BridgeError catch (error) {
      next = error.kind == BridgeErrorKind.cancelled
          ? const _Options()
          : _failed("Couldn't convert this picture", error.kind);
    }
    _finish(cancel, next, back: const _Options());
  }

  Future<void> _savePictures(List<ResultPdf> pictures) async {
    setState(() => _saving = true);
    String? message;
    try {
      final saved = await _backend.saveAll(
        [
          for (final (index, picture) in pictures.indexed)
            (
              file: picture,
              name: pagePictureName(_stem, index + 1, pictures.length, _format),
            ),
        ],
        mimeTypeOf(_format),
      );
      if (saved != null) {
        message = saved == 1 ? 'Saved 1 picture' : 'Saved $saved pictures';
        noteSaved(
          ref,
          'Convert',
          saved == 1
              ? pagePictureName(_stem, 1, pictures.length, _format)
              : '$saved pictures',
          pdf: false,
        );
      }
    } on SaveAllFailed catch (error) {
      message = 'Saving stopped after ${error.saved} of ${pictures.length} '
          'pictures. Check there is space on the device, then try again.';
    } on PlatformException {
      message = saveFailedMessage;
    }
    if (!mounted) return;
    setState(() => _saving = false);
    if (message != null) _show(message);
  }

  Future<void> _saveOne(ResultPdf file, String name, String mimeType) async {
    setState(() => _saving = true);
    String? message;
    try {
      if (await _backend.save(file, name, mimeType)) {
        message = savedMessage;
        noteSaved(ref, 'Convert', name, pdf: false);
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
      appBar: AppBar(title: const Text('Convert')),
      body: SafeArea(
        child: switch (phase) {
          _Choosing() => _choosing(context),
          _Options() => _options(context),
          _Working(:final cancel, :final title, :final body) => ToolStatus(
              busy: true,
              title: title,
              body: body,
              action: TextButton(
                style: TextButton.styleFrom(foregroundColor: palette.text),
                onPressed: cancel.cancel,
                child: const Text('Cancel'),
              ),
            ),
          _PicturesDone(:final pictures) => _picturesDone(context, pictures),
          _TextDone(:final file, :final text, :final pages) =>
            _textDone(context, file, text, pages),
          _PictureDone(:final picture) => _pictureDone(context, picture),
          _Failed(:final title, :final message) => ToolStatus(
              icon: Icons.error_outline,
              title: title,
              body: message,
              action: OutlinedButton(
                onPressed: () => _go(const _Choosing()),
                child: const Text('Back'),
              ),
            ),
        },
      ),
    );
  }

  Widget _secondary(BuildContext context, String text) => Text(
        text,
        style: Theme.of(context)
            .textTheme
            .bodySmall
            ?.copyWith(color: context.palette.textSecondary),
      );

  Widget _choosing(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    Widget row(
            IconData icon, String title, String subtitle, VoidCallback? on) =>
        Card(
          margin: const EdgeInsets.only(bottom: Space.sm),
          child: ListTile(
            leading: Icon(icon, color: palette.accent),
            title: Text(title),
            subtitle: Text(subtitle),
            trailing: const Icon(Icons.chevron_right),
            onTap: on,
          ),
        );
    return ListView(
      padding: const EdgeInsets.all(Space.lg),
      children: [
        Text(
          'Choose what to convert. Everything happens on this device, and '
          'your file is not changed.',
          style: text.bodyMedium?.copyWith(color: palette.textSecondary),
        ),
        const SizedBox(height: Space.lg),
        for (final kind in ConvertKind.values)
          row(kind.icon, kind.title, kind.subtitle,
              _picking ? null : () => _choose(kind)),
        row(
          Icons.collections_outlined,
          'Pictures to PDF',
          'Put photos and pictures in a PDF',
          () => Navigator.of(context).push(
            MaterialPageRoute<void>(builder: (_) => const ImagesToPdfScreen()),
          ),
        ),
        const SizedBox(height: Space.md),
        _secondary(context, officeMessage),
      ],
    );
  }

  Widget _formatChoice() => SegmentedButton<PictureFormat>(
        segments: const [
          ButtonSegment(value: PictureFormat.png, label: Text('PNG')),
          ButtonSegment(value: PictureFormat.jpeg, label: Text('JPEG')),
        ],
        selected: {_format},
        onSelectionChanged: (value) => setState(() => _format = value.single),
      );

  Widget _options(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final pages = _kind == ConvertKind.pdfToPictures;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.all(Space.lg),
            children: [
              Text(_kind.title, style: text.titleLarge),
              const SizedBox(height: Space.xs),
              Text(_file?.name ?? '', style: text.bodyMedium),
              const SizedBox(height: Space.lg),
              Text('Format', style: text.titleSmall),
              const SizedBox(height: Space.sm),
              _formatChoice(),
              const SizedBox(height: Space.xs),
              _secondary(
                context,
                _format == PictureFormat.png
                    ? 'PNG keeps every pixel. Best for text and drawings.'
                    : 'JPEG is smaller. Best for photos.',
              ),
              const SizedBox(height: Space.lg),
              Text('Size', style: text.titleSmall),
              const SizedBox(height: Space.sm),
              if (pages) ...[
                SegmentedButton<PageSize>(
                  segments: [
                    for (final size in PageSize.values)
                      ButtonSegment(value: size, label: Text(size.label)),
                  ],
                  selected: {_pageSize},
                  onSelectionChanged: (value) =>
                      setState(() => _pageSize = value.single),
                ),
                const SizedBox(height: Space.xs),
                _secondary(context, _pageSize.description),
                const SizedBox(height: Space.lg),
                _secondary(
                  context,
                  'Every page becomes its own picture, saved together in a '
                  'folder you choose.',
                ),
              ] else ...[
                SegmentedButton<PictureSize>(
                  segments: [
                    for (final size in PictureSize.values)
                      ButtonSegment(value: size, label: Text(size.label)),
                  ],
                  selected: {_pictureSize},
                  onSelectionChanged: (value) =>
                      setState(() => _pictureSize = value.single),
                ),
                const SizedBox(height: Space.xs),
                _secondary(context, _pictureSize.description),
                const SizedBox(height: Space.lg),
                _secondary(context, pictureNote),
              ],
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.all(Space.lg),
          child: Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: _picking ? null : () => _choose(_kind),
                  child: const Text('Choose another'),
                ),
              ),
              const SizedBox(width: Space.md),
              Expanded(
                child: FilledButton.icon(
                  onPressed: _convert,
                  icon: const Icon(Icons.sync),
                  label: const Text('Convert'),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _done(
    BuildContext context, {
    required String title,
    required String body,
    List<Widget> extra = const [],
    required List<Widget> actions,
    required _Phase back,
  }) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    return ListView(
      padding: const EdgeInsets.all(Space.lg),
      children: [
        Icon(Icons.check_circle_outline, size: 48, color: palette.accent),
        const SizedBox(height: Space.md),
        Semantics(
          liveRegion: true,
          child: Text(
            title,
            textAlign: TextAlign.center,
            style: text.titleLarge?.copyWith(color: palette.text),
          ),
        ),
        const SizedBox(height: Space.xs),
        Text(
          body,
          textAlign: TextAlign.center,
          style: text.bodyMedium?.copyWith(color: palette.textSecondary),
        ),
        ...extra,
        const SizedBox(height: Space.xl),
        for (final action in actions) ...[
          action,
          const SizedBox(height: Space.sm),
        ],
        TextButton(
          style: TextButton.styleFrom(foregroundColor: palette.text),
          onPressed: () => _go(back),
          child: const Text('Back'),
        ),
      ],
    );
  }

  Widget _picturesDone(BuildContext context, List<ResultPdf> pictures) {
    final bytes = pictures.fold<int>(0, (sum, p) => sum + p.bytes);
    final count = pictures.length;
    return _done(
      context,
      title: count == 1
          ? 'Your picture is ready'
          : 'Your $count pictures are '
              'ready',
      body: '${count == 1 ? '1 page' : '$count pages'} as '
          '${_format == PictureFormat.png ? 'PNG' : 'JPEG'}, '
          '${formatSize(bytes)} in all. Save them to keep them: they are '
          'deleted when you leave this screen.',
      actions: [
        FilledButton.icon(
          onPressed: _saving ? null : () => _savePictures(pictures),
          icon: const Icon(Icons.create_new_folder_outlined),
          label: const Text('Save to a folder'),
        ),
      ],
      back: const _Options(),
    );
  }

  Widget _textDone(
    BuildContext context,
    ResultPdf? file,
    String text,
    int pages,
  ) {
    final palette = context.palette;
    if (file == null) {
      return _done(
        context,
        title: 'No text found',
        body: noTextMessage,
        actions: const [],
        back: const _Choosing(),
      );
    }
    final shown = text.length > textPreviewLength
        ? '${text.substring(0, textPreviewLength)}…'
        : text;
    return _done(
      context,
      title: 'The text is ready',
      body: '${pages == 1 ? '1 page' : '$pages pages'}, '
          '${formatSize(file.bytes)}. Pictures, tables and layout are not '
          'kept: only the words, page by page.',
      extra: [
        const SizedBox(height: Space.lg),
        Container(
          constraints: const BoxConstraints(maxHeight: 280),
          padding: const EdgeInsets.all(Space.md),
          decoration: BoxDecoration(
            color: palette.surface,
            borderRadius: BorderRadius.circular(Radii.control),
            border: Border.all(color: palette.outline),
          ),
          child: SingleChildScrollView(child: SelectableText(shown)),
        ),
      ],
      actions: [
        FilledButton.icon(
          onPressed:
              _saving ? null : () => _saveOne(file, '$_stem.txt', 'text/plain'),
          icon: const Icon(Icons.save_alt),
          label: const Text('Save as text'),
        ),
        OutlinedButton.icon(
          onPressed: () async {
            await Clipboard.setData(ClipboardData(text: text));
            if (mounted) _show('Copied');
          },
          icon: const Icon(Icons.copy),
          label: const Text('Copy all'),
        ),
      ],
      back: const _Choosing(),
    );
  }

  Widget _pictureDone(BuildContext context, ResultPdf picture) {
    final format = _format == PictureFormat.png ? 'PNG' : 'JPEG';
    return _done(
      context,
      title: 'Your $format is ready',
      body: '${formatSize(picture.bytes)}. Save it to keep it: it is deleted '
          'when you leave this screen.',
      actions: [
        FilledButton.icon(
          onPressed: _saving
              ? null
              : () => _saveOne(
                    picture,
                    '$_stem.${extensionOf(_format)}',
                    mimeTypeOf(_format),
                  ),
          icon: const Icon(Icons.save_alt),
          label: const Text('Save to device'),
        ),
      ],
      back: const _Options(),
    );
  }
}

class _TooManyPages implements Exception {
  const _TooManyPages(this.pages);
  final int pages;
  String get message => tooManyPagesMessage(pages);
}

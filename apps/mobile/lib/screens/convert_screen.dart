import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/convert_backend.dart';
import '../documents/document_picker.dart';
import '../documents/security_copy.dart' show nameSays;
import '../documents/viewer_backend.dart';
import '../library/library.dart';
import '../settings/picture_format.dart';
import '../src/rust/api/probe.dart';
import '../theme/tokens.dart';
import '../widgets/file_picking.dart';
import '../widgets/first_page.dart';
import '../widgets/jacket.dart';
import '../widgets/paper.dart';
import '../widgets/screens.dart';
import '../widgets/tool_drawing.dart';
import '../widgets/tool_layouts.dart';
import 'ocr_screen.dart' show copiedMessage, imagePickerProvider, noTextTitle;

final convertBackendProvider =
    Provider<ConvertBackend>((ref) => CoreConvertBackend());

/// The most pages one conversion turns into pictures or text: each page is
/// its own job in the service.
const maxConvertPages = 500;

/// How much of the text the screen shows; all of it is saved.
const textPreviewLength = 4000;

/// What a file is turned into (#126).
enum ConvertInto {
  png('PNG pictures', 'Sharpest text', PictureFormat.png),
  jpeg('JPEG pictures', 'Smaller files', PictureFormat.jpeg),
  text('Text', 'The words of every page', null);

  const ConvertInto(this.title, this.note, this.format);

  final String title;
  final String note;

  /// Null for text.
  final PictureFormat? format;
}

/// How large PDF pages are drawn: the longest side in pixels.
enum PageSize {
  small(1200, 'Small', 'Up to 1200 pixels, to share and for small screens.'),
  medium(2000, 'Medium', 'Up to 2000 pixels, sharp on any screen.'),
  large(3500, 'Large', 'Up to 3500 pixels, about 300 dpi, for printing.');

  const PageSize(this.pixels, this.label, this.description);
  final int pixels;
  final String label;
  final String description;
}

/// How large a converted picture may be: its longest side, 0 for as it is.
enum PictureSize {
  original(0, 'Original', 'The same size as it is now.'),
  large(2048, '2048 px', 'No side longer than 2048 pixels.'),
  small(1024, '1024 px', 'No side longer than 1024 pixels, small to send.');

  const PictureSize(this.pixels, this.label, this.description);
  final int pixels;
  final String label;
  final String description;
}

const officeMessage = 'Word, Excel and PowerPoint files are not supported '
    'yet. PaperWarden has nothing that reads them safely on this phone '
    'without the Internet.';

const pictureNote = 'Location and camera details are removed, and the '
    'picture is turned the right way up. Transparent areas become white.';

const noPageTextMessage = 'The pages of this PDF may be scanned pictures. '
    'Read text can read a photo or a scan.';

String tooManyPagesMessage(int pages) => 'This PDF has $pages pages. Convert '
    'works on up to $maxConvertPages at a time. Use Extract to split it '
    'first.';

/// Why a conversion did not finish, in the user's words.
String convertFailureReason(BridgeErrorKind kind) => switch (kind) {
      BridgeErrorKind.refused =>
        "This file isn't one PaperWarden can open, is protected by a "
            'password, or is too large.',
      BridgeErrorKind.unreadable => "PaperWarden couldn't read this file.",
      BridgeErrorKind.timedOut => 'This took too long and was stopped.',
      BridgeErrorKind.storage =>
        "There isn't enough space on this phone for the result.",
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
  const ConvertScreen({super.key, this.file});

  /// The PDF to start with, in place of asking for one.
  final PickedPdf? file;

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
  const _Working(this.cancel, this.title, this.done, this.pages);
  final ViewerCancel cancel;
  final String title;

  /// How many of [pages] are done; [pages] is null while it isn't known.
  final int done;
  final int? pages;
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

class _ConvertScreenState extends ConsumerState<ConvertScreen> with PicksFile {
  _Phase _phase = const _Choosing();
  PickedPdf? _file;

  /// Whether [_file] is a picture rather than a PDF.
  var _isPicture = false;
  var _into = ConvertInto.png;
  var _saving = false;

  var _pageSize = PageSize.medium;
  var _pictureSize = PictureSize.original;

  late final ConvertBackend _backend;

  @override
  void initState() {
    super.initState();
    _backend = ref.read(convertBackendProvider);
    if (ref.read(pictureFormatProvider) == PictureFormat.jpeg) {
      _into = ConvertInto.jpeg;
    }
    if (widget.file case final file?) {
      _file = file;
      _phase = const _Options();
    }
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

  String get _stem => fileStem(_file?.name);

  PictureFormat get _format => _into.format ?? PictureFormat.png;

  String get _formatName => _format == PictureFormat.png ? 'PNG' : 'JPEG';

  Future<void> _choose({required bool picture}) async {
    final file = await pickFile(
      picker: picture ? ref.read(imagePickerProvider) : null,
    );
    if (file == null) return;
    _file?.release();
    _file = file;
    _isPicture = picture;
    if (picture && _into == ConvertInto.text) _into = ConvertInto.png;
    _go(const _Options());
  }

  Future<void> _convert() => _isPicture
      ? _convertPicture()
      : _into == ConvertInto.text
          ? _readText()
          : _drawPages();

  void _progress(ViewerCancel cancel, String title, [int done = 0, int? of]) {
    if (mounted && !cancel.isCancelled) {
      setState(() => _phase = _Working(cancel, title, done, of));
    }
  }

  /// Ends a job: shows [next], or goes back to the options if it was
  /// cancelled. What a cancelled or unmounted job made is deleted.
  void _finish(ViewerCancel cancel, _Phase next) {
    if (!mounted || cancel.isCancelled) {
      _leave(next);
      if (mounted) setState(() => _phase = const _Options());
      return;
    }
    setState(() => _phase = next);
  }

  _Failed _failed(String title, BridgeErrorKind kind) =>
      _Failed(title, convertFailureReason(kind));

  String _drawingTitle(int page, int? pages) =>
      pages == null ? 'Drawing page $page…' : 'Drawing page $page of $pages…';

  String _readingTitle(int page, int? pages) =>
      pages == null ? 'Reading page $page…' : 'Reading page $page of $pages…';

  Future<void> _drawPages() async {
    final file = _file;
    if (file == null) return;
    final cancel = ViewerCancel();
    final format = _format;
    final size = _pageSize.pixels;
    _progress(cancel, _drawingTitle(1, null));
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
          _progress(cancel, _drawingTitle(page + 1, pages), page, pages);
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
    _finish(cancel, next);
  }

  Future<void> _readText() async {
    final file = _file;
    if (file == null) return;
    final cancel = ViewerCancel();
    _progress(cancel, _readingTitle(1, null));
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
          _progress(cancel, _readingTitle(page + 1, pages), page, pages);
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
          ? const _Options()
          : _failed("Couldn't read this PDF", error.kind);
    }
    _finish(cancel, next);
  }

  Future<void> _convertPicture() async {
    final file = _file;
    if (file == null) return;
    final cancel = ViewerCancel();
    _progress(cancel, 'Making the $_formatName…');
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
    _finish(cancel, next);
  }

  Future<bool> _savePictures(List<ResultPdf> pictures) async {
    String? message;
    var done = false;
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
      if (saved != null && mounted) {
        done = true;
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
          'pictures. Check there is space on the phone, then try again.';
    } on PlatformException {
      message = saveFailedMessage;
    }
    if (mounted && message != null) say(context, message);
    return done;
  }

  Future<bool> _saveOne(ResultPdf file, String name, String mimeType) async {
    if (_saving) return false;
    setState(() => _saving = true);
    String? message;
    var done = false;
    try {
      if (await _backend.save(file, name, mimeType) && mounted) {
        done = true;
        message = savedMessage;
        noteSaved(ref, 'Convert', name, pdf: false);
      }
    } on PlatformException {
      message = saveFailedMessage;
    }
    if (!mounted) return done;
    setState(() => _saving = false);
    if (message != null) say(context, message);
    return done;
  }

  @override
  Widget build(BuildContext context) => switch (_phase) {
        _Choosing() => ToolStart(
            title: 'Convert',
            message: 'Turn a PDF into pictures or text, or change a picture to '
                'PNG or JPEG.',
            drawing: ToolDrawing.convert,
            more: const [Hint(officeMessage)],
            action: JacketAction(
              'Choose PDF',
              picking ? null : () => _choose(picture: false),
            ),
            second: JacketAction(
              useImageLabel,
              picking ? null : () => _choose(picture: true),
            ),
          ),
        _Options() => _options(_file!),
        _Working(:final cancel, :final title, :final done, :final pages) =>
          ToolWorking(
            tool: 'Convert',
            status: title,
            path: _isPicture ? null : _file?.path,
            done: done,
            count: pages,
            onCancel: cancel.cancel,
          ),
        _PicturesDone(:final pictures) => _picturesDone(pictures),
        _TextDone(:final file, :final text, :final pages) =>
          _textDone(file, text, pages),
        _PictureDone(:final picture) => FilesDone(
            tool: 'Convert',
            title: 'Your $_formatName is ready',
            drawing: ToolDrawing.convert,
            facts: [
              ('Was', formatSize(_file?.size ?? 0)),
              ('Now', formatSize(picture.bytes)),
            ],
            saveLabel: 'Save to device',
            save: () => _saveOne(
              picture,
              '$_stem.${extensionOf(_format)}',
              mimeTypeOf(_format),
            ),
            onBack: () => _go(const _Options()),
          ),
        _Failed(:final title, :final message) => ToolStart(
            title: title,
            message: message,
            drawing: ToolDrawing.convert,
            failed: true,
            action: JacketAction('Back', () => _go(const _Options())),
          ),
      };

  Widget _options(PickedPdf file) {
    final change = picking ? null : () => _choose(picture: _isPicture);
    return SheetScreen(
      title: 'Convert',
      jacket: JacketBar(JacketAction('Convert', _convert)),
      children: [
        if (_isPicture)
          PaperRow(
            page: true,
            leading: const PageSlot(),
            title: file.name ?? 'Picture',
            maxLines: 2,
            note: [
              if (file.name != null) nameSays(file.name),
              formatSize(file.size),
            ].join(' · '),
            link: 'Change',
            onTap: change,
          )
        else
          FileRow(
            path: file.path,
            name: paperName(file.name ?? 'PDF'),
            size: formatSize(file.size),
            onChange: change,
          ),
        const SectionLabel('Turn it into'),
        for (final into in ConvertInto.values)
          if (!_isPicture || into != ConvertInto.text)
            ChoiceRow(
              title: _isPicture
                  ? into == ConvertInto.png
                      ? 'PNG picture'
                      : 'JPEG picture'
                  : into.title,
              note: _isPicture
                  ? into == ConvertInto.png
                      ? 'Keeps every pixel'
                      : 'A smaller file, best for photos'
                  : into.note,
              chosen: _into == into,
              onTap: () => setState(() => _into = into),
            ),
        if (_isPicture) ...[
          const SectionLabel('Picture size', rule: false),
          CellBar(
            values: PictureSize.values,
            label: (size) => size.label,
            chosen: _pictureSize,
            onChosen: (size) => setState(() => _pictureSize = size),
          ),
          Hint(_pictureSize.description),
          const Hint(pictureNote),
        ] else if (_into != ConvertInto.text) ...[
          const SectionLabel('Picture size', rule: false),
          CellBar(
            values: PageSize.values,
            label: (size) => size.label,
            chosen: _pageSize,
            onChosen: (size) => setState(() => _pageSize = size),
          ),
          Hint(_pageSize.description),
        ] else
          const Hint(
            'Only the words are taken, page by page. Pictures, tables and '
            'layout are not.',
          ),
      ],
    );
  }

  Widget _picturesDone(List<ResultPdf> pictures) {
    final bytes = pictures.fold<int>(0, (sum, p) => sum + p.bytes);
    final count = pictures.length;
    return FilesDone(
      tool: 'Convert',
      title: count == 1 ? 'Your picture is ready' : 'Your pictures are ready',
      path: _file?.path,
      facts: [
        ('Pictures', '$count $_formatName'),
        ('Size', formatSize(bytes)),
      ],
      saveLabel: 'Save to a folder',
      save: () => _savePictures(pictures),
      onBack: () => _go(const _Options()),
    );
  }

  Widget _textDone(ResultPdf? file, String text, int pages) {
    if (file == null) {
      return ToolStart(
        title: noTextTitle,
        message: noPageTextMessage,
        drawing: ToolDrawing.convert,
        failed: true,
        action: JacketAction('Back', () => _go(const _Options())),
      );
    }
    final shown = text.length > textPreviewLength
        ? '${text.substring(0, textPreviewLength)}…'
        : text;
    return SheetScreen(
      title: 'The text is ready',
      actions: [
        LinkButton(
          'Copy',
          onPressed: () async {
            await Clipboard.setData(ClipboardData(text: text));
            if (mounted) say(context, copiedMessage);
          },
        ),
      ],
      jacket: JacketBar(
        JacketAction(
          'Save',
          _saving ? null : () => _saveOne(file, '$_stem.txt', 'text/plain'),
        ),
      ),
      children: [
        PaperRow(
          title: '$_stem.txt',
          note: '${pages == 1 ? '1 page' : '$pages pages'} · '
              '${formatSize(file.bytes)}',
          link: 'Change',
          onTap: () => _go(const _Options()),
        ),
        const SizedBox(height: Space.xl),
        SelectableText(shown, style: Theme.of(context).textTheme.bodyLarge),
        if (shown.length < text.length)
          const Remark('This is the beginning.', 'Save and Copy take it all.'),
      ],
    );
  }
}

class _TooManyPages implements Exception {
  const _TooManyPages(this.pages);
  final int pages;
  String get message => tooManyPagesMessage(pages);
}

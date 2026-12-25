// Runs on an Android device or emulator: reading a PDF form and filling it
// in, in the isolated service.
//
//   python scripts/fetch_qpdf.py
//   python scripts/fetch_pdfium.py android-x64   # or the device's ABI
//   flutter test integration_test/form_test.dart -d <device>

@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:paperwarden/documents/form_backend.dart';
import 'package:paperwarden/documents/viewer_backend.dart';
import 'package:paperwarden/src/rust/api/probe.dart';
import 'package:paperwarden/src/rust/frb_generated.dart';

const _widget = '/Type /Annot /Subtype /Widget';
const _state = '/AP << /N << /Yes 8 0 R /Off 8 0 R >> >> /AS /Off';

/// A page with a name, a check box and a list, all empty.
List<int> formPdf() {
  final objects = [
    '<< /Type /Catalog /Pages 2 0 R /AcroForm << /DA (/Helv 0 Tf 0 g) '
        '/Fields [4 0 R 5 0 R 6 0 R] >> >>',
    '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 400 400] '
        '/Annots [4 0 R 5 0 R 6 0 R] /Contents 7 0 R >>',
    '<< $_widget /FT /Tx /T (name) /TU (Full name) /Rect [20 320 380 380] >>',
    '<< $_widget /FT /Btn /T (agree) /Rect [20 260 40 280] $_state >>',
    '<< $_widget /FT /Ch /Ff 131072 /T (country) /Opt [(Poland) (Hungary)] '
        '/Rect [20 200 200 220] >>',
    '<< /Length 0 >>\nstream\n\nendstream',
    '<< /Type /XObject /Subtype /Form /BBox [0 0 20 20] /Length 0 >>\n'
        'stream\n\nendstream',
  ];
  final out = StringBuffer('%PDF-1.7\n');
  final offsets = <int>[];
  for (final (index, object) in objects.indexed) {
    offsets.add(out.length);
    out.write('${index + 1} 0 obj\n$object\nendobj\n');
  }
  final start = out.length;
  out.write('xref\n0 ${objects.length + 1}\n0000000000 65535 f \n');
  for (final offset in offsets) {
    out.write('${offset.toString().padLeft(10, '0')} 00000 n \n');
  }
  out.write('trailer\n<< /Size ${objects.length + 1} /Root 1 0 R >>\n'
      'startxref\n$start\n%%EOF\n');
  return latin1.encode(out.toString());
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late String pdf;
  final forms = CoreFormBackend();

  /// How many dark pixels the top of page 1 of [path] has, where the name is.
  Future<int> ink(String path) async {
    final page = await CoreViewerBackend().render(
      path,
      page: 0,
      maxWidth: 400,
      maxHeight: 400,
      cancel: ViewerCancel(),
    );
    final pixels = (await page.image.toByteData())!;
    var dark = 0;
    for (var at = 0; at < 400 * 80 * 4; at += 4) {
      if (pixels.getUint8(at) < 100) dark++;
    }
    page.dispose();
    return dark;
  }

  setUpAll(() async {
    await RustLib.init();
    dir = await Directory.systemTemp.createTemp('form-test');
    pdf = '${dir.path}/form.pdf';
    await File(pdf).writeAsBytes(formPdf());
  });

  tearDownAll(() => dir.delete(recursive: true));

  testWidgets('a form is read, filled in and shown filled in', (tester) async {
    final fields = await forms.read(pdf, ViewerCancel());
    expect(fields.map((f) => (f.label, f.kind, f.value)), [
      ('Full name', FormFieldKind.text, ''),
      ('agree', FormFieldKind.check, ''),
      ('country', FormFieldKind.choice, ''),
    ]);
    expect(await ink(pdf), 0);

    final result = await forms.fill(
      pdf,
      {fields[0].id: 'Zoë Smith', fields[1].id: '1', fields[2].id: 'Hungary'},
      ViewerCancel(),
    );
    final after = await forms.read(result.path, ViewerCancel());
    expect(after.map((f) => f.value), ['Zoë Smith', '1', 'Hungary']);
    expect(await ink(result.path), greaterThan(50), reason: 'the name shows');
    forms.discard(result);
  });

  testWidgets('long answers reach the service whole', (tester) async {
    final field = (await forms.read(pdf, ViewerCancel())).first;
    final long = 'word ' * 799;
    final result = await forms.fill(pdf, {field.id: long}, ViewerCancel());
    final after = await forms.read(result.path, ViewerCancel());
    expect(after.first.value, long);
    forms.discard(result);
  });

  testWidgets('letters are checked, and a bad file refused', (tester) async {
    expect(forms.canWrite('Zoë €'), isTrue);
    expect(forms.canWrite('Привет'), isFalse);
    final bad = '${dir.path}/bad.pdf';
    await File(bad).writeAsString('%PDF-1.7 not really');
    await expectLater(
      forms.read(bad, ViewerCancel()),
      throwsA(isA<BridgeError>()),
    );
  });
}

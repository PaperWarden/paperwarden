// The open-source notices of the native code and the font in the app (#7,
// THIRD_PARTY_LICENSES.md). Dart and Flutter packages register their own
// licences; native libraries do not, so their texts ship as assets and are
// added here, to show in Flutter's licence page.

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Native components, as the licence page lists them, and their licence
/// files in `assets/licenses/`.
const nativeLicenses = <String, List<String>>{
  'PDFium': ['pdfium-pdfium.txt'],
  'PDFium: Abseil': ['pdfium-abseil.txt'],
  'PDFium: Anti-Grain Geometry': ['pdfium-agg23.txt'],
  'PDFium: Catapult': ['pdfium-catapult.txt'],
  'PDFium: cpu_features': ['pdfium-cpu_features.txt'],
  'PDFium: dragonbox': [
    'pdfium-dragonbox-Apache2-LLVM.txt',
    'pdfium-dragonbox-Boost.txt',
  ],
  'PDFium: fast_float': ['pdfium-fast_float.txt'],
  // FreeType's licence asks for this credit (THIRD_PARTY_LICENSES.md).
  'PDFium: FreeType': ['pdfium-freetype.txt'],
  'PDFium: HarfBuzz': ['pdfium-harfbuzz.txt'],
  'PDFium: Highway': ['pdfium-highway.txt'],
  'PDFium: ICU': ['pdfium-icu.txt'],
  'PDFium: Little CMS': ['pdfium-lcms.txt'],
  'PDFium: libjpeg-turbo': ['pdfium-libjpeg_turbo.txt'],
  'PDFium: OpenJPEG': ['pdfium-libopenjpeg.txt'],
  'PDFium: libpng': ['pdfium-libpng.txt'],
  'PDFium: libunwind': ['pdfium-libunwind.txt'],
  'PDFium: LLVM libc': ['pdfium-llvm-libc.txt'],
  'PDFium: simdutf': ['pdfium-simdutf.txt'],
  'PDFium: zlib': ['pdfium-zlib.txt'],
  'qpdf': ['qpdf-LICENSE.txt', 'qpdf-NOTICE.txt'],
  'zlib (qpdf, Tesseract)': ['zlib.txt'],
  'IJG libjpeg (qpdf)': ['libjpeg-ijg.txt'],
  // Tesseract and its English model (tessdata_fast) are both Apache-2.0.
  'Tesseract OCR and its English model': ['tesseract-LICENSE.txt'],
  'Leptonica (Tesseract)': ['leptonica-license.txt'],
  'Schibsted Grotesk (font)': ['schibsted-grotesk-OFL.txt'],
};

/// Credits the licences require to appear as written.
const freeTypeCredit = 'Portions of this software are copyright The FreeType '
    'Project (www.freetype.org). All rights reserved.';
const ijgCredit =
    'This software is based in part on the work of the Independent JPEG Group.';

/// Adds the native components' notices to Flutter's licence registry. Call
/// once at startup.
void registerNativeLicenses([AssetBundle? bundle]) {
  final assets = bundle ?? rootBundle;
  LicenseRegistry.addLicense(() async* {
    for (final MapEntry(key: name, value: files) in nativeLicenses.entries) {
      final paragraphs = <LicenseParagraph>[];
      if (name == 'PDFium: FreeType') {
        paragraphs.add(const LicenseParagraph(freeTypeCredit, 0));
      }
      if (name == 'IJG libjpeg (qpdf)' || name == 'PDFium: libjpeg-turbo') {
        paragraphs.add(const LicenseParagraph(ijgCredit, 0));
      }
      for (final file in files) {
        final text = await assets.loadString('assets/licenses/$file');
        paragraphs.add(LicenseParagraph(text, LicenseParagraph.centeredIndent));
      }
      yield _NativeLicense([name], paragraphs);
    }
  });
}

class _NativeLicense extends LicenseEntry {
  _NativeLicense(this.packages, this._paragraphs);

  @override
  final List<String> packages;

  final List<LicenseParagraph> _paragraphs;

  @override
  Iterable<LicenseParagraph> get paragraphs => _paragraphs;
}

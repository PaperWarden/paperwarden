import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/app.dart';
import 'package:paperwarden/legal/native_licenses.dart';

import 'jacket_helpers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('every native component has its notice, with the required credits',
      () async {
    LicenseRegistry.reset();
    registerNativeLicenses();
    final entries = await LicenseRegistry.licenses.toList();
    final byName = {
      for (final entry in entries) entry.packages.single: entry,
    };

    expect(byName.keys.toSet(), nativeLicenses.keys.toSet());
    for (final MapEntry(key: name, value: entry) in byName.entries) {
      final text = entry.paragraphs.map((p) => p.text).join('\n');
      expect(text.trim(), isNotEmpty, reason: name);
    }
    String text(String name) =>
        byName[name]!.paragraphs.map((p) => p.text).join('\n');
    expect(text('PDFium'), contains('Copyright'));
    expect(text('PDFium: FreeType'), contains(freeTypeCredit));
    expect(text('IJG libjpeg (qpdf)'), contains(ijgCredit));
    expect(text('PDFium: libjpeg-turbo'), contains(ijgCredit));
    expect(text('qpdf'), contains('Apache License'));
    LicenseRegistry.reset();
  });

  testWidgets('Settings opens the open-source licences', (tester) async {
    await tester.pumpWidget(const ProviderScope(child: PaperWardenApp()));
    await openSettings(tester);
    await revealAndTap(tester, find.text('Licences'));

    expect(find.byType(LicensePage), findsOneWidget);
  });
}

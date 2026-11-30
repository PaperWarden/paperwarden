// Runs on a device or emulator against the real platform adapter and Rust
// core (#89):
//   flutter test integration_test/document_picker_test.dart -d <device>
//
// The last test needs someone (or adb) to pick a file in the system picker,
// so it runs only when told the picked file's size:
//   --dart-define=PW_PICK_SIZE=<bytes of the file that will be picked>

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:paperwarden/documents/document_picker.dart';
import 'package:paperwarden/src/rust/api/picked.dart';
import 'package:paperwarden/src/rust/frb_generated.dart';

const _pickSize = int.fromEnvironment('PW_PICK_SIZE');

Matcher _refused(String code) =>
    throwsA(isA<PlatformException>().having((e) => e.code, 'code', code));

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(RustLib.init);

  late String pickedDir;
  setUp(() async {
    pickedDir = (await pickerChannel.invokeMethod<String>('pickedDir'))!;
  });

  List<FileSystemEntity> left() {
    final dir = Directory(pickedDir);
    return dir.existsSync() ? dir.listSync() : [];
  }

  test('copies go in a private directory used for nothing else', () {
    expect(pickedDir, startsWith('/data/user/0/dev.paperwarden.paperwarden/'));
    expect(pickedDir, endsWith('/no_backup/picked'));
  });

  test('the core prepares an empty destination there and removes it', () async {
    final copy = await preparePickedCopy(pickedDir: pickedDir);
    final destination = File(copy.destination());
    expect(destination.path, startsWith('$pickedDir/'));
    expect(destination.lengthSync(), 0);

    copy.close();
    copy.dispose();
    expect(destination.existsSync(), isFalse);
    expect(left(), isEmpty);
  });

  test('the adapter copies only into a prepared destination', () async {
    final outside = File('${Directory.systemTemp.path}/pw-outside.pdf')
      ..writeAsBytesSync(const []);
    addTearDown(() => outside.deleteSync());
    final copy = await preparePickedCopy(pickedDir: pickedDir);
    addTearDown(() {
      copy.close();
      copy.dispose();
    });

    Future<void> pickInto(String destination, {int maxBytes = 1 << 20}) =>
        pickerChannel.invokeMethod<Object?>('pickPdf', {
          'destination': destination,
          'maxBytes': maxBytes,
        });

    // Outside the private directory, through `..`, missing, or a directory.
    await expectLater(pickInto(outside.path), _refused('invalid'));
    await expectLater(
      pickInto('$pickedDir/../../files/flutter_assets'),
      _refused('invalid'),
    );
    await expectLater(pickInto('$pickedDir/missing.pdf'), _refused('invalid'));
    await expectLater(pickInto(pickedDir), _refused('invalid'));
    // A destination that already holds something is not one the core prepared.
    File(copy.destination()).writeAsBytesSync([1]);
    await expectLater(pickInto(copy.destination()), _refused('invalid'));
    File(copy.destination()).writeAsBytesSync(const []);
    // No limit.
    await expectLater(
      pickInto(copy.destination(), maxBytes: 0),
      _refused('invalid'),
    );
  });

  test('copies a crash left behind are removed at startup', () async {
    final stale = Directory('$pickedDir/pw-open-crashed/input')
      ..createSync(recursive: true);
    File('${stale.path}/document.pdf').writeAsBytesSync([1, 2, 3]);
    final unrelated = File('$pickedDir/unrelated')..writeAsBytesSync([4]);
    addTearDown(() => unrelated.deleteSync());

    expect(await DocumentPicker().recover(), 1);
    expect(left().map((entry) => entry.path), [unrelated.path]);
  });

  test(
    'a file picked in the system picker is copied byte for byte',
    () async {
      final result = await DocumentPicker().pick();

      expect(result, isA<PickedPdf>());
      final picked = result as PickedPdf;
      final copy = File(picked.path);
      expect(copy.path, startsWith('$pickedDir/'));
      expect(picked.size, _pickSize);
      expect(copy.lengthSync(), _pickSize);
      expect(String.fromCharCodes(copy.readAsBytesSync().take(5)), '%PDF-');
      expect(picked.name, isNotEmpty);

      picked.release();
      expect(copy.existsSync(), isFalse);
      expect(left(), isEmpty);
    },
    skip:
        _pickSize == 0 ? 'needs PW_PICK_SIZE and a file picked by hand' : false,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}

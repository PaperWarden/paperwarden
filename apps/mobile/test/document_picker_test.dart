import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/documents/document_picker.dart';
import 'package:paperwarden/src/rust/api/probe.dart';

/// A private copy as the Rust core prepares it, recording what happens to it.
class FakeCopy implements PrivateCopy {
  FakeCopy({this.size = 1234, this.verifyError});

  final int size;
  final BridgeErrorKind? verifyError;
  int closed = 0;
  int verified = 0;

  @override
  String get destination => '/data/picked/pw-open-1/input/document.pdf';

  @override
  int get maxBytes => 256 << 20;

  @override
  Future<int> verify() async {
    verified++;
    final kind = verifyError;
    if (kind != null) throw BridgeError(kind: kind, message: 'test');
    return size;
  }

  @override
  void close() => closed++;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeCopy copy;
  late List<String> preparedIn;
  late List<String> recoveredIn;
  late List<MethodCall> calls;

  DocumentPicker picker({bool prepareFails = false, int recovered = 0}) =>
      DocumentPicker(
        prepare: (dir) async {
          if (prepareFails) {
            throw BridgeError(
                kind: BridgeErrorKind.invalidInput, message: 'test');
          }
          preparedIn.add(dir);
          return copy;
        },
        recover: (dir) async {
          recoveredIn.add(dir);
          return recovered;
        },
      );

  void answerPick(Object? Function(MethodCall call) pick) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pickerChannel, (call) async {
      calls.add(call);
      return switch (call.method) {
        'pickedDir' => '/data/picked',
        'pickPdf' => pick(call),
        _ => throw MissingPluginException(),
      };
    });
  }

  setUp(() {
    copy = FakeCopy();
    preparedIn = [];
    recoveredIn = [];
    calls = [];
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pickerChannel, null);
  });

  test('the platform is asked to copy into the prepared destination only',
      () async {
    answerPick((_) => {'result': 'picked', 'name': 'Report.pdf'});

    await picker().pick();

    expect(preparedIn, ['/data/picked']);
    final pick = calls.singleWhere((call) => call.method == 'pickPdf');
    expect(pick.arguments, {
      'destination': '/data/picked/pw-open-1/input/document.pdf',
      'maxBytes': 256 << 20,
      'mimeTypes': ['application/pdf'],
    });
  });

  test('an image picker offers PNG and JPEG images only', () async {
    answerPick((_) => {'result': 'picked', 'name': 'receipt.jpg'});

    final result = await DocumentPicker(
      prepare: (_) async => copy,
      types: imageTypes,
    ).pick();

    expect(result, isA<PickedPdf>());
    final pick = calls.singleWhere((call) => call.method == 'pickPdf');
    expect(
      (pick.arguments as Map)['mimeTypes'],
      ['image/png', 'image/jpeg'],
    );
  });

  test('a verified copy is returned with its path, name and size', () async {
    answerPick((_) => {'result': 'picked', 'name': 'Report.pdf'});

    final result = await picker().pick();

    expect(result, isA<PickedPdf>());
    final picked = result as PickedPdf;
    expect(picked.path, '/data/picked/pw-open-1/input/document.pdf');
    expect(picked.name, 'Report.pdf');
    expect(picked.size, 1234);
    expect(copy.verified, 1);
    expect(copy.closed, 0, reason: 'the caller owns the copy until release');

    picked.release();
    expect(copy.closed, 1);
  });

  test('a missing or malformed name is no name', () async {
    answerPick((_) => {'result': 'picked', 'name': 42});

    final result = await picker().pick() as PickedPdf;

    expect(result.name, isNull);
    result.release();
  });

  test('cancelling leaves no copy', () async {
    answerPick((_) => {'result': 'cancelled'});

    expect(await picker().pick(), isA<PickCancelled>());
    expect(copy.closed, 1);
    expect(copy.verified, 0);
  });

  final failures = {
    'tooLarge': PickFailure.tooLarge,
    'unreadable': PickFailure.unreadable,
    'somethingElse': PickFailure.unavailable,
  };
  for (final MapEntry(key: answer, value: failure) in failures.entries) {
    test('"$answer" from the platform is $failure and leaves no copy',
        () async {
      answerPick((_) => {'result': answer});

      final result = await picker().pick();

      expect(result, isA<PickFailed>());
      expect((result as PickFailed).reason, failure);
      expect(copy.closed, 1);
    });
  }

  test('a copy the core refuses is too large and is removed', () async {
    copy = FakeCopy(verifyError: BridgeErrorKind.refused);
    answerPick((_) => {'result': 'picked'});

    final result = await picker().pick();

    expect((result as PickFailed).reason, PickFailure.tooLarge);
    expect(copy.closed, 1);
  });

  test('a copy the core cannot read is unreadable and is removed', () async {
    copy = FakeCopy(verifyError: BridgeErrorKind.unreadable);
    answerPick((_) => {'result': 'picked'});

    final result = await picker().pick();

    expect((result as PickFailed).reason, PickFailure.unreadable);
    expect(copy.closed, 1);
  });

  test('a platform error or no answer is unavailable and leaves no copy',
      () async {
    for (final answer in <Object? Function(MethodCall)>[
      (_) => throw PlatformException(code: 'busy'),
      (_) => null,
      (_) => 'picked',
    ]) {
      copy = FakeCopy();
      answerPick(answer);

      final result = await picker().pick();

      expect((result as PickFailed).reason, PickFailure.unavailable);
      expect(copy.closed, 1);
    }
  });

  test('no platform adapter is unavailable and nothing is prepared', () async {
    final result = await picker().pick();

    expect((result as PickFailed).reason, PickFailure.unavailable);
    expect(preparedIn, isEmpty);
  });

  test('a destination the core cannot prepare is unavailable', () async {
    answerPick((_) => fail('the picker must not open'));

    final result = await picker(prepareFails: true).pick();

    expect((result as PickFailed).reason, PickFailure.unavailable);
  });

  test('recovery removes stale copies in the private directory', () async {
    answerPick((_) => fail('recovery never picks'));

    expect(await picker(recovered: 2).recover(), 2);
    expect(recoveredIn, ['/data/picked']);
  });

  test('recovery without a platform adapter removes nothing', () async {
    expect(await picker().recover(), 0);
    expect(recoveredIn, isEmpty);
  });
}

// The platform's isolated render service, as the Rust job runner's engine
// (#59, ADR-0007).
//
// `renderPdf` in the bridge runs the job: it stages the input, runs the
// pre-check and verifies the output. For the PDFium step it calls
// [renderInService], which asks the platform to render in a process of its
// own. On Android that is `RenderService`, an `android:isolatedProcess`, so
// the app process never loads PDFium. iOS has no such process: there
// [renderInAppProcess] renders in the app, behind the same pre-check (#91).
// This file only carries the request and the answer; it never reads the
// document.

import 'dart:io';

import 'package:flutter/services.dart';

import '../src/rust/api/find.dart';
import '../src/rust/api/ocr.dart';
import '../src/rust/api/scan.dart';
import '../src/rust/api/render.dart';
import '../src/rust/api/transform.dart';

/// The channel to the platform render service (`MainActivity.kt`).
const renderChannel = MethodChannel('dev.paperwarden/render');

/// The service's full answer. Everything beyond [outcome] is evidence for
/// tests and diagnostics: which process rendered, and what it could do.
class ServiceAnswer {
  const ServiceAnswer({
    required this.outcome,
    this.pid,
    this.uid,
    this.appPid,
    this.appUid,
    this.isolated,
    this.internetGranted,
    this.apkMappings,
  });

  /// An answer for a service that could not be reached.
  static const unavailable = ServiceAnswer(
    outcome: EngineOutcome(end: EngineEnd.unavailable, status: -1),
  );

  /// What the job runner is told.
  final EngineOutcome outcome;

  /// The service process; `null` unless it answered.
  final int? pid;
  final int? uid;

  /// The app process that asked.
  final int? appPid;
  final int? appUid;

  /// Whether the service ran in an isolated process.
  final bool? isolated;

  /// Whether the service process held the Internet permission.
  final bool? internetGranted;

  /// The service process's mappings of the APK (`/proc/self/maps` lines).
  /// Native libraries load from the APK, so the file offsets show which
  /// libraries the service loaded.
  final List<String>? apkMappings;

  static const _ends = {
    'finished': EngineEnd.finished,
    'timedOut': EngineEnd.timedOut,
    'died': EngineEnd.died,
    'unavailable': EngineEnd.unavailable,
  };

  /// Reads the platform's answer; anything malformed is [unavailable].
  static ServiceAnswer fromMap(Map<String, Object?>? map) {
    final end = _ends[map?['end']];
    final status = map?['status'];
    if (map == null || end == null || status is! int) return unavailable;
    return ServiceAnswer(
      outcome: EngineOutcome(end: end, status: status),
      pid: map['pid'] as int?,
      uid: map['uid'] as int?,
      appPid: map['appPid'] as int?,
      appUid: map['appUid'] as int?,
      isolated: map['isolated'] as bool?,
      internetGranted: map['internetGranted'] as bool?,
      apkMappings: (map['apkMappings'] as List?)?.cast<String>(),
    );
  }
}

/// Sends [request] to the platform render service and returns its answer.
///
/// Never throws: a platform without the service, or an error on the way,
/// is [ServiceAnswer.unavailable], so the job fails with a typed error.
Future<ServiceAnswer> callRenderService(EngineRequest request) async {
  try {
    final answer = await renderChannel.invokeMapMethod<String, Object?>(
      'render',
      {
        'input': request.input,
        'output': request.output,
        'page': request.page,
        'maxWidth': request.maxWidth,
        'maxHeight': request.maxHeight,
        'maxInputBytes': request.maxInputBytes.toInt(),
        'maxOutputBytes': request.maxOutputBytes.toInt(),
        'timeLimitMs': request.timeLimitMs.toInt(),
        'memoryBudgetBytes': request.memoryBudgetBytes.toInt(),
      },
    );
    return ServiceAnswer.fromMap(answer);
  } on MissingPluginException {
    return ServiceAnswer.unavailable;
  } on PlatformException {
    return ServiceAnswer.unavailable;
  }
}

/// The engine callback for `renderPdf`.
Future<EngineOutcome> renderInService(EngineRequest request) async =>
    (await callRenderService(request)).outcome;

/// The PDFium framework embedded in the iOS app, once found.
String? _pdfiumPath;

/// The engine callback for `renderPdf` on iOS (#91, ADR-0007): iOS has no
/// isolated process, so PDFium runs in this one, behind the pre-check
/// `renderPdf` has already run.
///
/// Never throws: if the app has no PDFium, or the core cannot be reached,
/// the answer is unavailable and the job fails with a typed error.
Future<EngineOutcome> renderInAppProcess(EngineRequest request) async {
  try {
    final library =
        _pdfiumPath ??= await renderChannel.invokeMethod<String>('pdfiumPath');
    if (library == null) return ServiceAnswer.unavailable.outcome;
    return await renderInProcess(request: request, pdfiumLibrary: library);
  } on MissingPluginException {
    return ServiceAnswer.unavailable.outcome;
  } on PlatformException {
    return ServiceAnswer.unavailable.outcome;
  }
}

/// The engine `renderPdf` uses here: in this process on iOS, the isolated
/// service everywhere else.
Future<EngineOutcome> Function(EngineRequest) renderEngine({bool? ios}) =>
    (ios ?? Platform.isIOS) ? renderInAppProcess : renderInService;

/// Sends a qpdf transform to the platform service (#80) and returns its
/// answer. [request]'s encoded transform can hold passwords; it is passed on
/// in memory only.
///
/// Never throws, like [callRenderService].
Future<ServiceAnswer> callTransformService(TransformRequest request) async {
  try {
    final answer = await renderChannel.invokeMapMethod<String, Object?>(
      'transform',
      {
        'input': request.input,
        'output': request.output,
        'transform': request.transform,
        'maxInputBytes': request.maxInputBytes.toInt(),
        'maxOutputBytes': request.maxOutputBytes.toInt(),
        'timeLimitMs': request.timeLimitMs.toInt(),
        'memoryBudgetBytes': request.memoryBudgetBytes.toInt(),
      },
    );
    return ServiceAnswer.fromMap(answer);
  } on MissingPluginException {
    return ServiceAnswer.unavailable;
  } on PlatformException {
    return ServiceAnswer.unavailable;
  }
}

/// Sends a search of [request]'s PDF to the platform service and returns its
/// answer. The encoded query is passed on in memory only. Never throws, like
/// [callRenderService].
Future<ServiceAnswer> callFindService(FindServiceRequest request) async {
  try {
    final answer = await renderChannel.invokeMapMethod<String, Object?>(
      'find',
      {
        'input': request.input,
        'output': request.output,
        'transform': request.query,
        'maxInputBytes': request.maxInputBytes.toInt(),
        'maxOutputBytes': request.maxOutputBytes.toInt(),
        'timeLimitMs': request.timeLimitMs.toInt(),
        'memoryBudgetBytes': request.memoryBudgetBytes.toInt(),
      },
    );
    return ServiceAnswer.fromMap(answer);
  } on MissingPluginException {
    return ServiceAnswer.unavailable;
  } on PlatformException {
    return ServiceAnswer.unavailable;
  }
}

/// The engine callback for `findInPdf`.
Future<EngineOutcome> findInService(FindServiceRequest request) async =>
    (await callFindService(request)).outcome;

/// Sends a recognition of [request]'s image to the platform service (#116)
/// and returns its answer. The platform supplies the model. Never throws,
/// like [callRenderService].
Future<ServiceAnswer> callOcrService(OcrServiceRequest request) async {
  try {
    final answer = await renderChannel.invokeMapMethod<String, Object?>(
      'ocr',
      {
        'input': request.input,
        'output': request.output,
        'maxInputBytes': request.maxInputBytes.toInt(),
        'maxOutputBytes': request.maxOutputBytes.toInt(),
        'timeLimitMs': request.timeLimitMs.toInt(),
        'memoryBudgetBytes': request.memoryBudgetBytes.toInt(),
      },
    );
    return ServiceAnswer.fromMap(answer);
  } on MissingPluginException {
    return ServiceAnswer.unavailable;
  } on PlatformException {
    return ServiceAnswer.unavailable;
  }
}

/// Sends a photo to the platform service to be written as a one-page PDF,
/// corrected (#117) or as it is (#121), and returns its answer. Never throws, like
/// [callRenderService].
Future<ServiceAnswer> callScanService(ScanServiceRequest request) async {
  try {
    final answer = await renderChannel.invokeMapMethod<String, Object?>(
      'scan',
      {
        'input': request.input,
        'output': request.output,
        'maxInputBytes': request.maxInputBytes.toInt(),
        'maxOutputBytes': request.maxOutputBytes.toInt(),
        'timeLimitMs': request.timeLimitMs.toInt(),
        'memoryBudgetBytes': request.memoryBudgetBytes.toInt(),
        'mode': request.mode,
      },
    );
    return ServiceAnswer.fromMap(answer);
  } on MissingPluginException {
    return ServiceAnswer.unavailable;
  } on PlatformException {
    return ServiceAnswer.unavailable;
  }
}

/// Sends a qpdf merge of [request]'s inputs, in order, to the platform
/// service (#84) and returns its answer. Never throws, like
/// [callRenderService].
Future<ServiceAnswer> callMergeService(MergeRequest request) async {
  try {
    final answer = await renderChannel.invokeMapMethod<String, Object?>(
      'merge',
      {
        'inputs': request.inputs,
        'output': request.output,
        'transform': request.transform,
        'maxInputBytes': request.maxInputBytes.toInt(),
        'maxOutputBytes': request.maxOutputBytes.toInt(),
        'timeLimitMs': request.timeLimitMs.toInt(),
        'memoryBudgetBytes': request.memoryBudgetBytes.toInt(),
      },
    );
    return ServiceAnswer.fromMap(answer);
  } on MissingPluginException {
    return ServiceAnswer.unavailable;
  } on PlatformException {
    return ServiceAnswer.unavailable;
  }
}

/// The engine callback for `mergePdfs`.
Future<EngineOutcome> mergeInService(MergeRequest request) async =>
    (await callMergeService(request)).outcome;

/// The engine callback for `transformPdf`.
Future<EngineOutcome> transformInService(TransformRequest request) async =>
    (await callTransformService(request)).outcome;

/// The engine callback for `recognizeImage`.
Future<EngineOutcome> ocrInService(OcrServiceRequest request) async =>
    (await callOcrService(request)).outcome;

/// [callScanService] as the scan engine the Rust job calls (#117).
Future<EngineOutcome> scanInService(ScanServiceRequest request) async =>
    (await callScanService(request)).outcome;

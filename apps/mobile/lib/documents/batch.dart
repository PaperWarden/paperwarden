// Batch (roadmap phase 11): the same steps on several PDFs, one file after
// another. Every step is one of the PDF tools' transforms, so each is
// checked and runs in the isolated service like it does on its own screen.
//
// A file's result exists only if all its steps worked. One that fails does
// not stop the others.

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../src/rust/api/probe.dart';
import '../src/rust/api/settings.dart';
import '../src/rust/api/transform.dart';
import 'pdf_tools_backend.dart';
import 'result_files.dart';
import 'viewer_backend.dart';

/// The most PDFs one batch takes: each is a private copy, and so is each
/// result.
const maxBatchFiles = 20;

/// What a batch can do to each PDF, in the order it is done. Repair comes
/// first so the others get a sound file, and the password last because
/// nothing can open the file after it.
enum BatchStep { repair, clean, rotate, compress, protect }

/// The steps a user chose. Never holds a password.
@immutable
class BatchPlan {
  const BatchPlan({
    this.steps = const {},
    this.quarterTurns = 1,
    this.level = PdfCompressLevel.balanced,
  });

  final Set<BatchStep> steps;

  /// For [BatchStep.rotate]: 1 to 3.
  final int quarterTurns;

  /// For [BatchStep.compress].
  final PdfCompressLevel level;

  BatchPlan copyWith({
    Set<BatchStep>? steps,
    int? quarterTurns,
    PdfCompressLevel? level,
  }) =>
      BatchPlan(
        steps: steps ?? this.steps,
        quarterTurns: quarterTurns ?? this.quarterTurns,
        level: level ?? this.level,
      );

  String encode() => jsonEncode({
        'version': 1,
        'steps': [
          for (final step in BatchStep.values)
            if (steps.contains(step)) step.name,
        ],
        'quarterTurns': quarterTurns,
        'level': level.name,
      });

  /// The plan [text] holds, or null if it isn't one this version knows. It
  /// can come from a backup file, so nothing in it is trusted.
  static BatchPlan? decode(String text) {
    try {
      if (jsonDecode(text)
          case {
            'version': 1,
            'steps': final List<Object?> names,
            'quarterTurns': final int turns,
            'level': final String level,
          } when names.isNotEmpty && turns >= 1 && turns <= 3) {
        return BatchPlan(
          steps: {
            for (final name in names) BatchStep.values.byName(name! as String),
          },
          quarterTurns: turns,
          level: PdfCompressLevel.values.byName(level),
        );
      }
    } on Object {
      // Not a plan.
    }
    return null;
  }

  /// The transform for [step].
  PdfTransform transform(BatchStep step, String password) => PdfTransform(
        kind: switch (step) {
          BatchStep.repair => PdfTransformKind.rewrite,
          BatchStep.clean => PdfTransformKind.sanitize,
          BatchStep.rotate => PdfTransformKind.rotate,
          BatchStep.compress => PdfTransformKind.compress,
          BatchStep.protect => PdfTransformKind.encrypt,
        },
        quarterTurns: step == BatchStep.rotate ? quarterTurns : 0,
        firstPage: 1,
        password: step == BatchStep.protect ? password : '',
        // The same password opens and owns the file, as in Add password.
        ownerPassword: step == BatchStep.protect ? password : '',
        compressLevel: level,
        // What Hidden details leaves out unless told otherwise.
        clean: step == BatchStep.clean
            ? const PdfClean(
                metadata: true,
                active: true,
                attachments: true,
                links: false,
                comments: true,
              )
            : noClean,
        order: Uint32List(0),
      );
}

/// One PDF of a batch.
typedef BatchInput = ({String path, int size, String name});

/// How one PDF of a batch ended.
sealed class BatchOutcome {
  const BatchOutcome(this.input);
  final BatchInput input;
}

final class BatchDone extends BatchOutcome {
  const BatchDone(super.input, this.result);
  final ResultPdf result;
}

/// Compress was the only step, and could not make it smaller.
final class BatchUnchanged extends BatchOutcome {
  const BatchUnchanged(super.input);
}

final class BatchFailed extends BatchOutcome {
  const BatchFailed(super.input, this.kind);
  final BridgeErrorKind kind;
}

/// Runs batches and saves what they made.
class BatchRunner {
  BatchRunner({PdfToolsBackend? tools, ResultFiles? files})
      : this._(tools, files ?? ResultFiles());

  BatchRunner._(PdfToolsBackend? tools, this._files)
      : _tools = tools ?? CorePdfToolsBackend(files: _files);

  final PdfToolsBackend _tools;
  final ResultFiles _files;

  /// Runs [plan] on each of [inputs]; [onStart] is told which one is next,
  /// [onEnd] how it ended.
  /// After [cancel], gives what was finished before it.
  Future<List<BatchOutcome>> run(
    List<BatchInput> inputs,
    BatchPlan plan,
    String password,
    ViewerCancel cancel, {
    void Function(int index)? onStart,
    void Function(BatchOutcome outcome)? onEnd,
  }) async {
    final outcomes = <BatchOutcome>[];
    for (final (index, input) in inputs.indexed) {
      if (cancel.isCancelled) break;
      onStart?.call(index);
      try {
        final result = await _runOne(input, plan, password, cancel);
        outcomes.add(
          result == null ? BatchUnchanged(input) : BatchDone(input, result),
        );
      } on BridgeError catch (error) {
        if (error.kind == BridgeErrorKind.cancelled) break;
        outcomes.add(BatchFailed(input, error.kind));
      }
      onEnd?.call(outcomes.last);
    }
    return outcomes;
  }

  Future<ResultPdf?> _runOne(
    BatchInput input,
    BatchPlan plan,
    String password,
    ViewerCancel cancel,
  ) async {
    ResultPdf? made;
    try {
      for (final step in BatchStep.values) {
        if (!plan.steps.contains(step)) continue;
        final next = await _tools.transform(
          made?.path ?? input.path,
          plan.transform(step, password),
          cancel,
        );
        if (step == BatchStep.compress &&
            next.bytes >= (made?.bytes ?? input.size)) {
          _tools.discard(next);
          continue;
        }
        if (made != null) _tools.discard(made);
        made = next;
      }
      return made;
    } on Object {
      // Half-done files are never kept: the password may be missing.
      if (made != null) _tools.discard(made);
      rethrow;
    }
  }

  /// See [ResultFiles.saveAll].
  Future<int?> saveAll(List<({ResultPdf file, String name})> files) =>
      _files.saveAll(files, 'application/pdf');

  void discard(ResultPdf result) => _tools.discard(result);
}

final batchRunnerProvider = Provider<BatchRunner>((ref) => BatchRunner());

/// Batches saved to run again.
abstract interface class SavedBatches {
  Future<Map<String, BatchPlan>> all();
  Future<void> save(String name, BatchPlan plan);
  Future<void> delete(String name);
}

/// In the local database.
class StoredBatches implements SavedBatches {
  StoredBatches(this._store);

  final SettingsStore _store;

  @override
  Future<Map<String, BatchPlan>> all() async => {
        for (final saved in await _store.workflows())
          if (BatchPlan.decode(saved.steps) case final plan?) saved.name: plan,
      };

  @override
  Future<void> save(String name, BatchPlan plan) =>
      _store.saveWorkflow(name: name, steps: plan.encode());

  @override
  Future<void> delete(String name) => _store.deleteWorkflow(name: name);
}

/// Where batches are saved. `main` overrides it with the local database;
/// null means there is none, and saving is not offered.
final savedBatchesProvider = Provider<SavedBatches?>((ref) => null);

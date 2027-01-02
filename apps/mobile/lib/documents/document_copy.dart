/// The words for what the document check found. The Rust core reports typed
/// values only, so all user-facing wording lives here, in one place.
library;

import '../src/rust/api/document.dart';
import '../src/rust/api/probe.dart';
import 'document_picker.dart';

/// Shown when a damaged file opened after repair.
const repairedTitle = 'This file was damaged';
const repairedBody =
    'PaperWarden repaired it so it could open. Some pages or content may be '
    'missing or look different. Your original file was not changed.';

/// Shown when content that could act on its own was found and not run.
const notRunTitle = 'Some content was not run';
const notRunIntro = 'PaperWarden never runs these or opens links by itself:';

/// Shown when a document is refused.
const refusedTitle = "PaperWarden can't open this file";
const refusedFooter =
    'Nothing in the file was run, and your original file was not changed.';

/// One line for each kind of content that was not run.
String notRunItem(DocumentNotice notice) => switch (notice) {
      DocumentNotice.scripts => 'Scripts',
      DocumentNotice.launchActions =>
        'Actions that would open other apps or files',
      DocumentNotice.webLinks => 'Links to websites',
      DocumentNotice.formSubmission =>
        'A form that would send its answers online',
      DocumentNotice.dataImport =>
        'An action that would import data from another file',
      DocumentNotice.otherDocuments => 'Links that would open other documents',
      DocumentNotice.embeddedFiles => 'Files attached inside the document',
      DocumentNotice.media => 'Video, sound or 3D content',
      DocumentNotice.interactiveForms =>
        'An interactive form that needs scripts',
      // Not content: the repair has its own notice.
      DocumentNotice.repaired => '',
    };

/// Why a document was refused, in plain words.
String refusalReason(RefusalReason reason) => switch (reason) {
      RefusalReason.notPdf => "This file isn't a PDF, whatever its name says.",
      RefusalReason.noContent => 'This PDF is empty or too damaged to repair.',
      RefusalReason.encrypted =>
        "This PDF uses a kind of encryption PaperWarden can't open.",
      RefusalReason.passwordRequired =>
        'This PDF needs a password. Remove it with the Password tool first, '
            'then try again.',
      RefusalReason.tooLarge =>
        'This file is larger than PaperWarden can open safely.',
      RefusalReason.nestedTooDeeply =>
        'This PDF is built in a way real documents never are, which is a '
            'common sign of an attack.',
      RefusalReason.tooManyParts =>
        'This PDF has more parts than PaperWarden can open safely.',
      RefusalReason.tooManyRevisions =>
        'This PDF has been saved over more times than PaperWarden can open '
            'safely.',
      RefusalReason.expandsTooMuch =>
        'Part of this PDF would expand to far more data than real documents '
            'hold, which is a common sign of an attack.',
      RefusalReason.imageTooLarge =>
        'This PDF contains an image too large to open safely.',
    };

// The viewer (#90).

/// Shown while the file is checked and its first page drawn.
const openingLabel = 'Opening this file safely…';

/// Shown when the user stopped opening the file.
const cancelledTitle = 'Opening stopped';
const cancelledBody =
    'Nothing was opened, and your original file was not changed.';

/// Shown when the file passed the check but could not be shown.
const failedTitle = "PaperWarden couldn't show this file";

/// Why a file that passed the check could not be shown.
String failureReason(BridgeErrorKind kind) => switch (kind) {
      BridgeErrorKind.unreadable => "The file couldn't be read.",
      BridgeErrorKind.timedOut =>
        'It took too long to draw, so PaperWarden stopped.',
      BridgeErrorKind.refused =>
        'It is larger or more complex than PaperWarden can show safely.',
      BridgeErrorKind.engineFailed =>
        "Its pages couldn't be drawn. Nothing in the file was run.",
      BridgeErrorKind.invalidInput ||
      BridgeErrorKind.storage ||
      BridgeErrorKind.cancelled =>
        'Something went wrong while opening it.',
    };

/// The label for page [number] (from 1) of [count], also read by screen
/// readers.
String pageLabel(int number, int count) => 'Page $number of $count';

/// Read by screen readers for a page without text.
const noPageText = 'This page has no text.';

/// Shown in place of a page whose drawing was stopped or failed.
const pageCancelled = 'Page not shown';
const pageFailed = "This page couldn't be shown";

/// Why picking a file failed.
String pickFailureMessage(PickFailure failure) => switch (failure) {
      PickFailure.tooLarge =>
        'This file is larger than PaperWarden can open safely.',
      PickFailure.unreadable => "That file couldn't be read.",
      PickFailure.unavailable => "The file picker couldn't be opened.",
    };

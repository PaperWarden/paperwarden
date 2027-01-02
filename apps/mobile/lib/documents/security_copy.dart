/// The words for what the security check found. The Rust core reports typed
/// values only; how serious each is, and how to say it, is decided here.
library;

import '../src/rust/api/document.dart';
import '../src/rust/api/inspect.dart';
import 'document_copy.dart';

/// How much a finding should worry the user.
enum Concern {
  /// Could harm the user if the file is opened elsewhere.
  danger,

  /// Worth knowing before opening it.
  caution,

  /// Ordinary, but not visible from outside.
  note,
}

/// One line of the report.
final class SecurityItem {
  const SecurityItem(this.concern, this.title, this.body,
      [this.details = const []]);

  final Concern concern;
  final String title;
  final String body;
  final List<String> details;
}

/// What the file is, in plain words.
String kindName(InspectedKind kind) => switch (kind) {
      InspectedKind.pdf => 'PDF document',
      InspectedKind.word => 'Word document',
      InspectedKind.excel => 'Excel workbook',
      InspectedKind.powerPoint => 'PowerPoint presentation',
      InspectedKind.openDocument => 'OpenDocument file',
      InspectedKind.legacyOffice => 'Older or password-protected Office file',
      InspectedKind.richText => 'Rich Text document',
      InspectedKind.zip => 'ZIP archive',
      InspectedKind.otherArchive => 'Archive',
      InspectedKind.image => 'Picture',
      InspectedKind.svg => 'SVG drawing',
      InspectedKind.webPage => 'Web page',
      InspectedKind.text => 'Text file',
      InspectedKind.program => 'Program or script',
      InspectedKind.unknown => 'Unknown kind of file',
    };

SecurityItem _finding(InspectedFinding finding) {
  final (concern, title, body) = switch (finding.kind) {
    InspectedFindingKind.program => (
        Concern.danger,
        'This is a program',
        'Opening it could install or run something. Only do that if you '
            'expected a program and trust who sent it.',
      ),
    InspectedFindingKind.disguisedName => (
        Concern.danger,
        'Its name is disguised',
        'The name is written to look like a different kind of file.',
      ),
    InspectedFindingKind.wrongExtension => (
        Concern.danger,
        "Its name doesn't match what it is",
        'The file is not what the end of its name says.',
      ),
    InspectedFindingKind.macros => (
        Concern.danger,
        'Contains macros',
        'Small programs that Office can run. Never choose "Enable content" '
            'unless you know who made this file and why it needs them.',
      ),
    InspectedFindingKind.activeX => (
        Concern.danger,
        'Contains ActiveX controls',
        'Program parts that Office on Windows can run.',
      ),
    InspectedFindingKind.scripts => (
        Concern.danger,
        'Contains scripts',
        'They run when the file is opened in a browser.',
      ),
    InspectedFindingKind.remoteContent => (
        Concern.danger,
        'Loads something from elsewhere',
        'Opening it in another app can contact these places, which can tell '
            'the sender you opened it or bring in harmful content.',
      ),
    InspectedFindingKind.embeddedObjects => (
        Concern.caution,
        'Has other files inside it',
        "Don't open them unless you expected them.",
      ),
    InspectedFindingKind.entityDeclarations => (
        Concern.danger,
        'Uses a known attack technique',
        'It declares XML entities, which ordinary documents never do. They '
            'can read files or use up all memory.',
      ),
    InspectedFindingKind.programsInside => (
        Concern.danger,
        'Has programs inside it',
        'Opening one could install or run something.',
      ),
    InspectedFindingKind.unsafePaths => (
        Concern.danger,
        'Would write outside its folder',
        'Unpacking it with a careless app could overwrite other files.',
      ),
    InspectedFindingKind.linkEntries => (
        Concern.danger,
        'Has links to other places on the device',
        'Unpacking it with a careless app could expose or overwrite other '
            'files.',
      ),
    InspectedFindingKind.disguisedEntries => (
        Concern.danger,
        'Has files with disguised names',
        'Their names are written to look like a different kind of file.',
      ),
    InspectedFindingKind.duplicateEntries => (
        Concern.caution,
        'Has files with the same name',
        'Unpacking it keeps only one of them, and apps may show different '
            'ones.',
      ),
    InspectedFindingKind.expandsTooMuch => (
        Concern.danger,
        'Expands to far too much data',
        'Unpacking it could fill this device. This is a common sign of an '
            'attack.',
      ),
    InspectedFindingKind.hugeImage => (
        Concern.danger,
        'The picture is impossibly large',
        'Opening it could use up all memory.',
      ),
    InspectedFindingKind.nestedArchives => (
        Concern.caution,
        'Has archives inside it',
        "What is in them wasn't checked.",
      ),
    InspectedFindingKind.passwordProtected => (
        Concern.caution,
        'Protected by a password',
        "What the password protects couldn't be checked. Harmful files are "
            'often sent this way, to get past such checks.',
      ),
    InspectedFindingKind.webLinks => (
        Concern.note,
        'Has links to websites',
        'They open only if you tap them. Check where they lead first.',
      ),
    InspectedFindingKind.damaged => (
        Concern.caution,
        'The file is damaged',
        'Parts of it could not be read or checked.',
      ),
    InspectedFindingKind.notFullyChecked => (
        Concern.caution,
        "Not everything could be checked",
        "PaperWarden can't see all of what is in this file.",
      ),
  };
  return SecurityItem(concern, title, body, finding.details);
}

/// The findings of the PDF pre-check.
List<SecurityItem> _pdfItems(PdfInspection pdf) {
  final refusal = pdf.refusal;
  if (refusal != null) {
    final attack = switch (refusal) {
      RefusalReason.nestedTooDeeply ||
      RefusalReason.expandsTooMuch ||
      RefusalReason.imageTooLarge =>
        true,
      _ => false,
    };
    return [
      SecurityItem(
        attack ? Concern.danger : Concern.caution,
        "PaperWarden won't open this PDF",
        refusalReason(refusal),
      ),
    ];
  }
  SecurityItem item(DocumentNotice notice) => switch (notice) {
        DocumentNotice.scripts => const SecurityItem(
            Concern.danger,
            'Contains scripts',
            'Some PDF apps run them. PaperWarden never does.',
          ),
        DocumentNotice.launchActions => const SecurityItem(
            Concern.danger,
            'Tries to open other apps or files',
            'Ordinary documents have no reason to.',
          ),
        DocumentNotice.formSubmission => const SecurityItem(
            Concern.caution,
            'Has a form that sends its answers online',
            'Check who receives them before you fill it in elsewhere.',
          ),
        DocumentNotice.dataImport => const SecurityItem(
            Concern.danger,
            'Tries to read data from another file',
            'Ordinary documents have no reason to.',
          ),
        DocumentNotice.otherDocuments => const SecurityItem(
            Concern.caution,
            'Has links to other documents',
            'They could be on this device or elsewhere.',
          ),
        DocumentNotice.embeddedFiles => const SecurityItem(
            Concern.caution,
            'Has files attached inside it',
            "Don't open them unless you expected them.",
          ),
        DocumentNotice.media => const SecurityItem(
            Concern.caution,
            'Has video, sound or 3D content',
            'PaperWarden never plays it.',
          ),
        DocumentNotice.interactiveForms => const SecurityItem(
            Concern.caution,
            'Has a form that needs scripts',
            'PaperWarden never runs them.',
          ),
        DocumentNotice.webLinks => const SecurityItem(
            Concern.note,
            'Has links to websites',
            'They open only if you tap them. Check where they lead first.',
          ),
        DocumentNotice.repaired => const SecurityItem(
            Concern.caution,
            'The file is damaged',
            'PaperWarden can repair it to show it.',
          ),
      };
  return [
    for (final notice in pdf.active) item(notice),
    if (pdf.damaged) item(DocumentNotice.repaired),
  ];
}

/// Everything to tell the user about [inspection], most serious first.
List<SecurityItem> securityItems(FileInspection inspection) {
  final pdf = inspection.pdf;
  final all = [
    ...inspection.findings.map(_finding),
    if (pdf != null) ..._pdfItems(pdf),
  ];
  return [
    for (final concern in Concern.values)
      ...all.where((item) => item.concern == concern),
  ];
}

/// The headline for [items].
String verdictTitle(List<SecurityItem> items) {
  final worst = items.isEmpty ? null : items.first.concern;
  return switch (worst) {
    Concern.danger => 'Be careful with this file',
    Concern.caution => 'Worth a look before you open it',
    Concern.note || null => 'Nothing suspicious found',
  };
}

/// What the end of [name] claims the file is: "PDF" for "bill.pdf".
String nameSays(String? name) {
  final dot = name?.lastIndexOf('.') ?? -1;
  if (name == null || dot < 1 || dot == name.length - 1) return 'Nothing';
  final end = name.substring(dot + 1);
  return end.length > 8 || end.contains(' ') ? 'Nothing' : end.toUpperCase();
}

/// Shown with every result.
const notAntivirusTitle = 'This is not an antivirus.';
const notAntivirus = 'It cannot promise a file is safe. If you did not expect '
    'it, ask the sender.';

//! The security check (roadmap phase 8): what a file really is, and what in
//! it could act on its own or mislead. It reads the private copy the picker
//! made, writes nothing, and runs or fetches nothing.

use paperwarden_inspect as inspect;

use super::document::{inspect_pdf_bytes, read_within_limit, PdfInspection};
use super::probe::{BridgeError, BridgeErrorKind, CancelHandle};

/// What a file is, by its content.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum InspectedKind {
    /// A PDF; see [`FileInspection::pdf`].
    Pdf,
    /// A Word document.
    Word,
    /// An Excel workbook.
    Excel,
    /// A PowerPoint presentation.
    PowerPoint,
    /// An OpenDocument file.
    OpenDocument,
    /// An older or password-protected Office file.
    LegacyOffice,
    /// A Rich Text Format document.
    RichText,
    /// A ZIP archive.
    Zip,
    /// Another kind of archive.
    OtherArchive,
    /// An image.
    Image,
    /// An SVG drawing.
    Svg,
    /// A web page.
    WebPage,
    /// Plain text.
    Text,
    /// A program or script.
    Program,
    /// None of these.
    Unknown,
}

/// Something the user should know before opening the file elsewhere. See
/// `paperwarden_inspect::FindingKind`.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum InspectedFindingKind {
    /// The file is a program or script.
    Program,
    /// The name is written to look like another kind of file.
    DisguisedName,
    /// The extension does not match the content.
    WrongExtension,
    /// Office macros.
    Macros,
    /// `ActiveX` controls.
    ActiveX,
    /// Scripts in a web page or drawing.
    Scripts,
    /// Content loaded from elsewhere on opening.
    RemoteContent,
    /// Embedded files or objects.
    EmbeddedObjects,
    /// XML entity declarations.
    EntityDeclarations,
    /// Programs in an archive.
    ProgramsInside,
    /// Entries that would be written outside the chosen folder.
    UnsafePaths,
    /// Entries that are links to other places.
    LinkEntries,
    /// Entries with disguised names.
    DisguisedEntries,
    /// Entries that would overwrite each other.
    DuplicateEntries,
    /// Content that expands far more than real content does.
    ExpandsTooMuch,
    /// An image far larger than real pictures.
    HugeImage,
    /// Archives in the archive.
    NestedArchives,
    /// Content behind a password, not checked.
    PasswordProtected,
    /// Links to web addresses.
    WebLinks,
    /// The file is damaged.
    Damaged,
    /// Some of the file could not be checked.
    NotFullyChecked,
}

/// One finding and a few names or addresses that show it.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct InspectedFinding {
    /// What was found.
    pub kind: InspectedFindingKind,
    /// Examples, fit to show as text.
    pub details: Vec<String>,
}

/// What the security check found.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct FileInspection {
    /// What the file is.
    pub kind: InspectedKind,
    /// Findings, each kind once, in a fixed order.
    pub findings: Vec<InspectedFinding>,
    /// The PDF pre-check's report, for a PDF.
    pub pdf: Option<PdfInspection>,
}

/// Checks the file at `path`, which the user knows as `name`.
///
/// Not `sync`: Dart gets a `Future`, so a large file never blocks the UI.
///
/// # Errors
///
/// - [`BridgeErrorKind::Unreadable`] if the file cannot be read.
/// - [`BridgeErrorKind::Refused`] if it is over the input limit.
/// - [`BridgeErrorKind::Cancelled`] if `cancel` is cancelled.
pub fn inspect_file(
    path: String,
    name: Option<String>,
    cancel: &CancelHandle,
) -> Result<FileInspection, BridgeError> {
    let bytes = read_within_limit(&path)?.ok_or_else(|| BridgeError {
        kind: BridgeErrorKind::Refused,
        message: "the file is over the input limit".to_owned(),
    })?;
    let token = cancel.token();
    let report = match inspect::inspect(&bytes, name.as_deref(), token) {
        Ok(report) => report,
        Err(inspect::Cancelled) => {
            token.check()?;
            return Err(BridgeError::invalid_input("the check was interrupted"));
        }
    };
    let pdf = if report.kind == inspect::FileKind::Pdf {
        Some(inspect_pdf_bytes(&bytes, cancel)?)
    } else {
        None
    };
    Ok(FileInspection {
        kind: kind(report.kind),
        findings: report
            .findings
            .into_iter()
            .map(|found| InspectedFinding {
                kind: finding(found.kind),
                details: found.details,
            })
            .collect(),
        pdf,
    })
}

fn kind(kind: inspect::FileKind) -> InspectedKind {
    match kind {
        inspect::FileKind::Pdf => InspectedKind::Pdf,
        inspect::FileKind::Word => InspectedKind::Word,
        inspect::FileKind::Excel => InspectedKind::Excel,
        inspect::FileKind::PowerPoint => InspectedKind::PowerPoint,
        inspect::FileKind::OpenDocument => InspectedKind::OpenDocument,
        inspect::FileKind::LegacyOffice => InspectedKind::LegacyOffice,
        inspect::FileKind::RichText => InspectedKind::RichText,
        inspect::FileKind::Zip => InspectedKind::Zip,
        inspect::FileKind::OtherArchive => InspectedKind::OtherArchive,
        inspect::FileKind::Image => InspectedKind::Image,
        inspect::FileKind::Svg => InspectedKind::Svg,
        inspect::FileKind::WebPage => InspectedKind::WebPage,
        inspect::FileKind::Text => InspectedKind::Text,
        inspect::FileKind::Program => InspectedKind::Program,
        inspect::FileKind::Unknown => InspectedKind::Unknown,
    }
}

fn finding(kind: inspect::FindingKind) -> InspectedFindingKind {
    match kind {
        inspect::FindingKind::Program => InspectedFindingKind::Program,
        inspect::FindingKind::DisguisedName => InspectedFindingKind::DisguisedName,
        inspect::FindingKind::WrongExtension => InspectedFindingKind::WrongExtension,
        inspect::FindingKind::Macros => InspectedFindingKind::Macros,
        inspect::FindingKind::ActiveX => InspectedFindingKind::ActiveX,
        inspect::FindingKind::Scripts => InspectedFindingKind::Scripts,
        inspect::FindingKind::RemoteContent => InspectedFindingKind::RemoteContent,
        inspect::FindingKind::EmbeddedObjects => InspectedFindingKind::EmbeddedObjects,
        inspect::FindingKind::EntityDeclarations => InspectedFindingKind::EntityDeclarations,
        inspect::FindingKind::ProgramsInside => InspectedFindingKind::ProgramsInside,
        inspect::FindingKind::UnsafePaths => InspectedFindingKind::UnsafePaths,
        inspect::FindingKind::LinkEntries => InspectedFindingKind::LinkEntries,
        inspect::FindingKind::DisguisedEntries => InspectedFindingKind::DisguisedEntries,
        inspect::FindingKind::DuplicateEntries => InspectedFindingKind::DuplicateEntries,
        inspect::FindingKind::ExpandsTooMuch => InspectedFindingKind::ExpandsTooMuch,
        inspect::FindingKind::HugeImage => InspectedFindingKind::HugeImage,
        inspect::FindingKind::NestedArchives => InspectedFindingKind::NestedArchives,
        inspect::FindingKind::PasswordProtected => InspectedFindingKind::PasswordProtected,
        inspect::FindingKind::WebLinks => InspectedFindingKind::WebLinks,
        inspect::FindingKind::Damaged => InspectedFindingKind::Damaged,
        inspect::FindingKind::NotFullyChecked => InspectedFindingKind::NotFullyChecked,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::Path;

    fn check(relative: &str, name: &str) -> FileInspection {
        let path = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../tests/corpus")
            .join(relative)
            .to_string_lossy()
            .into_owned();
        inspect_file(path, Some(name.to_owned()), &CancelHandle::new()).expect("inspected")
    }

    #[test]
    fn a_pdf_carries_the_pre_checks_report() {
        let found = check("security/pdf/hidden-data.pdf", "a.pdf");
        assert_eq!(found.kind, InspectedKind::Pdf);
        assert!(found.findings.is_empty());
        assert_eq!(found.pdf.expect("a PDF report").active.len(), 3);
    }

    #[test]
    fn findings_cross_with_their_details() {
        let found = check("security/office/remote-template.docx", "a.docx");
        assert_eq!(found.kind, InspectedKind::Word);
        assert_eq!(found.pdf, None);
        assert_eq!(
            found.findings,
            [InspectedFinding {
                kind: InspectedFindingKind::RemoteContent,
                details: vec!["paperwarden.invalid".to_owned()],
            }]
        );
    }

    #[test]
    fn a_missing_file_is_unreadable_and_cancel_stops_the_check() {
        let error = inspect_file("no/such".into(), None, &CancelHandle::new()).unwrap_err();
        assert_eq!(error.kind, BridgeErrorKind::Unreadable);

        let cancel = CancelHandle::new();
        cancel.cancel();
        let here = Path::new(env!("CARGO_MANIFEST_DIR")).join("Cargo.toml");
        let error = inspect_file(here.to_string_lossy().into_owned(), None, &cancel).unwrap_err();
        assert_eq!(error.kind, BridgeErrorKind::Cancelled);
    }
}

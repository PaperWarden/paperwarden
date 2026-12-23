//! The security inspector (roadmap phase 8): what a file really is, and what
//! in it could act on its own or mislead, without opening it.
//!
//! The file is identified by its content, never its name. Nothing is run,
//! fetched, extracted to disk or decoded as an image. Every read is bounded:
//! compressed parts are inflated only as far as needed and against one
//! budget for the whole file, and what could not be read is reported as
//! [`FindingKind::NotFullyChecked`] rather than passed over.
//!
//! PDFs are only identified here; `paperwarden-pdf-scan` inspects them.
//! This is not an antivirus: a file with no findings can still be harmful.

mod markup;
mod name;
mod office;
mod zip;

use paperwarden_core::CancellationToken;

/// Most details kept for one finding.
pub const MAX_DETAILS: usize = 5;
/// Longest detail, in characters.
pub const MAX_DETAIL_CHARS: usize = 120;
/// Most bytes inflated for one file, over all its parts.
const INFLATE_BUDGET: usize = 64 << 20;
/// Most pixels in an image before it is reported; as in the PDF pre-check.
const MAX_IMAGE_PIXELS: u64 = 40_000_000;

/// What a file is, by its content.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum FileKind {
    /// A PDF document.
    Pdf,
    /// A Word document (OOXML).
    Word,
    /// An Excel workbook (OOXML).
    Excel,
    /// A PowerPoint presentation (OOXML).
    PowerPoint,
    /// An OpenDocument file.
    OpenDocument,
    /// An older Office file (`.doc`, `.xls`, `.ppt`), or an Office file
    /// protected by a password: both are OLE2 containers.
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
    /// A program or script, for any system.
    Program,
    /// None of these.
    Unknown,
}

/// Something in a file the user should know before opening it elsewhere.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Ord, PartialOrd)]
pub enum FindingKind {
    /// The file is a program or script.
    Program,
    /// The name is written to look like another kind of file.
    DisguisedName,
    /// The name's extension does not match the content.
    WrongExtension,
    /// Office macros.
    Macros,
    /// `ActiveX` controls.
    ActiveX,
    /// Scripts in a web page or drawing.
    Scripts,
    /// Content loaded from elsewhere when the file is opened.
    RemoteContent,
    /// Other files or objects embedded in the document.
    EmbeddedObjects,
    /// XML entity declarations, which can read files or exhaust memory.
    EntityDeclarations,
    /// Programs inside an archive.
    ProgramsInside,
    /// Archive entries that would be written outside the chosen folder.
    UnsafePaths,
    /// Archive entries that are links to other places.
    LinkEntries,
    /// Archive entries whose names are disguised.
    DisguisedEntries,
    /// Archive entries that would overwrite each other.
    DuplicateEntries,
    /// Content that expands far more than real content does.
    ExpandsTooMuch,
    /// An image far larger than real pictures.
    HugeImage,
    /// Archives inside the archive.
    NestedArchives,
    /// Content protected by a password, which could not be checked.
    PasswordProtected,
    /// Links to web addresses, opened only when tapped.
    WebLinks,
    /// The file is damaged.
    Damaged,
    /// Some of the file could not be checked.
    NotFullyChecked,
}

/// One finding, with a few names or addresses that show it.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Finding {
    /// What was found.
    pub kind: FindingKind,
    /// At most [`MAX_DETAILS`] examples, fit to show as text.
    pub details: Vec<String>,
}

/// What the inspector found.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Report {
    /// What the file is.
    pub kind: FileKind,
    /// Findings, each kind once, in the order of [`FindingKind`].
    pub findings: Vec<Finding>,
}

/// The inspection was cancelled.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Cancelled;

/// Collects findings and spends the budget.
struct Job<'a> {
    findings: Vec<Finding>,
    budget: usize,
    token: &'a CancellationToken,
}

impl Job<'_> {
    fn add(&mut self, kind: FindingKind) {
        self.entry(kind);
    }

    /// Adds `detail` as an example of `kind`, unless there are enough.
    fn detail(&mut self, kind: FindingKind, detail: &str) {
        let detail = name::shown(detail);
        let finding = self.entry(kind);
        if finding.details.len() < MAX_DETAILS && !finding.details.contains(&detail) {
            finding.details.push(detail);
        }
    }

    fn entry(&mut self, kind: FindingKind) -> &mut Finding {
        let index = match self
            .findings
            .binary_search_by_key(&kind, |found| found.kind)
        {
            Ok(index) => index,
            Err(index) => {
                self.findings.insert(
                    index,
                    Finding {
                        kind,
                        details: Vec::new(),
                    },
                );
                index
            }
        };
        #[allow(clippy::indexing_slicing)] // `index` was found or inserted just above.
        &mut self.findings[index]
    }

    fn check(&self) -> Result<(), Cancelled> {
        self.token.check().map_err(|_| Cancelled)
    }
}

/// Inspects `data`, a file the user knows as `file_name`.
///
/// # Errors
///
/// [`Cancelled`] if `token` is cancelled.
pub fn inspect(
    data: &[u8],
    file_name: Option<&str>,
    token: &CancellationToken,
) -> Result<Report, Cancelled> {
    let mut job = Job {
        findings: Vec::new(),
        budget: INFLATE_BUDGET,
        token,
    };
    job.check()?;
    let mut kind = identify(data);
    match kind {
        FileKind::Zip => kind = office::inspect_zip(data, &mut job)?,
        FileKind::LegacyOffice => office::inspect_ole(data, &mut job),
        FileKind::RichText => office::inspect_rtf(data, &mut job),
        FileKind::Svg | FileKind::WebPage => markup::inspect_page(data, &mut job)?,
        FileKind::Image if png_pixels(data).is_some_and(|pixels| pixels > MAX_IMAGE_PIXELS) => {
            job.add(FindingKind::HugeImage);
        }
        _ => {}
    }
    if let Some(file_name) = file_name {
        let unclear = matches!(kind, FileKind::Text | FileKind::WebPage | FileKind::Unknown);
        if unclear && name::is_program(file_name) {
            kind = FileKind::Program;
        }
        name::check(file_name, kind, &mut job);
    }
    if kind == FileKind::Program {
        job.add(FindingKind::Program);
    }
    job.check()?;
    Ok(Report {
        kind,
        findings: job.findings,
    })
}

/// What `data` is, from its first bytes. A ZIP may turn out to be more.
fn identify(data: &[u8]) -> FileKind {
    let starts = |magic: &[u8]| data.starts_with(magic);
    let head = data.get(..data.len().min(1024)).unwrap_or_default();
    if starts(b"PK\x03\x04") || starts(b"PK\x05\x06") {
        FileKind::Zip
    } else if find(head, b"%PDF-").is_some() {
        FileKind::Pdf
    } else if starts(&[0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]) {
        FileKind::LegacyOffice
    } else if starts(b"{\\rt") {
        FileKind::RichText
    } else if starts(b"MZ")
        || starts(b"\x7FELF")
        || starts(b"dex\n")
        || starts(b"#!")
        || starts(&[0xCA, 0xFE, 0xBA, 0xBE])
        || starts(&[0xFE, 0xED, 0xFA, 0xCE])
        || starts(&[0xFE, 0xED, 0xFA, 0xCF])
        || starts(&[0xCE, 0xFA, 0xED, 0xFE])
        || starts(&[0xCF, 0xFA, 0xED, 0xFE])
    {
        FileKind::Program
    } else if starts(b"Rar!\x1A\x07")
        || starts(b"7z\xBC\xAF\x27\x1C")
        || starts(&[0x1F, 0x8B])
        || starts(b"BZh")
        || starts(b"\xFD7zXZ\0")
        || data.get(257..262) == Some(b"ustar")
    {
        FileKind::OtherArchive
    } else if starts(b"\x89PNG\r\n\x1A\n")
        || starts(&[0xFF, 0xD8, 0xFF])
        || starts(b"GIF8")
        || starts(b"II*\0")
        || starts(b"MM\0*")
        || (starts(b"BM") && data.get(6..10) == Some(&[0; 4]))
        || (starts(b"RIFF") && data.get(8..12) == Some(b"WEBP"))
        || is_heif(data)
    {
        FileKind::Image
    } else {
        text_kind(head)
    }
}

fn is_heif(data: &[u8]) -> bool {
    data.get(4..8) == Some(b"ftyp")
        && data.get(8..12).is_some_and(|brand| {
            [b"heic", b"heix", b"mif1", b"avif", b"heim"]
                .contains(&brand.try_into().unwrap_or(b"    "))
        })
}

/// Text, and which kind; `head` is the start of the file.
fn text_kind(head: &[u8]) -> FileKind {
    let text = markup::decode(head);
    if head.is_empty()
        || text
            .chars()
            .any(|c| c.is_control() && !matches!(c, '\n' | '\r' | '\t' | '\u{c}'))
    {
        return FileKind::Unknown;
    }
    let lower = text.to_ascii_lowercase();
    if lower.contains("<svg") {
        FileKind::Svg
    } else if ["<!doctype html", "<html", "<head", "<body", "<script"]
        .iter()
        .any(|tag| lower.contains(tag))
    {
        FileKind::WebPage
    } else {
        FileKind::Text
    }
}

/// Pixels a PNG's header declares.
fn png_pixels(data: &[u8]) -> Option<u64> {
    if !data.starts_with(b"\x89PNG") || data.get(12..16) != Some(b"IHDR") {
        return None;
    }
    let side = |range| {
        data.get(range)
            .and_then(|bytes: &[u8]| bytes.try_into().ok())
            .map(|bytes| u64::from(u32::from_be_bytes(bytes)))
    };
    Some(side(16..20)?.saturating_mul(side(20..24)?))
}

/// Where `needle` first occurs in `data`.
fn find(data: &[u8], needle: &[u8]) -> Option<usize> {
    data.windows(needle.len())
        .position(|window| window == needle)
}

#[cfg(test)]
mod tests;

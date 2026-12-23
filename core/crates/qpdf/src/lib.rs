//! qpdf structural transforms and encryption (feasibility spike PW-012;
//! `docs/feasibility/PW-012-qpdf.md`).
//!
//! qpdf 12.4.2 is built from pinned upstream source (`scripts/fetch_qpdf.py`,
//! `build.rs`) with its native crypto, and driven through its QPDFJob C API:
//! each operation is a JSON job description built here. qpdf never prints
//! (its logger discards everything) and never follows links or runs scripts;
//! it only reads and rewrites PDF structure.
//!
//! Before qpdf parses anything, [`QpdfProcessor`] runs PaperWarden's own
//! pre-check (`paperwarden-pdf-scan`), and qpdf's process-wide limits are set
//! once ([`LIMITS`]): its defaults leave Flate, DCT, PNG and TIFF decoding
//! memory unbounded. Every output is opened again by qpdf and pre-checked
//! before export ([`QpdfProcessor`] is also the job's verifier).
//!
//! Built without the fetched sources, the crate has no qpdf: every operation
//! returns [`QpdfError::Unavailable`] and [`available`] is `false`.

#[cfg(paperwarden_qpdf)]
#[allow(
    unsafe_code,
    reason = "qpdf's C API; every call and its SAFETY argument is in this one module"
)]
mod ffi;
#[cfg_attr(
    not(paperwarden_qpdf),
    allow(
        dead_code,
        reason = "drawing the answers is used only when qpdf is built in"
    )
)]
pub mod form;
#[cfg_attr(
    not(paperwarden_qpdf),
    allow(dead_code, reason = "used only when qpdf is built in")
)]
mod images;
#[cfg_attr(
    not(paperwarden_qpdf),
    allow(dead_code, reason = "burning is used only when qpdf is built in")
)]
pub mod redact;
pub mod service;
#[cfg_attr(
    not(paperwarden_qpdf),
    allow(dead_code, reason = "the drawing is used only when qpdf is built in")
)]
mod sign;

pub use redact::{Burned, Drawing, Redaction, MAX_REDACTED_PAGES, MAX_REDACTIONS};
pub use sign::{Ink, Placement, Signature, MAX_SIGNATURE_POINTS, MAX_SIGNATURE_STROKES};

use paperwarden_core::engine::{
    EngineError, Interruption, OutputVerifier, ProcessContext, Processor,
};
use paperwarden_core::validation::Rejection;
use paperwarden_core::Notice;
use paperwarden_pdf_scan::{scan, Interrupted, Report, ScanError, ScanLimits};
use std::cell::Cell;
use std::ffi::CString;
use std::fmt;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};

/// The qpdf release this crate builds.
pub const QPDF_VERSION: &str = "12.4.2";

/// qpdf's process-wide limits, as `(qpdf_param_e, value)`. They match the
/// pre-check's bounds (`ScanLimits::default()`) where both have one.
pub const LIMITS: &[(Limit, u32)] = &[
    (Limit::ParserMaxNesting, 32),
    (Limit::ParserMaxContainerSize, 1_000_000),
    (Limit::ParserMaxErrors, 15),
    (Limit::MaxStreamFilters, 8),
    (Limit::FlateMaxMemory, 64 << 20),
    (Limit::PngMaxMemory, 64 << 20),
    (Limit::TiffMaxMemory, 64 << 20),
    (Limit::RunLengthMaxMemory, 64 << 20),
    (Limit::DctMaxMemory, 64 << 20),
    (Limit::DocMaxWarnings, 1000),
];

/// One of qpdf's global limits (`qpdf_param_e` in `qpdf/Constants.h`).
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Limit {
    /// Warnings per document before qpdf gives up.
    DocMaxWarnings,
    /// Nesting depth of arrays and dictionaries.
    ParserMaxNesting,
    /// Parser errors before qpdf gives up on a damaged file.
    ParserMaxErrors,
    /// Elements in one array or dictionary.
    ParserMaxContainerSize,
    /// Filters on one stream.
    MaxStreamFilters,
    /// Memory for one DCT (JPEG) decode.
    DctMaxMemory,
    /// Memory for one Flate decode.
    FlateMaxMemory,
    /// Memory for one PNG predictor.
    PngMaxMemory,
    /// Memory for one run-length decode.
    RunLengthMaxMemory,
    /// Memory for one TIFF predictor.
    TiffMaxMemory,
}

impl Limit {
    /// The `qpdf_param_e` value.
    pub fn param(self) -> i32 {
        match self {
            Self::DocMaxWarnings => 0x12000,
            Self::ParserMaxNesting => 0x13000,
            Self::ParserMaxErrors => 0x13001,
            Self::ParserMaxContainerSize => 0x13002,
            Self::MaxStreamFilters => 0x14000,
            Self::DctMaxMemory => 0x14020,
            Self::FlateMaxMemory => 0x14030,
            Self::PngMaxMemory => 0x14040,
            Self::RunLengthMaxMemory => 0x14050,
            Self::TiffMaxMemory => 0x14060,
        }
    }
}

/// Why qpdf could not do what was asked.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum QpdfError {
    /// This build has no qpdf, or its limits could not be set.
    Unavailable,
    /// An argument was invalid: a password or path with a NUL byte, an
    /// empty owner password, or a page range out of order.
    InvalidArgument(&'static str),
    /// qpdf could not complete the operation: the file is not a PDF, is
    /// damaged beyond repair, exceeds one of qpdf's limits, or needs a
    /// password that was not given.
    Failed,
    /// The page range reaches outside the document.
    OutsideDocument,
    /// The result would be longer than the output limit.
    OutputTooLarge,
    /// The result did not reopen in qpdf with the expected number of pages.
    NotVerified,
}

impl fmt::Display for QpdfError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Unavailable => formatter.write_str("the PDF structure engine is unavailable"),
            Self::InvalidArgument(reason) => formatter.write_str(reason),
            Self::Failed => formatter.write_str("the PDF could not be processed"),
            Self::OutsideDocument => formatter.write_str("the page range is outside the document"),
            Self::OutputTooLarge => formatter.write_str("the result is too large"),
            Self::NotVerified => formatter.write_str("the result did not verify"),
        }
    }
}

impl std::error::Error for QpdfError {}

/// How an operation that succeeded went.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Outcome {
    /// No warnings.
    Clean,
    /// qpdf warned, typically because it repaired damage in the input.
    Repaired,
}

/// A quarter, half or three-quarter turn clockwise.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Rotation {
    /// 90 degrees.
    Quarter,
    /// 180 degrees.
    Half,
    /// 270 degrees.
    ThreeQuarters,
}

/// How hard [`Transform::Compress`] works on images (#118).
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum CompressLevel {
    /// Images at most 150 pixels per inch of their page, JPEG quality 75:
    /// sharp on screen and in print at normal sizes.
    Balanced,
    /// Images at most 100 pixels per inch, JPEG quality 55: for sending,
    /// where size matters more than detail.
    Smallest,
}

impl CompressLevel {
    fn settings(self) -> images::Settings {
        match self {
            Self::Balanced => images::Settings {
                pixels_per_inch: 150,
                quality: 75,
            },
            Self::Smallest => images::Settings {
                pixels_per_inch: 100,
                quality: 55,
            },
        }
    }
}

/// What [`Transform::Sanitize`] removes (roadmap phase 7). Whatever is
/// chosen, the result keeps no earlier saved versions and nothing the
/// document no longer uses: qpdf writes only what the newest version reaches.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct Clean {
    /// Document properties, XMP metadata, page thumbnails and application
    /// data.
    pub metadata: bool,
    /// JavaScript; actions that run on their own, launch applications,
    /// submit or import form data, or open other documents; movies, sounds,
    /// rich media and 3D; XFA forms.
    pub active: bool,
    /// Embedded files and file attachments.
    pub attachments: bool,
    /// Links to web addresses.
    pub links: bool,
    /// Comments, highlights and other markups, with their authors' names.
    pub comments: bool,
}

impl Clean {
    /// Everything.
    pub const ALL: Self = Self {
        metadata: true,
        active: true,
        attachments: true,
        links: true,
        comments: true,
    };

    fn bits(self) -> u8 {
        u8::from(self.metadata)
            | u8::from(self.active) << 1
            | u8::from(self.attachments) << 2
            | u8::from(self.links) << 3
            | u8::from(self.comments) << 4
    }

    fn from_bits(bits: u8) -> Option<Self> {
        (bits < 1 << 5).then_some(Self {
            metadata: bits & 1 != 0,
            active: bits & 1 << 1 != 0,
            attachments: bits & 1 << 2 != 0,
            links: bits & 1 << 3 != 0,
            comments: bits & 1 << 4 != 0,
        })
    }
}

/// Pages `first` to `last` (1-based, inclusive); `last: None` is the last
/// page.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct PageRange {
    /// The first page, from 1.
    pub first: u32,
    /// The last page, or `None` for the end of the document.
    pub last: Option<u32>,
}

impl PageRange {
    /// Every page.
    pub const ALL: Self = Self {
        first: 1,
        last: None,
    };

    fn spec(self) -> Result<String, QpdfError> {
        match self.last {
            _ if self.first == 0 => Err(QpdfError::InvalidArgument("pages count from 1")),
            Some(last) if last < self.first => {
                Err(QpdfError::InvalidArgument("the page range is out of order"))
            }
            Some(last) => Ok(format!("{}-{last}", self.first)),
            None => Ok(format!("{}-z", self.first)),
        }
    }

    /// How many pages the range selects in a document of `pages` pages, or
    /// `None` if it reaches past the end.
    pub fn len_in(self, pages: u32) -> Option<u32> {
        let last = self.last.unwrap_or(pages);
        (self.first >= 1 && last <= pages && last >= self.first).then(|| last - self.first + 1)
    }
}

/// A structural transform from one PDF to a new one.
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum Transform {
    /// Read and write the document again, repairing what qpdf can.
    Rewrite,
    /// Rotate `pages` clockwise.
    Rotate {
        /// How far.
        rotation: Rotation,
        /// Which pages.
        pages: PageRange,
    },
    /// Keep only `pages`.
    Extract {
        /// Which pages.
        pages: PageRange,
    },
    /// Append every page of `others`, in order.
    Merge {
        /// Further PDFs, already staged.
        others: Vec<PathBuf>,
    },
    /// Encrypt with AES-256 (revision 6). `owner` must not be empty; `user`
    /// may be, which lets anyone open the file but keeps it encrypted.
    Encrypt {
        /// The password needed to open the document.
        user: String,
        /// The password that controls permissions.
        owner: String,
    },
    /// Remove encryption, opening the input with `password`.
    Decrypt {
        /// The user or owner password.
        password: String,
    },
    /// Make the document smaller (#118): photos and scans are shrunk to the
    /// level's resolution for their page and re-encoded as JPEG where that
    /// is clearly smaller, and objects are packed into object streams. Text,
    /// vector graphics, masks and anything else are left as they are. Runs
    /// in memory only ([`transform_bytes`]).
    Compress {
        /// How hard.
        level: CompressLevel,
    },
    /// Remove what `clean` chooses: hidden data and active content (roadmap
    /// phase 7). The pages look as they did; earlier saved versions are
    /// always dropped, and an unencrypted result gets an ID made from its
    /// content, not the original's. Runs in memory only
    /// ([`transform_bytes`]).
    Sanitize {
        /// What to remove.
        clean: Clean,
    },
    /// Build a new document from the pages in `order` (1-based, in the order
    /// they are to appear): pages can be reordered, left out or repeated.
    /// Like [`Transform::Extract`], only the listed pages are copied, so
    /// nothing of the others can reach the result. Runs in memory only
    /// ([`transform_bytes`]); at most [`MAX_ARRANGE_PAGES`] pages.
    Arrange {
        /// The source page for each page of the result.
        order: Vec<u32>,
    },
    /// Draw a signature on a page, as vector strokes in the page's content
    /// (roadmap phase 10). The page's own content is kept as it was, in its
    /// own graphics state. A visible signature only, not a digital one.
    /// Runs in memory only ([`transform_bytes`]).
    Sign {
        /// What to draw, and where.
        signature: Signature,
    },
    /// Redact the boxes of `marks` for good (roadmap phase 9;
    /// `PRODUCT_INVARIANTS.md` 13): each page with a box is replaced by a
    /// picture of itself with the boxes burnt in, so nothing of what was
    /// under them, or of the page's text, is left. Form fields on those
    /// pages, the document's structure tree, properties and metadata go
    /// too. Its pages must be drawn first, by PDFium in the isolated service
    /// ([`service::serve_drawing`], [`redact_bytes`]).
    Redact {
        /// The boxes, at most [`MAX_REDACTIONS`].
        marks: Vec<Redaction>,
    },
    /// List the fields a user can fill in (roadmap phase 10). The result is
    /// not a PDF but [`form::write_form`]'s list. Runs in memory only
    /// ([`transform_bytes`]).
    ReadForm,
    /// Fill in form fields and draw their values. Any XFA form goes, since
    /// it holds every value again and would win over them. The result is read
    /// again, and must hold every value. Runs in memory only
    /// ([`transform_bytes`]).
    FillForm {
        /// The values, checked by [`form::check`].
        answers: Vec<form::Answer>,
    },
}

impl Transform {
    /// The password qpdf opens the input with, if any.
    fn input_password(&self) -> Option<&str> {
        match self {
            Self::Decrypt { password } => Some(password),
            _ => None,
        }
    }
}

/// Refuses text qpdf would read differently from what was meant: a NUL ends
/// a C string, so a password or path with one would be cut short.
fn no_nul(value: &str) -> Result<&str, QpdfError> {
    if value.contains('\0') {
        Err(QpdfError::InvalidArgument(
            "text for qpdf contains a NUL byte",
        ))
    } else {
        Ok(value)
    }
}

/// Appends `value` to `out` as a JSON string.
fn json_string(out: &mut String, value: &str) {
    out.push('"');
    for character in value.chars() {
        match character {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            character if u32::from(character) < 0x20 => {
                out.push_str(&format!("\\u{:04x}", u32::from(character)));
            }
            character => out.push(character),
        }
    }
    out.push('"');
}

fn path_str(path: &Path) -> Result<&str, QpdfError> {
    no_nul(
        path.to_str()
            .ok_or(QpdfError::InvalidArgument("the path is not valid text"))?,
    )
}

/// The QPDFJob JSON for `transform` from `input` to `output`.
fn job_json(input: &Path, output: &Path, transform: &Transform) -> Result<String, QpdfError> {
    let mut json = String::from("{\"inputFile\":");
    json_string(&mut json, path_str(input)?);
    json.push_str(",\"outputFile\":");
    json_string(&mut json, path_str(output)?);
    match transform {
        Transform::Rewrite => {}
        Transform::Rotate { rotation, pages } => {
            let degrees = match rotation {
                Rotation::Quarter => 90,
                Rotation::Half => 180,
                Rotation::ThreeQuarters => 270,
            };
            json.push_str(",\"rotate\":[");
            json_string(&mut json, &format!("+{degrees}:{}", pages.spec()?));
            json.push(']');
        }
        Transform::Extract { pages } => {
            json.push_str(",\"pages\":[{\"file\":\".\",\"range\":");
            json_string(&mut json, &pages.spec()?);
            json.push_str("}]");
        }
        Transform::Merge { others } => {
            json.push_str(",\"pages\":[{\"file\":\".\"}");
            for other in others {
                json.push_str(",{\"file\":");
                json_string(&mut json, path_str(other)?);
                json.push('}');
            }
            json.push(']');
        }
        Transform::Encrypt { user, owner } => {
            if owner.is_empty() {
                return Err(QpdfError::InvalidArgument("the owner password is empty"));
            }
            json.push_str(",\"encrypt\":{\"userPassword\":");
            json_string(&mut json, no_nul(user)?);
            json.push_str(",\"ownerPassword\":");
            json_string(&mut json, no_nul(owner)?);
            json.push_str(",\"256bit\":{}}");
        }
        Transform::Decrypt { password } => {
            json.push_str(",\"password\":");
            json_string(&mut json, no_nul(password)?);
            json.push_str(",\"decrypt\":\"\"");
        }
        // Images are recompressed by PaperWarden's own code, which a QPDFJob
        // cannot run.
        Transform::Compress { .. } => {
            return Err(QpdfError::InvalidArgument(
                "compressing runs in memory only",
            ))
        }
        // Like images for Compress, what is removed is chosen by
        // PaperWarden's own walk over the document.
        Transform::Sanitize { .. } => {
            return Err(QpdfError::InvalidArgument("cleaning runs in memory only"))
        }
        Transform::ReadForm | Transform::FillForm { .. } => {
            return Err(QpdfError::InvalidArgument("forms run in memory only"))
        }
        Transform::Arrange { .. } => {
            return Err(QpdfError::InvalidArgument(
                "arranging pages runs in memory only",
            ))
        }
        Transform::Sign { .. } => {
            return Err(QpdfError::InvalidArgument("signing runs in memory only"))
        }
        Transform::Redact { .. } => {
            return Err(QpdfError::InvalidArgument(
                "redacting runs in the isolated service only",
            ))
        }
    }
    json.push('}');
    Ok(json)
}

/// Whether this build includes qpdf.
pub fn available() -> bool {
    cfg!(paperwarden_qpdf)
}

/// Once per process: silences qpdf's default logger and sets [`LIMITS`].
/// `false` if either failed, in which case nothing may run.
#[cfg(paperwarden_qpdf)]
fn limited() -> bool {
    static SET: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *SET.get_or_init(|| {
        ffi::silence_default_logger()
            && LIMITS
                .iter()
                .all(|&(limit, value)| ffi::set_global(limit.param(), value))
    })
}

/// The value qpdf currently uses for `limit`, after the one-time setup;
/// `None` without qpdf. For tests and diagnostics.
pub fn limit_in_effect(limit: Limit) -> Option<u32> {
    #[cfg(paperwarden_qpdf)]
    {
        limited().then(|| ffi::get_global(limit.param())).flatten()
    }
    #[cfg(not(paperwarden_qpdf))]
    {
        let _ = limit;
        None
    }
}

/// A string for qpdf, which must not contain NUL. The bytes are cleared on
/// drop, since job descriptions can carry passwords (best effort: copies
/// qpdf makes are its own).
struct Secret(Option<CString>);

impl Secret {
    fn new(value: String) -> Result<Self, QpdfError> {
        CString::new(value)
            .map(|value| Self(Some(value)))
            .map_err(|_| QpdfError::InvalidArgument("text for qpdf contains a NUL byte"))
    }

    #[cfg(paperwarden_qpdf)]
    fn get(&self) -> &std::ffi::CStr {
        self.0.as_deref().unwrap_or_default()
    }
}

impl Drop for Secret {
    fn drop(&mut self) {
        if let Some(value) = self.0.take() {
            let mut bytes = value.into_bytes();
            bytes.fill(0);
            std::hint::black_box(&bytes);
        }
    }
}

/// Runs `transform`, writing a new PDF at `output`. `input` is never
/// modified.
///
/// # Errors
///
/// [`QpdfError`].
pub fn transform(input: &Path, output: &Path, transform: &Transform) -> Result<Outcome, QpdfError> {
    let job = Secret::new(job_json(input, output, transform)?)?;
    run(&job)
}

/// A PDF transformed in memory.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Transformed {
    /// The new PDF.
    pub bytes: Vec<u8>,
    /// Its number of pages, as qpdf reopened it.
    pub pages: u32,
    /// Whether qpdf repaired the input.
    pub outcome: Outcome,
}

/// Runs a single-input `transform` on the PDF in `input` without touching
/// the file system: what the isolated Android service runs (#80), and what
/// [`QpdfProcessor`] runs everywhere.
///
/// The result is opened again by qpdf before it is returned (with the user
/// password, for [`Transform::Encrypt`]) and must have the expected number
/// of pages. [`Transform::Extract`] copies only the chosen pages into a new
/// document, so nothing of the other pages can reach the result.
///
/// # Errors
///
/// - [`QpdfError::InvalidArgument`] for [`Transform::Merge`] (it needs every
///   input staged), an empty owner password, a range out of order, or text
///   with a NUL byte;
/// - [`QpdfError::OutsideDocument`] if the range reaches past the last page;
/// - [`QpdfError::OutputTooLarge`] if the result is over `max_output_bytes`;
/// - [`QpdfError::NotVerified`] if the result does not reopen as expected;
/// - [`QpdfError::Failed`] if qpdf cannot read or write the document,
///   including without the password it needs;
/// - [`QpdfError::Unavailable`] without qpdf.
pub fn transform_bytes(
    input: &[u8],
    transform: &Transform,
    max_output_bytes: u64,
) -> Result<Transformed, QpdfError> {
    // Arguments are checked before qpdf sees anything.
    let zero_based = |range: &PageRange| -> Result<(u32, Option<u32>), QpdfError> {
        range.spec()?;
        Ok((range.first - 1, range.last.map(|last| last - 1)))
    };
    let password = transform
        .input_password()
        .map(|password| Secret::new(password.to_owned()))
        .transpose()?;
    let mut passwords = None;
    let op = match transform {
        Transform::Rewrite => MemoryOp::Rewrite,
        Transform::Rotate { rotation, pages } => {
            let (first, last) = zero_based(pages)?;
            let degrees = match rotation {
                Rotation::Quarter => 90,
                Rotation::Half => 180,
                Rotation::ThreeQuarters => 270,
            };
            MemoryOp::Rotate {
                degrees,
                first,
                last,
            }
        }
        Transform::Extract { pages } => {
            let (first, last) = zero_based(pages)?;
            MemoryOp::Extract { first, last }
        }
        Transform::Merge { .. } => {
            return Err(QpdfError::InvalidArgument(
                "merging needs every input staged",
            ))
        }
        Transform::Encrypt { user, owner } => {
            if owner.is_empty() {
                return Err(QpdfError::InvalidArgument("the owner password is empty"));
            }
            passwords = Some((Secret::new(user.clone())?, Secret::new(owner.clone())?));
            MemoryOp::Encrypt
        }
        Transform::Decrypt { .. } => MemoryOp::Decrypt,
        Transform::Compress { level } => MemoryOp::Compress(level.settings()),
        Transform::Sanitize { clean } => MemoryOp::Sanitize(*clean),
        Transform::Arrange { order } => {
            if order.is_empty() || order.len() > MAX_ARRANGE_PAGES {
                return Err(QpdfError::InvalidArgument("the page list is empty or long"));
            }
            MemoryOp::Arrange(
                order
                    .iter()
                    .map(|&page| {
                        page.checked_sub(1)
                            .ok_or(QpdfError::InvalidArgument("pages count from 1"))
                    })
                    .collect::<Result<_, _>>()?,
            )
        }
        Transform::Sign { signature } => {
            signature.check()?;
            MemoryOp::Sign(signature.clone())
        }
        Transform::ReadForm => MemoryOp::ReadForm,
        Transform::FillForm { answers } => {
            form::check(answers)?;
            MemoryOp::FillForm(answers.clone())
        }
        // PDFium must draw the pages first: see redact_bytes.
        Transform::Redact { marks } => {
            redact::check(marks)?;
            return Err(QpdfError::InvalidArgument(
                "redacting needs its pages drawn first",
            ));
        }
    };
    memory(
        input,
        password.as_ref(),
        passwords.as_ref(),
        &op,
        max_output_bytes,
    )
}

/// Redacts the PDF in `input` (see [`Transform::Redact`]) without touching
/// the file system: each page of `burned`, drawn and burnt in from `marks`
/// ([`redact::burn`]), replaces its page. `burned` must hold exactly the
/// pages `marks` fall on. The result is opened again by qpdf before it is
/// returned and must have as many pages as `input`.
///
/// # Errors
///
/// - [`QpdfError::InvalidArgument`] for marks [`redact::check`] refuses, or
///   `burned` that does not match them;
/// - [`QpdfError::OutsideDocument`] for a mark past the last page;
/// - [`QpdfError::OutputTooLarge`], [`QpdfError::NotVerified`],
///   [`QpdfError::Failed`] and [`QpdfError::Unavailable`] as for
///   [`transform_bytes`].
pub fn redact_bytes(
    input: &[u8],
    marks: &[Redaction],
    burned: &[Burned],
    max_output_bytes: u64,
) -> Result<Transformed, QpdfError> {
    redact::check(marks)?;
    let drawn: Vec<u32> = burned.iter().map(|page| page.index).collect();
    if drawn != redact::pages(marks) {
        return Err(QpdfError::InvalidArgument(
            "the drawn pages don't match the redactions",
        ));
    }
    memory(
        input,
        None,
        None,
        &MemoryOp::Redact(burned.to_vec()),
        max_output_bytes,
    )
}

/// Merges the PDFs in `inputs`, in order, without touching the file system
/// (#82): every page of the second and later documents is appended to the
/// first. The result is opened again by qpdf before it is returned, and its
/// page count must be the sum of the inputs'.
///
/// # Errors
///
/// - [`QpdfError::InvalidArgument`] for fewer than two inputs;
/// - [`QpdfError::OutputTooLarge`] if the result is over `max_output_bytes`;
/// - [`QpdfError::NotVerified`] if the result does not reopen as expected;
/// - [`QpdfError::Failed`] if qpdf cannot read one of the inputs, or one
///   needs a password;
/// - [`QpdfError::Unavailable`] without qpdf.
pub fn merge_bytes(inputs: &[&[u8]], max_output_bytes: u64) -> Result<Transformed, QpdfError> {
    if inputs.len() < 2 {
        return Err(QpdfError::InvalidArgument(
            "merging needs at least two PDFs",
        ));
    }
    merged(inputs, max_output_bytes)
}

#[cfg(paperwarden_qpdf)]
fn merged(inputs: &[&[u8]], limit: u64) -> Result<Transformed, QpdfError> {
    if !limited() {
        return Err(QpdfError::Unavailable);
    }
    ffi::merge_memory(inputs, limit)
        .map(transformed)
        .map_err(memory_error)
}

#[cfg(not(paperwarden_qpdf))]
fn merged(_: &[&[u8]], _: u64) -> Result<Transformed, QpdfError> {
    Err(QpdfError::Unavailable)
}

#[cfg(paperwarden_qpdf)]
fn transformed(memory: ffi::Memory) -> Transformed {
    Transformed {
        bytes: memory.bytes,
        pages: memory.pages,
        outcome: if memory.warned {
            Outcome::Repaired
        } else {
            Outcome::Clean
        },
    }
}

#[cfg(paperwarden_qpdf)]
fn memory_error(error: ffi::MemoryError) -> QpdfError {
    use ffi::MemoryError;
    match error {
        MemoryError::Unavailable => QpdfError::Unavailable,
        MemoryError::Failed => QpdfError::Failed,
        MemoryError::Outside => QpdfError::OutsideDocument,
        MemoryError::TooLarge => QpdfError::OutputTooLarge,
        MemoryError::NotVerified => QpdfError::NotVerified,
    }
}

/// [`transform_bytes`]'s operation, before the passwords are attached.
#[cfg_attr(
    not(paperwarden_qpdf),
    allow(dead_code, reason = "read only when qpdf is built in")
)]
enum MemoryOp {
    Rewrite,
    Rotate {
        degrees: i32,
        first: u32,
        last: Option<u32>,
    },
    Extract {
        first: u32,
        last: Option<u32>,
    },
    Encrypt,
    Decrypt,
    Compress(images::Settings),
    Sanitize(Clean),
    /// Zero-based source pages, in result order.
    Arrange(Vec<u32>),
    /// A checked signature.
    Sign(Signature),
    /// Checked, burnt-in pages, in order.
    Redact(Vec<Burned>),
    ReadForm,
    /// Checked answers.
    FillForm(Vec<form::Answer>),
}

#[cfg(paperwarden_qpdf)]
fn memory(
    input: &[u8],
    password: Option<&Secret>,
    passwords: Option<&(Secret, Secret)>,
    op: &MemoryOp,
    limit: u64,
) -> Result<Transformed, QpdfError> {
    use ffi::MemoryOp as Op;
    if !limited() {
        return Err(QpdfError::Unavailable);
    }
    let op = match (op, passwords) {
        (MemoryOp::Rewrite, _) => Op::Rewrite,
        (
            &MemoryOp::Rotate {
                degrees,
                first,
                last,
            },
            _,
        ) => Op::Rotate {
            degrees,
            first,
            last,
        },
        (&MemoryOp::Extract { first, last }, _) => Op::Extract { first, last },
        (MemoryOp::Encrypt, Some((user, owner))) => Op::Encrypt {
            user: user.get(),
            owner: owner.get(),
        },
        (MemoryOp::Encrypt, None) => {
            return Err(QpdfError::InvalidArgument("the owner password is empty"))
        }
        (MemoryOp::Decrypt, _) => Op::Decrypt,
        (&MemoryOp::Compress(settings), _) => Op::Compress(settings),
        (&MemoryOp::Sanitize(clean), _) => Op::Sanitize(clean),
        (MemoryOp::Arrange(order), _) => Op::Arrange(order),
        (MemoryOp::Sign(signature), _) => Op::Sign(signature),
        (MemoryOp::Redact(burned), _) => Op::Redact(burned),
        (MemoryOp::ReadForm, _) => Op::ReadForm,
        (MemoryOp::FillForm(answers), _) => Op::FillForm(answers),
    };
    ffi::transform_memory(input, password.map(Secret::get), &op, limit)
        .map(transformed)
        .map_err(memory_error)
}

#[cfg(not(paperwarden_qpdf))]
fn memory(
    _: &[u8],
    _: Option<&Secret>,
    _: Option<&(Secret, Secret)>,
    _: &MemoryOp,
    _: u64,
) -> Result<Transformed, QpdfError> {
    Err(QpdfError::Unavailable)
}

/// The encoded form of a [`Transform`] starts with this, and its version.
const SPEC_MAGIC: &[u8; 4] = b"PWT1";
/// The longest encoded transform [`Transform::decode`] accepts.
///
/// It crosses to the service through a pipe that is filled before it is
/// read, so it must fit a pipe's buffer, 64 KiB on Android.
pub const MAX_SPEC_BYTES: usize = 32_768;

/// The most pages a [`Transform::Arrange`] can list: what fits in a spec.
pub const MAX_ARRANGE_PAGES: usize = 1000;

/// Reads an encoded transform front to back.
struct SpecReader<'a>(&'a [u8]);

impl<'a> SpecReader<'a> {
    fn take(&mut self, n: usize) -> Option<&'a [u8]> {
        let (head, tail) = self.0.split_at_checked(n)?;
        self.0 = tail;
        Some(head)
    }

    fn byte(&mut self) -> Option<u8> {
        self.take(1)?.first().copied()
    }

    fn u16(&mut self) -> Option<u16> {
        Some(u16::from_le_bytes(self.take(2)?.try_into().ok()?))
    }

    fn u32(&mut self) -> Option<u32> {
        Some(u32::from_le_bytes(self.take(4)?.try_into().ok()?))
    }

    fn pages(&mut self) -> Option<PageRange> {
        let first = self.u32()?;
        let last = Some(self.u32()?).filter(|&last| last != 0);
        Some(PageRange { first, last })
    }

    fn text(&mut self) -> Option<String> {
        let len = usize::try_from(self.u32()?).ok()?;
        String::from_utf8(self.take(len)?.to_vec()).ok()
    }
}

impl Transform {
    /// The transform as bytes, to hand to the isolated service (#80), which
    /// reads it with [`Transform::decode`]. The bytes can hold passwords:
    /// keep them in memory only and clear them after use.
    ///
    /// # Errors
    ///
    /// [`QpdfError::InvalidArgument`] for a [`Transform::Merge`] of paths
    /// (only a merge of the job's staged inputs, with `others` empty, crosses
    /// to the service), redactions [`redact::check`] refuses, or a password
    /// too long to encode.
    pub fn encode(&self) -> Result<Vec<u8>, QpdfError> {
        let mut out = SPEC_MAGIC.to_vec();
        let range = |out: &mut Vec<u8>, pages: &PageRange| {
            out.extend_from_slice(&pages.first.to_le_bytes());
            out.extend_from_slice(&pages.last.unwrap_or(0).to_le_bytes());
        };
        let text = |out: &mut Vec<u8>, value: &str| {
            let len = u32::try_from(value.len()).unwrap_or(u32::MAX);
            out.extend_from_slice(&len.to_le_bytes());
            out.extend_from_slice(value.as_bytes());
        };
        match self {
            Self::Rewrite => out.push(1),
            Self::Rotate { rotation, pages } => {
                out.push(2);
                out.push(match rotation {
                    Rotation::Quarter => 1,
                    Rotation::Half => 2,
                    Rotation::ThreeQuarters => 3,
                });
                range(&mut out, pages);
            }
            Self::Extract { pages } => {
                out.push(3);
                range(&mut out, pages);
            }
            Self::Encrypt { user, owner } => {
                out.push(4);
                text(&mut out, user);
                text(&mut out, owner);
            }
            Self::Decrypt { password } => {
                out.push(5);
                text(&mut out, password);
            }
            // A merge of the job's staged inputs (#84); a merge of other
            // paths never crosses to the service.
            Self::Merge { others } if others.is_empty() => out.push(6),
            Self::Merge { .. } => {
                return Err(QpdfError::InvalidArgument(
                    "only a merge of staged inputs can be encoded",
                ))
            }
            Self::Compress { level } => {
                out.push(7);
                out.push(match level {
                    CompressLevel::Balanced => 1,
                    CompressLevel::Smallest => 2,
                });
            }
            Self::Sanitize { clean } => {
                out.push(8);
                out.push(clean.bits());
            }
            Self::Sign { signature } => {
                out.push(10);
                out.extend_from_slice(&signature.page.to_le_bytes());
                let place = signature.place;
                for value in [place.x, place.y, place.width, place.height] {
                    out.extend_from_slice(&value.to_le_bytes());
                }
                out.push(match signature.ink {
                    Ink::Black => 1,
                    Ink::Blue => 2,
                });
                let count = |len: usize| u16::try_from(len).unwrap_or(u16::MAX).to_le_bytes();
                out.extend_from_slice(&count(signature.strokes.len()));
                for stroke in &signature.strokes {
                    out.extend_from_slice(&count(stroke.len()));
                    for (x, y) in stroke {
                        out.extend_from_slice(&x.to_le_bytes());
                        out.extend_from_slice(&y.to_le_bytes());
                    }
                }
            }
            Self::Redact { marks } => {
                // What the service would refuse is refused here.
                redact::check(marks)?;
                out.push(11);
                let count = u16::try_from(marks.len()).unwrap_or(u16::MAX);
                out.extend_from_slice(&count.to_le_bytes());
                for mark in marks {
                    out.extend_from_slice(&mark.page.to_le_bytes());
                    let area = mark.area;
                    for value in [area.x, area.y, area.width, area.height] {
                        out.extend_from_slice(&value.to_le_bytes());
                    }
                }
            }
            Self::ReadForm => out.push(12),
            Self::FillForm { answers } => {
                form::check(answers)?;
                out.push(13);
                let count = u16::try_from(answers.len()).unwrap_or(u16::MAX);
                out.extend_from_slice(&count.to_le_bytes());
                for answer in answers {
                    out.extend_from_slice(&answer.field.to_le_bytes());
                    text(&mut out, &answer.value);
                }
            }
            Self::Arrange { order } => {
                out.push(9);
                let count = u32::try_from(order.len()).unwrap_or(u32::MAX);
                out.extend_from_slice(&count.to_le_bytes());
                for page in order {
                    out.extend_from_slice(&page.to_le_bytes());
                }
            }
        }
        if out.len() > MAX_SPEC_BYTES {
            out.fill(0);
            return Err(QpdfError::InvalidArgument(
                "a password is too long, or the answers together are",
            ));
        }
        Ok(out)
    }

    /// Reads a transform written by [`Transform::encode`]; `None` for
    /// anything else, including trailing bytes.
    pub fn decode(bytes: &[u8]) -> Option<Self> {
        if bytes.len() > MAX_SPEC_BYTES {
            return None;
        }
        let mut reader = SpecReader(bytes.strip_prefix(SPEC_MAGIC)?);
        let transform = match reader.byte()? {
            1 => Self::Rewrite,
            2 => {
                let rotation = match reader.byte()? {
                    1 => Rotation::Quarter,
                    2 => Rotation::Half,
                    3 => Rotation::ThreeQuarters,
                    _ => return None,
                };
                Self::Rotate {
                    rotation,
                    pages: reader.pages()?,
                }
            }
            3 => Self::Extract {
                pages: reader.pages()?,
            },
            4 => Self::Encrypt {
                user: reader.text()?,
                owner: reader.text()?,
            },
            5 => Self::Decrypt {
                password: reader.text()?,
            },
            6 => Self::Merge { others: Vec::new() },
            7 => Self::Compress {
                level: match reader.byte()? {
                    1 => CompressLevel::Balanced,
                    2 => CompressLevel::Smallest,
                    _ => return None,
                },
            },
            8 => Self::Sanitize {
                clean: Clean::from_bits(reader.byte()?)?,
            },
            9 => {
                let count = usize::try_from(reader.u32()?).ok()?;
                if count == 0 || count > MAX_ARRANGE_PAGES {
                    return None;
                }
                let order = (0..count)
                    .map(|_| reader.u32())
                    .collect::<Option<Vec<_>>>()?;
                Self::Arrange { order }
            }
            10 => {
                let page = reader.u32()?;
                let place = Placement {
                    x: reader.u16()?,
                    y: reader.u16()?,
                    width: reader.u16()?,
                    height: reader.u16()?,
                };
                let ink = match reader.byte()? {
                    1 => Ink::Black,
                    2 => Ink::Blue,
                    _ => return None,
                };
                let strokes = (0..reader.u16()?)
                    .map(|_| {
                        (0..reader.u16()?)
                            .map(|_| Some((reader.u16()?, reader.u16()?)))
                            .collect::<Option<Vec<_>>>()
                    })
                    .collect::<Option<Vec<_>>>()?;
                let signature = Signature {
                    page,
                    place,
                    ink,
                    strokes,
                };
                // Only what could be signed is read back.
                signature.check().ok()?;
                Self::Sign { signature }
            }
            11 => {
                let count = reader.u16()?;
                if usize::from(count) > MAX_REDACTIONS {
                    return None;
                }
                let marks = (0..count)
                    .map(|_| {
                        Some(Redaction {
                            page: reader.u32()?,
                            area: Placement {
                                x: reader.u16()?,
                                y: reader.u16()?,
                                width: reader.u16()?,
                                height: reader.u16()?,
                            },
                        })
                    })
                    .collect::<Option<Vec<_>>>()?;
                // Only what could be redacted is read back.
                redact::check(&marks).ok()?;
                Self::Redact { marks }
            }
            12 => Self::ReadForm,
            13 => {
                let answers = (0..reader.u16()?)
                    .map(|_| {
                        Some(form::Answer {
                            field: reader.u32()?,
                            value: reader.text()?,
                        })
                    })
                    .collect::<Option<Vec<_>>>()?;
                form::check(&answers).ok()?;
                Self::FillForm { answers }
            }
            _ => return None,
        };
        reader.0.is_empty().then_some(transform)
    }
}

/// Checks the structure of the PDF at `input`, opened with `password` if
/// it needs one.
///
/// # Errors
///
/// [`QpdfError::Failed`] if qpdf finds errors.
pub fn check(input: &Path, password: Option<&str>) -> Result<Outcome, QpdfError> {
    let mut json = String::from("{\"inputFile\":");
    json_string(&mut json, path_str(input)?);
    if let Some(password) = password {
        json.push_str(",\"password\":");
        json_string(&mut json, no_nul(password)?);
    }
    json.push_str(",\"check\":\"\"}");
    run(&Secret::new(json)?)
}

#[cfg(paperwarden_qpdf)]
fn run(job: &Secret) -> Result<Outcome, QpdfError> {
    if !limited() {
        return Err(QpdfError::Unavailable);
    }
    // QPDFJob's exit codes: 0 success, 2 errors, 3 warnings.
    match ffi::run_job(job.get()) {
        Some(0) => Ok(Outcome::Clean),
        Some(3) => Ok(Outcome::Repaired),
        Some(_) => Err(QpdfError::Failed),
        None => Err(QpdfError::Unavailable),
    }
}

#[cfg(not(paperwarden_qpdf))]
fn run(_: &Secret) -> Result<Outcome, QpdfError> {
    Err(QpdfError::Unavailable)
}

/// The number of pages in the PDF at `path`, opened with `password` if it
/// needs one.
///
/// # Errors
///
/// [`QpdfError::Failed`] if qpdf cannot open it, including without the
/// password it needs or with a wrong one.
pub fn page_count(path: &Path, password: Option<&str>) -> Result<u32, QpdfError> {
    let path = Secret::new(path_str(path)?.to_owned())?;
    let password = password
        .map(|password| Secret::new(password.to_owned()))
        .transpose()?;
    pages(&path, password.as_ref())
}

#[cfg(paperwarden_qpdf)]
fn pages(path: &Secret, password: Option<&Secret>) -> Result<u32, QpdfError> {
    if !limited() {
        return Err(QpdfError::Unavailable);
    }
    ffi::page_count(path.get(), password.map(Secret::get)).ok_or(QpdfError::Failed)
}

#[cfg(not(paperwarden_qpdf))]
fn pages(_: &Secret, _: Option<&Secret>) -> Result<u32, QpdfError> {
    Err(QpdfError::Unavailable)
}

/// PaperWarden's pre-check, as a job step (the same mapping as
/// `paperwarden_pdf::precheck`, without depending on PDFium).
fn precheck(
    bytes: &[u8],
    limits: &ScanLimits,
    mut checkpoint: impl FnMut() -> Result<(), Interruption>,
) -> Result<Report, EngineError> {
    let mut interruption = None;
    let result = scan(bytes, limits, &mut || {
        checkpoint().map_err(|stopped| {
            interruption = Some(stopped);
            Interrupted
        })
    });
    match result {
        Ok(report) => Ok(report),
        Err(ScanError::Limit(limit)) => Err(EngineError::LimitExceeded(limit.reason())),
        Err(ScanError::Interrupted) => Err(EngineError::Interrupted(
            interruption.unwrap_or(Interruption::Cancelled),
        )),
        Err(error) => Err(EngineError::Failed(error.reason())),
    }
}

fn engine_error(error: QpdfError) -> EngineError {
    match error {
        QpdfError::Unavailable => EngineError::Failed("the PDF structure engine is unavailable"),
        QpdfError::InvalidArgument(reason) => EngineError::Failed(reason),
        QpdfError::Failed => EngineError::Failed("the PDF could not be processed"),
        QpdfError::OutsideDocument => EngineError::Failed("the page range is outside the document"),
        QpdfError::OutputTooLarge => EngineError::OutputLimit,
        QpdfError::NotVerified => EngineError::Failed("the result did not verify"),
    }
}

/// A single-input transform as a job: pre-check, qpdf, then verification of
/// the output (page count through qpdf, and the pre-check again on an
/// unencrypted result). Use the same value as the job's processor and
/// verifier.
///
/// [`Transform::Merge`] merges the job's staged inputs, in order
/// ([`JobRunner::run_many`](paperwarden_core::JobRunner::run_many)); its
/// `others` must be empty, since a job reads only what it staged. Every
/// input is pre-checked, and the result's page count must be their sum.
#[derive(Debug)]
pub struct QpdfProcessor {
    transform: Transform,
    limits: ScanLimits,
    expected_pages: Cell<Option<u32>>,
}

impl QpdfProcessor {
    /// A processor for `transform`.
    pub fn new(transform: Transform) -> Self {
        Self {
            transform,
            limits: ScanLimits::default(),
            expected_pages: Cell::new(None),
        }
    }

    /// The password the output opens with, if it needs one.
    fn output_password(&self) -> Option<&str> {
        match &self.transform {
            Transform::Encrypt { user, .. } if !user.is_empty() => Some(user),
            _ => None,
        }
    }
}

impl QpdfProcessor {
    /// Merges the job's staged inputs, in order (#82), after pre-checking
    /// each.
    fn merge(
        &self,
        context: &mut ProcessContext<'_>,
        others: &[PathBuf],
    ) -> Result<(), EngineError> {
        // Inside a job only staged copies are read, never other paths.
        if !others.is_empty() {
            return Err(EngineError::Failed(
                "a merge job merges its staged inputs only",
            ));
        }
        if context.inputs().len() < 2 {
            return Err(EngineError::Failed("merging needs at least two PDFs"));
        }
        let mut documents = Vec::with_capacity(context.inputs().len());
        let mut notices = Vec::new();
        for input in context.inputs() {
            let mut bytes = Vec::new();
            std::fs::File::open(input.path())?
                .take(input.len())
                .read_to_end(&mut bytes)?;
            let report = precheck(&bytes, &self.limits, || context.checkpoint())?;
            notices.extend(report.notices());
            documents.push(bytes);
        }
        for notice in notices {
            context.notice(notice);
        }
        context.checkpoint()?;

        let inputs: Vec<&[u8]> = documents.iter().map(Vec::as_slice).collect();
        let merged = merge_bytes(&inputs, u64::MAX).map_err(engine_error)?;
        drop(inputs);
        drop(documents);
        self.expected_pages.set(Some(merged.pages));
        let mut output = context.create_output()?;
        output.write_all(&merged.bytes)?;
        output.flush()?;
        drop(output);
        if merged.outcome == Outcome::Repaired {
            context.notice(Notice::Repaired);
        }
        context.checkpoint()?;
        Ok(())
    }
}

impl Processor for QpdfProcessor {
    fn process(&self, context: &mut ProcessContext<'_>) -> Result<(), EngineError> {
        self.expected_pages.set(None);
        if let Transform::Merge { others } = &self.transform {
            return self.merge(context, others);
        }
        // PaperWarden's pre-check first. A password-protected input cannot
        // be measured before it is decrypted, so for Decrypt the pre-check
        // runs on the decrypted output instead (in verify).
        let mut bytes = Vec::new();
        std::fs::File::open(context.input_path())?
            .take(context.input_len())
            .read_to_end(&mut bytes)?;
        if !matches!(self.transform, Transform::Decrypt { .. }) {
            let report = precheck(&bytes, &self.limits, || context.checkpoint())?;
            for notice in report.notices() {
                context.notice(notice);
            }
        }
        context.checkpoint()?;

        // In memory, as in the Android service; the job's output writer
        // enforces the output limit.
        let transformed =
            transform_bytes(&bytes, &self.transform, u64::MAX).map_err(engine_error)?;
        drop(bytes);
        self.expected_pages.set(Some(transformed.pages));
        let mut output = context.create_output()?;
        output.write_all(&transformed.bytes)?;
        output.flush()?;
        drop(output);
        if transformed.outcome == Outcome::Repaired {
            context.notice(Notice::Repaired);
        }
        context.checkpoint()?;
        Ok(())
    }
}

impl OutputVerifier for QpdfProcessor {
    fn verify(&self, output: &Path, _len: u64) -> Result<(), Rejection> {
        let Some(expected) = self.expected_pages.get() else {
            return Err(Rejection("the job did not run"));
        };
        let pages = page_count(output, self.output_password())
            .map_err(|_| Rejection("the result is not a PDF qpdf can open"))?;
        if pages != expected {
            return Err(Rejection("the result has the wrong number of pages"));
        }
        // An unencrypted result must pass the pre-check like any input.
        if !matches!(self.transform, Transform::Encrypt { .. }) {
            let bytes =
                std::fs::read(output).map_err(|_| Rejection("the result cannot be read"))?;
            scan(&bytes, &self.limits, &mut || Ok(()))
                .map_err(|_| Rejection("the result does not pass the PDF pre-check"))?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn json(transform: &Transform) -> String {
        job_json(Path::new("/w/in.pdf"), Path::new("/w/out.pdf"), transform).unwrap()
    }

    #[test]
    fn each_transform_becomes_a_qpdf_job() {
        let head = r#"{"inputFile":"/w/in.pdf","outputFile":"/w/out.pdf""#;
        let cases = [
            (Transform::Rewrite, "}"),
            (
                Transform::Rotate {
                    rotation: Rotation::Quarter,
                    pages: PageRange::ALL,
                },
                r#","rotate":["+90:1-z"]}"#,
            ),
            (
                Transform::Extract {
                    pages: PageRange {
                        first: 2,
                        last: Some(3),
                    },
                },
                r#","pages":[{"file":".","range":"2-3"}]}"#,
            ),
            (
                Transform::Merge {
                    others: vec![PathBuf::from("/w/b.pdf")],
                },
                r#","pages":[{"file":"."},{"file":"/w/b.pdf"}]}"#,
            ),
            (
                Transform::Encrypt {
                    user: "u".into(),
                    owner: "o".into(),
                },
                r#","encrypt":{"userPassword":"u","ownerPassword":"o","256bit":{}}}"#,
            ),
            (
                Transform::Decrypt {
                    password: "p".into(),
                },
                r#","password":"p","decrypt":""}"#,
            ),
        ];
        for (transform, tail) in cases {
            assert_eq!(json(&transform), format!("{head}{tail}"), "{transform:?}");
        }
    }

    #[test]
    fn json_strings_are_escaped() {
        let mut out = String::new();
        json_string(&mut out, "a\"b\\c\n\u{1}é");
        assert_eq!(out, r#""a\"b\\c\u000a\u0001é""#);
        // A password cannot add keys to the job.
        let job = json(&Transform::Decrypt {
            password: r#"x","outputFile":"/etc/passwd"#.into(),
        });
        assert_eq!(job.matches("\"outputFile\":").count(), 1);
    }

    #[test]
    fn invalid_arguments_are_refused_before_qpdf() {
        let invalid = [
            Transform::Encrypt {
                user: "u".into(),
                owner: String::new(),
            },
            Transform::Extract {
                pages: PageRange {
                    first: 0,
                    last: None,
                },
            },
            Transform::Rotate {
                rotation: Rotation::Half,
                pages: PageRange {
                    first: 3,
                    last: Some(2),
                },
            },
        ];
        for transform in invalid {
            assert!(
                matches!(
                    job_json(Path::new("a"), Path::new("b"), &transform),
                    Err(QpdfError::InvalidArgument(_))
                ),
                "{transform:?}"
            );
        }
        let nul = transform(
            Path::new("a"),
            Path::new("b"),
            &Transform::Decrypt {
                password: "a\0b".into(),
            },
        );
        assert!(matches!(nul, Err(QpdfError::InvalidArgument(_))));
    }

    #[test]
    fn every_single_input_transform_round_trips_through_its_encoding() {
        let range = PageRange {
            first: 2,
            last: Some(7),
        };
        let transforms = [
            Transform::Rewrite,
            Transform::Rotate {
                rotation: Rotation::ThreeQuarters,
                pages: PageRange::ALL,
            },
            Transform::Rotate {
                rotation: Rotation::Quarter,
                pages: range,
            },
            Transform::Extract { pages: range },
            Transform::Encrypt {
                user: String::new(),
                owner: "o\"\u{e9}".into(),
            },
            Transform::Decrypt {
                password: "p".into(),
            },
            Transform::Merge { others: Vec::new() },
            Transform::Compress {
                level: CompressLevel::Balanced,
            },
            Transform::Compress {
                level: CompressLevel::Smallest,
            },
            Transform::Sanitize {
                clean: Clean::default(),
            },
            Transform::Sanitize { clean: Clean::ALL },
            Transform::Sanitize {
                clean: Clean {
                    metadata: true,
                    links: true,
                    ..Clean::default()
                },
            },
            Transform::Arrange { order: vec![1] },
            Transform::Arrange {
                order: vec![3, 1, 1, 2],
            },
            Transform::Arrange {
                order: (1..=1000).collect(),
            },
            Transform::Sign {
                signature: Signature {
                    page: 3,
                    place: Placement {
                        x: 100,
                        y: 200,
                        width: 3000,
                        height: 1000,
                    },
                    ink: Ink::Blue,
                    strokes: vec![vec![(1, 2), (3, 4)], vec![(65_535, 0)]],
                },
            },
            // The largest signature fits in a spec.
            Transform::Sign {
                signature: Signature {
                    page: u32::MAX,
                    place: Placement {
                        x: 0,
                        y: 0,
                        width: 65_535,
                        height: 65_535,
                    },
                    ink: Ink::Black,
                    strokes: vec![
                        vec![(7, 7); MAX_SIGNATURE_POINTS / MAX_SIGNATURE_STROKES];
                        MAX_SIGNATURE_STROKES
                    ],
                },
            },
            Transform::Redact {
                marks: vec![
                    Redaction {
                        page: 2,
                        area: Placement {
                            x: 10,
                            y: 20,
                            width: 3000,
                            height: 1000,
                        },
                    },
                    Redaction {
                        page: 1,
                        area: Placement {
                            x: 0,
                            y: 0,
                            width: 65535,
                            height: 65535,
                        },
                    },
                ],
            },
            // The most redactions fit in a spec.
            Transform::Redact {
                marks: (0..MAX_REDACTIONS)
                    .map(|n| Redaction {
                        page: u32::try_from(n % MAX_REDACTED_PAGES).unwrap() + 1,
                        area: Placement {
                            x: 1,
                            y: 2,
                            width: 3,
                            height: 4,
                        },
                    })
                    .collect(),
            },
        ];
        for transform in transforms {
            let bytes = transform.encode().unwrap();
            assert_eq!(Transform::decode(&bytes), Some(transform.clone()));
            // Every truncation, and any trailing byte, is refused.
            for cut in 0..bytes.len() {
                assert_eq!(Transform::decode(&bytes[..cut]), None, "{transform:?}");
            }
            let mut longer = bytes.clone();
            longer.push(0);
            assert_eq!(Transform::decode(&longer), None, "{transform:?}");
        }
    }

    #[test]
    fn compressing_and_cleaning_run_in_memory_only() {
        for transform in [
            Transform::Compress {
                level: CompressLevel::Balanced,
            },
            Transform::Sanitize { clean: Clean::ALL },
            Transform::Arrange { order: vec![1] },
            Transform::Sign {
                signature: Signature {
                    page: 1,
                    place: Placement {
                        x: 0,
                        y: 0,
                        width: 1,
                        height: 1,
                    },
                    ink: Ink::Black,
                    strokes: vec![vec![(0, 0)]],
                },
            },
            Transform::Redact {
                marks: vec![Redaction {
                    page: 1,
                    area: Placement {
                        x: 0,
                        y: 0,
                        width: 1,
                        height: 1,
                    },
                }],
            },
        ] {
            assert!(matches!(
                job_json(Path::new("a"), Path::new("b"), &transform),
                Err(QpdfError::InvalidArgument(_))
            ));
        }
    }

    #[test]
    fn each_part_of_a_clean_has_its_own_bit() {
        for bits in 0..32u8 {
            assert_eq!(Clean::from_bits(bits).map(Clean::bits), Some(bits));
        }
        assert_eq!(Clean::from_bits(32), None);
        assert_eq!(Clean::ALL.bits(), 31);
    }

    #[test]
    fn what_cannot_be_encoded_or_decoded_is_refused() {
        // A merge of paths outside the job never crosses to the service.
        let merge = Transform::Merge {
            others: vec![PathBuf::from("/elsewhere.pdf")],
        };
        assert!(matches!(merge.encode(), Err(QpdfError::InvalidArgument(_))));
        let long = Transform::Decrypt {
            password: "x".repeat(MAX_SPEC_BYTES),
        };
        assert!(matches!(long.encode(), Err(QpdfError::InvalidArgument(_))));
        // Redactions the service would refuse are not encoded.
        for marks in [
            Vec::new(),
            vec![Redaction {
                page: 1,
                area: Placement {
                    x: 65_000,
                    y: 0,
                    width: 1000,
                    height: 1,
                },
            }],
        ] {
            let redact = Transform::Redact { marks };
            assert!(matches!(
                redact.encode(),
                Err(QpdfError::InvalidArgument(_))
            ));
        }
        for bad in [
            &b""[..],
            b"PWT0\x01",
            b"PWT1\x00",
            b"PWT1\x09",
            b"PWT1\x02\x04\x01\x00\x00\x00\x00\x00\x00\x00",
            b"PWT1\x05\xff\xff\xff\xff",
            b"PWT1\x05\x01\x00\x00\x00\xff",
            b"PWT1\x07\x00",
            b"PWT1\x07\x03",
            b"PWT1\x08",
            b"PWT1\x08\x20",
            b"PWT1\x08\xff",
            b"PWT1\x0a",
            // A signature in an ink that doesn't exist.
            b"PWT1\x0a\x01\x00\x00\x00\x00\x00\x00\x00\x01\x00\x01\x00\x03\x01\x00\x01\x00\x00\x00\x00\x00",
            // With no strokes.
            b"PWT1\x0a\x01\x00\x00\x00\x00\x00\x00\x00\x01\x00\x01\x00\x01\x00\x00",
            // Reaching past the right edge.
            b"PWT1\x0a\x01\x00\x00\x00\x01\x00\x00\x00\xff\xff\x01\x00\x01\x01\x00\x01\x00\x00\x00\x00\x00",
            // On page 0.
            b"PWT1\x0a\x00\x00\x00\x00\x00\x00\x00\x00\x01\x00\x01\x00\x01\x01\x00\x01\x00\x00\x00\x00\x00",
            // No redactions.
            b"PWT1\x0b\x00\x00",
            // A redaction with no width.
            b"PWT1\x0b\x01\x00\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x01\x00",
            // On page 0.
            b"PWT1\x0b\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x01\x00\x01\x00",
            // More redactions than allowed (the count alone is refused).
            b"PWT1\x0b\x01\x01",
        ] {
            assert_eq!(Transform::decode(bad), None, "{bad:?}");
        }
    }

    #[test]
    fn memory_transforms_check_their_arguments_before_qpdf() {
        let one = b"%PDF-1.7\n";
        let invalid = [
            Transform::Merge { others: Vec::new() },
            Transform::Redact { marks: Vec::new() },
            // Valid, but it needs its pages drawn (redact_bytes).
            Transform::Redact {
                marks: vec![Redaction {
                    page: 1,
                    area: Placement {
                        x: 0,
                        y: 0,
                        width: 1,
                        height: 1,
                    },
                }],
            },
            Transform::Sign {
                signature: Signature {
                    page: 1,
                    place: Placement {
                        x: 0,
                        y: 0,
                        width: 1,
                        height: 1,
                    },
                    ink: Ink::Black,
                    strokes: Vec::new(),
                },
            },
            Transform::Encrypt {
                user: "u".into(),
                owner: String::new(),
            },
            Transform::Extract {
                pages: PageRange {
                    first: 0,
                    last: None,
                },
            },
            Transform::Rotate {
                rotation: Rotation::Half,
                pages: PageRange {
                    first: 3,
                    last: Some(2),
                },
            },
            Transform::Decrypt {
                password: "a\0b".into(),
            },
        ];
        for transform in invalid {
            assert!(
                matches!(
                    transform_bytes(one, &transform, u64::MAX),
                    Err(QpdfError::InvalidArgument(_))
                ),
                "{transform:?}"
            );
        }
    }

    #[test]
    fn page_ranges_count_pages_inside_the_document() {
        let range = |first, last| PageRange { first, last };
        assert_eq!(PageRange::ALL.len_in(5), Some(5));
        assert_eq!(range(2, Some(3)).len_in(5), Some(2));
        assert_eq!(range(5, None).len_in(5), Some(1));
        assert_eq!(range(2, Some(6)).len_in(5), None);
        assert_eq!(range(6, None).len_in(5), None);
        assert_eq!(range(0, None).len_in(5), None);
    }

    #[test]
    fn every_limit_has_a_distinct_qpdf_parameter() {
        let mut params: Vec<_> = LIMITS.iter().map(|(limit, _)| limit.param()).collect();
        params.sort_unstable();
        params.dedup();
        assert_eq!(params.len(), LIMITS.len());
    }

    #[cfg(not(paperwarden_qpdf))]
    #[test]
    fn without_qpdf_every_operation_is_unavailable() {
        assert!(!available());
        let result = transform(Path::new("a"), Path::new("b"), &Transform::Rewrite);
        assert_eq!(result, Err(QpdfError::Unavailable));
        assert_eq!(
            page_count(Path::new("a"), None),
            Err(QpdfError::Unavailable)
        );
    }
}

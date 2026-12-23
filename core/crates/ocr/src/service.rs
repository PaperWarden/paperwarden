//! Tesseract in the disposable, confined service process (#112, PW-015).
//!
//! Tesseract's C functions do not catch C++ exceptions, so one that escaped
//! would abort the process (`ffi.rs`). On Android the app therefore never
//! runs it: like PDFium and qpdf, it runs in the service declared with
//! `android:isolatedProcess` (no permissions, no network, no access to the
//! app's files), which is handed the image, the model and the job's output as
//! file descriptors and calls [`serve`]. That:
//!
//! 1. confines the process (watchdog at the time limit, memory ceiling)
//!    before reading anything;
//! 2. decodes the image in safe Rust ([`GrayImage::from_image`]), turns it
//!    upright by its orientation tag and shrinks it to at most
//!    [`MAX_SIDE`] pixels a side;
//! 3. recognises it at whichever quarter turn reads best
//!    ([`detect_rotation`]) and writes the text and its confidence, within
//!    the output limit.
//!
//! One process serves one job, as for rendering.

use std::fs::File;
use std::io::{self, Read, Write};
use std::time::{Duration, Instant};

use paperwarden_core::CancellationToken;
use paperwarden_service::{read_bounded, Capped};
pub use paperwarden_service::{JobBounds, ServiceStatus};

use crate::{detect_rotation, Bounds, GrayImage, Model, OcrError, MAX_MODEL_BYTES};

/// The language of the bundled model.
pub const MODEL_LANGUAGE: &str = "eng";

/// The longest side an image is recognised at. A phone photo of a page is
/// far larger; at this size its text is still about 300 pixels per inch.
pub const MAX_SIDE: u32 = 3000;

/// The most bytes of text the service returns: far more than a page holds,
/// bounded so a hostile image cannot fill the answer.
pub const MAX_TEXT_BYTES: usize = 256 << 10;

/// The service's answer starts with this tag and its version.
const RECOGNIZED_MAGIC: &[u8; 4] = b"PWT1";

/// What the app asks the service to do.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct OcrRequest {
    /// The job's input limit; the staged image never exceeds it.
    pub max_input_bytes: u64,
    /// The job's output limit.
    pub max_output_bytes: u64,
    /// The time left in the job.
    pub time_limit: Duration,
    /// Memory the job may use above the service's starting size.
    pub memory_budget: u64,
}

impl OcrRequest {
    /// The limits the job runs under.
    pub fn bounds(&self) -> JobBounds {
        JobBounds {
            max_input_bytes: self.max_input_bytes,
            max_output_bytes: self.max_output_bytes,
            time_limit: self.time_limit,
            memory_budget: self.memory_budget,
        }
    }
}

/// What recognition found, as the service answers it.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Recognized<'a> {
    /// Mean word confidence, 0 to 100.
    pub confidence: i32,
    /// The text, lines separated by newlines; may be empty.
    pub text: &'a str,
}

/// Confines this process, then recognises the image read from `input` with
/// the model read from `model`, and writes the answer to `output`.
///
/// Call it only in the service process: it sets process-wide limits that
/// cannot be undone, and the watchdog kills the process at the time limit.
pub fn serve(input: File, model: File, output: File, request: &OcrRequest) -> ServiceStatus {
    paperwarden_service::run_confined(&request.bounds(), |deadline| {
        recognize_into(input, model, output, request, deadline)
    })
}

fn recognize_into(
    input: impl Read,
    model: impl Read,
    output: impl Write,
    request: &OcrRequest,
    deadline: Instant,
) -> ServiceStatus {
    let bytes = match read_bounded(input, request.max_input_bytes) {
        Ok(Some(bytes)) => bytes,
        Ok(None) => return ServiceStatus::InputTooLarge,
        Err(_) => return ServiceStatus::Unreadable,
    };
    let limit = u64::try_from(MAX_MODEL_BYTES).unwrap_or(u64::MAX);
    let Ok(Some(model_bytes)) = read_bounded(model, limit) else {
        return ServiceStatus::LibraryUnavailable;
    };
    let Ok(model) = Model::new(MODEL_LANGUAGE, model_bytes) else {
        return ServiceStatus::LibraryUnavailable;
    };
    let image = match GrayImage::from_image(&bytes) {
        Ok(image) => image.fit_within(MAX_SIDE),
        Err(OcrError::ImageTooLarge) => return ServiceStatus::InputTooLarge,
        Err(_) => return ServiceStatus::OpenFailed,
    };
    drop(bytes);
    let time_limit = deadline.saturating_duration_since(Instant::now());
    if time_limit.is_zero() {
        return ServiceStatus::TimedOut;
    }
    let bounds = Bounds {
        ppi: 300,
        time_limit,
        cancel: CancellationToken::new(),
    };
    let recognition = match detect_rotation(&model, &image, &bounds) {
        Ok((_, recognition)) => recognition,
        Err(error) => return failure(error),
    };
    let mut output = Capped::new(output, request.max_output_bytes);
    match write_recognized(
        &mut output,
        recognition.mean_confidence,
        bounded_text(&recognition.text),
    ) {
        Ok(()) => ServiceStatus::Recognized,
        Err(error) if error.kind() == io::ErrorKind::FileTooLarge => ServiceStatus::OutputTooLarge,
        Err(_) => ServiceStatus::WriteFailed,
    }
}

fn failure(error: OcrError) -> ServiceStatus {
    match error {
        OcrError::Unavailable | OcrError::InvalidModel => ServiceStatus::LibraryUnavailable,
        OcrError::ImageTooLarge => ServiceStatus::InputTooLarge,
        OcrError::InvalidImage => ServiceStatus::OpenFailed,
        OcrError::Cancelled | OcrError::TimedOut => ServiceStatus::TimedOut,
        _ => ServiceStatus::PageFailed,
    }
}

/// Writes the service's answer: a 4-byte tag, the confidence (`i32`) and the
/// text's length (`u32`), both little-endian, then the text.
///
/// # Errors
///
/// Any error from `output`, or [`io::ErrorKind::InvalidInput`] for text over
/// [`MAX_TEXT_BYTES`].
pub fn write_recognized(output: &mut impl Write, confidence: i32, text: &str) -> io::Result<()> {
    let len = u32::try_from(text.len())
        .ok()
        .filter(|&len| len as usize <= MAX_TEXT_BYTES)
        .ok_or_else(|| io::Error::from(io::ErrorKind::InvalidInput))?;
    output.write_all(RECOGNIZED_MAGIC)?;
    output.write_all(&confidence.to_le_bytes())?;
    output.write_all(&len.to_le_bytes())?;
    output.write_all(text.as_bytes())
}

/// Reads an answer written by [`write_recognized`]; `None` for anything
/// else: another tag, a confidence outside 0 to 100, too much text, text that
/// is not UTF-8, or bytes after the text.
pub fn split_recognized(bytes: &[u8]) -> Option<Recognized<'_>> {
    let rest = bytes.strip_prefix(RECOGNIZED_MAGIC)?;
    let (confidence, rest) = rest.split_at_checked(4)?;
    let (len, text) = rest.split_at_checked(4)?;
    let confidence = i32::from_le_bytes(confidence.try_into().ok()?);
    let len = usize::try_from(u32::from_le_bytes(len.try_into().ok()?)).ok()?;
    if !(0..=100).contains(&confidence) || len > MAX_TEXT_BYTES || text.len() != len {
        return None;
    }
    Some(Recognized {
        confidence,
        text: std::str::from_utf8(text).ok()?,
    })
}

/// The longest prefix of `text` within [`MAX_TEXT_BYTES`] that ends on a
/// character boundary.
fn bounded_text(text: &str) -> &str {
    if text.len() <= MAX_TEXT_BYTES {
        return text;
    }
    let mut end = MAX_TEXT_BYTES;
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    text.get(..end).unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn request() -> OcrRequest {
        OcrRequest {
            max_input_bytes: 1 << 20,
            max_output_bytes: 1 << 20,
            time_limit: Duration::from_secs(30),
            memory_budget: 256 << 20,
        }
    }

    fn soon() -> Instant {
        Instant::now() + Duration::from_secs(30)
    }

    #[test]
    fn an_answer_round_trips() {
        let mut bytes = Vec::new();
        write_recognized(&mut bytes, 91, "Invoice 42\nTotal: 10.00").unwrap();
        assert_eq!(
            split_recognized(&bytes),
            Some(Recognized {
                confidence: 91,
                text: "Invoice 42\nTotal: 10.00"
            })
        );
    }

    #[test]
    fn malformed_answers_are_refused() {
        let mut good = Vec::new();
        write_recognized(&mut good, 50, "text").unwrap();
        let mut trailing = good.clone();
        trailing.push(b'x');
        let mut short = good.clone();
        short.pop();
        let mut wrong_tag = good.clone();
        wrong_tag[3] = b'2';
        let mut confidence = good.clone();
        confidence[4..8].copy_from_slice(&101i32.to_le_bytes());
        let mut not_utf8 = Vec::new();
        not_utf8.extend_from_slice(b"PWT1");
        not_utf8.extend_from_slice(&1i32.to_le_bytes());
        not_utf8.extend_from_slice(&1u32.to_le_bytes());
        not_utf8.push(0xff);
        for bytes in [trailing, short, wrong_tag, confidence, not_utf8, Vec::new()] {
            assert_eq!(split_recognized(&bytes), None, "{bytes:?}");
        }
    }

    #[test]
    fn long_text_is_cut_on_a_character_boundary() {
        let text = "é".repeat(MAX_TEXT_BYTES);
        let cut = bounded_text(&text);
        assert!(cut.len() <= MAX_TEXT_BYTES);
        assert!(cut.chars().all(|c| c == 'é'));
    }

    #[test]
    fn what_is_not_an_image_is_refused_before_recognition() {
        // The model is checked first, so give it a valid table header.
        let mut model = 1i32.to_le_bytes().to_vec();
        model.extend_from_slice(&[0; 16]);
        let mut output = Vec::new();
        let status = recognize_into(
            &b"%PDF-1.7 not an image"[..],
            &model[..],
            &mut output,
            &request(),
            soon(),
        );
        assert_eq!(status, ServiceStatus::OpenFailed);
        assert!(output.is_empty());
    }

    #[test]
    fn an_oversized_input_is_refused() {
        let input = vec![0u8; 2 << 20];
        let status = recognize_into(&input[..], &[][..], Vec::new(), &request(), soon());
        assert_eq!(status, ServiceStatus::InputTooLarge);
    }
}

//! The project's own qpdf service job behind C functions, to measure how
//! large a document each tool can take in the helper (#151). Not for
//! shipping.

use std::ffi::{c_char, CStr};
use std::io::Write;
use std::path::Path;
use std::slice;
use std::time::{Duration, Instant};

use paperwarden_pdf::{Document, PdfEngine};
use paperwarden_qpdf::form::Answer;
use paperwarden_qpdf::service::{transform_job_drawing, transform_job_many, Pages, ServiceStatus};
use paperwarden_qpdf::{
    merge_bytes, transform_bytes, Clean, CompressLevel, Drawing, Ink, PageRange, Placement, QpdfError, Redaction,
    Rotation, Signature, Transform,
};
use paperwarden_service::JobBounds;

pub mod samples;

pub const TOOLS: [&str; 16] = [
    "rewrite", "rotate", "extract", "merge 2", "merge 10", "encrypt", "decrypt", "compress", "compress smallest",
    "privacy", "organize", "organize, pages twice", "sign", "redact", "redact 10 pages", "fill form",
];

const PASSWORD: &str = "trial";

fn transform(tool: &str, pages: u32) -> Transform {
    let place = Placement { x: 6000, y: 6000, width: 20_000, height: 6000 };
    match tool {
        "rotate" => Transform::Rotate { rotation: Rotation::Quarter, pages: PageRange::ALL },
        "extract" => Transform::Extract { pages: PageRange::ALL },
        "merge 2" | "merge 10" => Transform::Merge { others: Vec::new() },
        "encrypt" => Transform::Encrypt { user: PASSWORD.into(), owner: PASSWORD.into() },
        "decrypt" => Transform::Decrypt { password: PASSWORD.into() },
        "compress" => Transform::Compress { level: CompressLevel::Balanced },
        "compress smallest" => Transform::Compress { level: CompressLevel::Smallest },
        "privacy" => Transform::Sanitize { clean: Clean::ALL },
        "organize" => Transform::Arrange { order: (1..=pages.min(1000)).rev().collect() },
        "organize, pages twice" => {
            let once = pages.min(500);
            Transform::Arrange { order: (1..=once).chain(1..=once).collect() }
        }
        "sign" => Transform::Sign {
            signature: Signature {
                page: 1,
                place,
                ink: Ink::Blue,
                strokes: vec![(0..400).map(|n| (n * 160, (n * 7919) % 65_000)).collect()],
            },
        },
        "redact" => Transform::Redact { marks: vec![Redaction { page: 1, area: place }] },
        // Every page with a box becomes a picture, so the result can be larger.
        "redact 10 pages" => Transform::Redact {
            marks: (1..=pages.min(10)).map(|page| Redaction { page, area: place }).collect(),
        },
        "fill form" => Transform::FillForm {
            answers: (0..20).map(|field| Answer { field, value: format!("Answer {field}") }).collect(),
        },
        _ => Transform::Rewrite,
    }
}

/// The inputs of `tool` for a document of `size` bytes in all, on the
/// app's side, and how many pages each has.
pub fn inputs(tool: &str, kind: &str, size: usize) -> Vec<Vec<u8>> {
    let count = match tool {
        "merge 2" => 2,
        "merge 10" => 10,
        _ => 1,
    };
    let one = samples::make(kind, size / count);
    let one = if tool == "decrypt" { run_whole("encrypt", &one) } else { one };
    vec![one; count]
}

pub fn pages(document: &[u8]) -> u32 {
    let count = document.windows(7).filter(|at| at == b"/Count ").count();
    if count == 0 {
        return 1;
    }
    let at = document.windows(7).rposition(|at| at == b"/Count ").unwrap_or(0) + 7;
    document[at..].iter().take_while(|byte| byte.is_ascii_digit()).fold(0, |n, byte| n * 10 + u32::from(byte - b'0'))
}

fn run_whole(tool: &str, input: &[u8]) -> Vec<u8> {
    let mut output = Vec::new();
    let status = run(tool, &[input], &mut output, pages(input), None);
    assert!(matches!(status, ServiceStatus::Transformed), "{tool}: {status:?}");
    output
}

struct PdfiumPages<'a>(Document<'a>);

// As core/crates/bridge/src/pdfium_pages.rs.
impl Pages for PdfiumPages<'_> {
    fn count(&self) -> u32 {
        self.0.page_count()
    }

    fn size(&mut self, index: u32) -> Option<(f64, f64)> {
        let (width, height) = self.0.page_size(index).ok()?;
        Some((f64::from(width), f64::from(height)))
    }

    fn draw(&mut self, index: u32, max_side: u32) -> Option<Drawing> {
        let image = self.0.render(index, max_side, max_side).ok()?;
        Some(Drawing { width_pt: 0.0, height_pt: 0.0, width: image.width, height: image.height, rgba: image.rgba })
    }

    fn text(&mut self, index: u32) -> Option<String> {
        self.0.text(index).ok()
    }
}

/// The job as the service runs it.
pub fn run(tool: &str, inputs: &[&[u8]], output: impl Write, pages: u32, pdfium: Option<&Path>) -> ServiceStatus {
    let Ok(spec) = transform(tool, pages).encode() else {
        return ServiceStatus::InvalidRequest;
    };
    let bounds = JobBounds {
        max_input_bytes: 256 << 20,
        max_output_bytes: 256 << 20,
        time_limit: Duration::from_secs(20),
        memory_budget: 512 << 20,
    };
    let deadline = Instant::now() + bounds.time_limit;
    match (inputs, pdfium) {
        ([input], Some(library)) if tool.starts_with("redact") => {
            transform_job_drawing(*input, output, &spec, &bounds, deadline, &|bytes| {
                let engine = PdfEngine::load(library).map_err(|_| ServiceStatus::LibraryUnavailable)?;
                let document = engine.open(bytes).map_err(|_| ServiceStatus::OpenFailed)?;
                Ok(Box::new(PdfiumPages(document)))
            })
        }
        _ => transform_job_many(inputs.to_vec(), output, &spec, &bounds, deadline),
    }
}

/// The least memory our code can do it in as it is: qpdf reads `inputs`
/// where they are, without the service's own copy.
fn run_in_place(tool: &str, inputs: &[&[u8]], output: &mut impl Write, pages: u32) -> String {
    let limit = 256 << 20;
    let result = match inputs {
        [input] => transform_bytes(input, &transform(tool, pages), limit),
        _ => merge_bytes(inputs, limit),
    };
    match result {
        Ok(done) => match output.write_all(&done.bytes) {
            Ok(()) => "Transformed".into(),
            Err(error) => format!("write: {error}"),
        },
        Err(QpdfError::Failed) => "Failed".into(),
        Err(error) => format!("{error:?}"),
    }
}

fn say(message: &str, buffer: *mut c_char, size: usize) {
    let bytes = message.as_bytes();
    let length = bytes.len().min(size.saturating_sub(1));
    // SAFETY: the caller gives `size` writable bytes.
    unsafe {
        std::ptr::copy_nonoverlapping(bytes.as_ptr().cast(), buffer, length);
        *buffer.add(length) = 0;
    }
}

/// In the app: puts the inputs of a job one after the other into `output`
/// and their lengths into `lengths` (room for 10). Returns how many there
/// are, or 0 if they do not fit.
///
/// # Safety
/// Every pointer has the size given with it, and both names are C strings.
#[no_mangle]
pub unsafe extern "C" fn trial_make(
    tool: *const c_char,
    kind: *const c_char,
    size: usize,
    output: *mut u8,
    capacity: usize,
    lengths: *mut usize,
    page_count: *mut u32,
) -> usize {
    let (tool, kind) = (CStr::from_ptr(tool).to_string_lossy(), CStr::from_ptr(kind).to_string_lossy());
    let made = inputs(&tool, &kind, size);
    if made.iter().map(Vec::len).sum::<usize>() > capacity {
        return 0;
    }
    *page_count = if tool == "decrypt" { 1 } else { pages(&made[0]) };
    let mut at = 0;
    for (n, one) in made.iter().enumerate() {
        std::ptr::copy_nonoverlapping(one.as_ptr(), output.add(at), one.len());
        *lengths.add(n) = one.len();
        at += one.len();
    }
    made.len()
}

/// In the helper: runs `tool` on the `count` inputs that [`trial_make`] put
/// at `input`, and returns how much it wrote to `output`.
///
/// # Safety
/// As [`trial_make`].
#[no_mangle]
pub unsafe extern "C" fn trial_tool(
    tool: *const c_char,
    library: *const c_char,
    input: *const u8,
    lengths: *const usize,
    count: usize,
    page_count: u32,
    in_place: bool,
    output: *mut u8,
    capacity: usize,
    buffer: *mut c_char,
    size: usize,
) -> usize {
    let tool = CStr::from_ptr(tool).to_string_lossy();
    let library = CStr::from_ptr(library).to_string_lossy().into_owned();
    let mut inputs = Vec::new();
    let mut at = 0;
    for &length in slice::from_raw_parts(lengths, count) {
        inputs.push(slice::from_raw_parts(input.add(at), length));
        at += length;
    }
    let mut rest = slice::from_raw_parts_mut(output, capacity);
    let answer = if in_place && !tool.starts_with("redact") {
        run_in_place(&tool, &inputs, &mut rest, page_count)
    } else {
        format!("{:?}", run(&tool, &inputs, &mut rest, page_count, Some(Path::new(&library))))
    };
    say(&answer, buffer, size);
    capacity - rest.len()
}

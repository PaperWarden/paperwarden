//! The JNI entry points of the Android render service (#59, #80).
//!
//! `RenderService` runs in its own `android:isolatedProcess` and calls this
//! with the staged input and the job's output as file descriptors it has
//! detached from their `ParcelFileDescriptor`s. Everything after taking
//! ownership of the descriptors is safe Rust in
//! [`paperwarden_pdf::service::serve`] (PDFium),
//! [`paperwarden_pdf::find::serve`] (PDFium, searching the text),
//! [`paperwarden_qpdf::service::serve_drawing`] (qpdf, with PDFium for Redact),
//! [`paperwarden_ocr::service::serve`] (Tesseract) or
//! [`paperwarden_scan::service::serve`] (scan correction).
//!
//! The arguments are JNI primitives only (`jint`, `jlong`), so no JNI
//! environment calls are needed. The answer is a `ServiceStatus` code.

use std::ffi::c_void;
use std::fs::File;
use std::os::fd::{FromRawFd, OwnedFd};
use std::path::Path;
use std::time::Duration;

use paperwarden_pdf::service::{serve, ServiceRequest, ServiceStatus};
use paperwarden_service::JobBounds;

/// PaperWarden's PDFium build, found by name in the app's native libraries.
/// It is loaded only here, in the service process. The APK ships it under its
/// own name because every Android process already maps the system's
/// `libpdfium.so` (inherited from zygote); a distinct name means this can
/// only ever load the pinned, verified build (`scripts/fetch_pdfium.py`).
const PDFIUM: &str = "libpaperwarden_pdfium.so";

fn take(fd: i32) -> Option<File> {
    if fd < 0 {
        return None;
    }
    // SAFETY: the caller detached `fd` from its ParcelFileDescriptor and
    // passes its ownership here; nothing else uses or closes it afterwards.
    Some(File::from(unsafe { OwnedFd::from_raw_fd(fd) }))
}

fn unsigned(value: i64) -> Option<u64> {
    u64::try_from(value).ok()
}

/// `dev.paperwarden.paperwarden.RenderNative.render`.
#[no_mangle]
#[allow(
    clippy::too_many_arguments,
    reason = "the JNI signature is flat by design"
)]
pub extern "system" fn Java_dev_paperwarden_paperwarden_RenderNative_render(
    _env: *mut c_void,
    _class: *mut c_void,
    input: i32,
    output: i32,
    page: i32,
    max_width: i32,
    max_height: i32,
    max_input_bytes: i64,
    max_output_bytes: i64,
    time_limit_ms: i64,
    memory_budget_bytes: i64,
) -> i32 {
    // Both descriptors are owned from here on, and closed on every path.
    let (input, output) = (take(input), take(output));
    let request = (|| {
        Some(ServiceRequest {
            page: u32::try_from(page).ok()?,
            max_width: u32::try_from(max_width).ok()?,
            max_height: u32::try_from(max_height).ok()?,
            max_input_bytes: unsigned(max_input_bytes)?,
            max_output_bytes: unsigned(max_output_bytes)?,
            time_limit: Duration::from_millis(unsigned(time_limit_ms)?),
            memory_budget: unsigned(memory_budget_bytes)?,
        })
    })();
    let (Some(input), Some(output), Some(request)) = (input, output, request) else {
        return ServiceStatus::InvalidRequest.code();
    };
    serve(Path::new(PDFIUM), input, output, &request).code()
}

/// `dev.paperwarden.paperwarden.RenderNative.transform`: qpdf, with the
/// encoded transform read from `spec`, a pipe the service filled.
#[no_mangle]
#[allow(
    clippy::too_many_arguments,
    reason = "the JNI signature is flat by design"
)]
pub extern "system" fn Java_dev_paperwarden_paperwarden_RenderNative_transform(
    _env: *mut c_void,
    _class: *mut c_void,
    input: i32,
    output: i32,
    spec: i32,
    max_input_bytes: i64,
    max_output_bytes: i64,
    time_limit_ms: i64,
    memory_budget_bytes: i64,
) -> i32 {
    // All three descriptors are owned from here on, and closed on every path.
    let (input, output, spec) = (take(input), take(output), take(spec));
    let bounds = (|| {
        Some(JobBounds {
            max_input_bytes: unsigned(max_input_bytes)?,
            max_output_bytes: unsigned(max_output_bytes)?,
            time_limit: Duration::from_millis(unsigned(time_limit_ms)?),
            memory_budget: unsigned(memory_budget_bytes)?,
        })
    })();
    let (Some(input), Some(output), Some(spec), Some(bounds)) = (input, output, spec, bounds)
    else {
        return ServiceStatus::InvalidRequest.code();
    };
    // PDFium shares the process, to draw the pages Redact replaces.
    paperwarden_qpdf::service::serve_drawing(input, output, spec, &bounds, &|bytes| {
        crate::pdfium_pages::open(Path::new(PDFIUM), bytes)
    })
    .code()
}

/// `dev.paperwarden.paperwarden.RenderNative.find`: PDFium searching the
/// document's text for the encoded query read from `query`, a pipe the
/// service filled.
#[no_mangle]
#[allow(
    clippy::too_many_arguments,
    reason = "the JNI signature is flat by design"
)]
pub extern "system" fn Java_dev_paperwarden_paperwarden_RenderNative_find(
    _env: *mut c_void,
    _class: *mut c_void,
    input: i32,
    output: i32,
    query: i32,
    max_input_bytes: i64,
    max_output_bytes: i64,
    time_limit_ms: i64,
    memory_budget_bytes: i64,
) -> i32 {
    // All three descriptors are owned from here on, and closed on every path.
    let (input, output, query) = (take(input), take(output), take(query));
    let bounds = (|| {
        Some(JobBounds {
            max_input_bytes: unsigned(max_input_bytes)?,
            max_output_bytes: unsigned(max_output_bytes)?,
            time_limit: Duration::from_millis(unsigned(time_limit_ms)?),
            memory_budget: unsigned(memory_budget_bytes)?,
        })
    })();
    let (Some(input), Some(output), Some(query), Some(bounds)) = (input, output, query, bounds)
    else {
        return ServiceStatus::InvalidRequest.code();
    };
    paperwarden_pdf::find::serve(Path::new(PDFIUM), input, output, query, &bounds).code()
}

/// `dev.paperwarden.paperwarden.RenderNative.merge`: qpdf merging several
/// inputs (#84). `handoff` is a pipe the service filled with the number of
/// inputs, each input's descriptor (detached for Rust to own), and the
/// encoded transform ([`paperwarden_qpdf::service::split_handoff`]).
#[no_mangle]
pub extern "system" fn Java_dev_paperwarden_paperwarden_RenderNative_merge(
    _env: *mut c_void,
    _class: *mut c_void,
    output: i32,
    handoff: i32,
    max_input_bytes: i64,
    max_output_bytes: i64,
    time_limit_ms: i64,
    memory_budget_bytes: i64,
) -> i32 {
    use paperwarden_qpdf::service::{serve_many, split_handoff, MAX_HANDOFF_BYTES};
    use std::io::Read;

    let (output, handoff) = (take(output), take(handoff));
    let Some(handoff) = handoff else {
        return ServiceStatus::InvalidRequest.code();
    };
    let mut bytes = Vec::new();
    let limit = u64::try_from(MAX_HANDOFF_BYTES).unwrap_or(u64::MAX);
    if handoff
        .take(limit.saturating_add(1))
        .read_to_end(&mut bytes)
        .is_err()
        || bytes.len() > MAX_HANDOFF_BYTES
    {
        bytes.fill(0);
        return ServiceStatus::InvalidRequest.code();
    }
    // The service detached every listed descriptor for us, so each is owned
    // from here on and closed on every path, even if the request is refused.
    let Some((descriptors, spec)) = split_handoff(&bytes) else {
        bytes.fill(0);
        return ServiceStatus::InvalidRequest.code();
    };
    let inputs: Vec<File> = descriptors.iter().filter_map(|&fd| take(fd)).collect();
    let spec = spec.to_vec();
    bytes.fill(0);
    let bounds = (|| {
        Some(JobBounds {
            max_input_bytes: unsigned(max_input_bytes)?,
            max_output_bytes: unsigned(max_output_bytes)?,
            time_limit: Duration::from_millis(unsigned(time_limit_ms)?),
            memory_budget: unsigned(memory_budget_bytes)?,
        })
    })();
    let (Some(output), Some(bounds)) = (output, bounds) else {
        return ServiceStatus::InvalidRequest.code();
    };
    if inputs.len() != descriptors.len() {
        return ServiceStatus::InvalidRequest.code();
    }
    let status = serve_many(inputs, output, &spec, &bounds).code();
    let mut spec = spec;
    spec.fill(0);
    status
}

/// `dev.paperwarden.paperwarden.RenderNative.ocr`: Tesseract recognising the
/// image read from `input` with the model read from `model`, both opened
/// read-only by the service (#116).
#[no_mangle]
#[allow(
    clippy::too_many_arguments,
    reason = "the JNI signature is flat by design"
)]
pub extern "system" fn Java_dev_paperwarden_paperwarden_RenderNative_ocr(
    _env: *mut c_void,
    _class: *mut c_void,
    input: i32,
    model: i32,
    output: i32,
    max_input_bytes: i64,
    max_output_bytes: i64,
    time_limit_ms: i64,
    memory_budget_bytes: i64,
) -> i32 {
    // All three descriptors are owned from here on, and closed on every path.
    let (input, model, output) = (take(input), take(model), take(output));
    let request = (|| {
        Some(paperwarden_ocr::service::OcrRequest {
            max_input_bytes: unsigned(max_input_bytes)?,
            max_output_bytes: unsigned(max_output_bytes)?,
            time_limit: Duration::from_millis(unsigned(time_limit_ms)?),
            memory_budget: unsigned(memory_budget_bytes)?,
        })
    })();
    let (Some(input), Some(model), Some(output), Some(request)) = (input, model, output, request)
    else {
        return ServiceStatus::InvalidRequest.code();
    };
    paperwarden_ocr::service::serve(input, model, output, &request).code()
}

/// `dev.paperwarden.paperwarden.RenderNative.scan`: the photo read from
/// `input` corrected and written to `output` as a one-page PDF (#117).
#[no_mangle]
pub extern "system" fn Java_dev_paperwarden_paperwarden_RenderNative_scan(
    _env: *mut c_void,
    _class: *mut c_void,
    input: i32,
    output: i32,
    max_input_bytes: i64,
    max_output_bytes: i64,
    time_limit_ms: i64,
    memory_budget_bytes: i64,
    mode: i32,
) -> i32 {
    // Both descriptors are owned from here on, and closed on every path.
    let (input, output) = (take(input), take(output));
    let request = (|| {
        Some(paperwarden_scan::service::ScanRequest {
            max_input_bytes: unsigned(max_input_bytes)?,
            max_output_bytes: unsigned(max_output_bytes)?,
            time_limit: Duration::from_millis(unsigned(time_limit_ms)?),
            memory_budget: unsigned(memory_budget_bytes)?,
            mode: paperwarden_scan::service::ScanMode::from_code(mode)?,
        })
    })();
    let (Some(input), Some(output), Some(request)) = (input, output, request) else {
        return ServiceStatus::InvalidRequest.code();
    };
    paperwarden_scan::service::serve(input, output, &request).code()
}

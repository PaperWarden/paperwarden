//! The project's own PDFium and qpdf code behind two C functions, for the
//! helper trial (#151). Not for shipping.

use std::ffi::{c_char, CStr};
use std::path::Path;
use std::slice;
use std::time::Duration;

use paperwarden_pdf::service::{render_in_process, ServiceRequest};
use paperwarden_qpdf::{transform_bytes, Transform};

fn say(message: &str, buffer: *mut c_char, size: usize) {
    let bytes = message.as_bytes();
    let length = bytes.len().min(size.saturating_sub(1));
    // SAFETY: the caller gives `size` writable bytes.
    unsafe {
        std::ptr::copy_nonoverlapping(bytes.as_ptr().cast(), buffer, length);
        *buffer.add(length) = 0;
    }
}

/// Renders page 1 of the `length` bytes at `input` into the `capacity` bytes
/// at `output`, and returns how many it wrote.
///
/// # Safety
/// `library` is a C string and every pointer has the size given with it.
#[no_mangle]
pub unsafe extern "C" fn trial_render(
    library: *const c_char,
    input: *const u8,
    length: usize,
    output: *mut u8,
    capacity: usize,
    limit_ms: u64,
    buffer: *mut c_char,
    size: usize,
) -> usize {
    let library = CStr::from_ptr(library).to_string_lossy().into_owned();
    let input = slice::from_raw_parts(input, length);
    let mut rest = slice::from_raw_parts_mut(output, capacity);
    let request = ServiceRequest {
        page: 0,
        max_width: 1200,
        max_height: 1600,
        max_input_bytes: 64 << 20,
        max_output_bytes: capacity as u64,
        time_limit: Duration::from_millis(limit_ms),
        memory_budget: 512 << 20,
    };
    let status = render_in_process(Path::new(&library), input, &mut rest, &request);
    say(&format!("{status:?}"), buffer, size);
    capacity - rest.len()
}

/// Rewrites the document, as [`trial_render`] renders it.
///
/// # Safety
/// As [`trial_render`].
#[no_mangle]
pub unsafe extern "C" fn trial_qpdf(
    input: *const u8,
    length: usize,
    output: *mut u8,
    capacity: usize,
    buffer: *mut c_char,
    size: usize,
) -> usize {
    let input = slice::from_raw_parts(input, length);
    match transform_bytes(input, &Transform::Rewrite, capacity as u64) {
        Ok(done) => {
            slice::from_raw_parts_mut(output, done.bytes.len()).copy_from_slice(&done.bytes);
            say(&format!("Rewritten, {} pages", done.pages), buffer, size);
            done.bytes.len()
        }
        Err(error) => {
            say(&format!("{error:?}"), buffer, size);
            0
        }
    }
}

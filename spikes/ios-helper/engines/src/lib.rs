//! The project's own PDFium and qpdf code behind two C functions, for the
//! helper trial (#151). Not for shipping.

use std::ffi::{c_char, CStr};
use std::fs::File;
use std::io::{BufWriter, Read, Write};
use std::mem::ManuallyDrop;
use std::os::fd::FromRawFd;
use std::path::Path;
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

/// # Safety
/// `library` is a C string, both descriptors are open, `buffer` has `size`
/// writable bytes.
#[no_mangle]
pub unsafe extern "C" fn trial_render(
    library: *const c_char,
    input: i32,
    output: i32,
    limit_ms: u64,
    buffer: *mut c_char,
    size: usize,
) {
    let library = CStr::from_ptr(library).to_string_lossy().into_owned();
    let input = ManuallyDrop::new(File::from_raw_fd(input));
    let output = ManuallyDrop::new(File::from_raw_fd(output));
    let request = ServiceRequest {
        page: 0,
        max_width: 1200,
        max_height: 1600,
        max_input_bytes: 64 << 20,
        max_output_bytes: 64 << 20,
        time_limit: Duration::from_millis(limit_ms),
        memory_budget: 512 << 20,
    };
    // `write_ppm` writes pixel by pixel; without a buffer, each is a system call.
    let output = BufWriter::new(&*output);
    let status = render_in_process(Path::new(&library), &*input, output, &request);
    say(&format!("{status:?}"), buffer, size);
}

/// # Safety
/// As [`trial_render`].
#[no_mangle]
pub unsafe extern "C" fn trial_qpdf(input: i32, output: i32, buffer: *mut c_char, size: usize) {
    let mut input = ManuallyDrop::new(File::from_raw_fd(input));
    let mut output = ManuallyDrop::new(File::from_raw_fd(output));
    let mut bytes = Vec::new();
    let answer = match input.read_to_end(&mut bytes) {
        Err(error) => format!("read: {error}"),
        Ok(_) => match transform_bytes(&bytes, &Transform::Rewrite, 64 << 20) {
            Ok(done) => match output.write_all(&done.bytes) {
                Ok(()) => format!("Rewritten, {} pages", done.pages),
                Err(error) => format!("write: {error}"),
            },
            Err(error) => format!("{error:?}"),
        },
    };
    say(&answer, buffer, size);
}

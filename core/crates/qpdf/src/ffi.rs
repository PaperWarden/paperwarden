//! The only `unsafe` code in this crate: qpdf's C API (PW-012).
//!
//! qpdf's C functions catch every C++ exception and report through return
//! values, so nothing unwinds across this boundary. Every handle is owned by
//! a guard that cleans it up on every path. Only these entry points are
//! declared, by hand from `qpdfjob-c.h`, `qpdflogger-c.h` and `qpdf-c.h`;
//! there is no generated binding.

use std::ffi::{c_char, c_int, c_void, CStr};

#[repr(C)]
struct JobHandle {
    _private: [u8; 0],
}
#[repr(C)]
struct LoggerHandle {
    _private: [u8; 0],
}
#[repr(C)]
struct QpdfData {
    _private: [u8; 0],
}

type LogFn = Option<unsafe extern "C" fn(*const c_char, usize, *mut c_void) -> c_int>;

/// `qpdf_log_dest_discard`: qpdf's messages go nowhere. They can name
/// files and objects, and PaperWarden reports through return values only.
const LOG_DISCARD: c_int = 3;
/// `QPDF_ERRORS`, a bit of `qpdf_read`'s result.
const QPDF_ERRORS: c_int = 1 << 1;
/// `QPDF_TRUE`.
const QPDF_TRUE: c_int = 1;

extern "C" {
    fn qpdfjob_init() -> *mut JobHandle;
    fn qpdfjob_cleanup(job: *mut *mut JobHandle);
    fn qpdfjob_set_logger(job: *mut JobHandle, logger: *mut LoggerHandle);
    fn qpdfjob_initialize_from_json(job: *mut JobHandle, json: *const c_char) -> c_int;
    fn qpdfjob_run(job: *mut JobHandle) -> c_int;

    fn qpdflogger_create() -> *mut LoggerHandle;
    fn qpdflogger_default_logger() -> *mut LoggerHandle;
    fn qpdflogger_cleanup(logger: *mut *mut LoggerHandle);
    fn qpdflogger_set_info(logger: *mut LoggerHandle, dest: c_int, f: LogFn, udata: *mut c_void);
    fn qpdflogger_set_warn(logger: *mut LoggerHandle, dest: c_int, f: LogFn, udata: *mut c_void);
    fn qpdflogger_set_error(logger: *mut LoggerHandle, dest: c_int, f: LogFn, udata: *mut c_void);

    fn qpdf_init() -> *mut QpdfData;
    fn qpdf_cleanup(qpdf: *mut *mut QpdfData);
    fn qpdf_silence_errors(qpdf: *mut QpdfData);
    fn qpdf_set_suppress_warnings(qpdf: *mut QpdfData, value: c_int);
    fn qpdf_read(qpdf: *mut QpdfData, filename: *const c_char, password: *const c_char) -> c_int;
    fn qpdf_get_num_pages(qpdf: *mut QpdfData) -> c_int;
    fn qpdf_get_error(qpdf: *mut QpdfData) -> *mut c_void;

    fn qpdf_global_set_uint32(param: c_int, value: u32) -> c_int;
    fn qpdf_global_get_uint32(param: c_int, value: *mut u32) -> c_int;

    fn qpdf_read_memory(
        qpdf: *mut QpdfData,
        description: *const c_char,
        buffer: *const c_char,
        size: u64,
        password: *const c_char,
    ) -> c_int;
    fn qpdf_empty_pdf(qpdf: *mut QpdfData) -> c_int;
    fn qpdf_more_warnings(qpdf: *mut QpdfData) -> c_int;
    fn qpdf_next_warning(qpdf: *mut QpdfData) -> *mut c_void;
    fn qpdf_init_write_memory(qpdf: *mut QpdfData) -> c_int;
    fn qpdf_get_buffer_length(qpdf: *mut QpdfData) -> usize;
    fn qpdf_get_buffer(qpdf: *mut QpdfData) -> *const u8;
    fn qpdf_set_preserve_encryption(qpdf: *mut QpdfData, value: c_int);
    #[allow(
        clippy::too_many_arguments,
        reason = "qpdf's C signature, one flag per permission"
    )]
    fn qpdf_set_r6_encryption_parameters2(
        qpdf: *mut QpdfData,
        user_password: *const c_char,
        owner_password: *const c_char,
        allow_accessibility: c_int,
        allow_extract: c_int,
        allow_assemble: c_int,
        allow_annotate_and_form: c_int,
        allow_form_filling: c_int,
        allow_modify_other: c_int,
        print: c_int,
        encrypt_metadata: c_int,
    );
    fn qpdf_write(qpdf: *mut QpdfData) -> c_int;
    fn qpdf_get_page_n(qpdf: *mut QpdfData, zero_based_index: usize) -> u32;
    fn qpdf_push_inherited_attributes_to_page(qpdf: *mut QpdfData) -> c_int;
    fn qpdf_add_page(
        qpdf: *mut QpdfData,
        newpage_qpdf: *mut QpdfData,
        newpage: u32,
        first: c_int,
    ) -> c_int;
    fn qpdf_oh_get_key(qpdf: *mut QpdfData, oh: u32, key: *const c_char) -> u32;
    fn qpdf_oh_is_integer(qpdf: *mut QpdfData, oh: u32) -> c_int;
    fn qpdf_oh_get_int_value_as_int(qpdf: *mut QpdfData, oh: u32) -> c_int;
    fn qpdf_oh_new_integer(qpdf: *mut QpdfData, value: i64) -> u32;
    fn qpdf_oh_replace_key(qpdf: *mut QpdfData, oh: u32, key: *const c_char, item: u32);
}

struct Logger(*mut LoggerHandle);

impl Drop for Logger {
    fn drop(&mut self) {
        // SAFETY: the handle came from qpdflogger_create and is cleaned up
        // once; qpdflogger_cleanup accepts a null handle.
        unsafe { qpdflogger_cleanup(&mut self.0) };
    }
}

struct Job(*mut JobHandle);

impl Drop for Job {
    fn drop(&mut self) {
        // SAFETY: the handle came from qpdfjob_init and is cleaned up once.
        unsafe { qpdfjob_cleanup(&mut self.0) };
    }
}

struct Document(*mut QpdfData);

impl Drop for Document {
    fn drop(&mut self) {
        // SAFETY: the handle came from qpdf_init and is cleaned up once.
        unsafe { qpdf_cleanup(&mut self.0) };
    }
}

/// Runs a QPDFJob described by `json` and returns its exit code, or `None`
/// if qpdf could not even start (out of memory) or refused the job's JSON.
pub(crate) fn run_job(json: &CStr) -> Option<c_int> {
    // SAFETY: qpdflogger_create has no preconditions.
    let logger = Logger(unsafe { qpdflogger_create() });
    if logger.0.is_null() {
        return None;
    }
    // SAFETY: the logger is live; a discard destination takes no function.
    unsafe {
        qpdflogger_set_info(logger.0, LOG_DISCARD, None, std::ptr::null_mut());
        qpdflogger_set_warn(logger.0, LOG_DISCARD, None, std::ptr::null_mut());
        qpdflogger_set_error(logger.0, LOG_DISCARD, None, std::ptr::null_mut());
    }
    // SAFETY: qpdfjob_init has no preconditions.
    let job = Job(unsafe { qpdfjob_init() });
    if job.0.is_null() {
        return None;
    }
    // SAFETY: both handles are live; the job keeps its own reference to the
    // logger, so dropping our handle first is fine.
    unsafe { qpdfjob_set_logger(job.0, logger.0) };
    // SAFETY: `json` is a NUL-terminated string that outlives the call.
    if unsafe { qpdfjob_initialize_from_json(job.0, json.as_ptr()) } != 0 {
        return None;
    }
    // SAFETY: the job was initialized above.
    Some(unsafe { qpdfjob_run(job.0) })
}

/// The number of pages in the PDF at `path`, opened with `password` (none:
/// a null pointer, which qpdf reads as no password), or `None` if qpdf
/// cannot open it.
pub(crate) fn page_count(path: &CStr, password: Option<&CStr>) -> Option<u32> {
    // SAFETY: qpdf_init has no preconditions.
    let document = Document(unsafe { qpdf_init() });
    if document.0.is_null() {
        return None;
    }
    // SAFETY: the handle is live and both strings outlive the calls.
    unsafe {
        qpdf_silence_errors(document.0);
        qpdf_set_suppress_warnings(document.0, QPDF_TRUE);
        let password = password.map_or(std::ptr::null(), CStr::as_ptr);
        let read = qpdf_read(document.0, path.as_ptr(), password);
        let pages = qpdf_get_num_pages(document.0);
        // Collect any error, so qpdf_cleanup has none left to report.
        let _ = qpdf_get_error(document.0);
        if read & QPDF_ERRORS != 0 {
            return None;
        }
        u32::try_from(pages).ok()
    }
}

/// A single-input transform, for [`transform_memory`]. Pages count from 0
/// and `last` is inclusive.
pub(crate) enum MemoryOp<'a> {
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
    Encrypt {
        user: &'a CStr,
        owner: &'a CStr,
    },
    Decrypt,
}

/// Why [`transform_memory`] failed.
#[derive(Debug, Eq, PartialEq)]
pub(crate) enum MemoryError {
    /// qpdf could not start (out of memory).
    Unavailable,
    /// qpdf could not read, change or write the document.
    Failed,
    /// The page range reaches outside the document.
    Outside,
    /// The result is longer than the limit.
    TooLarge,
    /// The result did not reopen with the expected number of pages.
    NotVerified,
}

/// A transformed document.
pub(crate) struct Memory {
    pub(crate) bytes: Vec<u8>,
    pub(crate) pages: u32,
    pub(crate) warned: bool,
}

/// `qpdf_r3p_full`.
const PRINT_FULL: c_int = 0;

impl Document {
    fn new() -> Result<Self, MemoryError> {
        // SAFETY: qpdf_init has no preconditions.
        let document = Self(unsafe { qpdf_init() });
        if document.0.is_null() {
            return Err(MemoryError::Unavailable);
        }
        // SAFETY: the handle is live.
        unsafe {
            qpdf_silence_errors(document.0);
            qpdf_set_suppress_warnings(document.0, QPDF_TRUE);
        }
        Ok(document)
    }

    /// Reads `bytes`, which must outlive `self`: qpdf reads from the buffer
    /// without copying it.
    fn read(&self, bytes: &[u8], password: Option<&CStr>) -> Result<(), MemoryError> {
        let size = u64::try_from(bytes.len()).map_err(|_| MemoryError::Failed)?;
        // SAFETY: the handle is live; the description and password are
        // NUL-terminated; `bytes` is valid for `size` bytes and outlives the
        // handle (every caller drops the Document first).
        let read = unsafe {
            qpdf_read_memory(
                self.0,
                c"input".as_ptr(),
                bytes.as_ptr().cast(),
                size,
                password.map_or(std::ptr::null(), CStr::as_ptr),
            )
        };
        self.result(read)
    }

    /// Collects the error of the last call, if any, so it is never reported
    /// on cleanup.
    fn result(&self, code: c_int) -> Result<(), MemoryError> {
        if code & QPDF_ERRORS == 0 {
            return Ok(());
        }
        // SAFETY: the handle is live.
        let _ = unsafe { qpdf_get_error(self.0) };
        Err(MemoryError::Failed)
    }

    fn pages(&self) -> Result<u32, MemoryError> {
        // SAFETY: the handle is live and holds a document.
        let pages = unsafe { qpdf_get_num_pages(self.0) };
        if pages < 0 {
            // SAFETY: as above.
            let _ = unsafe { qpdf_get_error(self.0) };
        }
        u32::try_from(pages).map_err(|_| MemoryError::Failed)
    }

    fn page(&self, index: u32) -> Result<u32, MemoryError> {
        let index = usize::try_from(index).map_err(|_| MemoryError::Failed)?;
        // SAFETY: the handle is live; an index out of range gives the
        // uninitialized handle 0, not undefined behaviour.
        match unsafe { qpdf_get_page_n(self.0, index) } {
            0 => Err(MemoryError::Failed),
            page => Ok(page),
        }
    }

    /// Whether qpdf warned, draining the warnings so none is reported on
    /// cleanup.
    fn warned(&self) -> bool {
        let mut warned = false;
        // SAFETY: the handle is live; each call takes one warning.
        while unsafe { qpdf_more_warnings(self.0) } != 0 {
            warned = true;
            // SAFETY: as above.
            let _ = unsafe { qpdf_next_warning(self.0) };
        }
        warned
    }

    /// Writes the document to memory, refusing a result over `limit`.
    fn write(
        &self,
        limit: u64,
        encrypt: Option<(&CStr, &CStr)>,
        decrypt: bool,
    ) -> Result<Vec<u8>, MemoryError> {
        // SAFETY: the handle is live and holds a document.
        self.result(unsafe { qpdf_init_write_memory(self.0) })?;
        // SAFETY: the handle is live and set up for writing; both passwords
        // are NUL-terminated and outlive the write.
        unsafe {
            if decrypt {
                qpdf_set_preserve_encryption(self.0, 0);
            }
            if let Some((user, owner)) = encrypt {
                // Every permission allowed and full printing, as qpdf's own
                // `--encrypt user owner 256`; metadata encrypted too.
                qpdf_set_r6_encryption_parameters2(
                    self.0,
                    user.as_ptr(),
                    owner.as_ptr(),
                    QPDF_TRUE,
                    QPDF_TRUE,
                    QPDF_TRUE,
                    QPDF_TRUE,
                    QPDF_TRUE,
                    QPDF_TRUE,
                    PRINT_FULL,
                    QPDF_TRUE,
                );
            }
        }
        // SAFETY: the handle is live and set up for writing.
        self.result(unsafe { qpdf_write(self.0) })?;
        // SAFETY: the write went to memory, so the buffer is qpdf's and valid
        // for its length until the handle is cleaned up; it is copied first.
        unsafe {
            let length = qpdf_get_buffer_length(self.0);
            if u64::try_from(length).map_or(true, |length| length > limit) {
                return Err(MemoryError::TooLarge);
            }
            let buffer = qpdf_get_buffer(self.0);
            if buffer.is_null() {
                return Err(MemoryError::Failed);
            }
            Ok(std::slice::from_raw_parts(buffer, length).to_vec())
        }
    }
}

/// The zero-based pages `first..=last` of a document with `pages` pages.
fn span(
    first: u32,
    last: Option<u32>,
    pages: u32,
) -> Result<std::ops::RangeInclusive<u32>, MemoryError> {
    let last = match last {
        Some(last) => last,
        None => pages.checked_sub(1).ok_or(MemoryError::Outside)?,
    };
    if first > last || last >= pages {
        return Err(MemoryError::Outside);
    }
    Ok(first..=last)
}

/// Runs `op` on the PDF in `input`, opened with `password`, and returns the
/// result after reopening it: it must open (with the user password, for
/// encryption) and have the expected number of pages.
pub(crate) fn transform_memory(
    input: &[u8],
    password: Option<&CStr>,
    op: &MemoryOp<'_>,
    limit: u64,
) -> Result<Memory, MemoryError> {
    let source = Document::new()?;
    source.read(input, password)?;
    let pages = source.pages()?;
    let (bytes, expected, warned) = match op {
        MemoryOp::Extract { first, last } => {
            let span = span(*first, *last, pages)?;
            // Only the chosen pages are copied into a new document, so
            // nothing of the others (outlines, names, forms) reaches the
            // result.
            let target = Document::new()?;
            // SAFETY: the handle is live.
            target.result(unsafe { qpdf_empty_pdf(target.0) })?;
            let expected = span.end() - span.start() + 1;
            for index in span {
                let page = source.page(index)?;
                // SAFETY: both handles are live and `page` belongs to
                // `source`, which outlives the write below (stream data is
                // copied from it when `target` is written).
                target.result(unsafe { qpdf_add_page(target.0, source.0, page, 0) })?;
            }
            let bytes = target.write(limit, None, false)?;
            let warned = target.warned();
            (bytes, expected, source.warned() | warned)
        }
        MemoryOp::Rotate {
            degrees,
            first,
            last,
        } => {
            let span = span(*first, *last, pages)?;
            // SAFETY: the handle is live and holds a document.
            source.result(unsafe { qpdf_push_inherited_attributes_to_page(source.0) })?;
            for index in span {
                let page = source.page(index)?;
                // SAFETY: the handle is live, `page` is one of its objects,
                // and the key is NUL-terminated. A missing or non-integer
                // /Rotate counts as 0, as in the PDF specification.
                unsafe {
                    let current = qpdf_oh_get_key(source.0, page, c"/Rotate".as_ptr());
                    let current = if qpdf_oh_is_integer(source.0, current) != 0 {
                        qpdf_oh_get_int_value_as_int(source.0, current)
                    } else {
                        0
                    };
                    let turned = (current.rem_euclid(360) + degrees).rem_euclid(360);
                    let value = qpdf_oh_new_integer(source.0, i64::from(turned));
                    qpdf_oh_replace_key(source.0, page, c"/Rotate".as_ptr(), value);
                }
            }
            (source.write(limit, None, false)?, pages, source.warned())
        }
        MemoryOp::Rewrite => (source.write(limit, None, false)?, pages, source.warned()),
        MemoryOp::Encrypt { user, owner } => (
            source.write(limit, Some((user, owner)), false)?,
            pages,
            source.warned(),
        ),
        MemoryOp::Decrypt => (source.write(limit, None, true)?, pages, source.warned()),
    };
    drop(source);

    let reopen_with = match op {
        MemoryOp::Encrypt { user, .. } => Some(*user),
        _ => None,
    };
    verified(bytes, reopen_with, expected, warned)
}

/// Appends every page of `inputs[1..]`, in order, to `inputs[0]` and returns
/// the result after reopening it: its page count must be the sum of the
/// inputs'. The first document keeps its own document-level structure; only
/// pages are copied from the others.
pub(crate) fn merge_memory(inputs: &[&[u8]], limit: u64) -> Result<Memory, MemoryError> {
    // Every document stays open until the result is written: stream data is
    // copied from them then.
    let mut documents = Vec::with_capacity(inputs.len());
    let mut expected: u32 = 0;
    for input in inputs {
        let document = Document::new()?;
        document.read(input, None)?;
        expected = expected
            .checked_add(document.pages()?)
            .ok_or(MemoryError::Failed)?;
        documents.push(document);
    }
    let (target, others) = documents.split_first().ok_or(MemoryError::Failed)?;
    for other in others {
        for index in 0..other.pages()? {
            let page = other.page(index)?;
            // SAFETY: both handles are live and `page` belongs to `other`,
            // which stays open until `target` is written below.
            target.result(unsafe { qpdf_add_page(target.0, other.0, page, 0) })?;
        }
    }
    let bytes = target.write(limit, None, false)?;
    let warned = documents
        .iter()
        .fold(false, |warned, document| document.warned() | warned);
    drop(documents);
    verified(bytes, None, expected, warned)
}

/// `bytes` as a result, once qpdf has reopened it (with `password`) and
/// found `expected` pages.
fn verified(
    bytes: Vec<u8>,
    password: Option<&CStr>,
    expected: u32,
    warned: bool,
) -> Result<Memory, MemoryError> {
    let check = Document::new()?;
    check
        .read(&bytes, password)
        .map_err(|_| MemoryError::NotVerified)?;
    let reopened = check.pages().map_err(|_| MemoryError::NotVerified)?;
    let _ = check.warned();
    drop(check);
    if reopened != expected {
        return Err(MemoryError::NotVerified);
    }
    Ok(Memory {
        bytes,
        pages: expected,
        warned,
    })
}

/// Points qpdf's process-wide default logger at nothing, so no qpdf code
/// path can print (some, such as `qpdf_cleanup`, use it directly). `false`
/// if qpdf has no default logger.
pub(crate) fn silence_default_logger() -> bool {
    // SAFETY: qpdflogger_default_logger has no preconditions and returns a
    // new handle to the shared logger, which is cleaned up below.
    let logger = Logger(unsafe { qpdflogger_default_logger() });
    if logger.0.is_null() {
        return false;
    }
    // SAFETY: the handle is live; a discard destination takes no function.
    unsafe {
        qpdflogger_set_info(logger.0, LOG_DISCARD, None, std::ptr::null_mut());
        qpdflogger_set_warn(logger.0, LOG_DISCARD, None, std::ptr::null_mut());
        qpdflogger_set_error(logger.0, LOG_DISCARD, None, std::ptr::null_mut());
    }
    true
}

/// Sets one of qpdf's process-wide limits (`qpdf_param_e`); `false` if qpdf
/// refused it.
pub(crate) fn set_global(param: c_int, value: u32) -> bool {
    // SAFETY: plain values; qpdf validates `param`.
    // qpdf_result_e: anything up to qpdf_r_success (0xffff) is success.
    unsafe { qpdf_global_set_uint32(param, value) <= 0xffff }
}

/// Reads one of qpdf's process-wide limits back, or `None` if qpdf refused.
pub(crate) fn get_global(param: c_int) -> Option<u32> {
    let mut value = 0_u32;
    // SAFETY: `value` is a valid, writable u32 for the duration of the call.
    let result = unsafe { qpdf_global_get_uint32(param, &mut value) };
    (result <= 0xffff).then_some(value)
}

//! The only `unsafe` code in this crate: qpdf's C API (PW-012).
//!
//! qpdf's C functions catch every C++ exception and report through return
//! values, so nothing unwinds across this boundary. Every handle is owned by
//! a guard that cleans it up on every path. Only these entry points are
//! declared, by hand from `qpdfjob-c.h`, `qpdflogger-c.h` and `qpdf-c.h`;
//! there is no generated binding.
//!
//! Compress (#118) walks images here, but every pixel is handled in safe
//! Rust (`images.rs`): this module only reads stream data out of qpdf and
//! puts replacements back. Sanitize (roadmap phase 7) walks every object the
//! document reaches and removes keys and array items; it changes no stream
//! data. Redact (roadmap phase 9) puts a picture burnt in by `redact.rs` in
//! place of each redacted page's content, and empties what belonged to it, so
//! that nothing is left for the rest of the document to refer to.

use crate::form;
use crate::images::{self, Data, Settings, Source};
use crate::{Burned, Clean, Signature};
use std::cell::{Cell, RefCell};
use std::collections::{HashMap, HashSet};
use std::ffi::{c_char, c_int, c_void, CStr, CString};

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
/// `qpdf_o_generate`: pack objects into object streams when writing.
const OBJECT_STREAMS_GENERATE: c_int = 2;
/// `qpdf_dl_none` and `qpdf_dl_generalized`.
const DECODE_NONE: c_int = 0;
const DECODE_GENERALIZED: c_int = 1;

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

    fn qpdf_set_object_stream_mode(qpdf: *mut QpdfData, mode: c_int);
    fn qpdf_oh_get_dict(qpdf: *mut QpdfData, oh: u32) -> u32;
    fn qpdf_oh_get_object_id(qpdf: *mut QpdfData, oh: u32) -> c_int;
    fn qpdf_oh_is_stream(qpdf: *mut QpdfData, oh: u32) -> c_int;
    fn qpdf_oh_is_dictionary(qpdf: *mut QpdfData, oh: u32) -> c_int;
    fn qpdf_oh_is_array(qpdf: *mut QpdfData, oh: u32) -> c_int;
    fn qpdf_oh_is_bool(qpdf: *mut QpdfData, oh: u32) -> c_int;
    fn qpdf_oh_get_bool_value(qpdf: *mut QpdfData, oh: u32) -> c_int;
    fn qpdf_oh_is_number(qpdf: *mut QpdfData, oh: u32) -> c_int;
    fn qpdf_oh_get_numeric_value(qpdf: *mut QpdfData, oh: u32) -> f64;
    fn qpdf_oh_is_name_and_equals(qpdf: *mut QpdfData, oh: u32, name: *const c_char) -> c_int;
    fn qpdf_oh_has_key(qpdf: *mut QpdfData, oh: u32, key: *const c_char) -> c_int;
    fn qpdf_oh_get_array_n_items(qpdf: *mut QpdfData, oh: u32) -> c_int;
    fn qpdf_oh_get_array_item(qpdf: *mut QpdfData, oh: u32, n: c_int) -> u32;
    fn qpdf_oh_begin_dict_key_iter(qpdf: *mut QpdfData, dict: u32);
    fn qpdf_oh_dict_more_keys(qpdf: *mut QpdfData) -> c_int;
    fn qpdf_oh_dict_next_key(qpdf: *mut QpdfData) -> *const c_char;
    fn qpdf_oh_new_name(qpdf: *mut QpdfData, name: *const c_char) -> u32;
    fn qpdf_oh_new_null(qpdf: *mut QpdfData) -> u32;
    fn qpdf_oh_remove_key(qpdf: *mut QpdfData, oh: u32, key: *const c_char);
    fn qpdf_oh_get_stream_data(
        qpdf: *mut QpdfData,
        stream: u32,
        decode_level: c_int,
        filtered: *mut c_int,
        bufp: *mut *mut u8,
        len: *mut usize,
    ) -> c_int;
    fn qpdf_oh_free_buffer(bufp: *mut *mut u8);
    fn qpdf_get_trailer(qpdf: *mut QpdfData) -> u32;
    fn qpdf_oh_is_string(qpdf: *mut QpdfData, oh: u32) -> c_int;
    fn qpdf_oh_get_name(qpdf: *mut QpdfData, oh: u32) -> *const c_char;
    fn qpdf_oh_is_name(qpdf: *mut QpdfData, oh: u32) -> c_int;
    fn qpdf_oh_get_value_as_utf8(
        qpdf: *mut QpdfData,
        oh: u32,
        value: *mut *const c_char,
        length: *mut usize,
    ) -> c_int;
    fn qpdf_oh_new_unicode_string(qpdf: *mut QpdfData, utf8: *const c_char) -> u32;
    fn qpdf_make_indirect_object(qpdf: *mut QpdfData, oh: u32) -> u32;
    fn qpdf_oh_release(qpdf: *mut QpdfData, oh: u32);
    fn qpdf_oh_erase_item(qpdf: *mut QpdfData, oh: u32, at: c_int);
    fn qpdf_set_deterministic_ID(qpdf: *mut QpdfData, value: c_int);
    fn qpdf_is_encrypted(qpdf: *mut QpdfData) -> c_int;
    fn qpdf_oh_new_stream(qpdf: *mut QpdfData) -> u32;
    fn qpdf_oh_new_array(qpdf: *mut QpdfData) -> u32;
    fn qpdf_oh_append_item(qpdf: *mut QpdfData, oh: u32, item: u32);
    fn qpdf_oh_new_dictionary(qpdf: *mut QpdfData) -> u32;
    fn qpdf_oh_new_real_from_double(qpdf: *mut QpdfData, value: f64, decimal_places: c_int) -> u32;
    fn qpdf_oh_replace_stream_data(
        qpdf: *mut QpdfData,
        stream: u32,
        buf: *const u8,
        len: usize,
        filter: u32,
        decode_parms: u32,
    );
}

/// A buffer qpdf allocated with `malloc`, freed once.
struct Buffer {
    data: *mut u8,
    len: usize,
}

impl Buffer {
    fn bytes(&self) -> &[u8] {
        if self.data.is_null() || self.len == 0 {
            return &[];
        }
        // SAFETY: qpdf_oh_get_stream_data allocated `len` bytes at `data`,
        // which stay valid until drop.
        unsafe { std::slice::from_raw_parts(self.data, self.len) }
    }
}

impl Drop for Buffer {
    fn drop(&mut self) {
        // SAFETY: `data` came from qpdf_oh_get_stream_data (or is null,
        // which free accepts) and is freed once.
        unsafe { qpdf_oh_free_buffer(&mut self.data) };
    }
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
    /// Shrink and re-encode images, and pack objects into object streams.
    Compress(Settings),
    /// Remove hidden data and active content.
    Sanitize(Clean),
    /// A new document of these zero-based pages, in this order, repeats
    /// allowed.
    Arrange(&'a [u32]),
    /// Draw a checked signature on its page.
    Sign(&'a Signature),
    /// Put these burnt-in pictures in place of their pages.
    Redact(&'a [Burned]),
    /// List the form's fields instead of writing a document.
    ReadForm,
    /// Fill these checked answers in.
    FillForm(&'a [form::Answer]),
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
        self.result(read)?;
        self.complete_trailer();
        Ok(())
    }

    /// Gives a trailer qpdf made up, for a file that lost its own, the `/Size`
    /// every PDF needs. qpdf's writer fills in the right number, but only
    /// where the entry is already there: without it the result is damaged,
    /// and with object streams it cannot be opened at all.
    fn complete_trailer(&self) {
        // SAFETY: the handle is live and holds a document.
        let trailer = unsafe { qpdf_get_trailer(self.0) };
        if !self.has_key(trailer, c"/Size") {
            // SAFETY: the handle is live.
            self.set(trailer, c"/Size", unsafe { qpdf_oh_new_integer(self.0, 0) });
        }
        self.release(trailer);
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
        self.write_with(limit, encrypt, decrypt, false, false)
    }

    /// [`Document::write`], packing objects into object streams if
    /// `object_streams`, and giving the result an ID made from its content
    /// if `content_id` (qpdf allows that only for an unencrypted result).
    fn write_with(
        &self,
        limit: u64,
        encrypt: Option<(&CStr, &CStr)>,
        decrypt: bool,
        object_streams: bool,
        content_id: bool,
    ) -> Result<Vec<u8>, MemoryError> {
        // SAFETY: the handle is live and holds a document.
        self.result(unsafe { qpdf_init_write_memory(self.0) })?;
        // SAFETY: the handle is live and set up for writing; both passwords
        // are NUL-terminated and outlive the write.
        unsafe {
            if object_streams {
                qpdf_set_object_stream_mode(self.0, OBJECT_STREAMS_GENERATE);
            }
            if content_id {
                qpdf_set_deterministic_ID(self.0, QPDF_TRUE);
            }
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

/// How deep Form XObjects may nest before Compress stops looking inside.
const MAX_FORM_DEPTH: u32 = 8;
/// A page with no usable `/MediaBox` is taken to be A4's long side, in
/// points.
const DEFAULT_PAGE_SIDE: f64 = 842.0;

/// An image Compress may change: its handle and the longest side, in pixels,
/// any page it appears on allows it.
struct Found {
    image: u32,
    max_side: u32,
}

impl Document {
    /// `oh` is a name equal to `name` (with its slash).
    fn is_name(&self, oh: u32, name: &CStr) -> bool {
        // SAFETY: the handle is live; `name` is NUL-terminated.
        unsafe { qpdf_oh_is_name_and_equals(self.0, oh, name.as_ptr()) != 0 }
    }

    fn key(&self, oh: u32, key: &CStr) -> u32 {
        // SAFETY: the handle is live and `key` NUL-terminated; a missing key
        // or a non-dictionary gives a null object.
        unsafe { qpdf_oh_get_key(self.0, oh, key.as_ptr()) }
    }

    fn has_key(&self, oh: u32, key: &CStr) -> bool {
        // SAFETY: as in `key`.
        unsafe { qpdf_oh_has_key(self.0, oh, key.as_ptr()) != 0 }
    }

    /// `oh`'s value if it is an integer that fits in `u32`.
    fn uint(&self, oh: u32) -> Option<u32> {
        // SAFETY: the handle is live; the value is read only if it is an
        // integer.
        unsafe {
            (qpdf_oh_is_integer(self.0, oh) != 0)
                .then(|| qpdf_oh_get_int_value_as_int(self.0, oh))
                .and_then(|value| u32::try_from(value).ok())
        }
    }

    /// `oh`'s items, if it is an array.
    fn items(&self, oh: u32) -> Vec<u32> {
        // SAFETY: the handle is live; items are read by index within the
        // count qpdf reports.
        unsafe {
            if qpdf_oh_is_array(self.0, oh) == 0 {
                return Vec::new();
            }
            let count = qpdf_oh_get_array_n_items(self.0, oh);
            (0..count)
                .map(|n| qpdf_oh_get_array_item(self.0, oh, n))
                .collect()
        }
    }

    /// `dict`'s keys and values. qpdf iterates one dictionary at a time, so
    /// they are all collected before any is looked into.
    fn entries(&self, dict: u32) -> Vec<u32> {
        let mut keys = Vec::new();
        // SAFETY: the handle is live; each key qpdf returns is copied
        // before the next call invalidates it.
        unsafe {
            if qpdf_oh_is_dictionary(self.0, dict) == 0 {
                return Vec::new();
            }
            qpdf_oh_begin_dict_key_iter(self.0, dict);
            while qpdf_oh_dict_more_keys(self.0) != 0 {
                let key = qpdf_oh_dict_next_key(self.0);
                if !key.is_null() {
                    keys.push(CStr::from_ptr(key).to_owned());
                }
            }
        }
        keys.iter().map(|key| self.key(dict, key)).collect()
    }

    /// The longer side of `page` in points, from its `/MediaBox`.
    fn page_side(&self, page: u32) -> f64 {
        let numbers: Vec<f64> = self
            .items(self.key(page, c"/MediaBox"))
            .into_iter()
            // SAFETY: the handle is live; the value is read only if it is a
            // number.
            .filter_map(|item| unsafe {
                (qpdf_oh_is_number(self.0, item) != 0)
                    .then(|| qpdf_oh_get_numeric_value(self.0, item))
            })
            .collect();
        match numbers.as_slice() {
            [x1, y1, x2, y2] => {
                let side = (x2 - x1).abs().max((y2 - y1).abs());
                if side.is_finite() && side >= 1.0 {
                    side
                } else {
                    DEFAULT_PAGE_SIDE
                }
            }
            _ => DEFAULT_PAGE_SIDE,
        }
    }

    /// Records every image XObject in `resources`, looking inside Form
    /// XObjects, with `max_side` the most pixels the page allows it.
    fn collect(
        &self,
        resources: u32,
        max_side: u32,
        depth: u32,
        found: &mut HashMap<c_int, Found>,
        forms: &mut HashMap<c_int, u32>,
        masks: &mut HashSet<c_int>,
    ) {
        for object in self.entries(self.key(resources, c"/XObject")) {
            // SAFETY: the handle is live.
            if unsafe { qpdf_oh_is_stream(self.0, object) } == 0 {
                continue;
            }
            // SAFETY: as above; `object` is a stream.
            let (dict, id) = unsafe {
                (
                    qpdf_oh_get_dict(self.0, object),
                    qpdf_oh_get_object_id(self.0, object),
                )
            };
            let subtype = self.key(dict, c"/Subtype");
            if self.is_name(subtype, c"/Image") {
                let entry = found.entry(id).or_insert(Found {
                    image: object,
                    max_side,
                });
                entry.max_side = entry.max_side.max(max_side);
                let mask = self.key(dict, c"/SMask");
                // SAFETY: the handle is live.
                if unsafe { qpdf_oh_is_stream(self.0, mask) } != 0 {
                    // SAFETY: as above.
                    masks.insert(unsafe { qpdf_oh_get_object_id(self.0, mask) });
                }
            } else if self.is_name(subtype, c"/Form") && depth < MAX_FORM_DEPTH {
                // A form already searched for as large a page is skipped:
                // shared forms are searched once, and loops end.
                if forms.get(&id).is_some_and(|&seen| seen >= max_side) {
                    continue;
                }
                forms.insert(id, max_side);
                let inner = self.key(dict, c"/Resources");
                self.collect(inner, max_side, depth + 1, found, forms, masks);
            }
        }
    }

    /// The stream data of `stream` at `level`, and whether every filter was
    /// removed; `None` if qpdf could not read it.
    fn stream_data(&self, stream: u32, level: c_int) -> Option<(Buffer, bool)> {
        let mut filtered: c_int = 0;
        let mut buffer = Buffer {
            data: std::ptr::null_mut(),
            len: 0,
        };
        // SAFETY: the handle is live and `stream` is a stream; qpdf writes a
        // malloc'd pointer and its length, owned by `buffer` from here.
        let code = unsafe {
            qpdf_oh_get_stream_data(
                self.0,
                stream,
                level,
                &mut filtered,
                &mut buffer.data,
                &mut buffer.len,
            )
        };
        self.result(code).ok()?;
        Some((buffer, filtered != 0))
    }

    /// 1 or 3 for a grey or RGB colour space, else `None`.
    fn components(&self, space: u32) -> Option<u8> {
        if self.is_name(space, c"/DeviceGray") {
            return Some(1);
        }
        if self.is_name(space, c"/DeviceRGB") {
            return Some(3);
        }
        match self.items(space).as_slice() {
            [family, _] if self.is_name(*family, c"/CalGray") => Some(1),
            [family, _] if self.is_name(*family, c"/CalRGB") => Some(3),
            [family, profile] if self.is_name(*family, c"/ICCBased") => {
                // SAFETY: the handle is live; a non-stream gives a null
                // dictionary, whose /N is not an integer.
                let dict = unsafe { qpdf_oh_get_dict(self.0, *profile) };
                match self.uint(self.key(dict, c"/N")) {
                    Some(1) => Some(1),
                    Some(3) => Some(3),
                    _ => None,
                }
            }
            _ => None,
        }
    }

    /// Whether `filter` is only `name`, alone or as a one-item array.
    fn only_filter(&self, filter: u32, name: &CStr) -> bool {
        self.is_name(filter, name)
            || matches!(self.items(filter).as_slice(), [only] if self.is_name(*only, name))
    }

    /// Replaces `image` with a smaller JPEG if one can be made: see
    /// [`images::recompress`]. Images whose look a JPEG could change in
    /// meaning are left alone: masks, colour-keyed or decoded images, and
    /// anything not 8-bit grey or RGB.
    fn compress_image(&self, image: u32, max_side: u32, quality: u8) {
        // SAFETY: the handle is live and `image` is a stream.
        let dict = unsafe { qpdf_oh_get_dict(self.0, image) };
        // SAFETY: the handle is live; read only if it is a boolean.
        let stencil = unsafe {
            let flag = qpdf_oh_get_key(self.0, dict, c"/ImageMask".as_ptr());
            qpdf_oh_is_bool(self.0, flag) != 0 && qpdf_oh_get_bool_value(self.0, flag) != 0
        };
        let keyed = !self.items(self.key(dict, c"/Mask")).is_empty();
        if stencil || keyed || self.has_key(dict, c"/Decode") {
            return;
        }
        let (Some(width), Some(height), Some(8), Some(components)) = (
            self.uint(self.key(dict, c"/Width")),
            self.uint(self.key(dict, c"/Height")),
            self.uint(self.key(dict, c"/BitsPerComponent")),
            self.components(self.key(dict, c"/ColorSpace")),
        ) else {
            return;
        };
        let filter = self.key(dict, c"/Filter");
        let Some((stored, _)) = self.stream_data(image, DECODE_NONE) else {
            return;
        };
        let decoded;
        let data = if self.only_filter(filter, c"/DCTDecode") {
            Data::Jpeg(stored.bytes())
        } else {
            // Flate, LZW or none: qpdf undoes them (and any predictor), within
            // its memory limits.
            match self.stream_data(image, DECODE_GENERALIZED) {
                Some((buffer, true)) => {
                    decoded = buffer;
                    Data::Samples(decoded.bytes())
                }
                _ => return,
            }
        };
        let source = Source {
            width,
            height,
            components,
            data,
            stored_len: stored.len,
        };
        let Some(new) = images::recompress(&source, max_side, quality) else {
            return;
        };
        let (new_width, new_height) = (i64::from(new.width), i64::from(new.height));
        // SAFETY: the handle is live and `image` a stream; qpdf copies the
        // data, and the names and keys are NUL-terminated.
        unsafe {
            let dct = qpdf_oh_new_name(self.0, c"/DCTDecode".as_ptr());
            let null = qpdf_oh_new_null(self.0);
            qpdf_oh_replace_stream_data(
                self.0,
                image,
                new.jpeg.as_ptr(),
                new.jpeg.len(),
                dct,
                null,
            );
            let dict = qpdf_oh_get_dict(self.0, image);
            qpdf_oh_remove_key(self.0, dict, c"/DecodeParms".as_ptr());
            for (key, value) in [
                (c"/Width", new_width),
                (c"/Height", new_height),
                (c"/BitsPerComponent", 8),
            ] {
                let value = qpdf_oh_new_integer(self.0, value);
                qpdf_oh_replace_key(self.0, dict, key.as_ptr(), value);
            }
        }
    }

    /// Recompresses every image on the document's `pages` pages that can be
    /// made smaller ([`Document::compress_image`]). Soft masks are left
    /// alone: JPEG noise in a mask shows as fringes around the image.
    fn compress_images(&self, pages: u32, settings: Settings) -> Result<(), MemoryError> {
        let mut found = HashMap::new();
        let mut forms = HashMap::new();
        let mut masks = HashSet::new();
        for index in 0..pages {
            let page = self.page(index)?;
            let inches = self.page_side(page) / 72.0;
            // At least one pixel; at most u32::MAX, as the cast saturates.
            #[allow(clippy::cast_possible_truncation, clippy::cast_sign_loss)]
            let max_side = (inches * f64::from(settings.pixels_per_inch))
                .ceil()
                .max(1.0) as u32;
            let resources = self.key(page, c"/Resources");
            self.collect(resources, max_side, 0, &mut found, &mut forms, &mut masks);
        }
        let mut images: Vec<(c_int, Found)> = found
            .into_iter()
            .filter(|(id, _)| !masks.contains(id))
            .collect();
        // In file order, so the result does not depend on hashing.
        images.sort_by_key(|(id, _)| *id);
        for (_, image) in images {
            self.compress_image(image.image, image.max_side, settings.quality);
        }
        Ok(())
    }
}

/// Most dictionaries, arrays and streams Sanitize looks at. A document that
/// reaches more is refused, never cleaned in part; the pre-check allows far
/// fewer objects than this.
const MAX_CLEAN_VISITS: u32 = 4_000_000;

/// Annotation subtypes that are comments or markups, with the pop-ups that
/// show them (as `paperwarden_pdf_scan` reports them).
const MARKUPS: [&CStr; 16] = [
    c"/Text",
    c"/FreeText",
    c"/Line",
    c"/Square",
    c"/Circle",
    c"/Polygon",
    c"/PolyLine",
    c"/Highlight",
    c"/Underline",
    c"/Squiggly",
    c"/StrikeOut",
    c"/Stamp",
    c"/Caret",
    c"/Ink",
    c"/Redact",
    c"/Popup",
];

/// Annotation subtypes that play media.
const MEDIA: [&CStr; 5] = [c"/RichMedia", c"/Screen", c"/Movie", c"/Sound", c"/3D"];

/// Actions that act on their own: run scripts, launch, submit or import
/// data, open other documents, or play media.
const ACTIVE_ACTIONS: [&CStr; 10] = [
    c"/JavaScript",
    c"/Launch",
    c"/SubmitForm",
    c"/ImportData",
    c"/GoToR",
    c"/GoToE",
    c"/Rendition",
    c"/Movie",
    c"/Sound",
    c"/RichMediaExecute",
];

/// Keys whose value is an action or, for `/Next`, possibly an array of them.
const ACTION_KEYS: [&CStr; 4] = [c"/A", c"/OpenAction", c"/Next", c"/PA"];

impl Document {
    /// Gives a handle back to qpdf: the walk visits every object, so it
    /// must not keep a handle per object.
    fn release(&self, oh: u32) {
        // SAFETY: the handle is live; releasing a handle twice or a null
        // handle is harmless in qpdf, but each is released once here.
        unsafe { qpdf_oh_release(self.0, oh) }
    }

    fn remove(&self, dict: u32, key: &CStr) {
        // SAFETY: the handle is live and `key` NUL-terminated; removing from
        // a non-dictionary, or a missing key, does nothing.
        unsafe { qpdf_oh_remove_key(self.0, dict, key.as_ptr()) }
    }

    fn is_container(&self, oh: u32) -> (bool, bool, bool) {
        // SAFETY: the handle is live.
        unsafe {
            (
                qpdf_oh_is_stream(self.0, oh) != 0,
                qpdf_oh_is_dictionary(self.0, oh) != 0,
                qpdf_oh_is_array(self.0, oh) != 0,
            )
        }
    }

    /// `dict`'s keys and values, keys collected first as in `entries`.
    fn pairs(&self, dict: u32) -> Vec<(CString, u32)> {
        let mut keys = Vec::new();
        // SAFETY: the handle is live; each key qpdf returns is copied
        // before the next call invalidates it.
        unsafe {
            if qpdf_oh_is_dictionary(self.0, dict) == 0 {
                return Vec::new();
            }
            qpdf_oh_begin_dict_key_iter(self.0, dict);
            while qpdf_oh_dict_more_keys(self.0) != 0 {
                let key = qpdf_oh_dict_next_key(self.0);
                if !key.is_null() {
                    keys.push(CStr::from_ptr(key).to_owned());
                }
            }
        }
        keys.into_iter()
            .map(|key| {
                let value = self.key(dict, &key);
                (key, value)
            })
            .collect()
    }

    /// Whether the name under `key` in `dict` is one of `names`.
    fn name_in(&self, dict: u32, key: &CStr, names: &[&CStr]) -> bool {
        let value = self.key(dict, key);
        let found = names.iter().any(|name| self.is_name(value, name));
        self.release(value);
        found
    }

    /// Whether `action` is an action `clean` removes.
    fn unwanted_action(&self, action: u32, clean: Clean) -> bool {
        (clean.active && self.name_in(action, c"/S", &ACTIVE_ACTIONS))
            || (clean.links && self.name_in(action, c"/S", &[c"/URI"]))
    }

    /// Whether `annotation` is an annotation `clean` removes.
    fn unwanted_annotation(&self, annotation: u32, clean: Clean) -> bool {
        (clean.attachments && self.name_in(annotation, c"/Subtype", &[c"/FileAttachment"]))
            || (clean.active && self.name_in(annotation, c"/Subtype", &MEDIA))
            || (clean.comments && self.name_in(annotation, c"/Subtype", &MARKUPS))
    }

    /// Erases the items of `array` that `unwanted` picks, last first so the
    /// indexes stay right. Does nothing to a non-array.
    fn erase_where(&self, array: u32, unwanted: impl Fn(u32) -> bool) {
        let items = self.items(array);
        for (index, &item) in items.iter().enumerate().rev() {
            if unwanted(item) {
                if let Ok(index) = c_int::try_from(index) {
                    // SAFETY: the handle is live, `array` an array and
                    // `index` within it: items are erased from the end.
                    unsafe { qpdf_oh_erase_item(self.0, array, index) };
                }
            }
        }
        for item in items {
            self.release(item);
        }
    }

    /// Removes from `dict` what `clean` chooses.
    fn clean_dict(&self, dict: u32, clean: Clean) {
        let mut keys: Vec<&CStr> = Vec::new();
        if clean.metadata {
            keys.extend([c"/Metadata", c"/PieceInfo", c"/Thumb"]);
        }
        if clean.active {
            // Additional actions run on events; /JavaScript is the name
            // tree of document scripts; an XFA form is a program of its own.
            keys.extend([c"/AA", c"/JS", c"/JavaScript", c"/XFA", c"/NeedsRendering"]);
        }
        if clean.attachments {
            keys.extend([c"/EmbeddedFiles", c"/EF", c"/AF", c"/Collection"]);
        }
        if clean.links {
            keys.push(c"/URI");
        }
        for key in keys {
            self.remove(dict, key);
        }
        for key in ACTION_KEYS {
            let value = self.key(dict, key);
            if self.unwanted_action(value, clean) {
                self.remove(dict, key);
            } else {
                self.erase_where(value, |action| self.unwanted_action(action, clean));
            }
            self.release(value);
        }
        let annotations = self.key(dict, c"/Annots");
        self.erase_where(annotations, |annotation| {
            self.unwanted_annotation(annotation, clean)
        });
        self.release(annotations);
    }

    /// Removes what `clean` chooses from every object the document reaches:
    /// the trailer's `/Info`, then everything from the catalog down. What is
    /// cut off is not written. With `structure`, what is left of a removed
    /// structure tree goes too.
    fn sanitize(&self, clean: Clean, structure: bool) -> Result<(), MemoryError> {
        // SAFETY: the handle is live and holds a document.
        let trailer = unsafe { qpdf_get_trailer(self.0) };
        if clean.metadata {
            self.remove(trailer, c"/Info");
        }
        let mut stack = vec![self.key(trailer, c"/Root")];
        self.release(trailer);
        let mut seen: HashSet<c_int> = HashSet::new();
        let mut visits: u32 = 0;
        while let Some(oh) = stack.pop() {
            visits += 1;
            if visits > MAX_CLEAN_VISITS {
                self.release(oh);
                for rest in stack {
                    self.release(rest);
                }
                return Err(MemoryError::Failed);
            }
            // SAFETY: the handle is live.
            let id = unsafe { qpdf_oh_get_object_id(self.0, oh) };
            if id != 0 && !seen.insert(id) {
                self.release(oh);
                continue;
            }
            let (stream, dictionary, array) = self.is_container(oh);
            let children = if stream || dictionary {
                let dict = if stream {
                    // SAFETY: the handle is live and `oh` a stream.
                    unsafe { qpdf_oh_get_dict(self.0, oh) }
                } else {
                    oh
                };
                self.clean_dict(dict, clean);
                if structure {
                    self.clean_structure(dict);
                }
                let values: Vec<u32> = self
                    .pairs(dict)
                    .into_iter()
                    .map(|(_, value)| value)
                    .collect();
                if stream {
                    self.release(dict);
                }
                values
            } else if array {
                self.items(oh)
            } else {
                Vec::new()
            };
            for child in children {
                let (stream, dictionary, array) = self.is_container(child);
                if stream || dictionary || array {
                    stack.push(child);
                } else {
                    self.release(child);
                }
            }
            self.release(oh);
        }
        Ok(())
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
        MemoryOp::Sign(signature) => {
            let index = signature.page.checked_sub(1).ok_or(MemoryError::Outside)?;
            if index >= pages {
                return Err(MemoryError::Outside);
            }
            // SAFETY: the handle is live and holds a document. The page's
            // boxes and rotation may be inherited; this puts them on it.
            source.result(unsafe { qpdf_push_inherited_attributes_to_page(source.0) })?;
            source.sign(source.page(index)?, signature);
            (source.write(limit, None, false)?, pages, source.warned())
        }
        MemoryOp::Redact(burned) => {
            if burned.iter().any(|page| page.index >= pages) {
                return Err(MemoryError::Outside);
            }
            // SAFETY: the handle is live and holds a document. A page's
            // rotation, boxes and resources may be inherited: this puts them
            // on the page, so none is left for the picture to inherit.
            source.result(unsafe { qpdf_push_inherited_attributes_to_page(source.0) })?;
            let mut gone = source.keep_unmarked(pages, burned)?;
            for page in *burned {
                let handle = source.page(page.index)?;
                source.picture_page(handle, page, &mut gone)?;
                source.release(handle);
            }
            source.forget(gone)?;
            // Properties, XMP metadata (which can hold a thumbnail of a page),
            // thumbnails and application data can repeat what was redacted.
            let clean = Clean {
                metadata: true,
                active: false,
                attachments: false,
                links: false,
                comments: false,
            };
            source.sanitize(clean, true)?;
            // SAFETY: the handle is live and holds a document.
            let encrypted = unsafe { qpdf_is_encrypted(source.0) } != 0;
            (
                source.write_with(limit, None, false, false, !encrypted)?,
                pages,
                source.warned(),
            )
        }
        MemoryOp::ReadForm => {
            let bytes = form::write_form(&source.fields()?);
            if u64::try_from(bytes.len()).map_or(true, |length| length > limit) {
                return Err(MemoryError::TooLarge);
            }
            return Ok(Memory {
                bytes,
                pages,
                warned: source.warned(),
            });
        }
        MemoryOp::FillForm(answers) => {
            source.fill(answers)?;
            (source.write(limit, None, false)?, pages, source.warned())
        }
        MemoryOp::Arrange(order) => {
            // As for Extract, only the listed pages are copied.
            let target = Document::new()?;
            // SAFETY: the handle is live.
            target.result(unsafe { qpdf_empty_pdf(target.0) })?;
            for &index in *order {
                if index >= pages {
                    return Err(MemoryError::Outside);
                }
                let page = source.page(index)?;
                // SAFETY: as for Extract. A page added again is copied by
                // qpdf as a page of its own.
                target.result(unsafe { qpdf_add_page(target.0, source.0, page, 0) })?;
            }
            let expected = u32::try_from(order.len()).map_err(|_| MemoryError::Outside)?;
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
        MemoryOp::Compress(settings) => {
            // SAFETY: the handle is live and holds a document.
            source.result(unsafe { qpdf_push_inherited_attributes_to_page(source.0) })?;
            source.compress_images(pages, *settings)?;
            (
                source.write_with(limit, None, false, true, false)?,
                pages,
                source.warned(),
            )
        }
        MemoryOp::Sanitize(clean) => {
            source.sanitize(*clean, false)?;
            // An encrypted document keeps its encryption, and with it its ID,
            // from which its key is made.
            // SAFETY: the handle is live and holds a document.
            let encrypted = unsafe { qpdf_is_encrypted(source.0) } != 0;
            (
                source.write_with(limit, None, false, false, !encrypted)?,
                pages,
                source.warned(),
            )
        }
    };
    drop(source);

    let reopen_with = match op {
        MemoryOp::Encrypt { user, .. } => Some(*user),
        _ => None,
    };
    let result = verified(bytes, reopen_with, expected, warned)?;
    if let MemoryOp::FillForm(answers) = op {
        let check = Document::new()?;
        check.read(&result.bytes, None)?;
        let fields = check.fields()?;
        let kept = answers.iter().all(|answer| {
            fields.iter().any(|field| {
                field.id == answer.field
                    && (field.value == answer.value || check.stores(field, &answer.value))
            })
        });
        drop(check);
        if !kept {
            return Err(MemoryError::NotVerified);
        }
    }
    Ok(result)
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

/// The page size used when a page has no usable `/MediaBox`, as PDFium
/// does: US Letter.
const LETTER: [f64; 4] = [0.0, 0.0, 612.0, 792.0];

impl Document {
    /// `dict`'s `key`, if it is an array of four finite numbers making a
    /// box at least a point across each way, corners in order.
    fn rect(&self, dict: u32, key: &CStr) -> Option<[f64; 4]> {
        let value = self.key(dict, key);
        let items = self.items(value);
        let numbers: Vec<f64> = items
            .iter()
            // SAFETY: the handle is live; the value is read only if it is a
            // number.
            .filter_map(|&item| unsafe {
                (qpdf_oh_is_number(self.0, item) != 0)
                    .then(|| qpdf_oh_get_numeric_value(self.0, item))
            })
            .collect();
        for item in items {
            self.release(item);
        }
        self.release(value);
        match numbers[..] {
            [x1, y1, x2, y2]
                if numbers.iter().all(|n| n.is_finite())
                    && (x2 - x1).abs() >= 1.0
                    && (y2 - y1).abs() >= 1.0 =>
            {
                Some([x1.min(x2), y1.min(y2), x1.max(x2), y1.max(y2)])
            }
            _ => None,
        }
    }

    /// The part of `page` that is shown, as PDFium shows it: its crop box
    /// within its media box.
    fn shown_box(&self, page: u32) -> [f64; 4] {
        let media = self.rect(page, c"/MediaBox").unwrap_or(LETTER);
        let Some(crop) = self.rect(page, c"/CropBox") else {
            return media;
        };
        let shown = [
            crop[0].max(media[0]),
            crop[1].max(media[1]),
            crop[2].min(media[2]),
            crop[3].min(media[3]),
        ];
        if shown[2] - shown[0] >= 1.0 && shown[3] - shown[1] >= 1.0 {
            shown
        } else {
            media
        }
    }

    /// How far `page` is turned clockwise, in quarter turns, read as PDFium
    /// reads `/Rotate`.
    fn quarter_turns(&self, page: u32) -> u8 {
        let value = self.key(page, c"/Rotate");
        // SAFETY: the handle is live; the value is read only if it is an
        // integer.
        let degrees = unsafe {
            if qpdf_oh_is_integer(self.0, value) != 0 {
                qpdf_oh_get_int_value_as_int(self.0, value)
            } else {
                0
            }
        };
        self.release(value);
        u8::try_from((degrees / 90).rem_euclid(4)).unwrap_or(0)
    }

    /// A new stream holding `data`, unfiltered: qpdf compresses it when it
    /// writes.
    fn new_stream(&self, data: &[u8]) -> u32 {
        // SAFETY: the handle is live; `data` is valid for its length and
        // copied by qpdf; the filter and its parameters are null, as for
        // data that is not encoded.
        unsafe {
            let stream = qpdf_oh_new_stream(self.0);
            let null = qpdf_oh_new_null(self.0);
            qpdf_oh_replace_stream_data(self.0, stream, data.as_ptr(), data.len(), null, null);
            self.release(null);
            stream
        }
    }

    /// Draws `signature` over `page`. The page's own content is wrapped in
    /// `q` … `Q`, so nothing it leaves set (a colour, a transformation)
    /// changes the signature, and is otherwise left as it is: it may be
    /// shared with other pages, so only this page's `/Contents` changes.
    fn sign(&self, page: u32, signature: &Signature) {
        let content = signature.content(self.shown_box(page), self.quarter_turns(page));
        let old = self.key(page, c"/Contents");
        let (stream, _, array) = self.is_container(old);
        let parts = if stream {
            vec![old]
        } else if array {
            self.items(old)
        } else {
            Vec::new()
        };
        // SAFETY: the handle is live.
        let contents = unsafe { qpdf_oh_new_array(self.0) };
        // With content of its own, the page's is wrapped; without, the
        // signature is all there is.
        let (open, close) = if parts.is_empty() {
            (None, self.new_stream(&content))
        } else {
            let mut closing = b"\nQ\n".to_vec();
            closing.extend_from_slice(&content);
            (Some(self.new_stream(b"q\n")), self.new_stream(&closing))
        };
        // SAFETY: the handle is live, and every handle appended or set
        // belongs to this document.
        unsafe {
            if let Some(open) = open {
                qpdf_oh_append_item(self.0, contents, open);
            }
            for &part in &parts {
                qpdf_oh_append_item(self.0, contents, part);
            }
            qpdf_oh_append_item(self.0, contents, close);
            qpdf_oh_replace_key(self.0, page, c"/Contents".as_ptr(), contents);
        }
        for handle in open.into_iter().chain([close, contents]) {
            self.release(handle);
        }
        if array {
            for part in parts {
                self.release(part);
            }
        }
        self.release(old);
    }
}

/// How deep form fields may nest under `/AcroForm`, and how many Redact may
/// visit, before it gives up pruning and removes the whole form.
const MAX_FIELD_DEPTH: u32 = 32;
const MAX_FIELD_VISITS: u32 = 100_000;

/// What Redact empties, and what it must not.
///
/// Taking an object off its page or out of the form is not enough: qpdf
/// writes whatever the document still reaches, and a bookmark, an action or
/// a reply elsewhere can point straight at a comment, a field or a structure
/// element. So the objects themselves are emptied.
#[derive(Default)]
struct Gone {
    /// The pages, the catalog, and the annotations unmarked pages list.
    kept: HashSet<c_int>,
    /// The fields above those annotations: they hold what is still shown.
    shown: HashSet<c_int>,
    /// The annotations and fields emptied.
    emptied: HashSet<c_int>,
    /// How many objects were looked at.
    visits: u32,
}

impl Document {
    /// What to keep when the pages in `burned` are redacted.
    fn keep_unmarked(&self, pages: u32, burned: &[Burned]) -> Result<Gone, MemoryError> {
        let mut gone = Gone::default();
        // SAFETY: the handle is live and holds a document.
        let trailer = unsafe { qpdf_get_trailer(self.0) };
        let root = self.key(trailer, c"/Root");
        gone.kept.insert(self.object_id(root));
        self.release(root);
        self.release(trailer);
        for index in 0..pages {
            let page = self.page(index)?;
            gone.kept.insert(self.object_id(page));
            if !burned.iter().any(|burned| burned.index == index) {
                let annotations = self.key(page, c"/Annots");
                for annotation in self.items(annotations) {
                    gone.kept.insert(self.object_id(annotation));
                    let mut field = self.field_above(annotation);
                    self.release(annotation);
                    while let Some(shown) = field {
                        let id = self.object_id(shown);
                        field = if id != 0 && gone.shown.insert(id) {
                            self.field_above(shown)
                        } else {
                            None
                        };
                        self.release(shown);
                    }
                }
                self.release(annotations);
            }
            self.release(page);
        }
        // 0 stands for every direct object, not for one.
        gone.kept.remove(&0);
        Ok(gone)
    }

    /// The field above the widget or field `object`. A pop-up's parent is its
    /// comment, not a field. qpdf warns about a key of what is not a
    /// dictionary, and a warning would report the document as damaged.
    fn field_above(&self, object: u32) -> Option<u32> {
        if !self.is_container(object).1 || self.name_in(object, c"/Subtype", &[c"/Popup"]) {
            return None;
        }
        let above = self.key(object, c"/Parent");
        if self.is_container(above).1 {
            Some(above)
        } else {
            self.release(above);
            None
        }
    }

    /// Empties the dictionary `dict` where it is, for everything that refers
    /// to it.
    fn empty(&self, dict: u32) {
        for (key, value) in self.pairs(dict) {
            self.release(value);
            self.remove(dict, &key);
        }
    }

    /// Empties the annotation or field `object`, its pop-up, and every field
    /// above and below it that no unmarked page shows.
    fn take(&self, object: u32, gone: &mut Gone) -> Result<(), MemoryError> {
        let mut stack = self.empty_field(object, gone);
        while let Some(oh) = stack.pop() {
            gone.visits += 1;
            if gone.visits > MAX_CLEAN_VISITS {
                return Err(MemoryError::Failed);
            }
            stack.extend(self.empty_field(oh, gone));
            self.release(oh);
        }
        Ok(())
    }

    /// Empties the annotation or field `oh`, unless it is kept, shown or
    /// already empty, and returns its pop-up and the fields next to it.
    fn empty_field(&self, oh: u32, gone: &mut Gone) -> Vec<u32> {
        let id = self.object_id(oh);
        if !self.is_container(oh).1
            || gone.kept.contains(&id)
            || gone.shown.contains(&id)
            || (id != 0 && !gone.emptied.insert(id))
        {
            return Vec::new();
        }
        let kids = self.key(oh, c"/Kids");
        let mut next = self.items(kids);
        self.release(kids);
        next.push(self.key(oh, c"/Popup"));
        next.extend(self.field_above(oh));
        self.empty(oh);
        next
    }

    /// Empties every element of the structure tree `tree`: any of them can
    /// hold a page's text, and refers to all the others through its parent.
    fn empty_structure(&self, tree: u32, gone: &mut Gone) -> Result<(), MemoryError> {
        if !self.is_container(tree).1 {
            return Ok(());
        }
        let mut stack = vec![self.key(tree, c"/K")];
        while let Some(oh) = stack.pop() {
            gone.visits += 1;
            if gone.visits > MAX_CLEAN_VISITS {
                return Err(MemoryError::Failed);
            }
            let (_, dictionary, array) = self.is_container(oh);
            if array {
                stack.extend(self.items(oh));
            } else if dictionary && !gone.kept.contains(&self.object_id(oh)) {
                // Emptied before its kids are looked at, so a loop ends.
                let kids = self.key(oh, c"/K");
                self.empty(oh);
                stack.push(kids);
            }
            self.release(oh);
        }
        self.empty(tree);
        Ok(())
    }

    /// Removes from `dict` what can lead to a structure element the tree did
    /// not list: a bookmark's `/SE`, and the structure destination `/SD` of
    /// an action or a named destination. Empties `dict` if it is one itself.
    fn clean_structure(&self, dict: u32) {
        if self.name_in(dict, c"/Type", &[c"/StructElem", c"/StructTreeRoot"]) {
            self.empty(dict);
            return;
        }
        // Both keys could also be the name of a font or a picture in a
        // page's resources, which looks like neither of these.
        if self.has_key(dict, c"/Title") {
            self.remove(dict, c"/SE");
        }
        let destination = self.key(dict, c"/SD");
        let items = self.items(destination);
        if items.first().is_some_and(|&to| self.is_container(to).1) {
            self.remove(dict, c"/SD");
        }
        for item in items {
            self.release(item);
        }
        self.release(destination);
    }

    /// A name object.
    fn name(&self, name: &CStr) -> u32 {
        // SAFETY: the handle is live; `name` is NUL-terminated, with its
        // slash.
        unsafe { qpdf_oh_new_name(self.0, name.as_ptr()) }
    }

    /// Sets `dict`'s `key` to `value` and releases `value`'s handle.
    fn set(&self, dict: u32, key: &CStr, value: u32) {
        // SAFETY: the handle is live, `key` NUL-terminated and `value` one
        // of this document's handles; qpdf keeps its own reference.
        unsafe { qpdf_oh_replace_key(self.0, dict, key.as_ptr(), value) };
        self.release(value);
    }

    fn object_id(&self, oh: u32) -> c_int {
        // SAFETY: the handle is live; a direct object has the ID 0.
        unsafe { qpdf_oh_get_object_id(self.0, oh) }
    }

    fn length(&self, array: u32) -> c_int {
        // SAFETY: the handle is live; read only if it is an array.
        unsafe {
            if qpdf_oh_is_array(self.0, array) == 0 {
                return 0;
            }
            qpdf_oh_get_array_n_items(self.0, array)
        }
    }

    /// Replaces everything `page` shows with `burned`'s picture, filling the
    /// page as shown. The page object stays (links and outlines may point at
    /// it), but of its dictionary only `/Type` and `/Parent` are kept: its
    /// content, resources, annotations, thumbnail, metadata, actions and
    /// structure entries all go, and with them anything only they reached.
    /// Its annotations and their fields are emptied ([`Self::take`]).
    fn picture_page(&self, page: u32, burned: &Burned, gone: &mut Gone) -> Result<(), MemoryError> {
        let annotations = self.key(page, c"/Annots");
        for annotation in self.items(annotations) {
            // It is on this page, so it goes even if one of its own is shown.
            gone.shown.remove(&self.object_id(annotation));
            self.take(annotation, gone)?;
            self.release(annotation);
        }
        self.release(annotations);
        for (key, value) in self.pairs(page) {
            self.release(value);
            if key.as_c_str() != c"/Type" && key.as_c_str() != c"/Parent" {
                self.remove(page, &key);
            }
        }
        // SAFETY: the handle is live; qpdf copies the JPEG, and the filter
        // name and null parameters belong to this document.
        let image = unsafe {
            let image = qpdf_oh_new_stream(self.0);
            let dct = self.name(c"/DCTDecode");
            let null = qpdf_oh_new_null(self.0);
            qpdf_oh_replace_stream_data(
                self.0,
                image,
                burned.jpeg.as_ptr(),
                burned.jpeg.len(),
                dct,
                null,
            );
            self.release(dct);
            self.release(null);
            image
        };
        // SAFETY: the handle is live and `image` a stream.
        let dict = unsafe { qpdf_oh_get_dict(self.0, image) };
        self.set(dict, c"/Type", self.name(c"/XObject"));
        self.set(dict, c"/Subtype", self.name(c"/Image"));
        self.set(dict, c"/ColorSpace", self.name(c"/DeviceRGB"));
        for (key, value) in [
            (c"/Width", i64::from(burned.width)),
            (c"/Height", i64::from(burned.height)),
            (c"/BitsPerComponent", 8),
        ] {
            // SAFETY: the handle is live.
            self.set(dict, key, unsafe { qpdf_oh_new_integer(self.0, value) });
        }
        self.release(dict);
        let (width, height) = (burned.width_pt, burned.height_pt);
        // SAFETY: the handle is live; every handle set belongs to this
        // document.
        unsafe {
            let xobjects = qpdf_oh_new_dictionary(self.0);
            self.set(xobjects, c"/R0", image);
            let resources = qpdf_oh_new_dictionary(self.0);
            self.set(resources, c"/XObject", xobjects);
            self.set(page, c"/Resources", resources);
            let media = qpdf_oh_new_array(self.0);
            for value in [0.0, 0.0, width, height] {
                let number = qpdf_oh_new_real_from_double(self.0, value, 4);
                qpdf_oh_append_item(self.0, media, number);
                self.release(number);
            }
            self.set(page, c"/MediaBox", media);
        }
        let content = format!("q\n{width:.4} 0 0 {height:.4} 0 0 cm\n/R0 Do\nQ\n");
        self.set(page, c"/Contents", self.new_stream(content.as_bytes()));
        self.set(page, c"/Type", self.name(c"/Page"));
        Ok(())
    }

    /// Removes what the document itself keeps of redacted pages' content:
    /// the form fields emptied with them (`gone`); any XFA form, which holds
    /// every field's value again; and the structure tree, which can hold a
    /// page's text as alternate text. If the form cannot be pruned within
    /// bounds, it goes whole.
    fn forget(&self, mut gone: Gone) -> Result<(), MemoryError> {
        // SAFETY: the handle is live and holds a document.
        let trailer = unsafe { qpdf_get_trailer(self.0) };
        let root = self.key(trailer, c"/Root");
        self.release(trailer);
        let tree = self.key(root, c"/StructTreeRoot");
        self.empty_structure(tree, &mut gone)?;
        self.release(tree);
        for key in [c"/StructTreeRoot", c"/MarkInfo"] {
            self.remove(root, key);
        }
        let form = self.key(root, c"/AcroForm");
        if self.is_container(form).1 {
            self.remove(form, c"/XFA");
            let gone = RefCell::new(gone);
            let visits = Cell::new(0_u32);
            let fields = self.key(form, c"/Fields");
            let pruned = self.prune_fields(fields, 0, &visits, &gone);
            self.release(fields);
            if pruned {
                let order = self.key(form, c"/CO");
                self.erase_where(order, |field| {
                    let id = self.object_id(field);
                    id != 0 && gone.borrow().emptied.contains(&id)
                });
                self.release(order);
            } else {
                self.remove(root, c"/AcroForm");
            }
        }
        self.release(form);
        self.release(root);
        Ok(())
    }

    /// Erases from the field list `fields` every field emptied, and every
    /// field all of whose kids were erased, which is emptied too. `false` if
    /// the fields nest too deep or are too many to finish.
    fn prune_fields(
        &self,
        fields: u32,
        depth: u32,
        visits: &Cell<u32>,
        gone: &RefCell<Gone>,
    ) -> bool {
        if depth > MAX_FIELD_DEPTH {
            return false;
        }
        let finished = Cell::new(true);
        self.erase_where(fields, |field| {
            visits.set(visits.get() + 1);
            if visits.get() > MAX_FIELD_VISITS || !finished.get() {
                finished.set(false);
                return false;
            }
            let id = self.object_id(field);
            if id != 0 && gone.borrow().emptied.contains(&id) {
                return true;
            }
            let kids = self.key(field, c"/Kids");
            let mut erase = false;
            if self.length(kids) > 0 {
                if !self.prune_fields(kids, depth + 1, visits, gone) {
                    finished.set(false);
                }
                erase = self.length(kids) == 0;
            }
            self.release(kids);
            if erase && self.take(field, &mut gone.borrow_mut()).is_err() {
                finished.set(false);
            }
            erase
        });
        finished.get()
    }
}

/// A field with no fields under it, and what it inherits.
struct Leaf {
    /// Its place in the walk.
    id: u32,
    /// The fields above it, outermost first, and itself last.
    chain: Vec<u32>,
    /// The annotations that show it.
    widgets: Vec<u32>,
}

/// What a field holds, as the PDF says.
enum Holds {
    Text {
        max_chars: u32,
        comb: bool,
    },
    /// Each on state's name, and what to call it.
    States(Vec<(CString, String)>),
    /// Each option's value and what it shows.
    Options {
        all: Vec<(String, String)>,
        combo: bool,
    },
}

/// `text` at most `most` characters long, on one line.
fn short(text: &str, most: usize) -> String {
    text.split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .chars()
        .take(most)
        .collect()
}

impl Document {
    /// A string's text, or `None` for anything else.
    fn text(&self, oh: u32) -> Option<String> {
        let mut value: *const c_char = std::ptr::null();
        let mut length = 0_usize;
        // SAFETY: the handle is live; on success qpdf points `value` at
        // `length` bytes that stay valid until its next call, and they are
        // copied before that.
        unsafe {
            if qpdf_oh_is_string(self.0, oh) == 0
                || qpdf_oh_get_value_as_utf8(self.0, oh, &raw mut value, &raw mut length) == 0
                || value.is_null()
            {
                return None;
            }
            let bytes = std::slice::from_raw_parts(value.cast::<u8>(), length);
            Some(String::from_utf8_lossy(bytes).into_owned())
        }
    }

    /// A name with its slash, or `None` for anything else.
    fn name_of(&self, oh: u32) -> Option<CString> {
        // SAFETY: the handle is live; qpdf's string is copied before its
        // next call.
        unsafe {
            if qpdf_oh_is_name(self.0, oh) == 0 {
                return None;
            }
            let name = qpdf_oh_get_name(self.0, oh);
            (!name.is_null()).then(|| CStr::from_ptr(name).to_owned())
        }
    }

    fn number(&self, oh: u32) -> Option<f64> {
        // SAFETY: the handle is live; read only if it is a number.
        unsafe {
            (qpdf_oh_is_number(self.0, oh) != 0)
                .then(|| qpdf_oh_get_numeric_value(self.0, oh))
                .filter(|number| number.is_finite())
        }
    }

    /// The document's form.
    fn form(&self) -> u32 {
        // SAFETY: the handle is live and holds a document.
        let trailer = unsafe { qpdf_get_trailer(self.0) };
        self.key(self.key(trailer, c"/Root"), c"/AcroForm")
    }

    /// Every field with none under it, in the form's order.
    fn leaves(&self, form: u32) -> Result<Vec<Leaf>, MemoryError> {
        let mut leaves = Vec::new();
        let mut visits = 0;
        self.walk(self.key(form, c"/Fields"), &[], &mut visits, &mut leaves)?;
        Ok(leaves)
    }

    fn walk(
        &self,
        fields: u32,
        above: &[u32],
        visits: &mut u32,
        leaves: &mut Vec<Leaf>,
    ) -> Result<(), MemoryError> {
        if above.len() > MAX_FIELD_DEPTH as usize {
            return Err(MemoryError::Failed);
        }
        for field in self.items(fields) {
            *visits += 1;
            if *visits > MAX_FIELD_VISITS {
                return Err(MemoryError::Failed);
            }
            let mut chain = above.to_vec();
            chain.push(field);
            let kids = self.key(field, c"/Kids");
            let widgets = self.items(kids);
            // Kids with a name of their own are fields; the rest show this one.
            if widgets.iter().any(|&kid| self.has_key(kid, c"/T")) {
                self.walk(kids, &chain, visits, leaves)?;
                continue;
            }
            *visits = visits.saturating_add(u32::try_from(widgets.len()).unwrap_or(u32::MAX));
            leaves.push(Leaf {
                id: u32::try_from(leaves.len()).map_err(|_| MemoryError::Failed)?,
                chain,
                widgets: if widgets.is_empty() {
                    vec![field]
                } else {
                    widgets
                },
            });
        }
        Ok(())
    }

    /// `leaf`'s `key`, its own or inherited.
    fn inherited(&self, leaf: &Leaf, key: &CStr) -> Option<u32> {
        leaf.chain
            .iter()
            .rev()
            .find(|&&field| self.has_key(field, key))
            .map(|&field| self.key(field, key))
    }

    fn flags(&self, leaf: &Leaf) -> u32 {
        self.inherited(leaf, c"/Ff")
            .and_then(|flags| self.uint(flags))
            .unwrap_or(0)
    }

    /// The on states `widget` can show.
    fn states(&self, widget: u32) -> Vec<CString> {
        let normal = self.key(self.key(widget, c"/AP"), c"/N");
        // A stream here is one fixed appearance, not a choice of states.
        if !self.is_container(normal).1 {
            return Vec::new();
        }
        self.pairs(normal)
            .into_iter()
            .map(|(name, _)| name)
            .filter(|name| name.as_c_str() != c"/Off")
            .collect()
    }

    /// What `leaf` holds; `None` for what a user cannot fill in here:
    /// read-only fields, push buttons, passwords, files and signatures.
    fn holds(&self, leaf: &Leaf) -> Option<Holds> {
        let flags = self.flags(leaf);
        let flag = |bit: u32| flags & (1 << (bit - 1)) != 0;
        let kind = self.inherited(leaf, c"/FT")?;
        if flag(1) {
            None
        } else if self.is_name(kind, c"/Tx") {
            let max_chars = self
                .inherited(leaf, c"/MaxLen")
                .and_then(|length| self.uint(length))
                .unwrap_or(0);
            (!flag(14) && !flag(21)).then_some(Holds::Text {
                max_chars,
                comb: flag(25) && !flag(13) && (1..=1000).contains(&max_chars),
            })
        } else if self.is_name(kind, c"/Btn") {
            if flag(17) {
                return None;
            }
            let labels: Vec<Option<String>> = self
                .inherited(leaf, c"/Opt")
                .map(|labels| self.items(labels))
                .unwrap_or_default()
                .into_iter()
                .map(|label| self.text(label))
                .collect();
            let mut states: Vec<(CString, String)> = Vec::new();
            for (at, &widget) in leaf.widgets.iter().enumerate() {
                for state in self.states(widget) {
                    if states.iter().any(|(known, _)| *known == state) {
                        continue;
                    }
                    let name = state.to_string_lossy();
                    let label = labels
                        .get(at)
                        .and_then(Clone::clone)
                        .unwrap_or_else(|| name.trim_start_matches('/').to_owned());
                    states.push((state, short(&label, form::MAX_LABEL_CHARS)));
                }
            }
            // Labels must tell the states apart; their names always do.
            let clash = states.iter().enumerate().any(|(at, (_, label))| {
                label.is_empty() || states.iter().skip(at + 1).any(|(_, other)| other == label)
            });
            if clash {
                for (state, label) in &mut states {
                    *label = short(&state.to_string_lossy(), form::MAX_LABEL_CHARS);
                }
            }
            (1..=form::MAX_OPTIONS)
                .contains(&states.len())
                .then_some(Holds::States(states))
        } else if self.is_name(kind, c"/Ch") {
            let mut all: Vec<(String, String)> = Vec::new();
            for option in self
                .inherited(leaf, c"/Opt")
                .map(|options| self.items(options))
                .unwrap_or_default()
                .into_iter()
                .take(form::MAX_OPTIONS)
            {
                let pair = match self.items(option)[..] {
                    [value, shown] => self.text(value).zip(self.text(shown)),
                    _ => self.text(option).map(|text| (text.clone(), text)),
                };
                if let Some((value, shown)) = pair {
                    let shown = short(&shown, form::MAX_LABEL_CHARS);
                    if !shown.is_empty() && all.iter().all(|(_, known)| *known != shown) {
                        all.push((value, shown));
                    }
                }
            }
            let combo = flag(18);
            (!all.is_empty() || (combo && flag(19))).then_some(Holds::Options { all, combo })
        } else {
            None
        }
    }

    /// `leaf`'s value, as [`form::Field::value`].
    fn value(&self, leaf: &Leaf, holds: &Holds) -> String {
        let Some(value) = self.inherited(leaf, c"/V") else {
            return String::new();
        };
        match holds {
            Holds::Text { .. } => self
                .text(value)
                .unwrap_or_default()
                .replace("\r\n", "\n")
                .replace('\r', "\n")
                .chars()
                .take(form::MAX_VALUE_CHARS)
                .collect(),
            Holds::States(states) => {
                let name = self.name_of(value);
                let at = states
                    .iter()
                    .position(|(state, _)| Some(state) == name.as_ref());
                match (
                    at.and_then(|at| states.get(at)),
                    is_check(self.flags(leaf), states),
                ) {
                    (Some(_), true) => "1".to_owned(),
                    (Some((_, label)), false) => label.clone(),
                    (None, _) => String::new(),
                }
            }
            Holds::Options { all, .. } => {
                let first = self.items(value).first().copied().unwrap_or(value);
                let text = self.text(first).unwrap_or_default();
                all.iter().find(|(value, _)| *value == text).map_or_else(
                    // Typed, so as it was typed: spaces count.
                    || {
                        text.replace("\r\n", " ")
                            .replace(['\r', '\n'], " ")
                            .chars()
                            .take(form::MAX_VALUE_CHARS)
                            .collect()
                    },
                    |(_, shown)| shown.clone(),
                )
            }
        }
    }

    /// Whether `field`, a list with room to type, stores exactly `value`.
    /// Someone can type what an option stores ("HU"); the field then reads
    /// back as what that option shows ("Hungary").
    fn stores(&self, field: &form::Field, value: &str) -> bool {
        let editable = form::FieldKind::Choice { editable: true };
        let leaves = self.leaves(self.form()).unwrap_or_default();
        field.kind == editable
            && usize::try_from(field.id)
                .ok()
                .and_then(|at| leaves.get(at))
                .and_then(|leaf| self.text(self.inherited(leaf, c"/V")?))
                .is_some_and(|stored| stored == value)
    }

    /// The fields a user can fill in, in reading order.
    fn fields(&self) -> Result<Vec<form::Field>, MemoryError> {
        let form = self.form();
        let mut page_of = HashMap::new();
        for index in 0..self.pages()? {
            let page = self.page(index)?;
            let annotations = self.key(page, c"/Annots");
            for annotation in self.items(annotations) {
                let id = self.object_id(annotation);
                if id != 0 {
                    page_of.entry(id).or_insert(index);
                }
                self.release(annotation);
            }
            self.release(annotations);
        }
        let mut found = Vec::new();
        for leaf in self.leaves(form)? {
            // One that no page shows cannot be filled in knowingly.
            let Some((page, place)) = leaf.widgets.iter().find_map(|&widget| {
                let page = page_of.get(&self.object_id(widget))?;
                let flags = self.uint(self.key(widget, c"/F")).unwrap_or(0);
                // Hidden, or not shown on screen.
                (flags & 0b10_0010 == 0)
                    .then(|| Some((*page, self.rect(widget, c"/Rect")?)))
                    .flatten()
            }) else {
                continue;
            };
            let Some(holds) = self.holds(&leaf) else {
                continue;
            };
            let flags = self.flags(&leaf);
            let (kind, options) = match &holds {
                Holds::Text { max_chars, .. } => (
                    form::FieldKind::Text {
                        multiline: flags & (1 << 12) != 0,
                        max_chars: *max_chars,
                    },
                    Vec::new(),
                ),
                Holds::States(states) if is_check(flags, states) => {
                    (form::FieldKind::Check, Vec::new())
                }
                Holds::States(states) => (
                    form::FieldKind::Choice { editable: false },
                    states.iter().map(|(_, label)| label.clone()).collect(),
                ),
                Holds::Options { all, combo } => (
                    form::FieldKind::Choice {
                        editable: *combo && flags & (1 << 18) != 0,
                    },
                    all.iter().map(|(_, shown)| shown.clone()).collect(),
                ),
            };
            let label = [c"/TU", c"/T"]
                .into_iter()
                .filter_map(|key| {
                    let text = self.text(self.key(*leaf.chain.last()?, key))?;
                    Some(short(&text, form::MAX_LABEL_CHARS))
                })
                .find(|label| !label.is_empty())
                .unwrap_or_default();
            found.push((
                (page, place),
                form::Field {
                    id: leaf.id,
                    page,
                    kind,
                    required: flags & 0b10 != 0,
                    label,
                    value: self.value(&leaf, &holds),
                    options,
                },
            ));
        }
        found.sort_by(|((page, a), _), ((other, b), _)| {
            page.cmp(other)
                .then(b[3].total_cmp(&a[3]))
                .then(a[0].total_cmp(&b[0]))
        });
        found.truncate(form::MAX_FIELDS);
        Ok(found.into_iter().map(|(_, field)| field).collect())
    }

    /// Sets every answer's field and draws its value.
    fn fill(&self, answers: &[form::Answer]) -> Result<(), MemoryError> {
        let form = self.form();
        let leaves = self.leaves(form)?;
        // SAFETY: the handle is live.
        let font = unsafe { qpdf_oh_new_dictionary(self.0) };
        for (key, value) in [
            (c"/Type", c"/Font"),
            (c"/Subtype", c"/Type1"),
            (c"/BaseFont", c"/Helvetica"),
            (c"/Encoding", c"/WinAnsiEncoding"),
        ] {
            self.set(font, key, self.name(value));
        }
        // SAFETY: the handle is live and `font` one of its objects.
        let font = unsafe { qpdf_make_indirect_object(self.0, font) };
        for answer in answers {
            let leaf = usize::try_from(answer.field)
                .ok()
                .and_then(|at| leaves.get(at))
                .ok_or(MemoryError::Outside)?;
            let holds = self.holds(leaf).ok_or(MemoryError::Outside)?;
            self.answer(form, leaf, &holds, &answer.value, font)?;
        }
        self.remove(form, c"/XFA");
        Ok(())
    }

    fn answer(
        &self,
        form: u32,
        leaf: &Leaf,
        holds: &Holds,
        value: &str,
        font: u32,
    ) -> Result<(), MemoryError> {
        let field = *leaf.chain.last().ok_or(MemoryError::Failed)?;
        let flags = self.flags(leaf);
        let multiline = flags & (1 << 12) != 0;
        let (stored, multiline, cells) = match holds {
            Holds::States(states) => {
                let state = if value.is_empty() {
                    c"/Off"
                } else if is_check(flags, states) {
                    states
                        .first()
                        .filter(|_| value == "1")
                        .map(|(state, _)| state.as_c_str())
                        .ok_or(MemoryError::Failed)?
                } else {
                    states
                        .iter()
                        .find(|(_, label)| label == value)
                        .map(|(state, _)| state.as_c_str())
                        .ok_or(MemoryError::Failed)?
                };
                self.set(field, c"/V", self.name(state));
                for &widget in &leaf.widgets {
                    let shown = self
                        .states(widget)
                        .iter()
                        .any(|own| own.as_c_str() == state);
                    let state = if shown { state } else { c"/Off" };
                    self.set(widget, c"/AS", self.name(state));
                }
                return Ok(());
            }
            Holds::Text { max_chars, comb } => {
                let length = value.chars().count();
                if (*max_chars > 0 && length > *max_chars as usize)
                    || (!multiline && value.contains('\n'))
                {
                    return Err(MemoryError::Failed);
                }
                (value, multiline, if *comb { *max_chars } else { 0 })
            }
            Holds::Options { all, combo } => {
                let known = all.iter().find(|(_, shown)| shown == value);
                let editable = *combo && flags & (1 << 18) != 0;
                if known.is_none() && !value.is_empty() && !editable || value.contains('\n') {
                    return Err(MemoryError::Failed);
                }
                self.remove(field, c"/I");
                // A list box shows its choice at the top.
                (known.map_or(value, |(stored, _)| stored), !combo, 0)
            }
        };
        let stored = CString::new(stored).map_err(|_| MemoryError::Failed)?;
        // SAFETY: the handle is live and `stored` NUL-terminated UTF-8.
        self.set(field, c"/V", unsafe {
            qpdf_oh_new_unicode_string(self.0, stored.as_ptr())
        });
        // The value with its formatting would win over the plain one.
        self.remove(field, c"/RV");

        let from_form = |key: &CStr| {
            self.inherited(leaf, key)
                .unwrap_or_else(|| self.key(form, key))
        };
        let align = u8::try_from(self.uint(from_form(c"/Q")).unwrap_or(0)).unwrap_or(0);
        let appearance = self.text(from_form(c"/DA")).unwrap_or_default();
        for &widget in &leaf.widgets {
            let Some([x1, y1, x2, y2]) = self.rect(widget, c"/Rect") else {
                continue;
            };
            let own = self.text(self.key(widget, c"/DA"));
            let (font_size, color) =
                form::default_appearance(own.as_deref().unwrap_or(&appearance));
            let looks = self.key(widget, c"/MK");
            let line = self
                .number(self.key(self.key(widget, c"/BS"), c"/W"))
                .unwrap_or(1.0)
                .clamp(0.0, 20.0);
            let turns = self.number(self.key(looks, c"/R")).unwrap_or(0.0) / 90.0;
            let turns = turns.rem_euclid(4.0);
            let (width, height) = (x2 - x1, y2 - y1);
            // The content is drawn upright, then turned into the box.
            let (size, matrix) = if (turns - 1.0).abs() < 0.01 {
                ((height, width), [0.0, 1.0, -1.0, 0.0, width, 0.0])
            } else if (turns - 2.0).abs() < 0.01 {
                ((width, height), [-1.0, 0.0, 0.0, -1.0, width, height])
            } else if (turns - 3.0).abs() < 0.01 {
                ((height, width), [0.0, -1.0, 1.0, 0.0, 0.0, height])
            } else {
                ((width, height), [1.0, 0.0, 0.0, 1.0, 0.0, 0.0])
            };
            let content = form::appearance(
                value,
                &form::Style {
                    size,
                    font_size,
                    color,
                    align,
                    multiline,
                    cells,
                    fill: self.color(self.key(looks, c"/BG")),
                    border: self
                        .color(self.key(looks, c"/BC"))
                        .filter(|_| line > 0.0)
                        .map(|color| (color, line)),
                },
            );
            self.draw(widget, &content, size, matrix, font);
        }
        Ok(())
    }

    /// Makes `content` the appearance of `widget`.
    fn draw(
        &self,
        widget: u32,
        content: &[u8],
        (width, height): (f64, f64),
        matrix: [f64; 6],
        font: u32,
    ) {
        let stream = self.new_stream(content);
        // SAFETY: the handle is live; every handle set belongs to this
        // document, and `font` stays valid for the next widget.
        unsafe {
            let dict = qpdf_oh_get_dict(self.0, stream);
            self.set(dict, c"/Type", self.name(c"/XObject"));
            self.set(dict, c"/Subtype", self.name(c"/Form"));
            self.set(dict, c"/BBox", self.reals(&[0.0, 0.0, width, height]));
            self.set(dict, c"/Matrix", self.reals(&matrix));
            let fonts = qpdf_oh_new_dictionary(self.0);
            qpdf_oh_replace_key(self.0, fonts, c"/PwHelv".as_ptr(), font);
            let resources = qpdf_oh_new_dictionary(self.0);
            self.set(resources, c"/Font", fonts);
            self.set(dict, c"/Resources", resources);
            self.release(dict);
            let appearances = qpdf_oh_new_dictionary(self.0);
            self.set(appearances, c"/N", stream);
            self.set(widget, c"/AP", appearances);
        }
        self.remove(widget, c"/AS");
    }

    fn reals(&self, values: &[f64]) -> u32 {
        // SAFETY: the handle is live; every number belongs to it.
        unsafe {
            let array = qpdf_oh_new_array(self.0);
            for &value in values {
                let number = qpdf_oh_new_real_from_double(self.0, value, 4);
                qpdf_oh_append_item(self.0, array, number);
                self.release(number);
            }
            array
        }
    }

    /// A colour array as red, green and blue; `None` if it is empty or not
    /// one.
    fn color(&self, oh: u32) -> Option<[f64; 3]> {
        let parts: Vec<f64> = self
            .items(oh)
            .into_iter()
            .filter_map(|part| self.number(part))
            .map(|part| part.clamp(0.0, 1.0))
            .collect();
        match parts[..] {
            [gray] => Some([gray; 3]),
            [r, g, b] => Some([r, g, b]),
            [c, m, y, k] => Some([c, m, y].map(|part| (1.0 - part) * (1.0 - k))),
            _ => None,
        }
    }
}

/// Whether a button with these flags and states is a plain check box: one
/// state, and not a radio button.
fn is_check(flags: u32, states: &[(CString, String)]) -> bool {
    states.len() == 1 && flags & (1 << 15) == 0
}

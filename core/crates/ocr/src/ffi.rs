//! The only `unsafe` code in this crate: Tesseract's C API (PW-015).
//!
//! Only these entry points are declared, by hand from `capi.h`; there is no
//! generated binding. Every handle is owned by a guard that frees it on
//! every path.
//!
//! Unlike qpdf's, Tesseract's C functions do not catch C++ exceptions. One
//! that escaped (in practice `std::bad_alloc`) would abort the process at
//! this boundary, never unwind into Rust. That is acceptable only where an
//! abort ends the job and nothing else: in the isolated service (#59, #80).

use std::ffi::{c_char, c_int, c_void, CStr, CString};
use std::path::Path;
use std::ptr;
use std::time::Duration;

use paperwarden_core::CancellationToken;

use crate::{GrayImage, OcrError};

#[repr(C)]
struct TessBaseApi {
    _private: [u8; 0],
}
#[repr(C)]
struct TessResultRenderer {
    _private: [u8; 0],
}
#[repr(C)]
struct EtextDesc {
    _private: [u8; 0],
}

type CancelFn = Option<unsafe extern "C" fn(*mut c_void, c_int) -> bool>;

/// `OEM_LSTM_ONLY`.
const OEM_LSTM_ONLY: c_int = 1;
/// `PSM_AUTO`: page segmentation without orientation detection.
const PSM_AUTO: c_int = 3;
/// C's `TRUE`.
const TRUE: c_int = 1;

extern "C" {
    fn TessBaseAPICreate() -> *mut TessBaseApi;
    fn TessBaseAPIDelete(handle: *mut TessBaseApi);
    fn TessBaseAPIEnd(handle: *mut TessBaseApi);
    fn TessBaseAPISetVariable(
        handle: *mut TessBaseApi,
        name: *const c_char,
        value: *const c_char,
    ) -> c_int;
    #[allow(clippy::too_many_arguments, reason = "Tesseract's signature")]
    fn TessBaseAPIInit5(
        handle: *mut TessBaseApi,
        data: *const c_char,
        data_size: c_int,
        language: *const c_char,
        mode: c_int,
        configs: *mut *mut c_char,
        configs_size: c_int,
        vars_vec: *mut *mut c_char,
        vars_values: *mut *mut c_char,
        vars_vec_size: usize,
        set_only_non_debug_params: c_int,
    ) -> c_int;
    fn TessBaseAPISetPageSegMode(handle: *mut TessBaseApi, mode: c_int);
    fn TessBaseAPISetImage(
        handle: *mut TessBaseApi,
        data: *const u8,
        width: c_int,
        height: c_int,
        bytes_per_pixel: c_int,
        bytes_per_line: c_int,
    );
    fn TessBaseAPISetSourceResolution(handle: *mut TessBaseApi, ppi: c_int);
    fn TessBaseAPIRecognize(handle: *mut TessBaseApi, monitor: *mut EtextDesc) -> c_int;
    fn TessBaseAPIGetUTF8Text(handle: *mut TessBaseApi) -> *mut c_char;
    fn TessBaseAPIMeanTextConf(handle: *mut TessBaseApi) -> c_int;
    fn TessDeleteText(text: *const c_char);

    fn TessMonitorCreate() -> *mut EtextDesc;
    fn TessMonitorDelete(monitor: *mut EtextDesc);
    fn TessMonitorSetCancelFunc(monitor: *mut EtextDesc, cancel: CancelFn);
    fn TessMonitorSetCancelThis(monitor: *mut EtextDesc, this: *mut c_void);
    fn TessMonitorSetDeadlineMSecs(monitor: *mut EtextDesc, deadline: c_int);

    fn TessPDFRendererCreate(
        outputbase: *const c_char,
        datadir: *const c_char,
        textonly: c_int,
    ) -> *mut TessResultRenderer;
    fn TessDeleteResultRenderer(renderer: *mut TessResultRenderer);
    fn TessResultRendererBeginDocument(
        renderer: *mut TessResultRenderer,
        title: *const c_char,
    ) -> c_int;
    fn TessResultRendererAddImage(
        renderer: *mut TessResultRenderer,
        api: *mut TessBaseApi,
    ) -> c_int;
    fn TessResultRendererEndDocument(renderer: *mut TessResultRenderer) -> c_int;
}

/// Asked by Tesseract between words: true stops recognition.
unsafe extern "C" fn cancelled(this: *mut c_void, _words: c_int) -> bool {
    // SAFETY: `this` is the `CancellationToken` that `Engine::recognize`
    // borrows for the whole `TessBaseAPIRecognize` call.
    let token = unsafe { &*this.cast::<CancellationToken>() };
    token.is_cancelled()
}

/// The null device, where Tesseract's diagnostics go: they could quote
/// recognised text, and PaperWarden reports through return values only.
#[cfg(windows)]
const NULL_DEVICE: &CStr = c"NUL";
#[cfg(not(windows))]
const NULL_DEVICE: &CStr = c"/dev/null";

/// One initialised Tesseract instance.
pub(crate) struct Engine {
    api: *mut TessBaseApi,
}

impl Engine {
    /// Loads the model from memory: Tesseract opens no file to read it.
    pub(crate) fn new(language: &str, model: &[u8]) -> Result<Self, OcrError> {
        let language = CString::new(language).map_err(|_| OcrError::InvalidModel)?;
        let size = c_int::try_from(model.len()).map_err(|_| OcrError::InvalidModel)?;
        // SAFETY: plain constructor; a null result is checked.
        let api = unsafe { TessBaseAPICreate() };
        if api.is_null() {
            return Err(OcrError::Failed);
        }
        // From here on, Drop frees `api`.
        let engine = Self { api };
        // SAFETY: `api` is live; the strings are NUL-terminated and outlive
        // the call.
        unsafe {
            TessBaseAPISetVariable(api, c"debug_file".as_ptr(), NULL_DEVICE.as_ptr());
        }
        // SAFETY: `model` and `language` outlive the call, which copies what
        // it keeps; no configs or variables are passed.
        let status = unsafe {
            TessBaseAPIInit5(
                api,
                model.as_ptr().cast(),
                size,
                language.as_ptr(),
                OEM_LSTM_ONLY,
                ptr::null_mut(),
                0,
                ptr::null_mut(),
                ptr::null_mut(),
                0,
                0,
            )
        };
        if status != 0 {
            return Err(OcrError::InvalidModel);
        }
        // SAFETY: `api` is live and initialised.
        unsafe { TessBaseAPISetPageSegMode(api, PSM_AUTO) };
        Ok(engine)
    }

    /// Recognises `image` at `ppi`, stopping when `cancel` is cancelled or
    /// after `limit`.
    pub(crate) fn recognize(
        &mut self,
        image: &GrayImage,
        ppi: u32,
        cancel: &CancellationToken,
        limit: Duration,
    ) -> Result<(), OcrError> {
        let width = c_int::try_from(image.width).map_err(|_| OcrError::ImageTooLarge)?;
        let height = c_int::try_from(image.height).map_err(|_| OcrError::ImageTooLarge)?;
        let ppi = c_int::try_from(ppi).map_err(|_| OcrError::InvalidImage)?;
        let deadline = c_int::try_from(limit.as_millis())
            .unwrap_or(c_int::MAX)
            .max(1);
        cancel.check().map_err(|_| OcrError::Cancelled)?;
        let monitor = Monitor::new()?;
        // SAFETY: `monitor.0` is live. The callback only reads the token,
        // which outlives the recognition below.
        unsafe {
            TessMonitorSetCancelFunc(monitor.0, Some(cancelled));
            TessMonitorSetCancelThis(monitor.0, ptr::from_ref(cancel).cast_mut().cast());
            TessMonitorSetDeadlineMSecs(monitor.0, deadline);
        }
        // SAFETY: `image.pixels` holds `width * height` bytes, one per pixel,
        // and outlives every use of the image by `api` (recognition and the
        // renderer run before `image` is released by the caller).
        let status = unsafe {
            TessBaseAPISetImage(self.api, image.pixels.as_ptr(), width, height, 1, width);
            TessBaseAPISetSourceResolution(self.api, ppi);
            TessBaseAPIRecognize(self.api, monitor.0)
        };
        if cancel.is_cancelled() {
            return Err(OcrError::Cancelled);
        }
        if status != 0 {
            // Tesseract stops at the deadline without saying why; the caller
            // tells a timeout from a failure by the clock.
            return Err(OcrError::Failed);
        }
        Ok(())
    }

    /// The recognised text, after [`recognize`](Self::recognize).
    pub(crate) fn text(&mut self) -> Result<String, OcrError> {
        // SAFETY: `api` is live; the result is owned by us until
        // `TessDeleteText`, and checked for null.
        let text = unsafe { TessBaseAPIGetUTF8Text(self.api) };
        if text.is_null() {
            return Err(OcrError::Failed);
        }
        // SAFETY: Tesseract returns a NUL-terminated string.
        let owned = unsafe { CStr::from_ptr(text) }
            .to_string_lossy()
            .into_owned();
        // SAFETY: allocated by Tesseract, freed once.
        unsafe { TessDeleteText(text) };
        Ok(owned)
    }

    /// The mean word confidence, 0 to 100, after recognition.
    pub(crate) fn mean_confidence(&mut self) -> i32 {
        // SAFETY: `api` is live.
        unsafe { TessBaseAPIMeanTextConf(self.api) }
    }

    /// Writes the recognised text as an invisible text layer, one page the
    /// size of the image at its resolution, to `<output_base>.pdf`.
    pub(crate) fn write_text_layer(&mut self, output_base: &Path) -> Result<(), OcrError> {
        let base = output_base.to_str().ok_or(OcrError::InvalidOutput)?;
        let base = CString::new(base).map_err(|_| OcrError::InvalidOutput)?;
        // The glyphless font is compiled in; a directory without `pdf.ttf`
        // makes Tesseract use it.
        let datadir = output_base.parent().and_then(Path::to_str).unwrap_or(".");
        let datadir = CString::new(datadir).map_err(|_| OcrError::InvalidOutput)?;
        // SAFETY: the strings outlive the call; a null result is checked.
        let renderer = unsafe { TessPDFRendererCreate(base.as_ptr(), datadir.as_ptr(), TRUE) };
        if renderer.is_null() {
            return Err(OcrError::Failed);
        }
        let renderer = Renderer(renderer);
        // SAFETY: both handles are live; recognition has run.
        let ok = unsafe {
            TessResultRendererBeginDocument(renderer.0, c"".as_ptr()) != 0
                && TessResultRendererAddImage(renderer.0, self.api) != 0
                && TessResultRendererEndDocument(renderer.0) != 0
        };
        if ok {
            Ok(())
        } else {
            Err(OcrError::Failed)
        }
    }
}

impl Drop for Engine {
    fn drop(&mut self) {
        // SAFETY: `api` came from `TessBaseAPICreate` and is freed once.
        unsafe {
            TessBaseAPIEnd(self.api);
            TessBaseAPIDelete(self.api);
        }
    }
}

struct Monitor(*mut EtextDesc);

impl Monitor {
    fn new() -> Result<Self, OcrError> {
        // SAFETY: plain constructor; a null result is checked.
        let monitor = unsafe { TessMonitorCreate() };
        if monitor.is_null() {
            Err(OcrError::Failed)
        } else {
            Ok(Self(monitor))
        }
    }
}

impl Drop for Monitor {
    fn drop(&mut self) {
        // SAFETY: created by `TessMonitorCreate`, freed once.
        unsafe { TessMonitorDelete(self.0) };
    }
}

struct Renderer(*mut TessResultRenderer);

impl Drop for Renderer {
    fn drop(&mut self) {
        // SAFETY: created by `TessPDFRendererCreate`, freed once.
        unsafe { TessDeleteResultRenderer(self.0) };
    }
}

//! Convert (#126): pictures to other picture formats, and PDF pages to
//! pictures, with the engines the app already has.
//!
//! - A PNG or JPEG is decoded and written again in the isolated image
//!   service (`paperwarden_scan::service::ScanMode::Convert`), like Scan and
//!   Images to PDF. The app never decodes it: it checks the file's
//!   structure ([`PictureVerifier`]) before saving it.
//! - A PDF page is drawn by PDFium in the isolated render service
//!   (`render_pdf`), which answers with a PPM the app verifies; [`page_picture`]
//!   writes those pixels, PaperWarden's own, as a PNG or JPEG.
//!
//! Office formats are not converted: there is no engine for them
//! (`ARCHITECTURE.md`, PW-013).

use std::fs::File;
use std::io::{BufWriter, Read, Write};
use std::path::Path;

use flutter_rust_bridge::DartFnFuture;
use paperwarden_core::engine::OutputVerifier;
use paperwarden_core::validation::Rejection;
use paperwarden_core::JobLimits;
use paperwarden_pdf::PpmVerifier;
use paperwarden_scan::photo::{ImageFormat, Photo};
use paperwarden_scan::service::MAX_CONVERT_SIDE;
use paperwarden_scan::MAX_PIXELS;

use super::probe::{BridgeError, BridgeErrorKind, CancelHandle};
use super::render::EngineOutcome;
use super::scan::{image_job, ScanServiceRequest, ScannedPage};

/// A picture file format.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum PictureFormat {
    /// Lossless; transparency becomes white.
    Png,
    /// Smaller, at quality 90.
    Jpeg,
}

impl PictureFormat {
    fn format(self) -> ImageFormat {
        match self {
            Self::Png => ImageFormat::Png,
            Self::Jpeg => ImageFormat::Jpeg,
        }
    }

    /// The image service's code for converting to this format, no side
    /// longer than `max_side` (0: as it is).
    fn code(self, max_side: u32) -> Option<i32> {
        let low = match self {
            Self::Png => 4,
            Self::Jpeg => 5,
        };
        (max_side <= MAX_CONVERT_SIDE)
            .then(|| i32::try_from(max_side << 8).ok())
            .flatten()
            .map(|side| side | low)
    }
}

/// Converts the PNG or JPEG at `path` to `format` through the job runner,
/// decoded and written again by `engine` (the isolated image service), and
/// saves it at `destination`, which must not exist. A `max_side` other than
/// 0 shrinks it so no side is longer. The result is upright, with no
/// metadata (no camera details or location).
///
/// # Errors
///
/// - `InvalidInput` for an existing destination or a `max_side` past 65535.
/// - `Unreadable` if the file cannot be read.
/// - `Refused` if it is not a PNG or JPEG image, or a limit refuses it.
/// - `TimedOut`, `Cancelled`.
/// - `EngineFailed` if the service failed, or wrote a file that is not a
///   well-formed picture of the format asked for.
pub fn convert_image(
    path: String,
    jobs_dir: String,
    destination: String,
    format: PictureFormat,
    max_side: u32,
    cancel: &CancelHandle,
    engine: impl Fn(ScanServiceRequest) -> DartFnFuture<EngineOutcome>,
) -> Result<ScannedPage, BridgeError> {
    convert_with(
        &path,
        (&jobs_dir, JobLimits::default()),
        &destination,
        (format, max_side),
        cancel,
        |request| futures_executor::block_on(engine(request)),
    )
}

fn convert_with(
    path: &str,
    jobs: (&str, JobLimits),
    destination: &str,
    (format, max_side): (PictureFormat, u32),
    cancel: &CancelHandle,
    engine: impl Fn(ScanServiceRequest) -> EngineOutcome,
) -> Result<ScannedPage, BridgeError> {
    let code = format
        .code(max_side)
        .ok_or_else(|| BridgeError::invalid_input("the longest side is too large"))?;
    let verifier = PictureVerifier { format, max_side };
    image_job(path, destination, jobs, code, &verifier, cancel, engine)
}

/// Writes the page image `render_pdf` saved at `ppm` to `destination`,
/// which must not exist, as a `format` file. Returns the bytes written.
///
/// # Errors
///
/// - `InvalidInput` if `ppm` is not a PPM `render_pdf` could have written,
///   or `destination` exists.
/// - `Unreadable` if either file cannot be read or written; nothing is
///   left at `destination` then.
pub fn page_picture(
    ppm: String,
    destination: String,
    format: PictureFormat,
) -> Result<u64, BridgeError> {
    let photo = read_ppm(Path::new(&ppm))?;
    let destination = Path::new(&destination);
    let file = File::create_new(destination).map_err(|error| {
        if error.kind() == std::io::ErrorKind::AlreadyExists {
            BridgeError::invalid_input("the destination exists")
        } else {
            unreadable(format!("the picture cannot be written: {error}"))
        }
    })?;
    let written = (|| {
        let mut output = BufWriter::new(file);
        photo.write_as(format.format(), &mut output)?;
        output.flush()?;
        output
            .into_inner()
            .map_err(|error| error.into_error())?
            .sync_all()?;
        std::fs::metadata(destination).map(|meta| meta.len())
    })();
    written.map_err(|error| {
        let _ = std::fs::remove_file(destination);
        unreadable(format!("the picture cannot be written: {error}"))
    })
}

fn unreadable(message: String) -> BridgeError {
    BridgeError {
        kind: BridgeErrorKind::Unreadable,
        message,
    }
}

/// The pixels of the PPM at `path`, once [`PpmVerifier`] accepts it.
fn read_ppm(path: &Path) -> Result<Photo, BridgeError> {
    let not_a_page = || BridgeError::invalid_input("this is not a rendered page");
    let len = std::fs::metadata(path)
        .map_err(|error| unreadable(format!("the page cannot be read: {error}")))?
        .len();
    PpmVerifier.verify(path, len).map_err(|_| not_a_page())?;
    let mut bytes = Vec::new();
    File::open(path)
        .and_then(|file| file.take(len).read_to_end(&mut bytes))
        .map_err(|error| unreadable(format!("the page cannot be read: {error}")))?;
    // "P6\n<width> <height>\n255\n", as the verifier checked.
    let mut fields = bytes.splitn(4, |&byte| byte == b'\n');
    let (Some(b"P6"), Some(size), Some(b"255"), Some(pixels)) =
        (fields.next(), fields.next(), fields.next(), fields.next())
    else {
        return Err(not_a_page());
    };
    let size = std::str::from_utf8(size).map_err(|_| not_a_page())?;
    let mut sides = size.split(' ').map(str::parse::<u32>);
    let (Some(Ok(width)), Some(Ok(height))) = (sides.next(), sides.next()) else {
        return Err(not_a_page());
    };
    Photo::new(width, height, 3, pixels.to_vec(), true).map_err(|_| not_a_page())
}

/// The app's own check of a converted picture, without decoding it: the
/// format asked for, a size within the limits, and the file complete.
struct PictureVerifier {
    format: PictureFormat,
    max_side: u32,
}

const PNG_SIGNATURE: &[u8] = b"\x89PNG\r\n\x1a\n";
const PNG_END: &[u8] = b"\0\0\0\0IEND\xaeB`\x82";

impl OutputVerifier for PictureVerifier {
    fn verify(&self, output: &Path, _len: u64) -> Result<(), Rejection> {
        let bytes = std::fs::read(output).map_err(|_| Rejection("the picture cannot be read"))?;
        let (width, height) = match self.format {
            PictureFormat::Png => png_size(&bytes),
            PictureFormat::Jpeg => jpeg_size(&bytes),
        }
        .ok_or(Rejection(
            "the picture is not a complete file of its format",
        ))?;
        let longest = width.max(height);
        if width == 0
            || height == 0
            || u64::from(width) * u64::from(height) > MAX_PIXELS
            || (self.max_side != 0 && longest > self.max_side)
        {
            return Err(Rejection("the picture is not the size asked for"));
        }
        Ok(())
    }
}

fn be_u16(bytes: &[u8], at: usize) -> Option<u16> {
    Some(u16::from_be_bytes(bytes.get(at..at + 2)?.try_into().ok()?))
}

fn be_u32(bytes: &[u8], at: usize) -> Option<u32> {
    Some(u32::from_be_bytes(bytes.get(at..at + 4)?.try_into().ok()?))
}

/// A PNG's size, if it starts with a header chunk and ends with IEND.
fn png_size(bytes: &[u8]) -> Option<(u32, u32)> {
    if !bytes.starts_with(PNG_SIGNATURE)
        || !bytes.ends_with(PNG_END)
        || be_u32(bytes, 8)? != 13
        || bytes.get(12..16)? != b"IHDR"
    {
        return None;
    }
    Some((be_u32(bytes, 16)?, be_u32(bytes, 20)?))
}

/// A JPEG's size, from its frame header, if it starts and ends as one.
fn jpeg_size(bytes: &[u8]) -> Option<(u32, u32)> {
    if !bytes.starts_with(&[0xff, 0xd8]) || !bytes.ends_with(&[0xff, 0xd9]) {
        return None;
    }
    let mut at = 2;
    loop {
        if *bytes.get(at)? != 0xff {
            return None;
        }
        let marker = *bytes.get(at + 1)?;
        let length = usize::from(be_u16(bytes, at + 2)?);
        match marker {
            // Start of frame, baseline or progressive.
            0xc0..=0xc2 => {
                let height = be_u16(bytes, at + 5)?;
                let width = be_u16(bytes, at + 7)?;
                return Some((u32::from(width), u32::from(height)));
            }
            // Start of scan before any frame.
            0xda => return None,
            _ => at = at.checked_add(2)?.checked_add(length)?,
        }
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used, clippy::indexing_slicing, reason = "test code")]
mod tests {
    use super::*;
    use crate::api::render::{EngineEnd, NEXT_JOB};
    use paperwarden_service::ServiceStatus;
    use std::cell::RefCell;
    use std::fs;
    use std::path::PathBuf;
    use std::sync::atomic::Ordering;
    use std::time::Duration;

    struct Dirs {
        root: PathBuf,
    }

    impl Dirs {
        fn new(name: &str) -> Self {
            let root = std::env::temp_dir().join(format!(
                "pw-convert-{name}-{}-{}",
                std::process::id(),
                NEXT_JOB.fetch_add(1, Ordering::Relaxed)
            ));
            let _ = fs::remove_dir_all(&root);
            fs::create_dir_all(&root).unwrap();
            Self { root }
        }

        fn jobs(&self) -> String {
            self.root.join("jobs").to_string_lossy().into_owned()
        }

        fn path(&self, name: &str) -> String {
            self.root.join(name).to_string_lossy().into_owned()
        }

        fn file(&self, name: &str, bytes: &[u8]) -> String {
            let path = self.path(name);
            fs::write(&path, bytes).unwrap();
            path
        }

        fn assert_no_workspace(&self) {
            let left: Vec<_> = fs::read_dir(self.root.join("jobs"))
                .map(|entries| entries.filter_map(Result::ok).map(|e| e.path()).collect())
                .unwrap_or_default();
            assert!(left.is_empty(), "workspaces left behind: {left:?}");
        }
    }

    impl Drop for Dirs {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.root);
        }
    }

    fn photo(width: u32, height: u32) -> Photo {
        let pixels = (0..width * height * 3).map(|i| (i % 251) as u8).collect();
        Photo::new(width, height, 3, pixels, true).unwrap()
    }

    fn encoded(photo: &Photo, format: ImageFormat) -> Vec<u8> {
        let mut bytes = Vec::new();
        photo.write_as(format, &mut bytes).unwrap();
        bytes
    }

    /// What the service writes: `bytes`, and its answer.
    fn writing(
        bytes: Vec<u8>,
        seen: &RefCell<Option<ScanServiceRequest>>,
    ) -> impl Fn(ScanServiceRequest) -> EngineOutcome + '_ {
        move |request| {
            fs::write(&request.output, &bytes).unwrap();
            *seen.borrow_mut() = Some(request);
            EngineOutcome {
                end: EngineEnd::Finished,
                status: ServiceStatus::Scanned.code(),
            }
        }
    }

    fn limits() -> JobLimits {
        JobLimits::new(64 << 20, 64 << 20, Duration::from_secs(30)).unwrap()
    }

    fn convert(
        dirs: &Dirs,
        destination: &str,
        format: PictureFormat,
        max_side: u32,
        engine: impl Fn(ScanServiceRequest) -> EngineOutcome,
    ) -> Result<ScannedPage, BridgeError> {
        let input = dirs.file("in.png", &encoded(&photo(30, 20), ImageFormat::Png));
        convert_with(
            &input,
            (&dirs.jobs(), limits()),
            destination,
            (format, max_side),
            &CancelHandle::new(),
            engine,
        )
    }

    #[test]
    fn each_format_and_size_reaches_the_service_as_the_code_it_reads() {
        use paperwarden_scan::service::ScanMode;
        for (format, side, expected) in [
            (PictureFormat::Png, 0, ImageFormat::Png),
            (PictureFormat::Jpeg, 2048, ImageFormat::Jpeg),
            (PictureFormat::Jpeg, MAX_CONVERT_SIDE, ImageFormat::Jpeg),
        ] {
            assert_eq!(
                ScanMode::from_code(format.code(side).unwrap()),
                Some(ScanMode::Convert {
                    format: expected,
                    max_side: side
                })
            );
        }
        assert_eq!(PictureFormat::Png.code(MAX_CONVERT_SIDE + 1), None);
    }

    #[test]
    fn a_converted_picture_is_checked_and_saved() {
        let dirs = Dirs::new("ok");
        let seen = RefCell::new(None);
        let out = dirs.path("out.jpg");
        let jpeg = encoded(&photo(30, 20), ImageFormat::Jpeg);
        let page = convert(
            &dirs,
            &out,
            PictureFormat::Jpeg,
            1024,
            writing(jpeg.clone(), &seen),
        )
        .unwrap();
        assert_eq!(fs::read(&out).unwrap(), jpeg);
        assert_eq!(page.bytes, jpeg.len() as u64);
        let request = seen.into_inner().unwrap();
        assert_eq!(request.mode, (1024 << 8) | 5);
        assert!(request.input.starts_with(&dirs.jobs()));
        dirs.assert_no_workspace();
    }

    #[test]
    fn what_is_not_the_picture_asked_for_is_never_saved() {
        let png = encoded(&photo(30, 20), ImageFormat::Png);
        let jpeg = encoded(&photo(30, 20), ImageFormat::Jpeg);
        let large = encoded(&photo(300, 20), ImageFormat::Png);
        let cases: [(PictureFormat, u32, Vec<u8>); 6] = [
            // The other format.
            (PictureFormat::Png, 0, jpeg.clone()),
            (PictureFormat::Jpeg, 0, png.clone()),
            // Cut short.
            (PictureFormat::Png, 0, png[..png.len() - 4].to_vec()),
            (PictureFormat::Jpeg, 0, jpeg[..jpeg.len() - 2].to_vec()),
            // Larger than asked for.
            (PictureFormat::Png, 100, large),
            (PictureFormat::Png, 0, b"not a picture".to_vec()),
        ];
        for (format, side, bytes) in cases {
            let dirs = Dirs::new("bad");
            let seen = RefCell::new(None);
            let out = dirs.path("out");
            let error = convert(&dirs, &out, format, side, writing(bytes, &seen)).unwrap_err();
            assert_eq!(
                error.kind,
                BridgeErrorKind::EngineFailed,
                "{format:?} {side}"
            );
            assert!(!Path::new(&out).exists());
            dirs.assert_no_workspace();
        }

        let dirs = Dirs::new("side");
        let error = convert(&dirs, &dirs.path("out"), PictureFormat::Png, 70_000, |_| {
            panic!("the service was asked for an impossible size")
        })
        .unwrap_err();
        assert_eq!(error.kind, BridgeErrorKind::InvalidInput);
    }

    #[test]
    fn only_pictures_reach_the_service() {
        let dirs = Dirs::new("pdf");
        let input = dirs.file("in.pdf", b"%PDF-1.7\n");
        let error = convert_with(
            &input,
            (&dirs.jobs(), limits()),
            &dirs.path("out"),
            (PictureFormat::Png, 0),
            &CancelHandle::new(),
            |_| panic!("a PDF reached the image service"),
        )
        .unwrap_err();
        assert_eq!(error.kind, BridgeErrorKind::Refused);
        dirs.assert_no_workspace();
    }

    #[test]
    fn a_rendered_page_becomes_a_png_or_a_jpeg() {
        let dirs = Dirs::new("page");
        let pixels: Vec<u8> = (0..4 * 3 * 3).map(|i| (i * 7) as u8).collect();
        let ppm = dirs.file(
            "page.ppm",
            &[b"P6\n4 3\n255\n".as_slice(), &pixels].concat(),
        );

        let png = dirs.path("page.png");
        let bytes = page_picture(ppm.clone(), png.clone(), PictureFormat::Png).unwrap();
        let written = fs::read(&png).unwrap();
        assert_eq!(bytes, written.len() as u64);
        assert_eq!(png_size(&written), Some((4, 3)));
        let back = Photo::decode(&written).unwrap();
        assert_eq!(back.pixels(), pixels);

        let jpg = dirs.path("page.jpg");
        page_picture(ppm.clone(), jpg.clone(), PictureFormat::Jpeg).unwrap();
        assert_eq!(jpeg_size(&fs::read(&jpg).unwrap()), Some((4, 3)));

        // Never over a file that is there.
        let error = page_picture(ppm, png.clone(), PictureFormat::Png).unwrap_err();
        assert_eq!(error.kind, BridgeErrorKind::InvalidInput);
        assert_eq!(fs::read(&png).unwrap(), written);
    }

    #[test]
    fn only_a_page_the_render_service_could_write_is_encoded() {
        let dirs = Dirs::new("ppm");
        for (name, bytes) in [
            ("short", b"P6\n4 3\n255\n\0\0\0".to_vec()),
            ("grey", b"P5\n1 1\n255\n\0".to_vec()),
            ("png", encoded(&photo(2, 2), ImageFormat::Png)),
        ] {
            let ppm = dirs.file(name, &bytes);
            let out = dirs.path(&format!("{name}.png"));
            let error = page_picture(ppm, out.clone(), PictureFormat::Png).unwrap_err();
            assert_eq!(error.kind, BridgeErrorKind::InvalidInput, "{name}");
            assert!(!Path::new(&out).exists());
        }
        let error =
            page_picture(dirs.path("missing"), dirs.path("x.png"), PictureFormat::Png).unwrap_err();
        assert_eq!(error.kind, BridgeErrorKind::Unreadable);
    }
}

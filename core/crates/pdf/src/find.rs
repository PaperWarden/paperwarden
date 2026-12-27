//! Searching a PDF's text for what the user may want to redact, or for the
//! words they typed (roadmap phase 9).
//!
//! One service job reads every page's text with PDFium, finds matches with
//! [`paperwarden_core::sensitive`], and answers with each match's page, text
//! and boxes. The boxes are in fractions of the page as it is shown, the
//! same units Redact takes, so rotated and cropped pages need no special
//! care in the app.
//!
//! Text drawn as a picture, such as a scan, has no characters to search. The
//! answer says how many pages had none, so the app can tell the user.

use std::fs::File;
use std::io::{self, Read, Write};
use std::path::Path;
use std::time::Instant;

use paperwarden_core::sensitive::{find_sensitive, find_text, Found, SensitiveKind};
use paperwarden_service::{read_bounded, Capped, JobBounds, ServiceStatus};
use pdfium_render::prelude::{PdfPage, PdfPageTextChars, PdfRenderConfig};

use crate::{Document, PdfEngine, PdfError};

/// Longest encoded [`Query`].
pub const MAX_QUERY_BYTES: usize = 512;
/// Most finds one answer holds.
pub const MAX_FINDS: usize = 2000;
/// Most boxes one find has: one for each line it is on.
pub const MAX_BOXES: usize = 8;
/// Most characters of a find's text that are shown.
pub const MAX_FIND_CHARS: usize = 120;
/// Most characters searched on one page.
const MAX_PAGE_CHARS: usize = 500_000;

const MAGIC: &[u8; 4] = b"PWF1";
/// A box's coordinates run from 0 to this.
const FULL: i32 = 65_535;

/// What to search for.
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum Query {
    /// Text that looks sensitive.
    Sensitive,
    /// These words, whatever their case.
    Words(String),
}

impl Query {
    /// The query as bytes for the service.
    pub fn encode(&self) -> Vec<u8> {
        match self {
            Self::Sensitive => vec![1],
            Self::Words(words) => [&[2], words.as_bytes()].concat(),
        }
    }

    /// Reads [`Query::encode`]'s bytes; `None` for anything else, for no
    /// words, or for more than [`MAX_QUERY_BYTES`].
    pub fn decode(bytes: &[u8]) -> Option<Self> {
        if bytes.len() > MAX_QUERY_BYTES {
            return None;
        }
        match bytes.split_first()? {
            (1, []) => Some(Self::Sensitive),
            (2, words) => {
                let words = std::str::from_utf8(words).ok()?;
                (!words.trim().is_empty()).then(|| Self::Words(words.to_owned()))
            }
            _ => None,
        }
    }

    fn search(&self, text: &[char]) -> Vec<Found> {
        match self {
            Self::Sensitive => find_sensitive(text),
            Self::Words(words) => find_text(text, words),
        }
    }
}

/// A box on a page as shown, in 65535ths of its width and height.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Area {
    /// Distance from the left edge.
    pub left: u16,
    /// Distance from the top edge.
    pub top: u16,
    /// Width; at least 1.
    pub width: u16,
    /// Height; at least 1.
    pub height: u16,
}

/// One match.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Find {
    /// The page it is on, from 0.
    pub page: u32,
    /// What it looks like.
    pub kind: SensitiveKind,
    /// Its text on one line, cut at [`MAX_FIND_CHARS`].
    pub text: String,
    /// Where it is: one box for each line, 1 to [`MAX_BOXES`].
    pub areas: Vec<Area>,
}

/// What a search found.
#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct Finds {
    /// Pages in the document.
    pub page_count: u32,
    /// Pages with no text to search, such as scans.
    pub pages_without_text: u32,
    /// Whether there was more than one answer holds.
    pub more: bool,
    /// The matches, in page order.
    pub finds: Vec<Find>,
}

fn kind_code(kind: SensitiveKind) -> u8 {
    match kind {
        SensitiveKind::Email => 1,
        SensitiveKind::Phone => 2,
        SensitiveKind::Card => 3,
        SensitiveKind::BankAccount => 4,
        SensitiveKind::SocialSecurity => 5,
        SensitiveKind::IpAddress => 6,
        SensitiveKind::Words => 7,
    }
}

fn kind_from(code: u8) -> Option<SensitiveKind> {
    [
        SensitiveKind::Email,
        SensitiveKind::Phone,
        SensitiveKind::Card,
        SensitiveKind::BankAccount,
        SensitiveKind::SocialSecurity,
        SensitiveKind::IpAddress,
        SensitiveKind::Words,
    ]
    .into_iter()
    .find(|&kind| kind_code(kind) == code)
}

/// Writes the service's answer, all numbers little-endian.
///
/// # Errors
///
/// Any error from `output`, or [`io::ErrorKind::InvalidInput`] for a find
/// outside the documented bounds.
pub fn write_finds(output: &mut impl Write, finds: &Finds) -> io::Result<()> {
    let invalid = || io::Error::from(io::ErrorKind::InvalidInput);
    let count = u32::try_from(finds.finds.len()).map_err(|_| invalid())?;
    if finds.finds.len() > MAX_FINDS {
        return Err(invalid());
    }
    output.write_all(MAGIC)?;
    output.write_all(&finds.page_count.to_le_bytes())?;
    output.write_all(&finds.pages_without_text.to_le_bytes())?;
    output.write_all(&[u8::from(finds.more)])?;
    output.write_all(&count.to_le_bytes())?;
    for find in &finds.finds {
        let boxes = u8::try_from(find.areas.len()).map_err(|_| invalid())?;
        let text = u16::try_from(find.text.len()).map_err(|_| invalid())?;
        output.write_all(&find.page.to_le_bytes())?;
        output.write_all(&[kind_code(find.kind), boxes])?;
        for area in &find.areas {
            for value in [area.left, area.top, area.width, area.height] {
                output.write_all(&value.to_le_bytes())?;
            }
        }
        output.write_all(&text.to_le_bytes())?;
        output.write_all(find.text.as_bytes())?;
    }
    Ok(())
}

/// Reads an answer written by [`write_finds`]. The service is not trusted:
/// `None` for a page outside the document, a box off the page, too many of
/// anything, text that is not UTF-8, or bytes left over.
pub fn split_finds(bytes: &[u8]) -> Option<Finds> {
    let mut rest = bytes.strip_prefix(MAGIC)?;
    let page_count = u32::from_le_bytes(take(&mut rest)?);
    let pages_without_text = u32::from_le_bytes(take(&mut rest)?);
    let [more] = take(&mut rest)?;
    let count = usize::try_from(u32::from_le_bytes(take(&mut rest)?)).ok()?;
    if page_count == 0 || pages_without_text > page_count || more > 1 || count > MAX_FINDS {
        return None;
    }
    let mut finds = Vec::with_capacity(count);
    for _ in 0..count {
        let page = u32::from_le_bytes(take(&mut rest)?);
        let [kind, boxes] = take(&mut rest)?;
        if page >= page_count || !(1..=MAX_BOXES).contains(&usize::from(boxes)) {
            return None;
        }
        let mut areas = Vec::with_capacity(usize::from(boxes));
        for _ in 0..boxes {
            let area = Area {
                left: u16::from_le_bytes(take(&mut rest)?),
                top: u16::from_le_bytes(take(&mut rest)?),
                width: u16::from_le_bytes(take(&mut rest)?),
                height: u16::from_le_bytes(take(&mut rest)?),
            };
            area.left.checked_add(area.width)?;
            area.top.checked_add(area.height)?;
            if area.width == 0 || area.height == 0 {
                return None;
            }
            areas.push(area);
        }
        let len = usize::from(u16::from_le_bytes(take(&mut rest)?));
        let (text, after) = rest.split_at_checked(len)?;
        let text = std::str::from_utf8(text).ok()?;
        if text.chars().count() > MAX_FIND_CHARS || text.chars().any(char::is_control) {
            return None;
        }
        rest = after;
        finds.push(Find {
            page,
            kind: kind_from(kind)?,
            text: text.to_owned(),
            areas,
        });
    }
    rest.is_empty().then_some(Finds {
        page_count,
        pages_without_text,
        more: more == 1,
        finds,
    })
}

fn take<const N: usize>(rest: &mut &[u8]) -> Option<[u8; N]> {
    let (head, tail) = rest.split_first_chunk::<N>()?;
    *rest = tail;
    Some(*head)
}

/// Confines this process, then searches the PDF read from `input` for the
/// encoded [`Query`] read from `query`, and writes [`write_finds`] to
/// `output`.
///
/// Call it only in the service process, like [`crate::service::serve`].
pub fn serve(
    library: &Path,
    input: File,
    output: File,
    query: impl Read,
    bounds: &JobBounds,
) -> ServiceStatus {
    let limit = u64::try_from(MAX_QUERY_BYTES).unwrap_or(u64::MAX);
    let Some(query) = read_bounded(query, limit)
        .ok()
        .flatten()
        .and_then(|bytes| Query::decode(&bytes))
    else {
        return ServiceStatus::InvalidRequest;
    };
    paperwarden_service::run_confined(bounds, |deadline| {
        search(library, &input, &output, &query, bounds, deadline)
    })
}

fn search(
    library: &Path,
    input: impl Read,
    output: impl Write,
    query: &Query,
    bounds: &JobBounds,
    deadline: Instant,
) -> ServiceStatus {
    let bytes = match read_bounded(input, bounds.max_input_bytes) {
        Ok(Some(bytes)) => bytes,
        Ok(None) => return ServiceStatus::InputTooLarge,
        Err(_) => return ServiceStatus::Unreadable,
    };
    let Ok(engine) = PdfEngine::load(library) else {
        return ServiceStatus::LibraryUnavailable;
    };
    let document = match engine.open(&bytes) {
        Ok(document) => document,
        Err(PdfError::TooManyPages(_)) => return ServiceStatus::TooManyPages,
        Err(_) => return ServiceStatus::OpenFailed,
    };
    if document.page_count() == 0 {
        return ServiceStatus::NoPages;
    }
    let Some(finds) = document.find(query, &mut || Instant::now() < deadline) else {
        return ServiceStatus::TimedOut;
    };
    match write_finds(&mut Capped::new(output, bounds.max_output_bytes), &finds) {
        Ok(()) => ServiceStatus::Searched,
        Err(error) if error.kind() == io::ErrorKind::FileTooLarge => ServiceStatus::OutputTooLarge,
        Err(_) => ServiceStatus::WriteFailed,
    }
}

impl Document<'_> {
    /// Searches every page for `query`. `None` once `keep_going`, asked
    /// before each page, says no.
    ///
    /// A page whose text cannot be read counts as one without text, so the
    /// user is told it was not searched.
    pub fn find(&self, query: &Query, keep_going: &mut dyn FnMut() -> bool) -> Option<Finds> {
        let mut all = Finds {
            page_count: self.page_count(),
            ..Finds::default()
        };
        for index in 0..self.page_count() {
            if !keep_going() {
                return None;
            }
            let had_text = self.find_on(index, query, &mut all).unwrap_or_default();
            if !had_text {
                all.pages_without_text += 1;
            }
            if all.finds.len() >= MAX_FINDS {
                all.more = true;
                break;
            }
        }
        Some(all)
    }

    /// Adds the matches on one page. Whether the page has any text.
    fn find_on(&self, index: u32, query: &Query, all: &mut Finds) -> Result<bool, PdfError> {
        let page = self.page(index)?;
        let text = page
            .text()
            .map_err(|error| PdfError::Page(error.to_string()))?;
        let chars = text.chars();
        // One entry for each of PDFium's characters, so indices agree.
        let letters: Vec<char> = chars
            .iter()
            .take(MAX_PAGE_CHARS + 1)
            .map(|c| c.unicode_char().unwrap_or(char::REPLACEMENT_CHARACTER))
            .collect();
        all.more |= letters.len() > MAX_PAGE_CHARS;
        for found in query.search(&letters) {
            if all.finds.len() >= MAX_FINDS {
                break;
            }
            let areas = areas(&page, &chars, &letters, &found);
            if areas.is_empty() {
                continue;
            }
            all.finds.push(Find {
                page: index,
                kind: found.kind,
                text: shown(letters.get(found.range).unwrap_or_default()),
                areas,
            });
        }
        Ok(letters.iter().any(|c| !c.is_whitespace()))
    }
}

/// The box around each line of a match, on the page as shown.
fn areas(
    page: &PdfPage<'_>,
    chars: &PdfPageTextChars<'_>,
    letters: &[char],
    found: &Found,
) -> Vec<Area> {
    // PDFium maps page coordinates to a bitmap, applying the page's rotation
    // and crop box; nothing is drawn. The bitmap is one box unit a pixel.
    let config = PdfRenderConfig::new().set_fixed_size(FULL, FULL);
    let mut lines: Vec<Option<[i32; 4]>> = vec![None];
    for index in found.range.clone() {
        if matches!(letters.get(index), Some('\r' | '\n')) {
            if lines.last().is_some_and(Option::is_some) && lines.len() < MAX_BOXES {
                lines.push(None);
            }
            continue;
        }
        let Some(character) = chars.get(index).ok() else {
            continue;
        };
        // The loose box covers the whole line height and the tight one any
        // part of the glyph that sticks out; a redaction must cover both.
        for bounds in [character.loose_bounds(), character.tight_bounds()] {
            let Ok(bounds) = bounds else { continue };
            for (x, y) in [
                (bounds.left(), bounds.top()),
                (bounds.right(), bounds.bottom()),
            ] {
                let Ok((x, y)) = page.points_to_pixels(x, y, &config) else {
                    continue;
                };
                if let Some(line) = lines.last_mut() {
                    *line = Some(line.map_or([x, y, x, y], |[left, top, right, bottom]| {
                        [left.min(x), top.min(y), right.max(x), bottom.max(y)]
                    }));
                }
            }
        }
    }
    lines.into_iter().flatten().filter_map(on_page).collect()
}

/// A box from its corners, kept on the page; `None` if none of it is.
fn on_page([left, top, right, bottom]: [i32; 4]) -> Option<Area> {
    let side = |low: i32, high: i32| {
        let from = low.clamp(0, FULL);
        let to = high.clamp(0, FULL);
        (to > from).then(|| Some((u16::try_from(from).ok()?, u16::try_from(to - from).ok()?)))?
    };
    let (left, width) = side(left, right)?;
    let (top, height) = side(top, bottom)?;
    Some(Area {
        left,
        top,
        width,
        height,
    })
}

/// A match's text fit to show on one line.
fn shown(letters: &[char]) -> String {
    let line: String = letters
        .iter()
        .map(|&c| match c {
            '\u{2}' => '-',
            c if c.is_control() => ' ',
            c => c,
        })
        .collect();
    line.split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .chars()
        .take(MAX_FIND_CHARS)
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn finds() -> Finds {
        let area = Area {
            left: 10,
            top: 20,
            width: 300,
            height: 40,
        };
        Finds {
            page_count: 3,
            pages_without_text: 1,
            more: false,
            finds: vec![
                Find {
                    page: 0,
                    kind: SensitiveKind::Email,
                    text: "jos\u{e9}@example.es".into(),
                    areas: vec![area],
                },
                Find {
                    page: 2,
                    kind: SensitiveKind::Words,
                    text: "John Smith".into(),
                    areas: vec![area, area],
                },
            ],
        }
    }

    fn written(finds: &Finds) -> Vec<u8> {
        let mut bytes = Vec::new();
        write_finds(&mut bytes, finds).unwrap();
        bytes
    }

    #[test]
    fn queries_survive_the_trip_and_others_are_refused() {
        for query in [Query::Sensitive, Query::Words("J\u{e9}r\u{f4}me 12".into())] {
            assert_eq!(Query::decode(&query.encode()), Some(query));
        }
        for bad in [
            &b""[..],
            b"\x01x",
            b"\x02",
            b"\x02  ",
            b"\x03a",
            b"\x02\xff",
        ] {
            assert_eq!(Query::decode(bad), None, "{bad:?}");
        }
        assert_eq!(Query::decode(&[2; MAX_QUERY_BYTES + 1]), None);
    }

    #[test]
    fn answers_survive_the_trip() {
        assert_eq!(split_finds(&written(&finds())), Some(finds()));
        let none = Finds {
            page_count: 1,
            ..Finds::default()
        };
        assert_eq!(split_finds(&written(&none)), Some(none));
    }

    #[test]
    fn malformed_answers_are_refused() {
        let good = written(&finds());
        for cut in 0..good.len() {
            assert_eq!(split_finds(&good[..cut]), None, "cut at {cut}");
        }
        assert_eq!(split_finds(&[good.as_slice(), b"x"].concat()), None);

        let mut spoiled: Vec<Finds> = vec![finds(); 6];
        spoiled[0].finds[0].page = 3;
        spoiled[1].pages_without_text = 4;
        spoiled[2].finds[0].areas[0].left = 65_400;
        spoiled[3].finds[0].areas[0].height = 0;
        spoiled[4].finds[0].areas.clear();
        spoiled[5].finds[0].text = "two\nlines".into();
        for bad in spoiled {
            assert_eq!(split_finds(&written(&bad)), None, "{bad:?}");
        }
        let mut many = finds();
        many.finds = vec![many.finds[0].clone(); MAX_FINDS + 1];
        assert!(write_finds(&mut Vec::new(), &many).is_err());
    }

    #[test]
    fn boxes_are_kept_on_the_page() {
        assert_eq!(
            on_page([-5, 10, 70_000, 20]),
            Some(Area {
                left: 0,
                top: 10,
                width: u16::MAX,
                height: 10
            })
        );
        assert_eq!(on_page([5, 5, 5, 9]), None);
        assert_eq!(on_page([70_000, 5, 70_010, 9]), None);
    }

    #[test]
    fn shown_text_is_one_short_line() {
        let text: Vec<char> = "a\r\n b\u{2}c\0".chars().collect();
        assert_eq!(shown(&text), "a b-c");
        assert_eq!(shown(&vec!['x'; 500]).len(), MAX_FIND_CHARS);
    }

    #[test]
    fn a_bad_query_is_refused_before_anything_is_confined() {
        let empty = || File::open(std::env::current_exe().unwrap()).unwrap();
        let bounds = JobBounds {
            max_input_bytes: 1,
            max_output_bytes: 1,
            time_limit: std::time::Duration::from_secs(1),
            memory_budget: paperwarden_service::DEFAULT_MEMORY_BUDGET,
        };
        let status = serve(Path::new("unused"), empty(), empty(), &b"\x09"[..], &bounds);
        assert_eq!(status, ServiceStatus::InvalidRequest);
    }
}

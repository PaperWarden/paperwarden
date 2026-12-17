//! True redaction (roadmap phase 9; `PRODUCT_INVARIANTS.md` 13).
//!
//! A box drawn over a page hides nothing: the text, images and drawings
//! under it are still in the file, and can be selected, searched, copied or
//! extracted. So a page with redactions is replaced by a picture of itself
//! with the boxes burnt in as black pixels: what was under a box is gone
//! from the result, and so is every other piece of the page's content
//! (its text can no longer be selected or searched either). Pages without
//! redactions are left as they are.
//!
//! PDFium draws the page in the isolated service ([`Pages`]); this module
//! decides the picture's size, burns the boxes in, rounding outward so a
//! box never covers less than was asked, and encodes it as a JPEG in safe
//! Rust. qpdf then puts the picture in place of the page's content
//! (`ffi.rs`), and the service checks with PDFium that the redacted pages
//! have no text left.
//!
//! [`Pages`]: crate::service::Pages

use crate::images;
use crate::{Placement, QpdfError};

/// The most redaction boxes in one job: enough for any page, and small
/// enough for the encoded transform's limit.
pub const MAX_REDACTIONS: usize = 256;

/// The most pages one job redacts: each is drawn and encoded in turn.
pub const MAX_REDACTED_PAGES: usize = 100;

/// A redacted page is drawn at this many pixels per inch ...
const PIXELS_PER_INCH: f64 = 200.0;
/// ... but never more than this many pixels along its longer side, nor
/// fewer than [`MIN_SIDE`].
pub const MAX_SIDE: u32 = 2200;
const MIN_SIDE: u32 = 300;
/// JPEG quality of the picture: text stays sharp.
const QUALITY: u8 = 88;
const FULL: f64 = 65_535.0;

/// A box to redact: the page (from 1) and the area, on the page as shown
/// (after its crop box and `/Rotate`), as in [`Placement`].
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Redaction {
    /// The page, from 1.
    pub page: u32,
    /// The area.
    pub area: Placement,
}

/// Checks a job's redactions: at least one, at most [`MAX_REDACTIONS`] on at
/// most [`MAX_REDACTED_PAGES`] pages, each on a page (from 1) with an area
/// that has a size and lies on the page.
///
/// # Errors
///
/// [`QpdfError::InvalidArgument`] for anything else.
pub fn check(marks: &[Redaction]) -> Result<(), QpdfError> {
    if marks.is_empty() {
        return Err(QpdfError::InvalidArgument("there is nothing to redact"));
    }
    if marks.len() > MAX_REDACTIONS || pages(marks).len() > MAX_REDACTED_PAGES {
        return Err(QpdfError::InvalidArgument("too many redactions"));
    }
    for mark in marks {
        let area = mark.area;
        if mark.page == 0 {
            return Err(QpdfError::InvalidArgument("pages count from 1"));
        }
        if area.width == 0
            || area.height == 0
            || u32::from(area.x) + u32::from(area.width) > 65_535
            || u32::from(area.y) + u32::from(area.height) > 65_535
        {
            return Err(QpdfError::InvalidArgument("a redaction is off the page"));
        }
    }
    Ok(())
}

/// The zero-based pages `marks` fall on, in order, each once.
pub fn pages(marks: &[Redaction]) -> Vec<u32> {
    let mut pages: Vec<u32> = marks
        .iter()
        .filter_map(|mark| mark.page.checked_sub(1))
        .collect();
    pages.sort_unstable();
    pages.dedup();
    pages
}

/// The longer side, in pixels, to draw a page of `width` x `height` points
/// at.
pub fn side_for(width: f64, height: f64) -> u32 {
    let longer = width.max(height);
    if !(longer.is_finite() && longer > 0.0) {
        return MIN_SIDE;
    }
    let side = (longer / 72.0 * PIXELS_PER_INCH).ceil();
    if side >= f64::from(MAX_SIDE) {
        MAX_SIDE
    } else {
        // Within MIN_SIDE..MAX_SIDE, so it fits.
        #[allow(clippy::cast_possible_truncation, clippy::cast_sign_loss)]
        let side = side as u32;
        side.max(MIN_SIDE)
    }
}

/// A page as shown, drawn by PDFium.
#[derive(Clone, Debug, PartialEq)]
pub struct Drawing {
    /// The page's width as shown, in points.
    pub width_pt: f64,
    /// Its height as shown, in points.
    pub height_pt: f64,
    /// The picture's width in pixels.
    pub width: u32,
    /// Its height in pixels.
    pub height: u32,
    /// `width * height * 4` bytes of RGBA, top row first.
    pub rgba: Vec<u8>,
}

/// A redacted page ready to go in place of the original.
#[derive(Clone, Debug, PartialEq)]
pub struct Burned {
    /// The page, from 0.
    pub index: u32,
    /// The page's width as shown, in points.
    pub width_pt: f64,
    /// Its height as shown, in points.
    pub height_pt: f64,
    /// The picture's width in pixels.
    pub width: u32,
    /// Its height in pixels.
    pub height: u32,
    /// The picture, as a baseline JPEG.
    pub jpeg: Vec<u8>,
}

/// The pixel columns or rows `[start, end)` an area from `offset` to
/// `offset + size` (in 1/65535) covers on a side of `pixels`, rounded
/// outward.
fn span(offset: u16, size: u16, pixels: u32) -> (usize, usize) {
    let scale = f64::from(pixels) / FULL;
    let start = (f64::from(offset) * scale).floor();
    let end = ((f64::from(offset) + f64::from(size)) * scale).ceil();
    let pixels = f64::from(pixels);
    // Both are within 0..=pixels, which fits.
    #[allow(clippy::cast_possible_truncation, clippy::cast_sign_loss)]
    (
        start.clamp(0.0, pixels) as usize,
        end.clamp(0.0, pixels) as usize,
    )
}

/// Burns the boxes of `marks` on page `index` (from 0) into `drawing`, then
/// encodes it. `None` if the drawing is not what its size says, or cannot
/// be encoded.
pub fn burn(drawing: Drawing, marks: &[Redaction], index: u32) -> Option<Burned> {
    let Drawing {
        width_pt,
        height_pt,
        width,
        height,
        rgba,
    } = drawing;
    let row = usize::try_from(width).ok()?;
    let rows = usize::try_from(height).ok()?;
    if width == 0 || height == 0 || rgba.len() != row.checked_mul(rows)?.checked_mul(4)? {
        return None;
    }
    if !(width_pt.is_finite() && height_pt.is_finite() && width_pt > 0.0 && height_pt > 0.0) {
        return None;
    }
    // RGB, with transparency over white as PDFium leaves it.
    let mut rgb: Vec<u8> = rgba
        .as_chunks::<4>()
        .0
        .iter()
        .flat_map(|&[r, g, b, a]| {
            let over_white = |c: u8| {
                let c = u16::from(c) * u16::from(a) + 255 * (255 - u16::from(a));
                // At most 255 * 255 / 255.
                #[allow(clippy::cast_possible_truncation)]
                let c = ((c + 127) / 255) as u8;
                c
            };
            [over_white(r), over_white(g), over_white(b)]
        })
        .collect();
    drop(rgba);
    for mark in marks
        .iter()
        .filter(|mark| mark.page.checked_sub(1) == Some(index))
    {
        let (left, right) = span(mark.area.x, mark.area.width, width);
        let (top, bottom) = span(mark.area.y, mark.area.height, height);
        for y in top..bottom {
            let from = (y * row + left) * 3;
            let to = (y * row + right) * 3;
            rgb.get_mut(from..to)?.fill(0);
        }
    }
    let jpeg = images::encode(&rgb, width, height, 3, QUALITY)?;
    Some(Burned {
        index,
        width_pt,
        height_pt,
        width,
        height,
        jpeg,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mark(page: u32, x: u16, y: u16, width: u16, height: u16) -> Redaction {
        Redaction {
            page,
            area: Placement {
                x,
                y,
                width,
                height,
            },
        }
    }

    #[test]
    fn redactions_are_bounded_and_on_their_page() {
        assert!(check(&[mark(1, 0, 0, 65_535, 65_535)]).is_ok());
        let many_pages: Vec<Redaction> = (1..=101).map(|page| mark(page, 0, 0, 1, 1)).collect();
        let many: Vec<Redaction> = (0..=MAX_REDACTIONS).map(|_| mark(1, 0, 0, 1, 1)).collect();
        for bad in [
            Vec::new(),
            vec![mark(0, 0, 0, 1, 1)],
            vec![mark(1, 0, 0, 0, 1)],
            vec![mark(1, 0, 0, 1, 0)],
            vec![mark(1, 65_000, 0, 536, 1)],
            vec![mark(1, 0, 65_000, 1, 536)],
            many_pages,
            many,
        ] {
            assert!(check(&bad).is_err(), "{bad:?}");
        }
        let hundred: Vec<Redaction> = (1..=100).map(|page| mark(page, 0, 0, 1, 1)).collect();
        assert!(check(&hundred).is_ok());
    }

    #[test]
    fn the_pages_are_listed_once_in_order() {
        let marks = [
            mark(3, 0, 0, 1, 1),
            mark(1, 0, 0, 1, 1),
            mark(3, 5, 5, 1, 1),
        ];
        assert_eq!(pages(&marks), vec![0, 2]);
    }

    #[test]
    fn pages_are_drawn_at_200_pixels_per_inch_within_bounds() {
        // Letter: 11 inches.
        assert_eq!(side_for(612.0, 792.0), 2200);
        // A5 landscape: 8.27 inches.
        assert_eq!(side_for(595.0, 420.0), 1653);
        assert_eq!(side_for(10.0, 10.0), MIN_SIDE);
        assert_eq!(side_for(5000.0, 100.0), MAX_SIDE);
        assert_eq!(side_for(f64::NAN, 1.0), MIN_SIDE);
    }

    fn drawing(width: u32, height: u32) -> Drawing {
        Drawing {
            width_pt: 100.0,
            height_pt: 50.0,
            width,
            height,
            rgba: vec![200; (width * height * 4) as usize],
        }
    }

    fn decoded(burned: &Burned) -> Vec<u8> {
        images::decode_jpeg(&burned.jpeg, burned.width, burned.height, 3).unwrap()
    }

    #[test]
    fn boxes_are_burnt_in_black_rounding_outward() {
        // A box from 1/4 to 1/2 across a 40-pixel row is 10..20; nudged a
        // little inside on each side, it still covers 10..20.
        let quarter = 65_535 / 4 + 1;
        let marks = [
            mark(2, quarter, 0, 65_535 / 4 - 2, 65_535),
            // Another page's box is left out.
            mark(1, 0, 0, 65_535, 65_535),
        ];
        let burned = burn(drawing(40, 20), &marks, 1).unwrap();
        assert_eq!((burned.index, burned.width, burned.height), (1, 40, 20));
        assert_eq!((burned.width_pt, burned.height_pt), (100.0, 50.0));
        let pixels = decoded(&burned);
        assert_eq!(pixels.len(), 40 * 20 * 3);
        for y in 0..20 {
            for x in 0..40 {
                let at = (y * 40 + x) * 3;
                let value = pixels[at];
                // JPEG is close, not exact; edges blur by a pixel or two.
                if (11..19).contains(&x) {
                    assert!(value < 40, "({x}, {y}) = {value}");
                } else if !(8..22).contains(&x) {
                    assert!(value > 160, "({x}, {y}) = {value}");
                }
            }
        }
    }

    #[test]
    fn the_whole_page_can_be_redacted() {
        let burned = burn(drawing(16, 16), &[mark(1, 0, 0, 65_535, 65_535)], 0).unwrap();
        assert!(decoded(&burned).iter().all(|&value| value < 24));
    }

    #[test]
    fn a_drawing_that_is_not_its_size_is_refused() {
        let mut short = drawing(4, 4);
        short.rgba.pop();
        let flat = Drawing {
            height_pt: 0.0,
            ..drawing(4, 4)
        };
        for bad in [short, flat, drawing(0, 4)] {
            assert_eq!(burn(bad, &[mark(1, 0, 0, 1, 1)], 0), None);
        }
    }
}

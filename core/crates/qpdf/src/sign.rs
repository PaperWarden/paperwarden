//! A drawn signature, added to a page as vector strokes (roadmap phase 10).
//!
//! The signature is lines, not a picture: no image is decoded anywhere, and
//! it stays sharp at any zoom. It becomes part of the page's content, as ink
//! on paper does, not an annotation that can be lifted off. It is a visible
//! signature only, not a digital (cryptographic) one.

use std::fmt::Write as _;

use crate::QpdfError;

/// The most points a [`Signature`] can hold, over all its strokes: what fits
/// in a transform spec.
pub const MAX_SIGNATURE_POINTS: usize = 900;

/// The most strokes a [`Signature`] can hold.
pub const MAX_SIGNATURE_STROKES: usize = 64;

/// Coordinates are fractions of this.
const FULL: f64 = 65_535.0;

/// The ink colour.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub enum Ink {
    /// Black.
    #[default]
    Black,
    /// Dark blue, like a ballpoint pen.
    Blue,
}

impl Ink {
    fn rgb(self) -> &'static str {
        match self {
            Self::Black => "0 0 0",
            Self::Blue => "0.05 0.15 0.55",
        }
    }
}

/// Where the signature goes on the page as it is shown (after its
/// `/Rotate`): the top-left corner and size, as fractions of the page's
/// width and height in units of 1/65535.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Placement {
    /// From the left edge.
    pub x: u16,
    /// From the top edge.
    pub y: u16,
    /// Across.
    pub width: u16,
    /// Down.
    pub height: u16,
}

/// A drawn signature, and where it goes.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Signature {
    /// The page, from 1.
    pub page: u32,
    /// Where on the page.
    pub place: Placement,
    /// The colour.
    pub ink: Ink,
    /// Each stroke's points, as fractions of the placement in units of
    /// 1/65535, from its top-left corner. A one-point stroke is a dot.
    pub strokes: Vec<Vec<(u16, u16)>>,
}

impl Signature {
    /// Refuses a signature that is empty, too large, off the page or on
    /// page 0.
    ///
    /// # Errors
    ///
    /// [`QpdfError::InvalidArgument`], saying why.
    pub fn check(&self) -> Result<(), QpdfError> {
        let points: usize = self.strokes.iter().map(Vec::len).sum();
        let place = self.place;
        if self.page == 0 {
            Err(QpdfError::InvalidArgument("pages count from 1"))
        } else if self.strokes.is_empty() || self.strokes.iter().any(Vec::is_empty) {
            Err(QpdfError::InvalidArgument("the signature has no strokes"))
        } else if self.strokes.len() > MAX_SIGNATURE_STROKES || points > MAX_SIGNATURE_POINTS {
            Err(QpdfError::InvalidArgument("the signature is too detailed"))
        } else if place.width == 0
            || place.height == 0
            || u32::from(place.x) + u32::from(place.width) > 65_535
            || u32::from(place.y) + u32::from(place.height) > 65_535
        {
            Err(QpdfError::InvalidArgument("the signature is off the page"))
        } else {
            Ok(())
        }
    }

    /// The page content that draws the signature on a page whose visible
    /// area is `page_box` (`[x1, y1, x2, y2]` in points) turned by
    /// `quarter_turns` clockwise, as its `/Rotate` says.
    pub(crate) fn content(&self, page_box: [f64; 4], quarter_turns: u8) -> Vec<u8> {
        let [x1, y1, x2, y2] = page_box;
        let (left, right) = (x1.min(x2), x1.max(x2));
        let (bottom, top) = (y1.min(y2), y1.max(y2));
        let (width, height) = (right - left, top - bottom);
        let turns = quarter_turns % 4;
        // A point at (u, v) of the page as shown, from its top-left corner,
        // in user space. Turning the page clockwise brings its left edge to
        // the top, and so on round.
        let to_page = |u: f64, v: f64| match turns {
            0 => (left + u * width, top - v * height),
            1 => (left + v * width, bottom + u * height),
            2 => (right - u * width, bottom + v * height),
            _ => (right - v * width, top - u * height),
        };
        let place = self.place;
        let (px, py) = (f64::from(place.x) / FULL, f64::from(place.y) / FULL);
        let (pw, ph) = (
            f64::from(place.width) / FULL,
            f64::from(place.height) / FULL,
        );
        // The pen follows the signature's size on the page as shown.
        let shown_height = if turns.is_multiple_of(2) {
            height
        } else {
            width
        };
        let pen = (ph * shown_height * 0.035).clamp(0.5, 6.0);

        let mut out = String::new();
        let _ = writeln!(out, "q\n{} RG\n{pen:.2} w\n1 J\n1 j", self.ink.rgb());
        for stroke in &self.strokes {
            let point = |&(sx, sy): &(u16, u16)| {
                to_page(
                    px + f64::from(sx) / FULL * pw,
                    py + f64::from(sy) / FULL * ph,
                )
            };
            let mut points = stroke.iter().map(point);
            let Some((x, y)) = points.next() else {
                continue;
            };
            let _ = write!(out, "{x:.2} {y:.2} m");
            let mut drawn = false;
            for (x, y) in points {
                let _ = write!(out, " {x:.2} {y:.2} l");
                drawn = true;
            }
            if !drawn {
                // A dot: a line of no length, drawn by the round cap.
                let _ = write!(out, " {x:.2} {y:.2} l");
            }
            out.push_str(" S\n");
        }
        out.push_str("Q\n");
        out.into_bytes()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn signature(place: Placement, strokes: Vec<Vec<(u16, u16)>>) -> Signature {
        Signature {
            page: 1,
            place,
            ink: Ink::Black,
            strokes,
        }
    }

    const WHOLE: Placement = Placement {
        x: 0,
        y: 0,
        width: 65_535,
        height: 65_535,
    };

    /// The numbers in a content stream, in order.
    fn numbers(content: &[u8]) -> Vec<f64> {
        String::from_utf8_lossy(content)
            .split_whitespace()
            .filter_map(|word| word.parse().ok())
            .collect()
    }

    /// The point drawn first, after the colour and the pen width.
    fn first_point(content: &[u8]) -> (f64, f64) {
        let numbers = numbers(content);
        (numbers[6], numbers[7])
    }

    #[test]
    fn corners_land_on_the_shown_corners_however_the_page_is_turned() {
        // A 600 x 800 page with its box not at the origin.
        let page = [10.0, 20.0, 610.0, 820.0];
        let top_left = signature(WHOLE, vec![vec![(0, 0)]]);
        let expected = [
            (10.0, 820.0),  // not turned: the top-left corner
            (10.0, 20.0),   // a quarter turn: the bottom-left comes to the top
            (610.0, 20.0),  // half a turn: the bottom-right
            (610.0, 820.0), // three quarters: the top-right
        ];
        for (turns, corner) in expected.into_iter().enumerate() {
            let turns = u8::try_from(turns).unwrap();
            assert_eq!(
                first_point(&top_left.content(page, turns)),
                corner,
                "{turns} quarter turns"
            );
        }
        // The box may be given corner by corner the other way round.
        assert_eq!(
            first_point(&top_left.content([610.0, 820.0, 10.0, 20.0], 0)),
            (10.0, 820.0)
        );
    }

    #[test]
    fn strokes_are_drawn_inside_their_placement() {
        // The right half of the page, top quarter.
        let place = Placement {
            x: 32_768,
            y: 0,
            width: 32_767,
            height: 16_384,
        };
        let line = signature(place, vec![vec![(0, 0), (65_535, 65_535)]]);
        let content = line.content([0.0, 0.0, 200.0, 400.0], 0);
        let text = String::from_utf8(content.clone()).unwrap();
        assert!(text.starts_with("q\n0 0 0 RG\n"), "{text}");
        assert!(text.ends_with(" l S\nQ\n"), "{text}");
        let numbers = numbers(&content);
        let (x1, y1, x2, y2) = (numbers[6], numbers[7], numbers[8], numbers[9]);
        assert!((x1 - 100.0).abs() < 0.01, "{x1}");
        assert!((y1 - 400.0).abs() < 0.01, "{y1}");
        assert!((x2 - 200.0).abs() < 0.01, "{x2}");
        assert!((y2 - 300.0).abs() < 0.01, "{y2}");
    }

    #[test]
    fn a_dot_is_a_line_of_no_length_and_every_stroke_ends() {
        let dots = signature(WHOLE, vec![vec![(0, 0)], vec![(65_535, 65_535)]]);
        let text = String::from_utf8(dots.content([0.0, 0.0, 100.0, 100.0], 0)).unwrap();
        assert!(text.contains("0.00 100.00 m 0.00 100.00 l S"), "{text}");
        assert!(text.contains("100.00 0.00 m 100.00 0.00 l S"), "{text}");
        assert_eq!(text.matches(" S\n").count(), 2);
        let blue = Signature {
            ink: Ink::Blue,
            ..dots
        };
        let text = String::from_utf8(blue.content([0.0, 0.0, 100.0, 100.0], 0)).unwrap();
        assert!(text.contains("0.05 0.15 0.55 RG"), "{text}");
    }

    #[test]
    fn the_pen_follows_the_signature_size_within_bounds() {
        let pen = |height: u16, page: [f64; 4]| {
            let place = Placement {
                x: 0,
                y: 0,
                width: 1000,
                height,
            };
            numbers(&signature(place, vec![vec![(0, 0)]]).content(page, 0))[3]
        };
        let letter = [0.0, 0.0, 612.0, 792.0];
        assert!((pen(65_535 / 10, letter) - 2.77).abs() < 0.01);
        assert!((pen(1, letter) - 0.5).abs() < f64::EPSILON);
        assert!((pen(65_535, [0.0, 0.0, 612.0, 9_000.0]) - 6.0).abs() < f64::EPSILON);
    }

    #[test]
    fn bad_signatures_are_refused() {
        let good = signature(WHOLE, vec![vec![(1, 1)]]);
        assert_eq!(good.check(), Ok(()));
        let refused = |signature: Signature| {
            assert!(
                matches!(signature.check(), Err(QpdfError::InvalidArgument(_))),
                "{signature:?}"
            );
        };
        refused(Signature {
            page: 0,
            ..good.clone()
        });
        refused(signature(WHOLE, vec![]));
        refused(signature(WHOLE, vec![vec![]]));
        refused(signature(
            WHOLE,
            vec![vec![(0, 0)]; MAX_SIGNATURE_STROKES + 1],
        ));
        refused(signature(
            WHOLE,
            vec![vec![(0, 0); MAX_SIGNATURE_POINTS / 2 + 1]; 2],
        ));
        for place in [
            Placement { width: 0, ..WHOLE },
            Placement { height: 0, ..WHOLE },
            Placement { x: 1, ..WHOLE },
            Placement { y: 1, ..WHOLE },
        ] {
            refused(signature(place, vec![vec![(0, 0)]]));
        }
    }
}

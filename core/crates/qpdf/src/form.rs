//! Filling in a PDF's own form fields (roadmap phase 10).
//!
//! [`Transform::ReadForm`](crate::Transform::ReadForm) lists the fields a
//! user can fill in, as an answer the app reads with [`split_form`];
//! [`Transform::FillForm`](crate::Transform::FillForm) writes the values and
//! draws them, so that every viewer shows them. A field is known by its place
//! in a fixed walk of the form, the same in both.
//!
//! No script in the document ever runs, so values a form would calculate are
//! left as they are. Text is drawn in Helvetica, which every viewer has, and
//! so only in the characters it has ([`drawable`]).

use std::fmt::Write as _;

use crate::QpdfError;

/// The most fields listed.
pub const MAX_FIELDS: usize = 1000;
/// The most options listed for one field.
pub const MAX_OPTIONS: usize = 300;
/// The longest label or option, in characters.
pub const MAX_LABEL_CHARS: usize = 200;
/// The longest value, in characters.
pub const MAX_VALUE_CHARS: usize = 4000;
/// The longest answer [`split_form`] reads.
pub const MAX_FORM_BYTES: usize = 8 << 20;

/// What can be put in a field.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum FieldKind {
    /// Text.
    Text {
        /// Whether it may have several lines.
        multiline: bool,
        /// The most characters it takes; 0 for no limit.
        max_chars: u32,
    },
    /// On or off.
    Check,
    /// One of the options, or none.
    Choice {
        /// Whether other text may be typed.
        editable: bool,
    },
}

/// A field the user can fill in.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Field {
    /// Its place in the walk of the form.
    pub id: u32,
    /// The page it is on, from 0.
    pub page: u32,
    /// What it takes.
    pub kind: FieldKind,
    /// Whether the form asks for it to be filled in.
    pub required: bool,
    /// What the form calls it.
    pub label: String,
    /// Its value: text, the chosen option, or `"1"` for a check that is on.
    pub value: String,
    /// The options of a choice.
    pub options: Vec<String>,
}

/// A new value for a field, in the form of [`Field::value`]; empty for none.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Answer {
    /// The field's [`Field::id`].
    pub field: u32,
    /// Its value.
    pub value: String,
}

/// Refuses answers that are empty, repeated, too long or not drawable.
///
/// # Errors
///
/// [`QpdfError::InvalidArgument`], saying why.
pub fn check(answers: &[Answer]) -> Result<(), QpdfError> {
    if answers.is_empty() || answers.len() > MAX_FIELDS {
        return Err(QpdfError::InvalidArgument("no answers, or too many"));
    }
    let mut ids: Vec<u32> = answers.iter().map(|answer| answer.field).collect();
    ids.sort_unstable();
    ids.dedup();
    if ids.len() != answers.len() {
        return Err(QpdfError::InvalidArgument("a field is answered twice"));
    }
    if answers
        .iter()
        .any(|answer| answer.value.chars().count() > MAX_VALUE_CHARS)
    {
        return Err(QpdfError::InvalidArgument("an answer is too long"));
    }
    if !answers.iter().all(|answer| drawable(&answer.value)) {
        return Err(QpdfError::InvalidArgument("an answer cannot be drawn"));
    }
    Ok(())
}

const MAGIC: &[u8; 4] = b"PWA1";

/// The fields as bytes, for the service's answer.
#[must_use]
pub fn write_form(fields: &[Field]) -> Vec<u8> {
    fn number(out: &mut Vec<u8>, value: usize) {
        out.extend_from_slice(&u32::try_from(value).unwrap_or(u32::MAX).to_le_bytes());
    }
    fn text(out: &mut Vec<u8>, value: &str) {
        number(out, value.len());
        out.extend_from_slice(value.as_bytes());
    }
    let mut out = MAGIC.to_vec();
    number(&mut out, fields.len());
    for field in fields {
        out.extend_from_slice(&field.id.to_le_bytes());
        out.extend_from_slice(&field.page.to_le_bytes());
        let (kind, flag, limit) = match field.kind {
            FieldKind::Text {
                multiline,
                max_chars,
            } => (1, multiline, max_chars),
            FieldKind::Check => (2, false, 0),
            FieldKind::Choice { editable } => (3, editable, 0),
        };
        out.extend_from_slice(&[kind, u8::from(flag), u8::from(field.required)]);
        out.extend_from_slice(&limit.to_le_bytes());
        text(&mut out, &field.label);
        text(&mut out, &field.value);
        number(&mut out, field.options.len());
        for option in &field.options {
            text(&mut out, option);
        }
    }
    out
}

/// Reads what [`write_form`] wrote; `None` for anything else.
#[must_use]
pub fn split_form(bytes: &[u8]) -> Option<Vec<Field>> {
    struct Reader<'a>(&'a [u8]);
    impl Reader<'_> {
        fn byte(&mut self) -> Option<u8> {
            let (&first, rest) = self.0.split_first()?;
            self.0 = rest;
            Some(first)
        }
        fn flag(&mut self) -> Option<bool> {
            match self.byte()? {
                0 => Some(false),
                1 => Some(true),
                _ => None,
            }
        }
        fn number(&mut self) -> Option<u32> {
            let (head, rest) = self.0.split_first_chunk::<4>()?;
            self.0 = rest;
            Some(u32::from_le_bytes(*head))
        }
        fn count(&mut self, most: usize) -> Option<usize> {
            usize::try_from(self.number()?)
                .ok()
                .filter(|&count| count <= most)
        }
        fn text(&mut self, most_chars: usize) -> Option<String> {
            let length = self.count(most_chars * 4)?;
            let (head, rest) = self.0.split_at_checked(length)?;
            self.0 = rest;
            let text = std::str::from_utf8(head).ok()?;
            (text.chars().count() <= most_chars).then(|| text.to_owned())
        }
    }
    if bytes.len() > MAX_FORM_BYTES {
        return None;
    }
    let mut reader = Reader(bytes.strip_prefix(MAGIC)?);
    let count = reader.count(MAX_FIELDS)?;
    let mut fields = Vec::new();
    for _ in 0..count {
        let (id, page) = (reader.number()?, reader.number()?);
        let (kind, flag, required) = (reader.byte()?, reader.flag()?, reader.flag()?);
        let max_chars = reader.number()?;
        let kind = match kind {
            1 => FieldKind::Text {
                multiline: flag,
                max_chars,
            },
            2 => FieldKind::Check,
            3 => FieldKind::Choice { editable: flag },
            _ => return None,
        };
        fields.push(Field {
            id,
            page,
            kind,
            required,
            label: reader.text(MAX_LABEL_CHARS)?,
            value: reader.text(MAX_VALUE_CHARS)?,
            options: {
                let count = reader.count(MAX_OPTIONS)?;
                (0..count)
                    .map(|_| reader.text(MAX_LABEL_CHARS))
                    .collect::<Option<_>>()?
            },
        });
    }
    reader.0.is_empty().then_some(fields)
}

/// Windows-1252's characters at 0x80 to 0x9F; NUL where it has none.
const CP1252: [char; 32] = [
    '\u{20AC}', '\0', '\u{201A}', '\u{0192}', '\u{201E}', '\u{2026}', '\u{2020}', '\u{2021}',
    '\u{02C6}', '\u{2030}', '\u{0160}', '\u{2039}', '\u{0152}', '\0', '\u{017D}', '\0', '\0',
    '\u{2018}', '\u{2019}', '\u{201C}', '\u{201D}', '\u{2022}', '\u{2013}', '\u{2014}', '\u{02DC}',
    '\u{2122}', '\u{0161}', '\u{203A}', '\u{0153}', '\0', '\u{017E}', '\u{0178}',
];

/// `character`'s code in WinAnsiEncoding, if it has one.
fn code(character: char) -> Option<u8> {
    match u32::from(character) {
        value @ (0x20..=0x7E | 0xA0..=0xFF) => u8::try_from(value).ok(),
        0 => None,
        _ => CP1252
            .iter()
            .position(|&known| known == character)
            .and_then(|at| u8::try_from(at + 0x80).ok()),
    }
}

/// Whether all of `text` can be drawn in a field: the Latin letters, digits
/// and signs of Windows-1252, and line breaks.
#[must_use]
pub fn drawable(text: &str) -> bool {
    text.chars()
        .all(|character| character == '\n' || code(character).is_some())
}

/// Helvetica's widths for 0x20 to 0x7E, in thousandths of the size.
const WIDTHS: [u16; 95] = [
    278, 278, 355, 556, 556, 889, 667, 191, 333, 333, 389, 584, 278, 333, 278, 278, 556, 556, 556,
    556, 556, 556, 556, 556, 556, 556, 278, 278, 584, 584, 584, 556, 1015, 667, 667, 722, 722, 667,
    611, 778, 722, 278, 500, 667, 556, 833, 722, 778, 667, 778, 722, 667, 611, 722, 667, 944, 667,
    667, 611, 278, 278, 278, 469, 556, 333, 556, 556, 500, 556, 556, 278, 556, 556, 222, 222, 500,
    222, 833, 556, 556, 556, 556, 333, 500, 278, 556, 500, 722, 500, 500, 500, 334, 260, 334, 584,
];

/// The width of a character, by its code. For those past ASCII, a width that
/// is right or a little too large, so that nothing is cut off.
fn width(code: u8) -> f64 {
    let known = usize::from(code)
        .checked_sub(0x20)
        .and_then(|at| WIDTHS.get(at));
    f64::from(match (known, code) {
        (Some(&width), _) => width,
        (None, 0x82 | 0x91 | 0x92 | 0xA0 | 0xB7) => 278,
        (None, 0x8B | 0x93 | 0x94 | 0x9B | 0xB0 | 0xB4 | 0xCC..=0xCF | 0xEC..=0xEF) => 400,
        (None, 0xC0..=0xC5 | 0xC7..=0xD6 | 0xD8..=0xDE) => 778,
        (None, 0xDF..=0xE5 | 0xE7..=0xFF) => 611,
        (None, _) => 1000,
    }) / 1000.0
}

fn measure(text: &[u8]) -> f64 {
    text.iter().map(|&code| width(code)).sum()
}

/// How a value is drawn in its box.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct Style {
    /// The box's width and height, in points.
    pub(crate) size: (f64, f64),
    /// The font size the form asks for; 0 to fit the box.
    pub(crate) font_size: f64,
    /// Red, green and blue of the text.
    pub(crate) color: [f64; 3],
    /// 0 left, 1 centred, 2 right.
    pub(crate) align: u8,
    /// Whether it wraps.
    pub(crate) multiline: bool,
    /// Into how many equal cells the box is split; 0 for none.
    pub(crate) cells: u32,
    /// The background, if any.
    pub(crate) fill: Option<[f64; 3]>,
    /// The border's colour and width, if any.
    pub(crate) border: Option<([f64; 3], f64)>,
}

const PADDING: f64 = 2.0;
const LINE: f64 = 1.15;

/// `text`'s lines, wrapped at spaces to `width` ems, long words cut.
fn wrap(text: &[Vec<u8>], width: f64) -> Vec<Vec<u8>> {
    let mut lines = Vec::new();
    for paragraph in text {
        let mut line: Vec<u8> = Vec::new();
        for word in paragraph.split(|&code| code == b' ') {
            let mut word = word.to_vec();
            if !line.is_empty() {
                if measure(&line) + measure(b" ") + measure(&word) > width {
                    lines.push(std::mem::take(&mut line));
                } else {
                    line.push(b' ');
                }
            }
            while measure(&word) > width && word.len() > 1 {
                let mut fits = 1;
                while measure(word.get(..=fits).unwrap_or_default()) <= width {
                    fits += 1;
                    if fits >= word.len() {
                        break;
                    }
                }
                let rest = word.split_off(fits.min(word.len()));
                lines.push(std::mem::replace(&mut word, rest));
            }
            line.extend_from_slice(&word);
        }
        lines.push(line);
    }
    lines
}

/// The content stream that draws `value`. The font is `/PwHelv`.
pub(crate) fn appearance(value: &str, style: &Style) -> Vec<u8> {
    let (box_width, box_height) = style.size;
    let mut out = String::new();
    if let Some([r, g, b]) = style.fill {
        let _ = writeln!(
            out,
            "{r:.3} {g:.3} {b:.3} rg 0 0 {box_width:.2} {box_height:.2} re f"
        );
    }
    if let Some(([r, g, b], line)) = style.border {
        let _ = writeln!(
            out,
            "{r:.3} {g:.3} {b:.3} RG {line:.2} w {:.2} {:.2} {:.2} {:.2} re S",
            line / 2.0,
            line / 2.0,
            (box_width - line).max(0.0),
            (box_height - line).max(0.0),
        );
    }
    let paragraphs: Vec<Vec<u8>> = value
        .split('\n')
        .map(|line| line.chars().filter_map(code).collect())
        .collect();
    let inside = (box_width - 2.0 * PADDING).max(1.0);
    let height = (box_height - 2.0 * PADDING).max(1.0);

    let (size, lines) = if style.multiline {
        let mut size: f64 = if style.font_size > 0.0 {
            style.font_size
        } else {
            12.0
        };
        let mut lines = wrap(&paragraphs, inside / size);
        // The form's own size is kept, even if the text then runs over.
        while style.font_size <= 0.0 && size > 4.0 && lines_height(lines.len(), size) > height {
            size -= 0.5;
            lines = wrap(&paragraphs, inside / size);
        }
        (size, lines)
    } else {
        let line = paragraphs.join(&b' ');
        let mut size = if style.font_size > 0.0 {
            style.font_size
        } else {
            (height / LINE).clamp(4.0, 12.0)
        };
        if style.font_size <= 0.0 && style.cells == 0 {
            size = size.min(inside / measure(&line).max(0.001)).max(4.0);
        }
        (size, vec![line])
    };

    let [r, g, b] = style.color;
    let _ = writeln!(
        out,
        "/Tx BMC\nq\n1 1 {:.2} {:.2} re W n\nBT\n/PwHelv {size:.2} Tf\n{r:.3} {g:.3} {b:.3} rg",
        (box_width - 2.0).max(0.0),
        (box_height - 2.0).max(0.0),
    );
    // The baseline of the first line: near the top, or in the middle.
    let mut y = if style.multiline {
        box_height - PADDING - size * 0.93
    } else {
        (box_height - size * 0.72) / 2.0
    };
    let mut put = |x: f64, y: f64, text: &[u8]| {
        let _ = write!(out, "1 0 0 1 {x:.2} {y:.2} Tm <");
        for code in text {
            let _ = write!(out, "{code:02X}");
        }
        out.push_str("> Tj\n");
    };
    for line in &lines {
        if style.cells > 0 {
            let cell = box_width / f64::from(style.cells);
            let mut left = 0.0;
            for &code in line {
                put(left + (cell - width(code) * size) / 2.0, y, &[code]);
                left += cell;
            }
        } else if !line.is_empty() {
            let free = (box_width - 2.0 * PADDING - measure(line) * size).max(0.0);
            let x = PADDING
                + match style.align {
                    1 => free / 2.0,
                    2 => free,
                    _ => 0.0,
                };
            put(x, y, line);
        }
        y -= size * LINE;
    }
    out.push_str("ET\nQ\nEMC\n");
    out.into_bytes()
}

#[allow(clippy::cast_precision_loss, reason = "a few thousand lines at most")]
fn lines_height(lines: usize, size: f64) -> f64 {
    lines as f64 * size * LINE
}

/// The font size and colour in a `/DA` string, such as `/Helv 9 Tf 0 g`.
/// What it does not say, or says wrongly, is 0 (fit the box) and black.
pub(crate) fn default_appearance(text: &str) -> (f64, [f64; 3]) {
    let mut size = 0.0;
    let mut color = [0.0; 3];
    let mut numbers: Vec<f64> = Vec::new();
    for word in text.split_whitespace() {
        if let Ok(number) = word.parse::<f64>() {
            numbers.push(if number.is_finite() { number } else { 0.0 });
            continue;
        }
        match (word, &numbers[..]) {
            ("Tf", [.., last]) => size = last.clamp(0.0, 300.0),
            ("g", [.., gray]) => color = [gray.clamp(0.0, 1.0); 3],
            ("rg", [.., r, g, b]) => color = [*r, *g, *b].map(|part| part.clamp(0.0, 1.0)),
            ("k", [.., c, m, y, k]) => {
                color = [c, m, y].map(|part| ((1.0 - part) * (1.0 - k)).clamp(0.0, 1.0));
            }
            _ => {}
        }
        numbers.clear();
    }
    (size, color)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fields() -> Vec<Field> {
        vec![
            Field {
                id: 3,
                page: 0,
                kind: FieldKind::Text {
                    multiline: true,
                    max_chars: 40,
                },
                required: true,
                label: "Név".into(),
                value: "one\ntwo".into(),
                options: vec![],
            },
            Field {
                id: 0,
                page: 1,
                kind: FieldKind::Choice { editable: true },
                required: false,
                label: String::new(),
                value: "b".into(),
                options: vec!["a".into(), "b".into()],
            },
            Field {
                id: 9,
                page: 1,
                kind: FieldKind::Check,
                required: false,
                label: "I agree".into(),
                value: "1".into(),
                options: vec![],
            },
        ]
    }

    #[test]
    fn a_form_is_read_back_whole_or_not_at_all() {
        let bytes = write_form(&fields());
        assert_eq!(split_form(&bytes), Some(fields()));
        assert_eq!(split_form(&write_form(&[])), Some(vec![]));
        for end in 0..bytes.len() {
            assert_eq!(split_form(&bytes[..end]), None, "cut at {end}");
        }
        let mut longer = bytes;
        longer.push(0);
        assert_eq!(split_form(&longer), None);
        assert_eq!(split_form(b"PWA1\xff\xff\xff\xff"), None);
    }

    #[test]
    fn answers_are_checked() {
        let answer = |field, value: &str| Answer {
            field,
            value: value.to_owned(),
        };
        assert_eq!(check(&[answer(1, "Zoë €5\n"), answer(2, "")]), Ok(()));
        for bad in [
            vec![],
            vec![answer(1, "a"), answer(1, "b")],
            vec![answer(1, &"x".repeat(MAX_VALUE_CHARS + 1))],
            vec![answer(1, "Привет")],
            vec![answer(1, "a\0b")],
            vec![answer(1, "a\tb")],
        ] {
            assert!(check(&bad).is_err(), "{bad:?}");
        }
    }

    fn style(multiline: bool) -> Style {
        Style {
            size: (100.0, 40.0),
            font_size: 10.0,
            color: [0.0; 3],
            align: 0,
            multiline,
            cells: 0,
            fill: None,
            border: None,
        }
    }

    fn drawn(value: &str, style: &Style) -> (String, Vec<(f64, f64, usize)>) {
        let text = String::from_utf8(appearance(value, style)).unwrap();
        let shown = text
            .lines()
            .filter(|line| line.ends_with("Tj"))
            .map(|line| {
                let parts: Vec<&str> = line.split(' ').collect();
                let (x, y) = (parts[4].parse().unwrap(), parts[5].parse().unwrap());
                (x, y, (parts[7].len() - 2) / 2)
            })
            .collect();
        (text, shown)
    }

    #[test]
    fn text_is_hex_in_winansi_and_never_an_operator() {
        let (text, _) = drawn("€) Tj ET", &style(false));
        assert!(text.contains("<802920546A204554> Tj"), "{text}");
    }

    #[test]
    fn long_text_wraps_inside_the_box_and_long_words_are_cut() {
        let (_, lines) = drawn(&"word ".repeat(8), &style(true));
        assert!(lines.len() > 1, "{lines:?}");
        assert!(lines.windows(2).all(|pair| pair[1].1 < pair[0].1));
        let (_, lines) = drawn(&"W".repeat(30), &style(true));
        assert_eq!(lines.iter().map(|line| line.2).sum::<usize>(), 30);
        assert!(lines.iter().all(|line| line.2 <= 10), "{lines:?}");
        // One narrow box, one wide letter: no endless loop.
        let narrow = Style {
            size: (5.0, 40.0),
            ..style(true)
        };
        assert_eq!(drawn("WWW", &narrow).1.len(), 3);
    }

    #[test]
    fn text_is_aligned_and_shrunk_to_fit() {
        let right = Style {
            align: 2,
            ..style(false)
        };
        assert!((drawn("0", &right).1[0].0 - (98.0 - 5.56)).abs() < 0.01);
        let auto = Style {
            font_size: 0.0,
            ..style(false)
        };
        let (text, _) = drawn(&"0".repeat(30), &auto);
        assert!(text.contains("/PwHelv 5.76 Tf"), "{text}");
    }

    #[test]
    fn cells_hold_one_letter_each() {
        let cells = Style {
            cells: 5,
            ..style(false)
        };
        let (_, shown) = drawn("007", &cells);
        assert_eq!(shown.len(), 3);
        assert!((shown[1].0 - shown[0].0 - 20.0).abs() < 0.011);
    }

    #[test]
    fn default_appearances_are_read_leniently() {
        assert_eq!(default_appearance("/Helv 9 Tf 0 g"), (9.0, [0.0; 3]));
        assert_eq!(
            default_appearance("0 0 1 rg /F 0 Tf"),
            (0.0, [0.0, 0.0, 1.0])
        );
        assert_eq!(default_appearance("0 0 0 1 k").1, [0.0; 3]);
        for odd in ["", "Tf", "g rg k", "NaN Tf", "1e999 Tf", "-5 Tf"] {
            let (size, color) = default_appearance(odd);
            assert!((0.0..=300.0).contains(&size), "{odd}: {size}");
            assert_eq!(color, [0.0; 3], "{odd}");
        }
    }
}

//! The document's properties (`/Info`), as text fit to show the user:
//! decoded from PDF text strings, stripped of control and
//! direction-changing characters, and cut short. Nothing here trusts the
//! document: a value is only ever text to display.

use crate::syntax::{Dict, Object};

/// Most properties reported; further ones are dropped.
pub const MAX_PROPERTIES: usize = 32;

/// Longest value reported, in characters; longer ones end with `…`.
pub const MAX_PROPERTY_CHARS: usize = 200;

/// Longest property name reported, in characters.
const MAX_NAME_CHARS: usize = 40;

/// The standard properties (ISO 32000-2, 14.3.3), in the order shown.
const STANDARD: [&[u8]; 9] = [
    b"Title",
    b"Author",
    b"Subject",
    b"Keywords",
    b"Creator",
    b"Producer",
    b"CreationDate",
    b"ModDate",
    b"Trapped",
];

/// One document property.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Property {
    /// Its name as the document gives it, such as `Author`.
    pub name: String,
    /// Its value as text: `None` if it is not text, is too long to keep, or
    /// the document is encrypted.
    pub value: Option<String>,
}

/// The properties in `info`, standard ones first, then others by name.
/// Properties whose value is empty text are left out: they say nothing.
pub(crate) fn properties(info: &Dict, encrypted: bool) -> Vec<Property> {
    // The last entry for a key wins, as in `Dict::get`.
    let mut keys: Vec<&[u8]> = Vec::new();
    for (key, _) in info.0.iter().rev() {
        if !keys.contains(&key.as_slice()) {
            keys.push(key);
        }
    }
    keys.sort_by(|a, b| {
        let rank = |key: &[u8]| STANDARD.iter().position(|name| *name == key);
        match (rank(a), rank(b)) {
            (Some(a), Some(b)) => a.cmp(&b),
            (Some(_), None) => std::cmp::Ordering::Less,
            (None, Some(_)) => std::cmp::Ordering::Greater,
            (None, None) => a.cmp(b),
        }
    });
    keys.into_iter()
        .filter_map(|key| {
            let value = match info.get(key)? {
                Object::Str(Some(bytes)) if !encrypted => {
                    let value = text(bytes, MAX_PROPERTY_CHARS);
                    if value.is_empty() {
                        return None;
                    }
                    Some(if matches!(key, b"CreationDate" | b"ModDate") {
                        date(&value).unwrap_or(value)
                    } else {
                        value
                    })
                }
                Object::Name(name) => Some(clean(&latin1(name), MAX_PROPERTY_CHARS)),
                _ => None,
            };
            let name = clean(&latin1(key), MAX_NAME_CHARS);
            (!name.is_empty()).then_some(Property { name, value })
        })
        .take(MAX_PROPERTIES)
        .collect()
}

/// A PDF text string as at most `max_chars` characters of plain text.
pub(crate) fn text(bytes: &[u8], max_chars: usize) -> String {
    let decoded: String = if let Some(utf16) = bytes.strip_prefix(&[0xFE, 0xFF]) {
        let units = utf16.chunks(2).map(|pair| {
            u16::from_be_bytes([
                pair.first().copied().unwrap_or(0),
                pair.get(1).copied().unwrap_or(0),
            ])
        });
        char::decode_utf16(units)
            .map(|unit| unit.unwrap_or(char::REPLACEMENT_CHARACTER))
            .collect()
    } else if let Some(utf8) = bytes.strip_prefix(&[0xEF, 0xBB, 0xBF]) {
        String::from_utf8_lossy(utf8).into_owned()
    } else {
        bytes.iter().map(|&byte| pdf_doc_encoding(byte)).collect()
    };
    clean(&decoded, max_chars)
}

fn latin1(bytes: &[u8]) -> String {
    bytes.iter().map(|&byte| char::from(byte)).collect()
}

/// PDFDocEncoding (ISO 32000-2, Annex D.2) for one byte.
fn pdf_doc_encoding(byte: u8) -> char {
    const ACCENTS: [char; 8] = ['˘', 'ˇ', 'ˆ', '˙', '˝', '˛', '˚', '˜'];
    const HIGH: [char; 33] = [
        '•', '†', '‡', '…', '—', '–', 'ƒ', '⁄', '‹', '›', '−', '‰', '„', '“', '”', '‘', '’', '‚',
        '™', 'ﬁ', 'ﬂ', 'Ł', 'Œ', 'Š', 'Ÿ', 'Ž', 'ı', 'ł', 'œ', 'š', 'ž', '\u{FFFD}', '€',
    ];
    let table = match byte {
        0x18..=0x1F => ACCENTS.get(usize::from(byte - 0x18)),
        0x80..=0xA0 => HIGH.get(usize::from(byte - 0x80)),
        _ => None,
    };
    table.copied().unwrap_or(char::from(byte))
}

/// Whether `c` changes the direction or joining of text, or is invisible:
/// shown, such characters could make a value read as something else.
fn is_format(c: char) -> bool {
    matches!(
        c,
        '\u{061C}'
            | '\u{200B}'..='\u{200F}'
            | '\u{202A}'..='\u{202E}'
            | '\u{2060}'..='\u{2069}'
            | '\u{FEFF}'
            | '\u{FFF9}'..='\u{FFFB}'
    )
}

/// `text` on one line, without control or format characters, runs of
/// spaces collapsed, and cut to `max_chars` with `…`.
fn clean(text: &str, max_chars: usize) -> String {
    let mut out = String::new();
    let mut chars = 0usize;
    let mut space = false;
    for c in text.chars() {
        if c.is_whitespace() {
            space = !out.is_empty();
            continue;
        }
        if c.is_control() || is_format(c) {
            continue;
        }
        let needed = if space { 2 } else { 1 };
        if chars + needed > max_chars {
            out.push('…');
            return out;
        }
        if space {
            out.push(' ');
            chars += 1;
            space = false;
        }
        out.push(c);
        chars += 1;
    }
    out
}

/// A PDF date (`D:YYYYMMDDHHmmSSOHH'mm`) as `YYYY-MM-DD HH:MM`, with its
/// offset from UTC if it has one; `None` if it is not a date.
fn date(text: &str) -> Option<String> {
    let text = text.strip_prefix("D:").unwrap_or(text);
    let digits: String = text.chars().take_while(char::is_ascii_digit).collect();
    if digits.len() < 4 || digits.len() > 14 || !digits.len().is_multiple_of(2) {
        return None;
    }
    let field = |at: usize, default: &str| -> String {
        digits.get(at..at + 2).unwrap_or(default).to_owned()
    };
    let year = digits.get(..4)?;
    let (month, day, hour, minute) = (
        field(4, "01"),
        field(6, "01"),
        field(8, "00"),
        field(10, "00"),
    );
    let in_range = |value: &str, low: u32, high: u32| {
        value
            .parse::<u32>()
            .is_ok_and(|value| (low..=high).contains(&value))
    };
    if !(in_range(&month, 1, 12)
        && in_range(&day, 1, 31)
        && in_range(&hour, 0, 23)
        && in_range(&minute, 0, 59))
    {
        return None;
    }
    let mut out = format!("{year}-{month}-{day}");
    if digits.len() >= 10 {
        out.push_str(&format!(" {hour}:{minute}"));
        let rest = &text[digits.len()..];
        match rest.chars().next() {
            Some('Z') => out.push_str(" UTC"),
            Some(sign @ ('+' | '-')) => {
                let offset: String = rest[1..]
                    .chars()
                    .filter(char::is_ascii_digit)
                    .take(4)
                    .collect();
                if offset.len() >= 2 && in_range(&offset[..2], 0, 23) {
                    let minutes = offset.get(2..4).unwrap_or("00");
                    out.push_str(&format!(" {sign}{}:{minutes}", &offset[..2]));
                }
            }
            _ => {}
        }
    }
    Some(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn dict(entries: &[(&str, Object)]) -> Dict {
        Dict(
            entries
                .iter()
                .map(|(key, value)| (key.as_bytes().to_vec(), value.clone()))
                .collect(),
        )
    }

    fn string(text: &[u8]) -> Object {
        Object::Str(Some(text.to_vec()))
    }

    #[test]
    fn standard_properties_come_first_and_empty_ones_are_left_out() {
        let info = dict(&[
            ("Zeta", string(b"custom")),
            ("Producer", string(b"Some PDF Library 1.0")),
            ("Author", string(b"Example Author")),
            ("Subject", string(b"")),
            ("Trapped", Object::Name(b"False".to_vec())),
            ("Alpha", Object::Int(7)),
        ]);
        let names: Vec<(String, Option<String>)> = properties(&info, false)
            .into_iter()
            .map(|property| (property.name, property.value))
            .collect();
        assert_eq!(
            names,
            [
                ("Author".into(), Some("Example Author".into())),
                ("Producer".into(), Some("Some PDF Library 1.0".into())),
                ("Trapped".into(), Some("False".into())),
                ("Alpha".into(), None),
                ("Zeta".into(), Some("custom".into())),
            ]
        );
    }

    #[test]
    fn encrypted_values_are_not_read() {
        let info = dict(&[("Author", string(b"\x93\x11garbled"))]);
        assert_eq!(
            properties(&info, true),
            [Property {
                name: "Author".into(),
                value: None
            }]
        );
    }

    #[test]
    fn text_strings_decode_in_every_encoding() {
        assert_eq!(text(b"\xFE\xFF\x00J\x00\xF6\x00r\x00g", 200), "Jörg");
        assert_eq!(text("\u{FEFF}Zoë".as_bytes(), 200), "Zoë");
        assert_eq!(text(b"Caf\xE9 \x84 \x93", 200), "Café — ﬁ");
    }

    #[test]
    fn nothing_can_disguise_a_value() {
        // A right-to-left override would show "fdp.exe" as "exe.pdf".
        assert_eq!(
            text("\u{FEFF}evil\u{202E}fdp.exe".as_bytes(), 200),
            "evilfdp.exe"
        );
        assert_eq!(
            text(b"two\r\nlines\x00\x07  and\ttabs", 200),
            "two lines and tabs"
        );
        assert_eq!(text(b"abcdefghij", 5), "abcde…");
        assert_eq!(text(b"   ", 5), "");
    }

    #[test]
    fn dates_are_shown_plainly() {
        assert_eq!(
            date("D:20260102030405+01'00'").as_deref(),
            Some("2026-01-02 03:04 +01:00")
        );
        assert_eq!(
            date("D:20260102030405Z").as_deref(),
            Some("2026-01-02 03:04 UTC")
        );
        assert_eq!(date("D:2026").as_deref(), Some("2026-01-01"));
        assert_eq!(date("D:20261399").as_deref(), None);
        assert_eq!(date("yesterday"), None);
    }
}

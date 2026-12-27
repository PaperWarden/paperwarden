//! Finding text people usually want to redact (roadmap phase 9).
//!
//! Pure logic over a page's characters: no I/O, no regular expressions, and
//! work bounded by a small constant for each character, so a hostile page
//! cannot make it slow. It runs in the isolated service, on the text the PDF
//! engine extracted.
//!
//! What it finds is a suggestion the user reviews, never a guarantee. It
//! prefers kinds that can be checked (a card number's Luhn digit, an IBAN's
//! check digits) and shapes that are rarely anything else. Names and
//! addresses have no such shape and are not guessed; [`find_text`] finds the
//! words the user types instead.

use std::ops::Range;

/// Longest text [`find_text`] looks for, in characters.
pub const MAX_QUERY_CHARS: usize = 100;

/// What a piece of text looks like.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Ord, PartialOrd, Hash)]
pub enum SensitiveKind {
    /// An email address.
    Email,
    /// A phone number.
    Phone,
    /// A payment card number with a valid check digit.
    Card,
    /// An international bank account number with valid check digits.
    BankAccount,
    /// A US social security number.
    SocialSecurity,
    /// An IPv4 address.
    IpAddress,
    /// The text the user asked for ([`find_text`]).
    Words,
}

/// Something found: what it looks like, and which characters it is.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Found {
    /// What it looks like.
    pub kind: SensitiveKind,
    /// Its characters' indices in the text searched.
    pub range: Range<usize>,
}

/// Finds text that looks sensitive, in order, none overlapping another.
pub fn find_sensitive(text: &[char]) -> Vec<Found> {
    let mut found: Vec<Found> = Vec::new();
    // Where the last address ended: the next one cannot reach back past it.
    let mut floor = 0;
    let mut at = 0;
    while at < text.len() {
        let hit = email(text, at, floor)
            .map(|range| (SensitiveKind::Email, range))
            .or_else(|| {
                starts_word(text, at)
                    .then(|| {
                        iban(text, at)
                            .map(|end| (SensitiveKind::BankAccount, at..end))
                            .or_else(|| number(text, at).map(|(kind, end)| (kind, at..end)))
                    })
                    .flatten()
            });
        match hit {
            Some((kind, range)) => {
                at = range.end.max(at + 1);
                if kind == SensitiveKind::Email {
                    floor = range.end;
                }
                // An address is recognised at its `@`, after its first part
                // may have been taken for something else.
                while found
                    .last()
                    .is_some_and(|last| last.range.end > range.start)
                {
                    found.pop();
                }
                found.push(Found { kind, range });
            }
            None => at += 1,
        }
    }
    found
}

/// Finds every place `query` appears, ignoring case and how much space is
/// between its words. Nothing for an empty query or one longer than
/// [`MAX_QUERY_CHARS`].
pub fn find_text(text: &[char], query: &str) -> Vec<Found> {
    let words: Vec<char> = query.trim().chars().collect();
    if words.is_empty() || words.len() > MAX_QUERY_CHARS {
        return Vec::new();
    }
    let mut found = Vec::new();
    let mut at = 0;
    while at < text.len() {
        match match_at(text, at, &words) {
            Some(end) => {
                found.push(Found {
                    kind: SensitiveKind::Words,
                    range: at..end,
                });
                at = end.max(at + 1);
            }
            None => at += 1,
        }
    }
    found
}

/// Spaces allowed where the query has one: a line end and an indent.
const MAX_GAP: usize = 8;

fn match_at(text: &[char], start: usize, words: &[char]) -> Option<usize> {
    let mut at = start;
    let mut wanted = words.iter().copied().peekable();
    while let Some(want) = wanted.next() {
        if want.is_whitespace() {
            while wanted.peek().is_some_and(|c| c.is_whitespace()) {
                wanted.next();
            }
            let gap = text
                .iter()
                .skip(at)
                .take(MAX_GAP)
                .take_while(|c| c.is_whitespace())
                .count();
            if gap == 0 {
                return None;
            }
            at += gap;
        } else {
            let have = *text.get(at)?;
            if !same_letter(have, want) {
                return None;
            }
            at += 1;
        }
    }
    Some(at)
}

fn same_letter(a: char, b: char) -> bool {
    a == b || a.to_lowercase().eq(b.to_lowercase()) || (is_dash(a) && is_dash(b))
}

fn is_dash(c: char) -> bool {
    // PDFium reports a hyphen at a line end as U+0002.
    matches!(
        c,
        '-' | '\u{2}' | '\u{ad}' | '\u{2010}'..='\u{2014}' | '\u{2212}'
    )
}

fn is_blank(c: char) -> bool {
    matches!(c, ' ' | '\u{a0}' | '\u{2007}' | '\u{2009}' | '\u{202f}')
}

fn char_at(text: &[char], at: usize) -> Option<char> {
    text.get(at).copied()
}

fn before(text: &[char], at: usize) -> Option<char> {
    char_at(text, at.checked_sub(1)?)
}

/// Whether a word or number can start at `at`: nothing that belongs to it
/// comes right before.
fn starts_word(text: &[char], at: usize) -> bool {
    before(text, at).is_none_or(|c| !c.is_alphanumeric() && !matches!(c, '_' | '+' | '@'))
}

/// Whether a number that ends before `at` is whole.
fn ends_word(text: &[char], at: usize) -> bool {
    char_at(text, at).is_none_or(|c| !c.is_alphanumeric() && c != '_')
}

const MAX_LOCAL: usize = 64;
const MAX_DOMAIN: usize = 253;

/// The address around the `@` at `at`, not reaching back before `floor`.
fn email(text: &[char], at: usize, floor: usize) -> Option<Range<usize>> {
    if char_at(text, at)? != '@' {
        return None;
    }
    let local = |c: char| c.is_alphanumeric() || matches!(c, '.' | '_' | '%' | '+' | '-' | '\'');
    let mut start = at;
    while start > floor && at - start < MAX_LOCAL && before(text, start).is_some_and(local) {
        start -= 1;
    }
    while start < at && char_at(text, start).is_some_and(|c| !c.is_alphanumeric()) {
        start += 1;
    }
    if start == at || before(text, at) == Some('.') {
        return None;
    }
    let mut end = at + 1;
    while end - at <= MAX_DOMAIN
        && char_at(text, end).is_some_and(|c| c.is_alphanumeric() || matches!(c, '.' | '-'))
    {
        end += 1;
    }
    while end > at + 1 && before(text, end).is_some_and(|c| !c.is_alphanumeric()) {
        end -= 1;
    }
    let domain = text.get(at + 1..end)?;
    let dot = domain.iter().rposition(|&c| c == '.')?;
    let (host, top) = (domain.get(..dot)?, domain.get(dot + 1..)?);
    let real = host.first().is_some_and(|c| c.is_alphanumeric())
        && host.last().is_some_and(|c| c.is_alphanumeric())
        && !host.windows(2).any(|pair| pair == ['.', '.'])
        && top.len() >= 2
        && top.iter().all(|c| c.is_alphabetic());
    real.then_some(start..end)
}

/// The length of an IBAN from each country that issues them, from the SWIFT
/// registry.
const IBAN_LENGTHS: &[(&str, usize)] = &[
    ("AD", 24),
    ("AE", 23),
    ("AL", 28),
    ("AT", 20),
    ("AZ", 28),
    ("BA", 20),
    ("BE", 16),
    ("BG", 22),
    ("BH", 22),
    ("BR", 29),
    ("BY", 28),
    ("CH", 21),
    ("CR", 22),
    ("CY", 28),
    ("CZ", 24),
    ("DE", 22),
    ("DK", 18),
    ("DO", 28),
    ("EE", 20),
    ("EG", 29),
    ("ES", 24),
    ("FI", 18),
    ("FO", 18),
    ("FR", 27),
    ("GB", 22),
    ("GE", 22),
    ("GI", 23),
    ("GL", 18),
    ("GR", 27),
    ("GT", 28),
    ("HR", 21),
    ("HU", 28),
    ("IE", 22),
    ("IL", 23),
    ("IQ", 23),
    ("IS", 26),
    ("IT", 27),
    ("JO", 30),
    ("KW", 30),
    ("KZ", 20),
    ("LB", 28),
    ("LC", 32),
    ("LI", 21),
    ("LT", 20),
    ("LU", 20),
    ("LV", 21),
    ("LY", 25),
    ("MC", 27),
    ("MD", 24),
    ("ME", 22),
    ("MK", 19),
    ("MR", 27),
    ("MT", 31),
    ("MU", 30),
    ("NL", 18),
    ("NO", 15),
    ("PK", 24),
    ("PL", 28),
    ("PS", 29),
    ("PT", 25),
    ("QA", 29),
    ("RO", 24),
    ("RS", 22),
    ("SA", 24),
    ("SC", 31),
    ("SE", 24),
    ("SI", 19),
    ("SK", 24),
    ("SM", 27),
    ("ST", 25),
    ("SV", 28),
    ("TL", 23),
    ("TN", 24),
    ("TR", 26),
    ("UA", 29),
    ("VA", 22),
    ("VG", 24),
    ("XK", 20),
];

/// The end of the IBAN that starts at `start`, written together or in
/// groups with a space between.
fn iban(text: &[char], start: usize) -> Option<usize> {
    let country: String = text.get(start..start + 2)?.iter().collect();
    let &(_, length) = IBAN_LENGTHS.iter().find(|(code, _)| *code == country)?;
    let mut remainder = 0_u32;
    let mut head = Vec::with_capacity(4);
    let mut taken = 0;
    let mut at = start;
    while taken < length {
        let mut c = char_at(text, at)?;
        if is_blank(c) && taken >= 4 {
            at += 1;
            c = char_at(text, at)?;
        }
        if !(c.is_ascii_digit() || c.is_ascii_uppercase()) {
            return None;
        }
        let value = c.to_digit(36)?;
        if taken < 4 {
            if taken >= 2 && value > 9 {
                return None;
            }
            head.push(value);
        } else {
            remainder = push_mod_97(remainder, value);
        }
        taken += 1;
        at += 1;
    }
    // ISO 7064: the country and check digits count as if written last.
    let check = head.into_iter().fold(remainder, push_mod_97);
    (check == 1 && ends_word(text, at)).then_some(at)
}

fn push_mod_97(remainder: u32, value: u32) -> u32 {
    (remainder * if value > 9 { 100 } else { 10 } + value) % 97
}

/// The number that starts at `at`, if it looks like one of the kinds.
fn number(text: &[char], at: usize) -> Option<(SensitiveKind, usize)> {
    let first = char_at(text, at)?;
    if !(first.is_ascii_digit() || matches!(first, '+' | '(')) {
        return None;
    }
    // Part of a longer number, such as 1.23 or 12-34.
    if first.is_ascii_digit()
        && before(text, at).is_some_and(|c| is_dash(c) || matches!(c, '.' | ',' | '/'))
        && at
            .checked_sub(2)
            .and_then(|i| char_at(text, i))
            .is_some_and(|c| c.is_ascii_digit())
    {
        return None;
    }
    card(text, at)
        .map(|end| (SensitiveKind::Card, end))
        .or_else(|| social_security(text, at).map(|end| (SensitiveKind::SocialSecurity, end)))
        .or_else(|| ip_address(text, at).map(|end| (SensitiveKind::IpAddress, end)))
        .or_else(|| phone(text, at).map(|end| (SensitiveKind::Phone, end)))
}

/// 13 to 19 digits, together or grouped with one kind of separator, that
/// start like a card and pass the Luhn check. The longest that does wins.
fn card(text: &[char], start: usize) -> Option<usize> {
    let mut digits = Vec::with_capacity(19);
    let mut separator = None;
    let mut best = None;
    let mut at = start;
    while digits.len() < 19 {
        let Some(c) = char_at(text, at) else { break };
        if let Some(digit) = c.to_digit(10) {
            digits.push(digit);
            at += 1;
            if digits.len() >= 13 && ends_word(text, at) && is_card(&digits) {
                best = Some(at);
            }
            continue;
        }
        let kind = if is_blank(c) {
            ' '
        } else if is_dash(c) {
            '-'
        } else {
            break;
        };
        if digits.is_empty() || *separator.get_or_insert(kind) != kind {
            break;
        }
        at += 1;
        if !char_at(text, at).is_some_and(|next| next.is_ascii_digit()) {
            break;
        }
    }
    best
}

fn is_card(digits: &[u32]) -> bool {
    let starts_like_one = matches!(digits.first(), Some(2..=6));
    let sum: u32 = digits
        .iter()
        .rev()
        .enumerate()
        .map(|(place, &digit)| match (place % 2, digit * 2) {
            (0, _) => digit,
            (_, doubled) if doubled > 9 => doubled - 9,
            (_, doubled) => doubled,
        })
        .sum();
    starts_like_one && sum.is_multiple_of(10)
}

/// Exactly `count` digits at `at`, as a number, and where they end.
fn digits(text: &[char], at: usize, count: usize) -> Option<(u32, usize)> {
    let end = at + count;
    let mut value = 0_u32;
    for &c in text.get(at..end)? {
        value = value * 10 + c.to_digit(10)?;
    }
    char_at(text, end)
        .is_none_or(|c| !c.is_ascii_digit())
        .then_some((value, end))
}

/// `123-45-6789`, with the numbers that are never issued left out.
fn social_security(text: &[char], start: usize) -> Option<usize> {
    let (area, at) = digits(text, start, 3)?;
    is_dash(char_at(text, at)?).then_some(())?;
    let (group, at) = digits(text, at + 1, 2)?;
    is_dash(char_at(text, at)?).then_some(())?;
    let (serial, end) = digits(text, at + 1, 4)?;
    let issued = area != 0 && area != 666 && area < 900 && group != 0 && serial != 0;
    (issued && ends_word(text, end) && !continues(text, end)).then_some(end)
}

/// Whether the number goes on after `end`: a dot or dash, then a digit.
fn continues(text: &[char], end: usize) -> bool {
    char_at(text, end).is_some_and(|c| c == '.' || is_dash(c))
        && char_at(text, end + 1).is_some_and(|c| c.is_ascii_digit())
}

fn ip_address(text: &[char], start: usize) -> Option<usize> {
    let mut at = start;
    for part in 0..4 {
        if part > 0 {
            (char_at(text, at)? == '.').then_some(())?;
            at += 1;
        }
        let length = text
            .iter()
            .skip(at)
            .take(4)
            .take_while(|c| c.is_ascii_digit())
            .count();
        if !(1..=3).contains(&length) || (length > 1 && char_at(text, at)? == '0') {
            return None;
        }
        let (value, end) = digits(text, at, length)?;
        (value <= 255).then_some(())?;
        at = end;
    }
    (ends_word(text, at) && !continues(text, at)).then_some(at)
}

/// An international number (`+` and 8 to 15 digits), or a national one: 10
/// or 11 digits that start with 0 or are grouped 3-3-4. The longest that is
/// one wins, so what follows the number does not hide it.
fn phone(text: &[char], start: usize) -> Option<usize> {
    let international = char_at(text, start)? == '+';
    let mut at = start + usize::from(international);
    let mut groups: Vec<usize> = Vec::new();
    let mut first_digit = None;
    let mut count = 0;
    let mut open = false;
    let mut slashes = false;
    let mut best = None;
    // At most two separators in a row, as in "(555) 123".
    let mut separators = 0;
    while let Some(c) = char_at(text, at) {
        if c.is_ascii_digit() {
            first_digit.get_or_insert(c);
            count += 1;
            if count > 15 {
                break;
            }
            match groups.last_mut() {
                Some(run) if separators == 0 => *run += 1,
                _ => groups.push(1),
            }
            separators = 0;
        } else {
            let allowed = match c {
                '(' if !open && separators <= 1 => {
                    open = true;
                    true
                }
                ')' if open && separators == 0 && count > 0 => {
                    open = false;
                    true
                }
                _ => count > 0 && (is_blank(c) || is_dash(c) || matches!(c, '.' | '/')),
            };
            slashes |= c == '/';
            separators += 1;
            if !allowed || separators > 2 {
                break;
            }
        }
        at += 1;
        let grouped = matches!(groups.as_slice(), [3, 3, 4] | [1, 3, 3, 4]);
        let whole = if international {
            (8..=15).contains(&count)
        } else {
            (10..=11).contains(&count) && (first_digit == Some('0') || grouped)
        };
        // Not in the middle of a longer number, or of two dates.
        let goes_on = continues(text, at)
            || (slashes
                && char_at(text, at) == Some('/')
                && char_at(text, at + 1).is_some_and(|next| next.is_ascii_digit()));
        let ends = c.is_ascii_digit() || c == ')';
        if whole && ends && !open && ends_word(text, at) && !goes_on {
            best = Some(at);
        }
    }
    best
}

#[cfg(test)]
mod tests {
    use super::*;

    fn found(text: &str) -> Vec<(SensitiveKind, String)> {
        let chars: Vec<char> = text.chars().collect();
        find_sensitive(&chars)
            .into_iter()
            .map(|hit| (hit.kind, chars[hit.range].iter().collect()))
            .collect()
    }

    fn one(text: &str, kind: SensitiveKind, expected: &str) {
        assert_eq!(found(text), [(kind, expected.to_owned())], "in {text:?}");
    }

    fn nothing(text: &str) {
        assert_eq!(found(text), [], "in {text:?}");
    }

    #[test]
    fn email_addresses_are_found_whole() {
        use SensitiveKind::Email;
        one(
            "Write to jo.smith+tax@mail.example.org.",
            Email,
            "jo.smith+tax@mail.example.org",
        );
        one("(j@example.com)", Email, "j@example.com");
        one("jos\u{e9}@example.es", Email, "jos\u{e9}@example.es");
        one(
            "0300-1234567@example.com",
            Email,
            "0300-1234567@example.com",
        );
        for text in [
            "a @ b.com",
            "@example.com",
            "me@example",
            "me@.com",
            "me@a..com",
            "x@1.23",
        ] {
            nothing(text);
        }
    }

    #[test]
    fn card_numbers_need_a_valid_check_digit() {
        use SensitiveKind::Card;
        one(
            "Card 4111 1111 1111 1111 exp 12/29",
            Card,
            "4111 1111 1111 1111",
        );
        one("5555-5555-5555-4444", Card, "5555-5555-5555-4444");
        one("378282246310005", Card, "378282246310005");
        // What follows the number is not taken with it.
        one("4111 1111 1111 1111 12", Card, "4111 1111 1111 1111");
        nothing("4111 1111 1111 1112");
        nothing("0000 0000 0000 0000");
        nothing("X4111111111111111");
    }

    #[test]
    fn bank_accounts_need_valid_check_digits_and_length() {
        use SensitiveKind::BankAccount;
        one(
            "IBAN GB82 WEST 1234 5698 7654 32, London",
            BankAccount,
            "GB82 WEST 1234 5698 7654 32",
        );
        one(
            "DE89370400440532013000",
            BankAccount,
            "DE89370400440532013000",
        );
        one(
            "PK36SCBL0000001123456702",
            BankAccount,
            "PK36SCBL0000001123456702",
        );
        for text in [
            "GB83 WEST 1234 5698 7654 32",
            "GB82 WEST 1234",
            "ZZ89370400440532013000",
        ] {
            assert!(
                found(text).iter().all(|(kind, _)| *kind != BankAccount),
                "{text}"
            );
        }
    }

    #[test]
    fn social_security_numbers_that_exist_are_found() {
        use SensitiveKind::SocialSecurity;
        one("SSN: 123-45-6789.", SocialSecurity, "123-45-6789");
        one(
            "123\u{2011}45\u{2011}6789",
            SocialSecurity,
            "123\u{2011}45\u{2011}6789",
        );
        for text in [
            "000-12-3456",
            "666-12-3456",
            "912-12-3456",
            "123-00-4567",
            "123-45-0000",
        ] {
            nothing(text);
        }
        nothing("123-45-67890");
        nothing("9-123-45-6789");
    }

    #[test]
    fn ip_addresses_are_found_and_versions_are_not() {
        use SensitiveKind::IpAddress;
        one("from 192.168.10.254:8080", IpAddress, "192.168.10.254");
        for text in ["1.2.3", "1.2.3.4.5", "256.1.1.1", "01.02.03.04"] {
            nothing(text);
        }
    }

    #[test]
    fn phone_numbers_are_found_in_the_usual_shapes() {
        for number in [
            "+44 20 7946 0958",
            "+92 300 1234567",
            "+1 (555) 123-4567",
            "(555) 123-4567",
            "555-123-4567",
            "555.123.4567",
            "1-555-123-4567",
            "020 7946 0958",
            "03001234567",
        ] {
            one(
                &format!("Call {number}, please"),
                SensitiveKind::Phone,
                number,
            );
        }
    }

    #[test]
    fn a_phone_number_is_found_whatever_follows_it() {
        for (text, number) in [
            ("555-123-4567 (home)", "555-123-4567"),
            ("Call (555) 123-4567 (office).", "(555) 123-4567"),
            ("020 7946 0018 (work)", "020 7946 0018"),
            ("+44 20 7946 0018 (work)", "+44 20 7946 0018"),
            ("+1 202 555 0143 (mobile)", "+1 202 555 0143"),
            ("555-123-4567 2024", "555-123-4567"),
            ("555-123-4567 (2)", "555-123-4567"),
            ("+44 20 7946 0018 / 2024 2025", "+44 20 7946 0018"),
            ("020 7946 0018 (2)", "020 7946 0018"),
            ("555-123-4567/8", "555-123-4567"),
        ] {
            one(text, SensitiveKind::Phone, number);
        }
        // Two in a row are two finds.
        let two = |a: &str, b: &str| {
            [a, b]
                .map(|n| (SensitiveKind::Phone, n.to_owned()))
                .to_vec()
        };
        assert_eq!(
            found("555-123-4567 555-987-6543"),
            two("555-123-4567", "555-987-6543")
        );
        assert_eq!(
            found("(555) 123-4567 (555) 987-6543"),
            two("(555) 123-4567", "(555) 987-6543")
        );
    }

    #[test]
    fn ordinary_numbers_are_left_alone() {
        for text in [
            "31/12/2026",
            "2026-12-31",
            "12.50",
            "1,234,567.89",
            "Invoice 1234567890",
            "Page 12 of 345",
            "+5",
            "(1)",
            "10 000 000 000",
            "ISO 9001:2015",
            // Two dates, and numbers that go on.
            "01/02/2024 05/06/2024",
            "01-02-2024 05-06-2024",
            "01.02.2024 05.06.2024",
            "555-123-4567-2023",
            "555.123.4567.2024",
        ] {
            nothing(text);
        }
    }

    #[test]
    fn several_finds_come_in_order_without_overlap() {
        let text = "a@b.co, 555-123-4567\r\n4111111111111111 and c@d.org";
        let chars: Vec<char> = text.chars().collect();
        let hits = find_sensitive(&chars);
        assert_eq!(hits.len(), 4);
        assert!(hits
            .windows(2)
            .all(|pair| pair[0].range.end <= pair[1].range.start));
    }

    #[test]
    fn typed_words_match_across_case_and_line_ends() {
        let chars: Vec<char> = "JOHN  Smith met John\r\nSmith; Johnsmith did not."
            .chars()
            .collect();
        let hits = find_text(&chars, " john smith ");
        let texts: Vec<String> = hits
            .iter()
            .map(|hit| chars[hit.range.clone()].iter().collect())
            .collect();
        assert_eq!(texts, ["JOHN  Smith", "John\r\nSmith"]);
        assert!(find_text(&chars, "  ").is_empty());
        assert!(find_text(&chars, &"x".repeat(MAX_QUERY_CHARS + 1)).is_empty());
    }

    #[test]
    fn a_hostile_page_takes_a_bounded_time() {
        // Long runs of everything each finder starts on.
        for unit in ["a@", "4", "4 ", "+1", "(", "GB82 ", "1.", "a.", "-1"] {
            let text: Vec<char> = unit.chars().cycle().take(200_000).collect();
            let started = std::time::Instant::now();
            let _ = find_sensitive(&text);
            let _ = find_text(&text, unit);
            assert!(started.elapsed().as_secs() < 5, "{unit:?}");
        }
    }
}

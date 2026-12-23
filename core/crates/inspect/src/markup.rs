//! Reading XML and HTML just far enough: each tag and its attributes, and
//! whether entities are declared. Nothing is expanded, resolved or built
//! into a tree, so nesting and entities cost nothing.

use std::borrow::Cow;

use super::{Cancelled, FindingKind, Job};

/// Tags read between two looks at the cancel token.
const CHECK_EVERY: usize = 4096;

/// `data` as text: UTF-16 with a byte order mark, or UTF-8.
pub(crate) fn decode(data: &[u8]) -> Cow<'_, str> {
    let wide = |order: fn([u8; 2]) -> u16| {
        let units: Vec<u16> = data
            .as_chunks::<2>()
            .0
            .iter()
            .skip(1)
            .map(|pair| order(*pair))
            .collect();
        Cow::Owned(String::from_utf16_lossy(&units))
    };
    if data.starts_with(&[0xFF, 0xFE]) {
        wide(u16::from_le_bytes)
    } else if data.starts_with(&[0xFE, 0xFF]) {
        wide(u16::from_be_bytes)
    } else {
        String::from_utf8_lossy(data.strip_prefix(b"\xEF\xBB\xBF").unwrap_or(data))
    }
}

/// Something read from markup.
pub(crate) enum Item<'a> {
    /// A tag that opens an element.
    Tag(Tag<'a>),
    /// A document type declaration, up to its first `>`.
    Doctype(&'a str),
}

/// An opening tag.
pub(crate) struct Tag<'a> {
    /// Its name, with any prefix.
    pub(crate) name: &'a str,
    rest: &'a str,
}

impl<'a> Tag<'a> {
    /// Its attributes, as written: entities in values are not expanded.
    pub(crate) fn attributes(&self) -> Attributes<'a> {
        Attributes { rest: self.rest }
    }

    /// The value of the attribute `name`, ignoring case.
    pub(crate) fn attribute(&self, name: &str) -> Option<&'a str> {
        self.attributes()
            .find(|(key, _)| key.eq_ignore_ascii_case(name))
            .map(|(_, value)| value)
    }
}

pub(crate) struct Attributes<'a> {
    rest: &'a str,
}

impl<'a> Iterator for Attributes<'a> {
    type Item = (&'a str, &'a str);

    fn next(&mut self) -> Option<Self::Item> {
        let rest = self
            .rest
            .trim_start_matches(|c: char| c.is_whitespace() || c == '/' || c == '=');
        let end = rest
            .find(|c: char| c.is_whitespace() || c == '=')
            .unwrap_or(rest.len());
        if end == 0 {
            return None;
        }
        let (key, rest) = rest.split_at(end);
        let Some(value) = rest.trim_start().strip_prefix('=') else {
            self.rest = rest;
            return Some((key, ""));
        };
        let value = value.trim_start();
        let (value, rest) = match value.chars().next() {
            Some(quote @ ('"' | '\'')) => {
                let inner = value.get(1..).unwrap_or_default();
                inner.split_once(quote).unwrap_or((inner, ""))
            }
            _ => value.split_at(value.find(char::is_whitespace).unwrap_or(value.len())),
        };
        self.rest = rest;
        Some((key, value))
    }
}

/// Reads `text` tag by tag.
pub(crate) struct Items<'a> {
    rest: &'a str,
}

impl<'a> Items<'a> {
    pub(crate) fn new(text: &'a str) -> Self {
        Self { rest: text }
    }

    /// Moves past the next `end`, or to the end of the text.
    fn skip_past(&mut self, end: &str) {
        self.rest = self.rest.split_once(end).map_or("", |(_, after)| after);
    }
}

impl<'a> Iterator for Items<'a> {
    type Item = Item<'a>;

    fn next(&mut self) -> Option<Item<'a>> {
        loop {
            let start = self.rest.find('<')?;
            self.rest = self.rest.get(start + 1..)?;
            if self.rest.starts_with("!--") {
                self.skip_past("-->");
            } else if self.rest.starts_with("![CDATA[") {
                self.skip_past("]]>");
            } else if self.rest.starts_with('?') {
                self.skip_past("?>");
            } else if self.rest.starts_with('!') {
                let end = self.rest.find('>').unwrap_or(self.rest.len());
                let (declaration, rest) = self.rest.split_at(end);
                self.rest = rest;
                return Some(Item::Doctype(declaration));
            } else if self.rest.starts_with(char::is_alphabetic) {
                let end = tag_end(self.rest);
                let (tag, rest) = self.rest.split_at(end);
                self.rest = rest;
                let name_end = tag
                    .find(|c: char| c.is_whitespace() || c == '/')
                    .unwrap_or(tag.len());
                let (name, attributes) = tag.split_at(name_end);
                return Some(Item::Tag(Tag {
                    name,
                    rest: attributes,
                }));
            }
        }
    }
}

/// Where the tag at the start of `text` ends: its first `>` outside quotes.
fn tag_end(text: &str) -> usize {
    let mut quote = None;
    for (index, character) in text.char_indices() {
        match (quote, character) {
            (None, '>') => return index,
            (None, '"' | '\'') => quote = Some(character),
            (Some(open), _) if open == character => quote = None,
            _ => {}
        }
    }
    text.len()
}

/// Whether a declaration defines entities or loads a definition of them.
pub(crate) fn declares_entities(declaration: &str) -> bool {
    declaration.contains("<!ENTITY")
        || declaration.starts_with("!ENTITY")
        || (declaration.starts_with("!DOCTYPE") && declaration.contains('['))
}

/// Where a remote address points, as shown to the user: scheme and host.
/// `None` if `address` is not remote.
pub(crate) fn remote_host(address: &str) -> Option<String> {
    let address = address.trim();
    let (scheme, rest) = if let Some(rest) = address
        .strip_prefix("//")
        .or_else(|| address.strip_prefix("\\\\"))
    {
        ("", rest)
    } else {
        address.split_once("://")?
    };
    let host = rest.split(['/', '\\', '?', '#']).next().unwrap_or(rest);
    // `file:///path` names a file on the device, not another machine.
    if host.is_empty() {
        return None;
    }
    // What stands before an `@` is not the host, but can look like one.
    let host = host.rsplit('@').next().unwrap_or(host);
    Some(if scheme.is_empty() || scheme.starts_with("http") {
        host.to_owned()
    } else {
        format!("{scheme}://{host}")
    })
}

/// Reports scripts, remote content and links in a web page or drawing.
pub(crate) fn inspect_page(data: &[u8], job: &mut Job<'_>) -> Result<(), Cancelled> {
    let text = decode(data);
    let mut items = Items::new(&text);
    let mut read = 0usize;
    while let Some(item) = items.next() {
        read = read.wrapping_add(1);
        if read.is_multiple_of(CHECK_EVERY) {
            job.check()?;
        }
        let tag = match item {
            Item::Tag(tag) => tag,
            Item::Doctype(declaration) => {
                if declares_entities(declaration) {
                    job.add(FindingKind::EntityDeclarations);
                }
                continue;
            }
        };
        let is_script = tag.name.eq_ignore_ascii_case("script");
        let is_link = ["a", "area"]
            .iter()
            .any(|name| tag.name.eq_ignore_ascii_case(name));
        if is_script {
            job.add(FindingKind::Scripts);
        }
        for (key, value) in tag.attributes() {
            let key = key.to_ascii_lowercase();
            let value_start = value.trim_start().get(..11).unwrap_or_default();
            if (key.len() > 2 && key.starts_with("on"))
                || value_start.eq_ignore_ascii_case("javascript:")
            {
                job.add(FindingKind::Scripts);
            }
            if [
                "src",
                "href",
                "xlink:href",
                "data",
                "poster",
                "action",
                "srcset",
                "background",
            ]
            .contains(&key.as_str())
            {
                if let Some(host) = remote_host(value) {
                    let kind = if is_link {
                        FindingKind::WebLinks
                    } else {
                        FindingKind::RemoteContent
                    };
                    job.detail(kind, &host);
                }
            }
        }
        if is_script {
            // Script text is not markup.
            let end = items.rest.find("</").unwrap_or(items.rest.len());
            items.rest = items.rest.get(end..).unwrap_or_default();
        }
    }
    Ok(())
}

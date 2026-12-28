//! Office documents: OOXML and OpenDocument packages, which are ZIPs, and
//! the older OLE2 and RTF formats.

use std::collections::BTreeSet;

use super::markup::{declares_entities, decode, remote_host, Item, Items};
use super::zip::{self, Entry};
use super::{find, name, Cancelled, FileKind, FindingKind, Job};

/// Most of a part read for its links.
const MAX_PART: usize = 16 << 20;
/// Most of a part read to reach its first element.
const MAX_PROLOG: usize = 64 << 10;

/// Reports what a ZIP holds and returns what it is.
pub(crate) fn inspect_zip(data: &[u8], job: &mut Job<'_>) -> Result<FileKind, Cancelled> {
    let entries = zip::read(data, job)?;
    let has = |key: &str| entries.iter().any(|entry| entry.key == key);
    let kind = if has("[content_types].xml") && entries.iter().any(|e| e.key.starts_with("word/")) {
        FileKind::Word
    } else if has("[content_types].xml") && entries.iter().any(|e| e.key.starts_with("xl/")) {
        FileKind::Excel
    } else if has("[content_types].xml") && entries.iter().any(|e| e.key.starts_with("ppt/")) {
        FileKind::PowerPoint
    } else if has("mimetype") && has("meta-inf/manifest.xml") {
        FileKind::OpenDocument
    } else if has("classes.dex") || has("androidmanifest.xml") || has("meta-inf/manifest.mf") {
        return Ok(FileKind::Program);
    } else {
        archive(&entries, job);
        return Ok(FileKind::Zip);
    };
    // Listed once: a file can hold thousands of parts that all claim to be the
    // list of types.
    let used: BTreeSet<&str> = entries.iter().filter_map(extension).collect();
    for entry in &entries {
        job.check()?;
        package_part(data, kind, entry, &used, job);
    }
    Ok(kind)
}

fn archive(entries: &[Entry], job: &mut Job<'_>) {
    for entry in entries {
        if name::is_program(&entry.name) {
            job.detail(FindingKind::ProgramsInside, &entry.name);
        } else if name::is_archive(&entry.name) {
            job.detail(FindingKind::NestedArchives, &entry.name);
        }
    }
}

fn package_part(
    data: &[u8],
    kind: FileKind,
    entry: &Entry,
    used: &BTreeSet<&str>,
    job: &mut Job<'_>,
) {
    let key = entry.key.as_str();
    if key.ends_with('/') {
        return;
    }
    let macros = if kind == FileKind::OpenDocument {
        key.starts_with("basic/") || key.starts_with("scripts/")
    } else {
        key.contains("vbaproject") || key.contains("/macrosheets/")
    };
    if macros {
        job.detail(FindingKind::Macros, &entry.name);
    }
    if key.contains("/activex/") {
        job.detail(FindingKind::ActiveX, &entry.name);
    }
    if key.contains("/embeddings/")
        || (kind == FileKind::OpenDocument && key.starts_with("object "))
    {
        job.detail(FindingKind::EmbeddedObjects, &entry.name);
    }
    let relationships = key.ends_with(".rels");
    let types = kind != FileKind::OpenDocument && key == "[content_types].xml";
    let linked = relationships
        || types
        || (kind == FileKind::OpenDocument && matches!(key, "content.xml" | "styles.xml"));
    let xml = linked || key.ends_with(".xml") || key.ends_with(".vml");
    if !xml {
        return;
    }
    let limit = if linked { MAX_PART } else { MAX_PROLOG };
    let Some((bytes, whole)) = zip::part(data, entry, limit, job) else {
        return;
    };
    let text = decode(&bytes);
    let mut started = false;
    for item in Items::new(&text) {
        let tag = match item {
            Item::Doctype(declaration) => {
                if declares_entities(declaration) {
                    job.detail(FindingKind::EntityDeclarations, &entry.name);
                }
                continue;
            }
            Item::Tag(tag) => tag,
        };
        started = true;
        if !linked {
            // Declarations stand before the first element.
            return;
        }
        if types {
            // A part can have any name; its type says what it is.
            if let Some(found) = tag.attribute("ContentType").and_then(|t| content(&t)) {
                if let Some(part) = tag.attribute("PartName") {
                    job.detail(found, part.trim_start_matches('/'));
                } else if found == FindingKind::Macros
                    || tag
                        .attribute("Extension")
                        .is_none_or(|e| used.contains(e.trim().to_ascii_lowercase().as_str()))
                {
                    job.add(found);
                }
            }
        } else if relationships {
            relationship(
                tag.attribute("TargetMode").as_deref(),
                tag.attribute("Type").as_deref(),
                tag.attribute("Target").as_deref(),
                job,
            );
        } else if let Some(host) = tag.attribute("xlink:href").as_deref().and_then(remote_host) {
            let is_link = matches!(tag.name, "text:a" | "draw:a" | "form:button");
            job.detail(link_kind(is_link), &host);
        } else if matches!(tag.name, "draw:object" | "draw:object-ole") {
            job.add(FindingKind::EmbeddedObjects);
        }
    }
    if !started || (linked && !whole) {
        job.add(FindingKind::NotFullyChecked);
    }
}

fn link_kind(is_link: bool) -> FindingKind {
    if is_link {
        FindingKind::WebLinks
    } else {
        FindingKind::RemoteContent
    }
}

/// Whether a content type or relationship type is that of a part with
/// macros: a VBA project, or an Excel 4 macro sheet.
fn is_macro(kind: &str) -> bool {
    let kind = kind.to_ascii_lowercase();
    kind.contains("vbaproject") || kind.contains("macrosheet")
}

/// What a part of the content type `kind` is, if it is worth reporting.
fn content(kind: &str) -> Option<FindingKind> {
    if is_macro(kind) {
        return Some(FindingKind::Macros);
    }
    let kind = kind.to_ascii_lowercase();
    if kind.contains("ms-office.activex") {
        Some(FindingKind::ActiveX)
    } else if kind.contains("officedocument.oleobject") {
        Some(FindingKind::EmbeddedObjects)
    } else {
        None
    }
}

/// The extension of a part's name, in lower case as the key is.
fn extension(entry: &Entry) -> Option<&str> {
    let name = entry.key.rsplit('/').next().unwrap_or_default();
    name.rsplit_once('.').map(|(_, extension)| extension)
}

/// An OOXML relationship: whether it leads to macros, an `ActiveX` control
/// or an object in the package, and to something outside the package. A
/// hyperlink waits for a tap; anything else outside is fetched when the
/// document opens.
fn relationship(mode: Option<&str>, kind: Option<&str>, target: Option<&str>, job: &mut Job<'_>) {
    if kind.is_some_and(is_macro) {
        job.add(FindingKind::Macros);
    }
    let external = mode.is_some_and(|mode| mode.trim().eq_ignore_ascii_case("external"));
    let last = kind.and_then(|kind| kind.trim().rsplit('/').next());
    let is = |name: &str| last.is_some_and(|last| last.eq_ignore_ascii_case(name));
    if is("control") || is("activeXControlBinary") {
        job.add(FindingKind::ActiveX);
    } else if !external && (is("oleObject") || is("package")) {
        job.add(FindingKind::EmbeddedObjects);
    }
    if !external {
        return;
    }
    let is_link = kind.is_some_and(|kind| kind.trim().ends_with("/hyperlink"));
    let target = target.unwrap_or_default();
    match remote_host(target) {
        Some(host) => job.detail(link_kind(is_link), &host),
        // `mailto:`, a place in the document, or a file on the device.
        None if is_link => job.add(FindingKind::WebLinks),
        None => job.detail(FindingKind::RemoteContent, target),
    }
}

/// OLE2: looks for the storage names Office uses, which are UTF-16.
pub(crate) fn inspect_ole(data: &[u8], job: &mut Job<'_>) {
    let has = |name: &str| {
        let wide: Vec<u8> = name.encode_utf16().flat_map(u16::to_le_bytes).collect();
        find(data, &wide).is_some()
    };
    if has("_VBA_PROJECT") {
        job.add(FindingKind::Macros);
    }
    if has("Ole10Native") || has("ObjectPool") {
        job.add(FindingKind::EmbeddedObjects);
    }
    if has("EncryptedPackage") {
        job.add(FindingKind::PasswordProtected);
    }
    // The rest of these formats is not parsed.
    job.add(FindingKind::NotFullyChecked);
}

pub(crate) fn inspect_rtf(data: &[u8], job: &mut Job<'_>) {
    if find(data, b"\\objdata").is_some() || find(data, b"\\object").is_some() {
        job.add(FindingKind::EmbeddedObjects);
    }
    // Control words can be obfuscated, so RTF is never fully checked.
    job.add(FindingKind::NotFullyChecked);
}

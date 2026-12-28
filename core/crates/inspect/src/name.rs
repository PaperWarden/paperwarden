//! What a file's name claims, against what the file is.

use super::{FileKind, FindingKind, Job, MAX_DETAIL_CHARS};

/// Extensions a system runs or installs when the file is opened.
const PROGRAMS: [&str; 44] = [
    "exe", "com", "scr", "pif", "msi", "msix", "dll", "cpl", "bat", "cmd", "ps1", "psm1", "vbs",
    "vbe", "js", "jse", "wsf", "wsh", "hta", "lnk", "reg", "inf", "jar", "apk", "apks", "xapk",
    "aab", "ipa", "app", "dmg", "pkg", "deb", "rpm", "sh", "bash", "command", "desktop", "run",
    "appimage", "elf", "so", "url", "gadget", "msp",
];

const ARCHIVES: [&str; 11] = [
    "zip", "7z", "rar", "gz", "tgz", "bz2", "xz", "tar", "iso", "img", "cab",
];

/// The last extension of `name`, in lower case.
fn extension(name: &str) -> Option<String> {
    let base = name.rsplit(['/', '\\']).next()?;
    let (stem, extension) = base.trim_end_matches([' ', '.']).rsplit_once('.')?;
    (!stem.is_empty() && extension.chars().count() <= 10).then(|| extension.to_lowercase())
}

pub(crate) fn is_program(name: &str) -> bool {
    extension(name).is_some_and(|extension| PROGRAMS.contains(&extension.as_str()))
}

pub(crate) fn is_archive(name: &str) -> bool {
    extension(name).is_some_and(|extension| ARCHIVES.contains(&extension.as_str()))
}

/// Characters that change how a name is displayed.
fn misleads(character: char) -> bool {
    matches!(character,
        '\u{200B}'..='\u{200F}' | '\u{202A}'..='\u{202E}' | '\u{2060}'..='\u{2069}' | '\u{FEFF}')
        || character.is_control()
}

/// Whether `name` is written to look like something else: hidden or
/// direction-changing characters, or a document's extension before a
/// program's, such as `invoice.pdf.exe`.
pub(crate) fn is_disguised(name: &str) -> bool {
    if name.chars().any(misleads) {
        return true;
    }
    if !is_program(name) {
        return false;
    }
    let base = name.rsplit(['/', '\\']).next().unwrap_or(name);
    let stem = base
        .trim_end_matches([' ', '.'])
        .rsplit_once('.')
        .map_or("", |(stem, _)| stem)
        .trim_end();
    extension(stem).is_some_and(|inner| !expected(&inner).is_empty() || is_archive(stem))
}

/// The kinds a file with this extension may be; empty if it says nothing.
fn expected(extension: &str) -> &'static [FileKind] {
    use FileKind::{
        Excel, Image, LegacyOffice, OpenDocument, OtherArchive, Pdf, PowerPoint, RichText, Svg,
        Text, WebPage, Word, Zip,
    };
    match extension {
        "pdf" => &[Pdf],
        // A password turns an OOXML file into an OLE2 container.
        "docx" | "docm" | "dotx" | "dotm" => &[Word, LegacyOffice],
        "xlsx" | "xlsm" | "xltx" | "xltm" | "xlsb" => &[Excel, LegacyOffice],
        "pptx" | "pptm" | "potx" | "ppsx" | "ppsm" => &[PowerPoint, LegacyOffice],
        // Older extensions are often RTF or web pages saved by other apps.
        "doc" | "dot" => &[LegacyOffice, RichText, Word],
        "xls" => &[LegacyOffice, Excel],
        "ppt" | "pps" => &[LegacyOffice, PowerPoint],
        "odt" | "ods" | "odp" | "odg" => &[OpenDocument],
        "rtf" => &[RichText],
        "zip" => &[Zip, Word, Excel, PowerPoint, OpenDocument],
        "7z" | "rar" | "gz" | "tgz" | "bz2" | "xz" | "tar" => &[OtherArchive],
        "png" | "jpg" | "jpeg" | "gif" | "bmp" | "tif" | "tiff" | "webp" | "heic" | "heif"
        | "avif" => &[Image],
        "svg" => &[Svg],
        "htm" | "html" | "xhtml" => &[WebPage, Text],
        "txt" | "csv" | "md" | "log" => &[Text, WebPage, Svg],
        _ => &[],
    }
}

/// Reports a disguised name, and one that does not match `kind`.
pub(crate) fn check(name: &str, kind: FileKind, job: &mut Job<'_>) {
    if is_disguised(name) {
        job.detail(FindingKind::DisguisedName, name);
        return;
    }
    let Some(extension) = extension(name) else {
        return;
    };
    let kinds = expected(&extension);
    if !kinds.is_empty() && !kinds.contains(&kind) {
        job.detail(FindingKind::WrongExtension, &format!(".{extension}"));
    }
}

/// `text` fit to show: characters that mislead are replaced, and it is cut
/// to [`MAX_DETAIL_CHARS`].
pub(crate) fn shown(text: &str) -> String {
    let mut shown: String = text
        .chars()
        .take(MAX_DETAIL_CHARS)
        .map(|c| if misleads(c) { '\u{FFFD}' } else { c })
        .collect();
    if text.chars().nth(MAX_DETAIL_CHARS).is_some() {
        shown.pop();
        shown.push('…');
    }
    shown
}

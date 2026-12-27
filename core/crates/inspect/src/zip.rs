//! Reading a ZIP's directory and the start of its parts, in memory.

use std::collections::HashSet;

use miniz_oxide::inflate::{decompress_to_vec_with_limit, TINFLStatus};
use paperwarden_core::archive::{EntryPath, EntryPathError};

use super::{name, Cancelled, FindingKind, Job};

/// Most entries read; the rest are reported as not checked.
const MAX_ENTRIES: usize = 100_000;
/// An entry that declares more than this many times its stored size, and
/// more than [`RATIO_FLOOR`] bytes, is reported. As in the PDF pre-check.
const MAX_RATIO: u64 = 256;
const RATIO_FLOOR: u64 = 1 << 20;
/// Archives that declare more than this in all are reported.
const MAX_TOTAL: u64 = 4 << 30;

/// One entry of the directory.
pub(crate) struct Entry {
    /// Its name, as decoded text.
    pub(crate) name: String,
    /// The name in lower case with `/` separators.
    pub(crate) key: String,
    encrypted: bool,
    method: u16,
    stored: u64,
    expanded: u64,
    offset: u64,
}

fn u16_at(data: &[u8], at: usize) -> Option<u16> {
    let bytes = data.get(at..at.checked_add(2)?)?;
    Some(u16::from_le_bytes(bytes.try_into().ok()?))
}

fn u32_at(data: &[u8], at: usize) -> Option<u32> {
    let bytes = data.get(at..at.checked_add(4)?)?;
    Some(u32::from_le_bytes(bytes.try_into().ok()?))
}

fn u64_at(data: &[u8], at: usize) -> Option<u64> {
    let bytes = data.get(at..at.checked_add(8)?)?;
    Some(u64::from_le_bytes(bytes.try_into().ok()?))
}

/// Where the central directory starts, and how many entries it says it has.
fn directory(data: &[u8]) -> Option<(usize, u64)> {
    let first = data.len().saturating_sub(22 + 0xFFFF);
    let end = (first..=data.len().checked_sub(22)?).rev().find(|&at| {
        u32_at(data, at) == Some(0x0605_4B50)
            && u16_at(data, at + 20)
                .is_some_and(|comment| at + 22 + usize::from(comment) <= data.len())
    })?;
    let count = u16_at(data, end + 10)?;
    let offset = u32_at(data, end + 16)?;
    if count == u16::MAX || offset == u32::MAX {
        // ZIP64: a locator just before the record points at the real one.
        if let Some(locator) = end.checked_sub(20) {
            if u32_at(data, locator) == Some(0x0706_4B50) {
                let record = usize::try_from(u64_at(data, locator + 8)?).ok()?;
                if u32_at(data, record) != Some(0x0606_4B50) {
                    return None;
                }
                let count = u64_at(data, record.checked_add(32)?)?;
                let offset = u64_at(data, record.checked_add(48)?)?;
                return Some((usize::try_from(offset).ok()?, count));
            }
        }
    }
    Some((usize::try_from(offset).ok()?, u64::from(count)))
}

/// Sizes and offset over 4 GiB, from the ZIP64 extra field.
fn wide(extra: &[u8], expanded: &mut u64, stored: &mut u64, offset: &mut u64) {
    let mut at = 0usize;
    while let (Some(id), Some(length)) = (u16_at(extra, at), u16_at(extra, at + 2)) {
        let mut field = at + 4;
        if id == 1 {
            for value in [expanded, stored, offset] {
                if *value == u64::from(u32::MAX) {
                    let Some(real) = u64_at(extra, field) else {
                        return;
                    };
                    *value = real;
                    field += 8;
                }
            }
            return;
        }
        at = field + usize::from(length);
    }
}

/// Reads the directory and reports what its entries alone show. An archive
/// whose directory cannot be read is reported as damaged.
pub(crate) fn read(data: &[u8], job: &mut Job<'_>) -> Result<Vec<Entry>, Cancelled> {
    let Some((mut at, count)) = directory(data) else {
        job.add(FindingKind::Damaged);
        return Ok(Vec::new());
    };
    let mut entries = Vec::new();
    let mut seen = HashSet::new();
    let mut total = 0u64;
    while (entries.len() as u64) < count {
        if entries.len() == MAX_ENTRIES {
            job.add(FindingKind::NotFullyChecked);
            break;
        }
        if entries.len().is_multiple_of(1024) {
            job.check()?;
        }
        let Some((entry, link, next)) = entry(data, at, job) else {
            job.add(FindingKind::Damaged);
            break;
        };
        at = next;
        total = total.saturating_add(entry.expanded);
        if entry.expanded > RATIO_FLOOR && entry.expanded > entry.stored.saturating_mul(MAX_RATIO) {
            job.detail(FindingKind::ExpandsTooMuch, &entry.name);
        }
        if link {
            job.detail(FindingKind::LinkEntries, &entry.name);
        }
        if entry.encrypted {
            job.add(FindingKind::PasswordProtected);
        }
        if !seen.insert(entry.key.clone()) {
            job.detail(FindingKind::DuplicateEntries, &entry.name);
        }
        entries.push(entry);
    }
    if total > MAX_TOTAL {
        job.add(FindingKind::ExpandsTooMuch);
    }
    Ok(entries)
}

/// The directory entry at `at`, whether it is a link, and where the next
/// starts. Reports a name the archive rules refuse.
fn entry(data: &[u8], at: usize, job: &mut Job<'_>) -> Option<(Entry, bool, usize)> {
    if u32_at(data, at)? != 0x0201_4B50 {
        return None;
    }
    let made_by = u16_at(data, at + 4)?;
    let flags = u16_at(data, at + 8)?;
    let method = u16_at(data, at + 10)?;
    let mut stored = u64::from(u32_at(data, at + 20)?);
    let mut expanded = u64::from(u32_at(data, at + 24)?);
    let name_end = (at + 46).checked_add(usize::from(u16_at(data, at + 28)?))?;
    let extra_end = name_end.checked_add(usize::from(u16_at(data, at + 30)?))?;
    let next = extra_end.checked_add(usize::from(u16_at(data, at + 32)?))?;
    let attributes = u32_at(data, at + 38)?;
    let mut offset = u64::from(u32_at(data, at + 42)?);
    let raw = data.get(at + 46..name_end)?;
    wide(
        data.get(name_end..extra_end)?,
        &mut expanded,
        &mut stored,
        &mut offset,
    );

    let utf8 = flags & 0x800 != 0;
    let text = String::from_utf8_lossy(raw).into_owned();
    let checked = if utf8 {
        EntryPath::parse(raw)
    } else {
        EntryPath::parse_cp437(raw)
    };
    match checked {
        Ok(_) => {}
        Err(EntryPathError::BidiControl | EntryPathError::ControlCharacter) => {
            job.detail(FindingKind::DisguisedEntries, &text);
        }
        Err(
            EntryPathError::Traversal
            | EntryPathError::Absolute
            | EntryPathError::Backslash
            | EntryPathError::Colon,
        ) => {
            job.detail(FindingKind::UnsafePaths, &text);
        }
        Err(_) => job.add(FindingKind::Damaged),
    }
    if checked.is_ok() && name::is_disguised(&text) {
        job.detail(FindingKind::DisguisedEntries, &text);
    }
    // Unix, or macOS, with a symbolic link's file type.
    let link = matches!(made_by >> 8, 3 | 19) && (attributes >> 16) & 0o170_000 == 0o120_000;
    let entry = Entry {
        key: text.replace('\\', "/").to_lowercase(),
        name: text,
        encrypted: flags & 1 != 0,
        method,
        stored,
        expanded,
        offset,
    };
    Some((entry, link, next))
}

/// Up to `limit` bytes of the start of `entry`, and whether that is all of
/// it. `None`, reported as not checked, if it cannot be read.
pub(crate) fn part(
    data: &[u8],
    entry: &Entry,
    limit: usize,
    job: &mut Job<'_>,
) -> Option<(Vec<u8>, bool)> {
    let limit = limit.min(job.budget);
    let read = if entry.encrypted || limit == 0 {
        None
    } else {
        content(data, entry).and_then(|stored| {
            let (read, work) = expand(stored, entry.method, limit);
            job.budget = job.budget.saturating_sub(work);
            read
        })
    };
    if read.is_none() {
        job.add(FindingKind::NotFullyChecked);
    }
    read
}

fn content<'a>(data: &'a [u8], entry: &Entry) -> Option<&'a [u8]> {
    let at = usize::try_from(entry.offset).ok()?;
    if u32_at(data, at)? != 0x0403_4B50 {
        return None;
    }
    let start = at
        .checked_add(30)?
        .checked_add(usize::from(u16_at(data, at + 26)?))?
        .checked_add(usize::from(u16_at(data, at + 28)?))?;
    data.get(start..start.checked_add(usize::try_from(entry.stored).ok()?)?)
}

/// Up to `limit` bytes of what `stored` holds and whether that is all of it,
/// and the bytes it took. Those count even if it failed or held nothing:
/// many entries can point at the same broken data.
fn expand(stored: &[u8], method: u16, limit: usize) -> (Option<(Vec<u8>, bool)>, usize) {
    match method {
        0 => {
            let bytes = stored.get(..limit).unwrap_or(stored).to_vec();
            let work = bytes.len();
            (Some((bytes, stored.len() <= limit)), work)
        }
        8 => {
            let (read, written) = match decompress_to_vec_with_limit(stored, limit) {
                Ok(bytes) => {
                    let written = bytes.len();
                    (Some((bytes, true)), written)
                }
                Err(error) => {
                    let written = error.output.len();
                    let more = error.status == TINFLStatus::HasMoreOutput;
                    (more.then_some((error.output, false)), written)
                }
            };
            (read, written.max(stored.len()))
        }
        _ => (None, 0),
    }
}

//! The security inspector reads any file a user is unsure about. For any
//! input and name it must finish without panicking, give the same answer
//! twice, and keep its findings few, ordered and short.

#![no_main]

use libfuzzer_sys::fuzz_target;
use paperwarden_core::CancellationToken;
use paperwarden_inspect::{inspect, MAX_DETAILS, MAX_DETAIL_CHARS};

fuzz_target!(|data: &[u8]| {
    // The end of the input doubles as the name, so seeds are plain files.
    let end = data.get(data.len().saturating_sub(24)..).unwrap_or_default();
    let name = String::from_utf8_lossy(end);
    let name = Some(name.as_ref());
    let token = CancellationToken::new();
    let report = inspect(data, name, &token).expect("not cancelled");
    assert_eq!(Ok(&report), inspect(data, name, &token).as_ref());
    assert!(report
        .findings
        .windows(2)
        .all(|pair| pair[0].kind < pair[1].kind));
    for finding in &report.findings {
        assert!(finding.details.len() <= MAX_DETAILS);
        assert!(finding
            .details
            .iter()
            .all(|detail| detail.chars().count() <= MAX_DETAIL_CHARS));
    }
});

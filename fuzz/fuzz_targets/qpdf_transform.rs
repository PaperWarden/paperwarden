//! qpdf parses attacker-controlled PDFs in native code (ADR-0008). For any
//! input, with PaperWarden's limits in effect, a transform must end in a typed
//! error or a result qpdf can read again, and never crash, hang or print.
//!
//! The fuzz workflow builds qpdf from the fetched sources with coverage
//! instrumentation (`docs/ci/fuzzing.md`), so the fuzzer is guided through
//! qpdf's own parser, not only the Rust around it.

#![no_main]

use libfuzzer_sys::fuzz_target;
use paperwarden_qpdf::{
    available, limit_in_effect, merge_bytes, transform_bytes, PageRange, Rotation, Transform,
    LIMITS,
};
use std::sync::Once;

/// Far above anything an 8 KiB input can legitimately become.
const MAX_OUTPUT: u64 = 16 << 20;

fuzz_target!(|data: &[u8]| {
    static LIMITS_CHECKED: Once = Once::new();
    LIMITS_CHECKED.call_once(|| {
        // A run without qpdf built in would test nothing.
        assert!(
            available(),
            "qpdf is not built in: run scripts/fetch_qpdf.py"
        );
        for &(limit, value) in LIMITS {
            assert_eq!(
                limit_in_effect(limit),
                Some(value),
                "{limit:?} not in effect"
            );
        }
    });

    let Ok(rewritten) = transform_bytes(data, &Transform::Rewrite, MAX_OUTPUT) else {
        return;
    };
    // transform_bytes reopened the result; qpdf must read its own output
    // again, with the same pages.
    let again = transform_bytes(&rewritten.bytes, &Transform::Rewrite, MAX_OUTPUT)
        .expect("qpdf cannot read its own output");
    assert_eq!(
        again.pages, rewritten.pages,
        "page count changed on rewrite"
    );

    if rewritten.pages > 0 {
        let first = PageRange {
            first: 1,
            last: Some(1),
        };
        if let Ok(extracted) =
            transform_bytes(data, &Transform::Extract { pages: first }, MAX_OUTPUT)
        {
            assert_eq!(extracted.pages, 1, "extracting one page");
        }
        let rotate = Transform::Rotate {
            rotation: Rotation::Quarter,
            pages: PageRange::ALL,
        };
        if let Ok(rotated) = transform_bytes(data, &rotate, MAX_OUTPUT) {
            assert_eq!(rotated.pages, rewritten.pages, "rotation changed the pages");
        }
    }
    if let Ok(merged) = merge_bytes(&[data, &rewritten.bytes], MAX_OUTPUT) {
        assert_eq!(
            Some(merged.pages),
            rewritten.pages.checked_mul(2),
            "a merge is the sum of its inputs"
        );
    }
});

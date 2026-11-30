//! The encoded transform crosses into the isolated Android service (#80),
//! where `Transform::decode` reads it before anything else. For any bytes it
//! must not panic, and whatever it accepts must encode back to exactly the
//! same bytes: one meaning per encoding, no trailing data.

#![no_main]

use libfuzzer_sys::fuzz_target;
use paperwarden_qpdf::{Transform, MAX_SPEC_BYTES};

fuzz_target!(|data: &[u8]| {
    if let Some(transform) = Transform::decode(data) {
        assert!(
            data.len() <= MAX_SPEC_BYTES,
            "accepted an oversized transform"
        );
        let encoded = transform.encode().expect("a decoded transform encodes");
        assert_eq!(encoded, data, "decode and encode disagree");
    }
});

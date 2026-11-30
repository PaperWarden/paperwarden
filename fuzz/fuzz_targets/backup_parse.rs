//! A settings backup (#64) comes from a file the user picks, so any bytes
//! must either be refused with a typed error or describe entries the store
//! accepts. An accepted backup must survive a round trip unchanged: applied
//! to an empty store, exported, and parsed again, it is the same backup.

#![no_main]

use libfuzzer_sys::fuzz_target;
use paperwarden_store::{parse_backup, Store};

fuzz_target!(|data: &[u8]| {
    let Ok(backup) = parse_backup(data) else {
        return;
    };
    let mut store = Store::open_in_memory().expect("open");
    let changes = store.import_changes(&backup).expect("preview");
    assert_eq!(
        changes.len(),
        backup.settings.len() + backup.workflows.len(),
        "everything is new to an empty store"
    );
    store
        .apply_backup(&backup)
        .expect("a parsed backup is always accepted by the store");
    let exported = store.export_backup().expect("export");
    let again = parse_backup(&exported).expect("an export always parses");
    assert_eq!(again, backup, "a round trip changed the backup");
    assert!(
        store.import_changes(&again).expect("preview").is_empty(),
        "re-importing changed something"
    );
});

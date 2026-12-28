//! App Lock: the PIN that opens the app, and the limits on guessing it.
//!
//! The lock keeps someone holding the unlocked phone out of PaperWarden. It
//! does not encrypt anything: the database relies on the operating system's
//! storage encryption, as the rest of the store does.
//!
//! The PIN is kept only as a salted PBKDF2-HMAC-SHA256 hash, in a table of
//! its own: no setting, backup or list of settings can hold or change it.
//! After [`FREE_TRIES`] wrong PINs each further try must wait, for longer
//! each time, and the count survives a restart.

use pbkdf2::pbkdf2_hmac;
use rusqlite::{params, OptionalExtension};
use sha2::Sha256;

use crate::{Result, Store, StoreError};

/// Fewest digits in a PIN.
pub const MIN_PIN_DIGITS: usize = 4;
/// Most digits in a PIN.
pub const MAX_PIN_DIGITS: usize = 12;
/// Wrong PINs before tries must wait.
pub const FREE_TRIES: u32 = 5;
/// The first wait, in seconds; it doubles with each further wrong PIN.
const FIRST_WAIT: i64 = 30;
/// The longest wait, in seconds.
const LONGEST_WAIT: i64 = 15 * 60;
/// PBKDF2 rounds for new PINs (OWASP's 2023 figure for HMAC-SHA256).
#[cfg(not(test))]
const ROUNDS: u32 = 600_000;
#[cfg(test)]
const ROUNDS: u32 = 1000;

/// What the lock is set to.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct LockSettings {
    /// Whether a PIN is set.
    pub enabled: bool,
    /// Whether the device's fingerprint or face unlock may be used instead.
    pub biometric: bool,
}

/// The answer to a PIN.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum PinCheck {
    /// The PIN is right, or no PIN is set.
    Correct,
    /// The PIN is wrong; the next may be tried after this many seconds.
    Wrong(u32),
    /// Too soon after wrong PINs: this one was not looked at. The next may
    /// be tried after this many seconds.
    TooSoon(u32),
}

struct Row {
    salt: Vec<u8>,
    hash: Vec<u8>,
    rounds: u32,
    failures: u32,
    failed_at: i64,
}

fn check_format(pin: &str) -> Result<()> {
    if (MIN_PIN_DIGITS..=MAX_PIN_DIGITS).contains(&pin.len())
        && pin.bytes().all(|byte| byte.is_ascii_digit())
    {
        Ok(())
    } else {
        Err(StoreError::Invalid("a PIN is 4 to 12 digits"))
    }
}

fn derive(pin: &str, salt: &[u8], rounds: u32) -> [u8; 32] {
    let mut hash = [0; 32];
    pbkdf2_hmac::<Sha256>(pin.as_bytes(), salt, rounds, &mut hash);
    hash
}

/// Compares without stopping at the first difference.
fn same(a: &[u8], b: &[u8]) -> bool {
    a.len() == b.len() && a.iter().zip(b).fold(0, |all, (x, y)| all | (x ^ y)) == 0
}

/// Seconds to wait after `failures` wrong PINs in a row.
fn wait_after(failures: u32) -> i64 {
    let Some(over) = failures.checked_sub(FREE_TRIES) else {
        return 0;
    };
    FIRST_WAIT
        .checked_shl(over.min(16))
        .map_or(LONGEST_WAIT, |wait| wait.min(LONGEST_WAIT))
}

/// Seconds left of the wait that started at `failed_at`. A clock set back
/// never makes it longer than the wait itself.
fn left(failures: u32, failed_at: i64, now: i64) -> u32 {
    let wait = wait_after(failures);
    let passed = now.saturating_sub(failed_at).max(0);
    u32::try_from(wait.saturating_sub(passed).max(0)).unwrap_or(0)
}

impl Store {
    /// What the lock is set to.
    ///
    /// # Errors
    ///
    /// Returns a database error.
    pub fn lock_settings(&self) -> Result<LockSettings> {
        Ok(self
            .connection
            .query_row("SELECT biometric FROM app_lock", [], |row| {
                Ok(LockSettings {
                    enabled: true,
                    biometric: row.get(0)?,
                })
            })
            .optional()?
            .unwrap_or_default())
    }

    /// Sets the first PIN, or changes it. The caller checks the current PIN
    /// with [`check_pin`](Self::check_pin) first.
    ///
    /// # Errors
    ///
    /// Returns [`StoreError::Invalid`] unless `pin` is
    /// [`MIN_PIN_DIGITS`] to [`MAX_PIN_DIGITS`] digits, or a database error.
    pub fn set_pin(&mut self, pin: &str) -> Result<()> {
        check_format(pin)?;
        let salt: Vec<u8> = self
            .connection
            .query_row("SELECT randomblob(16)", [], |row| row.get(0))?;
        let hash = derive(pin, &salt, ROUNDS);
        self.connection.execute(
            "INSERT INTO app_lock (id, salt, hash, rounds) VALUES (1, ?1, ?2, ?3)
             ON CONFLICT (id) DO UPDATE SET salt = excluded.salt, hash = excluded.hash,
                 rounds = excluded.rounds, failures = 0, failed_at = 0",
            params![salt, hash.as_slice(), ROUNDS],
        )?;
        Ok(())
    }

    /// Checks `pin` at the time `now`, in seconds since the Unix epoch.
    ///
    /// # Errors
    ///
    /// Returns a database error; the PIN then counts as not accepted.
    pub fn check_pin(&mut self, pin: &str, now: i64) -> Result<PinCheck> {
        let row = self
            .connection
            .query_row(
                "SELECT salt, hash, rounds, failures, failed_at FROM app_lock",
                [],
                |row| {
                    Ok(Row {
                        salt: row.get(0)?,
                        hash: row.get(1)?,
                        rounds: row.get(2)?,
                        failures: row.get(3)?,
                        failed_at: row.get(4)?,
                    })
                },
            )
            .optional()?;
        let Some(row) = row else {
            return Ok(PinCheck::Correct);
        };
        let wait = left(row.failures, row.failed_at, now);
        if wait > 0 {
            return Ok(PinCheck::TooSoon(wait));
        }
        // Counted before the answer is known, so stopping the app while it
        // is worked out does not save the try.
        let failures = row.failures.saturating_add(1);
        self.connection.execute(
            "UPDATE app_lock SET failures = ?1, failed_at = ?2",
            params![failures, now],
        )?;
        let right =
            check_format(pin).is_ok() && same(&derive(pin, &row.salt, row.rounds), &row.hash);
        if !right {
            return Ok(PinCheck::Wrong(left(failures, now, now)));
        }
        self.connection
            .execute("UPDATE app_lock SET failures = 0, failed_at = 0", [])?;
        Ok(PinCheck::Correct)
    }

    /// Seconds until a PIN may be tried.
    ///
    /// # Errors
    ///
    /// Returns a database error.
    pub fn pin_wait(&self, now: i64) -> Result<u32> {
        Ok(self
            .connection
            .query_row("SELECT failures, failed_at FROM app_lock", [], |row| {
                Ok(left(row.get(0)?, row.get(1)?, now))
            })
            .optional()?
            .unwrap_or_default())
    }

    /// Allows or refuses fingerprint and face unlock. Does nothing without
    /// a PIN.
    ///
    /// # Errors
    ///
    /// Returns a database error.
    pub fn set_lock_biometric(&mut self, allowed: bool) -> Result<()> {
        self.connection
            .execute("UPDATE app_lock SET biometric = ?1", [allowed])?;
        Ok(())
    }

    /// Turns the lock off and forgets the PIN. The caller checks the current
    /// PIN first.
    ///
    /// # Errors
    ///
    /// Returns a database error.
    pub fn remove_lock(&mut self) -> Result<()> {
        self.connection.execute("DELETE FROM app_lock", [])?;
        self.purge()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn store() -> Store {
        Store::open_in_memory().expect("open")
    }

    #[test]
    fn a_pin_locks_and_can_be_changed_and_removed() {
        let mut store = store();
        assert_eq!(store.lock_settings().unwrap(), LockSettings::default());
        assert_eq!(store.check_pin("0000", 0).unwrap(), PinCheck::Correct);

        store.set_pin("2468").unwrap();
        assert!(store.lock_settings().unwrap().enabled);
        assert_eq!(store.check_pin("2469", 0).unwrap(), PinCheck::Wrong(0));
        assert_eq!(store.check_pin("24680", 0).unwrap(), PinCheck::Wrong(0));
        assert_eq!(store.check_pin("", 0).unwrap(), PinCheck::Wrong(0));
        assert_eq!(store.check_pin("2468", 0).unwrap(), PinCheck::Correct);

        store.set_lock_biometric(true).unwrap();
        store.set_pin("135790").unwrap();
        assert!(store.lock_settings().unwrap().biometric, "kept on a change");
        assert_eq!(store.check_pin("2468", 0).unwrap(), PinCheck::Wrong(0));
        assert_eq!(store.check_pin("135790", 0).unwrap(), PinCheck::Correct);

        store.remove_lock().unwrap();
        assert_eq!(store.lock_settings().unwrap(), LockSettings::default());
    }

    #[test]
    fn only_digits_of_a_fair_length_are_a_pin() {
        let mut store = store();
        for pin in ["", "123", "1234567890123", "12a4", "١٢٣٤", "12 4"] {
            assert!(store.set_pin(pin).is_err(), "{pin:?}");
        }
        assert!(!store.lock_settings().unwrap().enabled);
    }

    #[test]
    fn wrong_pins_wait_longer_each_time_and_a_right_one_resets() {
        let mut store = store();
        store.set_pin("2468").unwrap();
        let mut now = 1000;
        for _ in 1..FREE_TRIES {
            assert_eq!(store.check_pin("1111", now).unwrap(), PinCheck::Wrong(0));
        }
        for wait in [30, 60, 120, 240, 480, 900, 900] {
            assert_eq!(store.check_pin("1111", now).unwrap(), PinCheck::Wrong(wait));
            // The right PIN is not even looked at during the wait.
            now += i64::from(wait) - 1;
            assert_eq!(store.check_pin("2468", now).unwrap(), PinCheck::TooSoon(1));
            assert_eq!(store.pin_wait(now).unwrap(), 1);
            now += 1;
            assert_eq!(store.pin_wait(now).unwrap(), 0);
        }
        // A clock set far back waits no longer than the wait itself.
        assert_eq!(store.check_pin("1111", now).unwrap(), PinCheck::Wrong(900));
        assert_eq!(store.pin_wait(0).unwrap(), 900);
        now += 900;
        assert_eq!(store.check_pin("2468", now).unwrap(), PinCheck::Correct);
        assert_eq!(store.check_pin("1111", now).unwrap(), PinCheck::Wrong(0));
    }

    #[test]
    fn the_pin_is_salted_and_never_in_a_backup_or_setting() {
        let (mut one, mut two) = (store(), store());
        let hash = |store: &Store| -> Vec<u8> {
            store
                .connection
                .query_row("SELECT hash FROM app_lock", [], |row| row.get(0))
                .unwrap()
        };
        one.set_pin("2468").unwrap();
        two.set_pin("2468").unwrap();
        assert_ne!(hash(&one), hash(&two));

        let backup = String::from_utf8(one.export_backup().unwrap()).unwrap();
        assert!(
            !backup.contains("lock") && !backup.contains("2468"),
            "{backup}"
        );
        let settings: i64 = one
            .connection
            .query_row("SELECT count(*) FROM settings", [], |row| row.get(0))
            .unwrap();
        assert_eq!(settings, 0);
    }
}

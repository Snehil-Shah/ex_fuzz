//! The comparison log.
//!
//! Instrumented code logs each comparison with its site's id and both operands,
//! recorded only during the engine's trace executions, between [`enable`] and [`take`].

use std::sync::{
    Mutex, MutexGuard, PoisonError,
    atomic::{AtomicBool, Ordering::Relaxed},
};

/// Comparisons kept per site.
// NOTE: LibAFL's `CMPLOG_MAP_H`, its cmplog map's entries per site.
const MAX_VALUES: usize = 32;

/// A logged comparison's operands.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Operands {
    /// Two byte strings.
    Bytes(Vec<u8>, Vec<u8>),
    /// Two integers, in 64 bits.
    Integers {
        left: u64,
        right: u64,
        left_is_const: bool,
    },
}

/// One comparison site's log.
#[derive(Debug, Clone, Default)]
pub(crate) struct Site {
    /// How many times it was logged.
    pub(crate) hits: usize,
    /// The last [`MAX_VALUES`] comparisons, as a ring.
    pub(crate) values: Vec<Operands>,
}

/// Whether a trace execution is recording.
static ENABLED: AtomicBool = AtomicBool::new(false);

/// Every site's log.
static SITES: Mutex<Vec<Site>> = Mutex::new(Vec::new());

/// Initialize an empty log of `len` sites, not recording.
pub(crate) fn init(len: usize) {
    ENABLED.store(false, Relaxed);
    *sites() = vec![Site::default(); len];
}

/// Whether a trace execution is recording.
pub(crate) fn enabled() -> bool {
    ENABLED.load(Relaxed)
}

/// Start recording, from an empty log.
pub(crate) fn enable() {
    sites().iter_mut().for_each(|site| *site = Site::default());
    ENABLED.store(true, Relaxed);
}

/// Record a comparison at `site`, if a trace execution is recording.
pub(crate) fn log(site: usize, operands: Operands) {
    if !enabled() {
        return;
    }
    let mut sites = sites();
    let site = &mut sites[site];
    let slot = site.hits % MAX_VALUES;
    if slot < site.values.len() {
        site.values[slot] = operands;
    } else {
        site.values.push(operands);
    }
    site.hits += 1;
}

/// Get a site's logged comparisons.
pub(crate) fn get(site: usize) -> Vec<Operands> {
    sites()[site].values.clone()
}

/// Stop recording and take every site's log.
pub(crate) fn take() -> Vec<Site> {
    ENABLED.store(false, Relaxed);
    let len = sites().len();
    std::mem::replace(&mut *sites(), vec![Site::default(); len])
}

/// Get the log.
fn sites() -> MutexGuard<'static, Vec<Site>> {
    SITES.lock().unwrap_or_else(PoisonError::into_inner)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test::support::lock_map;

    fn integers(left: u64, right: u64) -> Operands {
        Operands::Integers {
            left,
            right,
            left_is_const: false,
        }
    }

    #[test]
    fn records_only_between_enable_and_take() {
        let _lock = lock_map();
        init(1);
        log(0, integers(1, 2));
        enable();
        log(0, integers(3, 4));
        let sites = take();
        log(0, integers(5, 6));

        assert_eq!(sites[0].hits, 1);
        assert_eq!(sites[0].values, [integers(3, 4)]);
        assert_eq!(take()[0].hits, 0, "take stops recording");
    }

    #[test]
    fn get_reads_a_site() {
        let _lock = lock_map();
        init(2);
        enable();
        log(1, integers(1, 2));

        assert_eq!(get(1), [integers(1, 2)]);
        assert_eq!(get(0), []);
        assert_eq!(take()[1].values, [integers(1, 2)], "still recorded");
    }

    #[test]
    fn a_site_keeps_its_last_32_comparisons() {
        let _lock = lock_map();
        init(1);
        enable();
        for n in 0..40 {
            log(0, integers(n, n));
        }
        let sites = take();

        assert_eq!(sites[0].hits, 40);
        let mut kept: Vec<u64> = sites[0]
            .values
            .iter()
            .map(|operands| match operands {
                Operands::Integers { left, .. } => *left,
                Operands::Bytes(..) => unreachable!(),
            })
            .collect();
        kept.sort_unstable();
        assert_eq!(kept, (8..40).collect::<Vec<_>>());
    }
}

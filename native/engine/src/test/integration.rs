//! Integration tests.

use crate::cmplog::{self, Operands};
use crate::coverage;
use crate::drivers::libafl::CALIBRATION_RUNS;
use crate::fuzzer::{Config, Engine, Outcome, Verdict};
use crate::test::support::lock_map;

/// Crashes only on inputs starting with "FUZZ".
fn planted_bug(input: &[u8], coverage: bool) -> Outcome {
    let hit = |id| {
        if coverage {
            coverage::hit(id)
        }
    };
    hit(0);
    for (depth, expected) in b"FUZZ".iter().enumerate() {
        if input.get(depth) != Some(expected) {
            return Outcome::Ok;
        }
        hit(depth + 1);
    }
    Outcome::Crash
}

/// Run the caller-owned loop until the objective fires or `budget` executions pass.
/// Returns the input that triggered the objective.
fn fuzz(engine: &mut Engine, budget: u64, target: impl Fn(&[u8]) -> Outcome) -> Option<Vec<u8>> {
    for _ in 0..budget {
        let input = engine.next().unwrap();
        if engine.report(target(&input)).unwrap() == Verdict::Solution {
            return Some(input);
        }
    }
    None
}

/// Base config.
fn config() -> Config {
    Config {
        coverage_probes: 8,
        cmp_sites: 0,
        tokens: Vec::new(),
        seeds: vec![b"AAAA".to_vec()],
        max_input_len: 4096,
        rng_seed: Some(42),
    }
}

#[test]
fn finds_bug_behind_four_byte_magic_with_coverage() {
    let _lock = lock_map();
    let mut engine = Engine::new(config()).unwrap();
    let found = fuzz(&mut engine, 2_000_000, |input| planted_bug(input, true));
    let found = found.expect("planted bug not found within budget");
    assert!(found.starts_with(b"FUZZ"), "objective fired on {found:?}");
    assert_eq!(engine.stats().solutions, 1);
}

#[test]
fn does_not_find_bug_without_coverage() {
    // Control: the same search with no coverage probes is blind (odds ~1 in 2^32 per input).
    let _lock = lock_map();
    let mut engine = Engine::new(config()).unwrap();
    assert_eq!(
        fuzz(&mut engine, 200_000, |input| planted_bug(input, false)),
        None
    );
}

#[test]
fn finds_bug_behind_a_token() {
    // No coverage probes, so only the token can lead there.
    const TOKEN: &[u8] = b"ExFuzzToken";
    let _lock = lock_map();
    let mut engine = Engine::new(Config {
        tokens: vec![TOKEN.to_vec()],
        ..config()
    })
    .unwrap();
    let found = fuzz(&mut engine, 200_000, |input| {
        if input.windows(TOKEN.len()).any(|window| window == TOKEN) {
            Outcome::Crash
        } else {
            Outcome::Ok
        }
    });
    let found = found.expect("token never reached");
    assert!(found.windows(TOKEN.len()).any(|window| window == TOKEN));
}

#[test]
fn finds_bug_behind_a_logged_comparison() {
    // No coverage probes or tokens, so only the logged comparison can lead there.
    const EXPECTED: &[u8] = b"CMPLOG!";
    let _lock = lock_map();
    let mut engine = Engine::new(Config {
        cmp_sites: 1,
        seeds: vec![b"AAAAAAAA".to_vec()],
        ..config()
    })
    .unwrap();
    let found = fuzz(&mut engine, 200_000, |input| {
        let prefix = &input[..input.len().min(EXPECTED.len())];
        cmplog::log(0, Operands::Bytes(prefix.to_vec(), EXPECTED.to_vec()));
        if prefix == EXPECTED {
            Outcome::Crash
        } else {
            Outcome::Ok
        }
    });
    let found = found.expect("comparison never solved");
    assert!(found.starts_with(EXPECTED));
}

#[test]
fn finds_bug_behind_a_logged_integer_comparison() {
    // No coverage probes or tokens, so only the logged comparison can lead there.
    const EXPECTED: u32 = 0xCAFE_BABE;
    let _lock = lock_map();
    let mut engine = Engine::new(Config {
        cmp_sites: 1,
        seeds: vec![b"ABCDEFGH".to_vec()],
        ..config()
    })
    .unwrap();
    let found = fuzz(&mut engine, 200_000, |input| {
        let Some(bytes) = input.first_chunk::<4>() else {
            return Outcome::Ok;
        };
        let value = u32::from_be_bytes(*bytes);
        cmplog::log(
            0,
            Operands::Integers {
                left: value.into(),
                right: EXPECTED.into(),
                left_is_const: false,
            },
        );
        if value == EXPECTED {
            Outcome::Crash
        } else {
            Outcome::Ok
        }
    });
    let found = found.expect("comparison never solved");
    assert!(found.starts_with(&EXPECTED.to_be_bytes()));
}

#[test]
fn new_coverage_is_reported_as_corpus_verdict() {
    let _lock = lock_map();
    let mut engine = Engine::new(config()).unwrap();
    // The seed and its calibration runs first.
    for _ in 0..=CALIBRATION_RUNS {
        engine.next().unwrap();
        engine.report(Outcome::Ok).unwrap();
    }

    engine.next().unwrap();
    coverage::hit(0);
    assert_eq!(
        engine.report(Outcome::Ok),
        Ok(Verdict::Corpus),
        "probe 0, first reached"
    );
    engine.next().unwrap();
    coverage::hit(0);
    assert_eq!(
        engine.report(Outcome::Ok),
        Ok(Verdict::None),
        "probe 0 again"
    );
    assert_eq!(engine.stats().corpus, 2);
}

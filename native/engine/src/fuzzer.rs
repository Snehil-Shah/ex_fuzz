//! The fuzzing engine.
//!
//! [`Driver`] is the engine's contract. Implementations live in [`crate::drivers`].
//!
//! SAFETY: The coverage map is process-wide, so only one engine should be running at a time per OS process.

use std::fmt;

use crate::{cmplog, coverage};

/// Engine configuration.
#[derive(Debug, Clone)]
pub struct Config {
    /// Number of coverage probes.
    pub coverage_probes: usize,
    /// Number of comparison sites.
    pub cmp_sites: usize,
    /// Dictionary of byte strings that mutations insert into inputs.
    pub tokens: Vec<Vec<u8>>,
    /// Initial corpus.
    pub seeds: Vec<Vec<Vec<u8>>>,
    /// Upper bound on each generated input's length, in bytes.
    pub max_input_len: usize,
    /// Seed for the engine's random number generator. `None` seeds from the clock.
    pub rng_seed: Option<u64>,
}

/// How the target finished running the inputs.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Outcome {
    /// No issues. Maps to [`ExitKind::Ok`](libafl::executors::ExitKind::Ok).
    Ok,
    /// A crash. Maps to [`ExitKind::Crash`](libafl::executors::ExitKind::Crash).
    Crash,
    /// The execution timed out. Maps to [`ExitKind::Timeout`](libafl::executors::ExitKind::Timeout).
    Timeout,
}

/// What the engine did with the inputs once their outcome was reported.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Verdict {
    /// It was not interesting.
    None,
    /// It reached new coverage and was added to the corpus.
    Corpus,
    /// It triggered the objective (a crash or timeout) and was added to the solutions.
    Solution,
}

/// The engine's progress so far.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Stats {
    /// Inputs in the corpus, seeds included.
    pub corpus: usize,
    /// Inputs that triggered the objective (crashes and timeouts).
    pub solutions: usize,
    /// Inputs whose outcome has been reported.
    pub executions: u64,
}

/// Why an engine call failed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Error {
    /// The configuration was rejected.
    InvalidConfig(String),
    /// A call was out of protocol (see [`Engine`]).
    Protocol(&'static str),
    /// The driver reported an error.
    Engine(String),
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::InvalidConfig(msg) => write!(f, "invalid engine config: {msg}"),
            Error::Protocol(msg) => write!(f, "engine protocol error: {msg}"),
            Error::Engine(msg) => write!(f, "engine error: {msg}"),
        }
    }
}

impl std::error::Error for Error {}

/// A fuzzing engine.
///
/// # Protocol
///
/// The caller runs inputs between two calls, in this order:
///
/// 1. [`Engine::next`] hands out inputs, which are then pending.
/// 2. The caller runs them.
/// 3. [`Engine::report`] scores the pending inputs' outcome.
///
/// A call out of this order returns [`Error::Protocol`].
pub struct Engine {
    inner: Box<dyn Driver>,
}

impl Engine {
    /// Create an engine with a new coverage map.
    pub fn new(config: Config) -> Result<Self, Error> {
        if config.coverage_probes == 0 {
            return Err(Error::InvalidConfig(
                "coverage_probes must be at least 1".into(),
            ));
        }
        if config.max_input_len == 0 {
            return Err(Error::InvalidConfig(
                "max_input_len must be at least 1".into(),
            ));
        }
        let Some(seed) = config.seeds.first() else {
            return Err(Error::InvalidConfig(
                "seeds must have at least 1 seed".into(),
            ));
        };
        let inputs = seed.len();
        if inputs == 0 || config.seeds.iter().any(|seed| seed.len() != inputs) {
            return Err(Error::InvalidConfig(
                "seeds must have the same number of inputs, at least 1".into(),
            ));
        }
        // One counter per probe + the entry counter (Why? See `Engine::next`).
        let counters = coverage::init(config.coverage_probes + 1);
        cmplog::init(config.cmp_sites);
        Ok(Self {
            // TODO: drivers will eventually be configurable via experimental flags.
            inner: crate::drivers::libafl::build(config, counters)?,
        })
    }

    /// Hand out the next inputs to run. They stay pending until [`Engine::report`].
    ///
    /// The coverage map is reset just before, so run the inputs right away.
    pub fn next(&mut self) -> Result<Vec<Vec<u8>>, Error> {
        if self.inner.awaiting_outcome() {
            return Err(Error::Protocol("the pending inputs must be reported first"));
        }
        coverage::reset();
        // HACK: The last counter marks that an execution reached the target, as the counter at the start of
        // a C harness does, since C harnesses are instrumented with the code they fuzz. Our fuzz test body
        // isn't, so an execution that calls no instrumented code would otherwise cover nothing. LibAFL's
        // power schedule weighs entries by how much they cover, and rejects an entry that covers nothing.
        coverage::hit(coverage::len() - 1);
        self.inner.next()
    }

    /// Report the pending inputs' outcome and get the verdict on them.
    pub fn report(&mut self, outcome: Outcome) -> Result<Verdict, Error> {
        if !self.inner.awaiting_outcome() {
            return Err(Error::Protocol(
                "an outcome was given but no inputs are pending",
            ));
        }
        self.inner.report(outcome)
    }

    /// Progress statistics.
    pub fn stats(&self) -> Stats {
        self.inner.stats()
    }
}

/// Driver contract.
pub(crate) trait Driver: Send {
    /// Score the pending inputs' execution.
    fn report(&mut self, outcome: Outcome) -> Result<Verdict, Error>;
    /// Hand out the next inputs. They stay pending until reported.
    fn next(&mut self) -> Result<Vec<Vec<u8>>, Error>;
    /// See [`Engine::stats`].
    fn stats(&self) -> Stats;
    /// Whether inputs have been handed out and not reported yet.
    fn awaiting_outcome(&self) -> bool;
}

#[cfg(test)]
mod tests {
    use std::sync::{Arc, Mutex, MutexGuard};

    use super::*;
    use crate::test::support::lock_map;

    /// Config with an empty seed and a clock-seeded RNG.
    fn base(coverage_probes: usize, max_input_len: usize) -> Config {
        Config {
            coverage_probes,
            cmp_sites: 0,
            tokens: Vec::new(),
            seeds: vec![vec![Vec::new()]],
            max_input_len,
            rng_seed: None,
        }
    }

    #[test]
    fn rejects_invalid_config() {
        assert!(matches!(
            Engine::new(base(0, 4096)),
            Err(Error::InvalidConfig(_))
        ));
        assert!(matches!(
            Engine::new(base(8, 0)),
            Err(Error::InvalidConfig(_))
        ));
        assert!(matches!(
            Engine::new(Config {
                seeds: Vec::new(),
                ..base(8, 4096)
            }),
            Err(Error::InvalidConfig(_))
        ));
    }

    #[test]
    fn rejects_seeds_without_inputs_or_with_different_numbers_of_them() {
        let seeded = |seeds: Vec<Vec<Vec<u8>>>| {
            Engine::new(Config {
                seeds,
                ..base(8, 4096)
            })
        };
        assert!(matches!(seeded(vec![vec![]]), Err(Error::InvalidConfig(_))));
        assert!(matches!(
            seeded(vec![
                vec![b"a".to_vec()],
                vec![b"b".to_vec(), b"c".to_vec()]
            ]),
            Err(Error::InvalidConfig(_))
        ));
    }

    /// A driver call, as recorded by `CallRecordingDriver`.
    #[derive(Debug, PartialEq)]
    enum Call {
        Report(Outcome),
        Next,
    }

    /// Every call a `CallRecordingDriver` receives, shared with the test.
    type Calls = Arc<Mutex<Vec<Call>>>;

    /// Mock driver that records every call it receives.
    struct CallRecordingDriver {
        calls: Calls,
        pending: bool,
    }

    impl Driver for CallRecordingDriver {
        fn report(&mut self, outcome: Outcome) -> Result<Verdict, Error> {
            self.calls.lock().unwrap().push(Call::Report(outcome));
            self.pending = false;
            Ok(Verdict::None)
        }

        fn next(&mut self) -> Result<Vec<Vec<u8>>, Error> {
            self.calls.lock().unwrap().push(Call::Next);
            self.pending = true;
            Ok(vec![Vec::new()])
        }

        fn stats(&self) -> Stats {
            Stats::default()
        }

        fn awaiting_outcome(&self) -> bool {
            self.pending
        }
    }

    /// An engine around a `CallRecordingDriver`, plus a handle to the calls the driver receives.
    fn call_recording_engine() -> (MutexGuard<'static, ()>, Engine, Calls) {
        let guard = lock_map();
        coverage::init(8);
        let calls = Arc::new(Mutex::new(Vec::new()));
        let engine = Engine {
            inner: Box::new(CallRecordingDriver {
                calls: calls.clone(),
                pending: false,
            }),
        };
        (guard, engine, calls)
    }

    #[test]
    fn report_requires_pending_inputs() {
        let (_lock, mut engine, calls) = call_recording_engine();
        assert_eq!(
            engine.report(Outcome::Ok),
            Err(Error::Protocol(
                "an outcome was given but no inputs are pending"
            ))
        );
        assert!(
            calls.lock().unwrap().is_empty(),
            "driver must not be called"
        );
    }

    #[test]
    fn next_requires_the_pending_inputs_to_be_reported() {
        let (_lock, mut engine, calls) = call_recording_engine();
        engine.next().unwrap();
        assert_eq!(
            engine.next(),
            Err(Error::Protocol("the pending inputs must be reported first"))
        );
        assert_eq!(*calls.lock().unwrap(), vec![Call::Next]);
    }

    #[test]
    fn protocol_errors_leave_the_pending_inputs_reportable() {
        let (_lock, mut engine, calls) = call_recording_engine();
        engine.next().unwrap();
        assert!(engine.next().is_err());
        engine.report(Outcome::Crash).unwrap();
        engine.next().unwrap();
        assert_eq!(
            *calls.lock().unwrap(),
            vec![Call::Next, Call::Report(Outcome::Crash), Call::Next]
        );
    }

    /// Mock driver that records the value of probe 0 at the moment its `report` runs.
    struct MapReadingDriver {
        seen: Arc<Mutex<Vec<u8>>>,
        pending: bool,
    }

    impl Driver for MapReadingDriver {
        fn report(&mut self, _outcome: Outcome) -> Result<Verdict, Error> {
            self.seen.lock().unwrap().push(coverage::get(0));
            self.pending = false;
            Ok(Verdict::None)
        }

        fn next(&mut self) -> Result<Vec<Vec<u8>>, Error> {
            self.pending = true;
            Ok(vec![Vec::new()])
        }

        fn stats(&self) -> Stats {
            Stats::default()
        }

        fn awaiting_outcome(&self) -> bool {
            self.pending
        }
    }

    #[test]
    fn next_resets_the_map_and_report_reads_it_untouched() {
        let _lock = lock_map();
        coverage::init(8);
        let seen = Arc::new(Mutex::new(Vec::new()));
        let mut engine = Engine {
            inner: Box::new(MapReadingDriver {
                seen: seen.clone(),
                pending: false,
            }),
        };

        coverage::hit(0);
        engine.next().unwrap();
        assert_eq!(coverage::get(0), 0, "next reset the map");
        assert_eq!(coverage::get(7), 1, "and marked the entry");

        coverage::hit(0);
        engine.report(Outcome::Ok).unwrap();
        assert_eq!(
            *seen.lock().unwrap(),
            vec![1],
            "the driver read the execution's hits"
        );
    }

    #[test]
    fn new_allocates_a_counter_per_coverage_probe_and_one_for_the_entry() {
        let _lock = lock_map();
        let _engine = Engine::new(base(16, 4096)).unwrap();
        assert_eq!(coverage::get(15), 0, "the last probe is inside the map");
        assert_eq!(coverage::get(16), 0, "and the entry after it");
        assert!(!coverage::hit(17), "the map ends after the entry");
    }
}

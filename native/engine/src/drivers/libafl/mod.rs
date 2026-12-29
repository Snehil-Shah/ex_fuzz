//! The LibAFL driver.
//!
//! LibAFL hands out one execution's inputs at a time and the caller runs them,
//! and each round follows AFL++'s stages on one corpus entry.
//!
//! Ref: <https://github.com/AFLplusplus/AFLplusplus/blob/stable/docs/afl-fuzz_approach.md>

mod calibration;
mod mutational;
mod penalty;

use std::{
    collections::VecDeque,
    sync::atomic::{AtomicU8, Ordering::Relaxed},
};

use libafl::{
    HasMetadata, HasNamedMetadata, StdFuzzer,
    corpus::{Corpus, CorpusId, InMemoryCorpus},
    events::NopEventManager,
    executors::ExitKind,
    feedback_or_fast,
    feedbacks::{CrashFeedback, MapIndexesMetadata, MaxMapFeedback, TimeoutFeedback},
    fuzzer::{ExecuteInputResult, ExecutionProcessor, HasScheduler},
    inputs::{BytesInput, MultipartInput},
    mutators::{
        HavocScheduledMutator, I2SRandReplace, Mutator, Tokens, havoc_mutations, tokens_mutations,
    },
    observers::{
        CanTrack, CmpMap, CmpValues, CmpValuesMetadata, CmplogBytes, HitcountsMapObserver,
        ObserversTuple, StdMapObserver,
    },
    schedulers::{MinimizerScheduler, Scheduler, StdWeightedScheduler, powersched::PowerSchedule},
    state::{HasCorpus, HasExecutions, HasMaxSize, HasRand, HasSolutions, StdState},
};
use libafl_bolts::{
    Named, current_nanos,
    rands::StdRand,
    tuples::{Merge, tuple_list},
};

use self::calibration::CalibrationStage;
use self::mutational::{Iterations, MutationalStage};
use self::penalty::LenTimePenalty;
use crate::cmplog::{self, Operands};
use crate::fuzzer::{Config, Driver, Error, Outcome, Stats, Verdict};

impl From<Outcome> for ExitKind {
    fn from(outcome: Outcome) -> Self {
        match outcome {
            Outcome::Ok => ExitKind::Ok,
            Outcome::Crash => ExitKind::Crash,
            Outcome::Timeout => ExitKind::Timeout,
        }
    }
}

impl From<libafl::Error> for Error {
    fn from(e: libafl::Error) -> Self {
        Error::Engine(e.to_string())
    }
}

/// A trace execution's comparison log, read by LibAFL as a [`CmpMap`].
#[derive(Debug)]
struct CmpLog(Vec<cmplog::Site>);

impl CmpMap for CmpLog {
    fn len(&self) -> usize {
        self.0.len()
    }

    fn executions_for(&self, idx: usize) -> usize {
        self.0[idx].hits
    }

    fn usable_executions_for(&self, idx: usize) -> usize {
        self.0[idx].values.len()
    }

    fn values_of(&self, idx: usize, execution: usize) -> Option<CmpValues> {
        self.0[idx].values.get(execution).and_then(cmp_values)
    }

    fn reset(&mut self) -> Result<(), libafl::Error> {
        self.0.clear();
        Ok(())
    }
}

/// `operands` as LibAFL's [`CmpValues`], or `None` if there is nothing to replace.
fn cmp_values(operands: &Operands) -> Option<CmpValues> {
    Some(match *operands {
        Operands::Bytes(ref left, ref right) => {
            // NOTE: `I2SRandReplace` settles for a shared first byte (`"tpye"` vs `"type"` writes `t` over `t`).
            // Hence, we trim to only the differing bytes before replacement.
            let (left, right) = trim(left, right);
            if left.is_empty() || right.is_empty() {
                return None;
            }
            CmpValues::Bytes((cmplog_bytes(left), cmplog_bytes(right)))
        }
        Operands::Integers {
            left,
            right,
            left_is_const,
        } => match left.max(right) {
            n if n <= u8::MAX.into() => CmpValues::U8((left as u8, right as u8, left_is_const)),
            n if n <= u16::MAX.into() => CmpValues::U16((left as u16, right as u16, left_is_const)),
            n if n <= u32::MAX.into() => CmpValues::U32((left as u32, right as u32, left_is_const)),
            _ => CmpValues::U64((left, right, left_is_const)),
        },
    })
}

/// Both byte strings without their common prefix and suffix.
fn trim<'a>(left: &'a [u8], right: &'a [u8]) -> (&'a [u8], &'a [u8]) {
    let prefix = left.iter().zip(right).take_while(|(a, b)| a == b).count();
    let (left, right) = (&left[prefix..], &right[prefix..]);
    let suffix = left
        .iter()
        .rev()
        .zip(right.iter().rev())
        .take_while(|(a, b)| a == b)
        .count();
    (&left[..left.len() - suffix], &right[..right.len() - suffix])
}

fn cmplog_bytes(bytes: &[u8]) -> CmplogBytes {
    let len = bytes.len().min(32);
    let mut buf = [0; 32];
    buf[..len].copy_from_slice(&bytes[..len]);
    CmplogBytes::from_buf_and_len(buf, len as u8)
}

/// Where the current round is.
#[derive(Debug, Clone, Copy)]
enum Round {
    /// Between rounds.
    Idle,
    /// This entry is being calibrated.
    Calibrate(CorpusId),
    /// This entry is due for its trace execution.
    Trace(CorpusId),
    /// The I2S stage is mutating this entry.
    I2s(CorpusId),
    /// The power stage is mutating this entry.
    Power(CorpusId),
}

/// The coverage map's name, which its feedback's metadata is stored under.
const MAP_NAME: &str = "coverage";

/// An execution's inputs, keyed by position.
type Inputs = MultipartInput<BytesInput, usize>;

/// `inputs` as [`Inputs`].
fn to_inputs(inputs: Vec<Vec<u8>>) -> Inputs {
    Inputs::new(
        inputs
            .into_iter()
            .map(BytesInput::new)
            .enumerate()
            .collect(),
    )
}

/// LibAFL's `IndexesLenTimeMinimizerScheduler`, with [`LenTimePenalty`].
type IndexesLenTimeMinimizerScheduler<CS, O> =
    MinimizerScheduler<CS, LenTimePenalty, Inputs, MapIndexesMetadata, O>;

/// A scheduler whose entry weights can be rebuilt.
trait RefreshWeights<S> {
    /// Rebuild the weights from each entry's current data.
    fn refresh_weights(&self, state: &mut S) -> Result<(), libafl::Error>;
}

impl<C, O, M, S> RefreshWeights<S>
    for IndexesLenTimeMinimizerScheduler<StdWeightedScheduler<C, O>, M>
where
    C: Named,
    M: CanTrack,
    S: HasCorpus<Inputs> + HasMetadata,
{
    fn refresh_weights(&self, state: &mut S) -> Result<(), libafl::Error> {
        self.base().create_alias_table(state)
    }
}

/// The engine's LibAFL parts, plus the state needed to drive the stages step by step.
struct LibAflDriver<Z, S, EM, OT, HM, IM> {
    /// Scheduler, feedback and objective.
    /// Maps to [`StdFuzzer`] (built in [`build`]).
    fuzzer: Z,
    /// RNG, corpus, solutions, execution count and metadata.
    /// Maps to [`StdState`].
    state: S,
    /// Event manager. A no-op for now (no stats reporting or multi-process sync).
    /// Maps to [`NopEventManager`].
    mgr: EM,
    /// The coverage map observer.
    /// Maps to a one-element tuple of [`HitcountsMapObserver`] over a [`StdMapObserver`].
    observers: OT,
    /// The power stage: havoc and token mutations.
    /// Maps to `StdPowerMutationalStage`.
    power: MutationalStage<HM>,
    /// The input-to-state stage, replacing logged comparison operands.
    /// Maps to `StdMutationalStage` with [`I2SRandReplace`].
    i2s: MutationalStage<IM>,
    /// The coverage map.
    map: &'static [AtomicU8],
    /// The current entry's calibration.
    calibration: CalibrationStage,
    /// Whether calibration times executions by the clock.
    timed: bool,
    /// Number of comparison sites.
    cmp_sites: usize,
    /// Seeds not yet run. `next` hands out the front one, `report` pops it once done.
    seeds: VecDeque<Inputs>,
    /// Input handed out by the last `next`, awaiting its outcome.
    pending: Option<Inputs>,
    /// Where the current round is.
    round: Round,
}

// SAFETY: two parts aren't `Send`. The coverage observer's pointer to the map, which `coverage::init`
// leaks and never frees. And LibAFL's metadata maps, whose `dyn SerdeAny` values only hold owned data.
unsafe impl<Z, S, EM, OT, HM, IM> Send for LibAflDriver<Z, S, EM, OT, HM, IM> {}

impl<Z, S, EM, OT, HM, IM> Driver for LibAflDriver<Z, S, EM, OT, HM, IM>
where
    Z: ExecutionProcessor<EM, Inputs, OT, S> + HasScheduler<Inputs, S>,
    <Z as HasScheduler<Inputs, S>>::Scheduler: RefreshWeights<S>,
    HM: Mutator<Inputs, S>,
    IM: Mutator<Inputs, S>,
    S: HasCorpus<Inputs>
        + HasSolutions<Inputs>
        + HasExecutions
        + HasMetadata
        + HasNamedMetadata
        + HasRand,
    OT: ObserversTuple<Inputs, S>,
{
    /// Hand the finished execution to LibAFL and work out what it did with the inputs.
    fn report(&mut self, outcome: Outcome) -> Result<Verdict, Error> {
        let inputs = self
            .pending
            .take()
            .expect("Engine::report checks the protocol against awaiting_outcome()");
        *self.state.executions_mut() += 1;

        let corpus_before = self.state.corpus().count();
        let solutions_before = self.state.solutions().count();
        let exit_kind = outcome.into();

        // Bucket the hit counts via the observers' post-execution hook.
        self.observers
            .post_exec_all(&mut self.state, &inputs, &exit_kind)?;

        // Trace and calibration executions are only judged when they fail.
        match self.round {
            Round::Trace(id) => {
                // Log the comparisons for I2S, as `StdCmpObserver::post_exec` does.
                self.state
                    .metadata_or_insert_with(CmpValuesMetadata::new)
                    .add_from(self.cmp_sites, &mut CmpLog(cmplog::take()));
                let verdict = self.judge_failure(&inputs, exit_kind)?;
                self.start_i2s(id)?;
                return Ok(verdict);
            }
            Round::Calibrate(id) => {
                let verdict = self.judge_failure(&inputs, exit_kind)?;
                self.calibrate(id, exit_kind)?;
                return Ok(verdict);
            }
            _ => {}
        }

        let added = self.evaluate(&inputs, exit_kind)?;
        let seed = self.seeds.pop_front().is_some();
        if !seed {
            match self.round {
                Round::I2s(_) => self.i2s.post_exec(&mut self.state, added)?,
                _ => self.power.post_exec(&mut self.state, added)?,
            }
        }

        Ok(if self.state.solutions().count() > solutions_before {
            Verdict::Solution
        } else if !seed && self.state.corpus().count() > corpus_before {
            Verdict::Corpus
        } else {
            Verdict::None
        })
    }

    /// Hand out the next seed, or the next inputs of the current round.
    fn next(&mut self) -> Result<Vec<Vec<u8>>, Error> {
        let inputs = match self.seeds.front() {
            Some(seed) => seed.clone(),
            None => self.next_inputs()?,
        };
        let parts = inputs
            .parts()
            .iter()
            .map(|(_, part)| part.as_ref().clone())
            .collect();
        self.pending = Some(inputs);
        Ok(parts)
    }

    /// Read the counts from LibAFL's state.
    fn stats(&self) -> Stats {
        Stats {
            corpus: self.state.corpus().count(),
            solutions: self.state.solutions().count(),
            executions: *self.state.executions(),
        }
    }

    fn awaiting_outcome(&self) -> bool {
        self.pending.is_some()
    }
}

impl<Z, S, EM, OT, HM, IM> LibAflDriver<Z, S, EM, OT, HM, IM>
where
    OT: ObserversTuple<Inputs, S>,
    Z: ExecutionProcessor<EM, Inputs, OT, S> + HasScheduler<Inputs, S>,
    <Z as HasScheduler<Inputs, S>>::Scheduler: RefreshWeights<S>,
    HM: Mutator<Inputs, S>,
    IM: Mutator<Inputs, S>,
    S: HasCorpus<Inputs>
        + HasSolutions<Inputs>
        + HasExecutions
        + HasMetadata
        + HasNamedMetadata
        + HasRand,
{
    /// Add an execution's inputs to the corpus if they reached new coverage,
    /// or to the solutions if they failed.
    fn evaluate(
        &mut self,
        inputs: &Inputs,
        exit_kind: ExitKind,
    ) -> Result<Option<CorpusId>, Error> {
        // Count their path for the power schedule.
        self.fuzzer
            .scheduler_mut()
            .on_evaluation(&mut self.state, inputs, &self.observers)?;
        let (_result, added) = self.fuzzer.evaluate_execution(
            &mut self.state,
            &mut self.mgr,
            inputs,
            &self.observers,
            &exit_kind,
            true,
        )?;
        Ok(added)
    }

    /// Judge a failed execution against the objective.
    fn judge_failure(&mut self, inputs: &Inputs, exit_kind: ExitKind) -> Result<Verdict, Error> {
        if exit_kind == ExitKind::Ok {
            return Ok(Verdict::None);
        }
        let result = self.fuzzer.check_results(
            &mut self.state,
            &mut self.mgr,
            inputs,
            &self.observers,
            &exit_kind,
        )?;
        if !matches!(result, ExecuteInputResult::Solution) {
            return Ok(Verdict::None);
        }
        self.fuzzer.process_execution(
            &mut self.state,
            &mut self.mgr,
            inputs,
            &result,
            &exit_kind,
            &self.observers,
        )?;
        Ok(Verdict::Solution)
    }

    /// Get the next inputs of the current round, starting a new round when needed.
    fn next_inputs(&mut self) -> Result<Inputs, Error> {
        loop {
            match self.round {
                Round::Idle => {
                    let id = self.fuzzer.scheduler_mut().next(&mut self.state)?;
                    // An entry is calibrated the first time it's picked.
                    if self.state.corpus().get(id)?.borrow().scheduled_count() == 0 {
                        self.calibration.start();
                        self.round = Round::Calibrate(id);
                    } else {
                        self.start_trace(id)?;
                    }
                }
                Round::Calibrate(id) => {
                    let inputs = self.state.corpus().cloned_input_for_id(id)?;
                    self.calibration.handed_out(self.timed);
                    return Ok(inputs);
                }
                Round::Trace(id) => {
                    cmplog::enable();
                    return Ok(self.state.corpus().cloned_input_for_id(id)?);
                }
                Round::I2s(id) => match self.i2s.next(&mut self.state)? {
                    Some(inputs) => return Ok(inputs),
                    None => self.start_power(id)?,
                },
                Round::Power(id) => match self.power.next(&mut self.state)? {
                    Some(inputs) => return Ok(inputs),
                    None => self.end_round(id)?,
                },
            }
        }
    }

    /// Record a calibration execution of entry `id`, and move on after the last.
    fn calibrate(&mut self, id: CorpusId, exit_kind: ExitKind) -> Result<(), Error> {
        let map: Vec<u8> = self.map.iter().map(|count| count.load(Relaxed)).collect();
        if !self.calibration.report(&mut self.state, &map, exit_kind) {
            return Ok(());
        }
        self.calibration.finish(&mut self.state, id, &map)?;

        // NOTE: The scheduler only rebuilds its weights when an entry is added, which is before the entry is
        // calibrated, so it would keep a placeholder weight until the next one. Hence, we rebuild them now.
        self.fuzzer.scheduler().refresh_weights(&mut self.state)?;
        self.start_trace(id)
    }

    /// Start the trace execution on corpus entry `id`, or havoc when there are no comparisons to trace.
    fn start_trace(&mut self, id: CorpusId) -> Result<(), Error> {
        if self.cmp_sites == 0 {
            return self.start_power(id);
        }
        self.round = Round::Trace(id);
        Ok(())
    }

    /// End the round on corpus entry `id`, counting it as scheduled.
    fn end_round(&mut self, id: CorpusId) -> Result<(), Error> {
        let mut testcase = self.state.corpus().get(id)?.borrow_mut();
        let scheduled = testcase.scheduled_count();
        testcase.set_scheduled_count(scheduled + 1);
        drop(testcase);
        self.round = Round::Idle;
        Ok(())
    }

    /// Start the I2S stage on corpus entry `id`.
    fn start_i2s(&mut self, id: CorpusId) -> Result<(), Error> {
        self.i2s.start(&mut self.state, id)?;
        self.round = Round::I2s(id);
        Ok(())
    }

    /// Start the power stage on corpus entry `id`.
    fn start_power(&mut self, id: CorpusId) -> Result<(), Error> {
        self.power.start(&mut self.state, id)?;
        self.round = Round::Power(id);
        Ok(())
    }
}

/// Assemble the LibAFL parts for a validated `config`, observing the engine's `counters`.
pub(crate) fn build(
    config: Config,
    counters: &'static [AtomicU8],
) -> Result<Box<dyn Driver>, Error> {
    // SAFETY: the pointer is valid for `counters.len()` bytes for the rest of the program,
    // since the map is leaked, never freed. `AtomicU8` has the same layout as `u8`.
    let map = unsafe {
        StdMapObserver::from_mut_ptr(
            MAP_NAME,
            counters.as_ptr().cast::<u8>().cast_mut(),
            counters.len(),
        )
    };
    // Bucket the counts, so a loop running one more time isn't new coverage,
    // and track which entries each execution's inputs cover, for the scheduler's minimizer.
    let observer = HitcountsMapObserver::new(map).track_indices();
    let mut feedback = MaxMapFeedback::new(&observer);
    // An execution is a bug if it crashed or timed out.
    let mut objective = feedback_or_fast!(CrashFeedback::new(), TimeoutFeedback::new());
    let rng = StdRand::with_seed(config.rng_seed.unwrap_or_else(current_nanos));
    let mut state = StdState::new(
        rng,
        InMemoryCorpus::<Inputs>::new(),
        InMemoryCorpus::<Inputs>::new(),
        &mut feedback,
        &mut objective,
    )?;
    state.set_max_size(config.max_input_len);
    if !config.tokens.is_empty() {
        state.add_metadata(Tokens::from(config.tokens));
    }

    let seeds: VecDeque<Inputs> = config.seeds.into_iter().map(to_inputs).collect();

    let scheduler = IndexesLenTimeMinimizerScheduler::new(
        &observer,
        StdWeightedScheduler::with_schedule(&mut state, &observer, Some(PowerSchedule::explore())),
    );
    let fuzzer = StdFuzzer::new(scheduler, feedback, objective);
    let power = MutationalStage::new(
        HavocScheduledMutator::new(havoc_mutations().merge(tokens_mutations())),
        Iterations::Power,
    );
    let i2s = MutationalStage::new(
        HavocScheduledMutator::new(tuple_list!(I2SRandReplace::new())),
        Iterations::Random,
    );
    Ok(Box::new(LibAflDriver {
        fuzzer,
        state,
        mgr: NopEventManager::new(),
        observers: tuple_list!(observer),
        power,
        i2s,
        map: counters,
        calibration: CalibrationStage::default(),
        timed: config.rng_seed.is_none(),
        cmp_sites: config.cmp_sites,
        seeds,
        pending: None,
        round: Round::Idle,
    }))
}

#[cfg(test)]
mod tests {
    use std::{thread, time::Duration};

    use libafl::stages::mutational::DEFAULT_MUTATIONAL_MAX_ITERATIONS;
    use libafl_bolts::ToSlice;

    use super::*;
    use crate::coverage;
    use crate::test::support::lock_map;

    /// Executions of a fresh entry's calibration, as `calibration.rs` sets them.
    const CALIBRATION_EXECS: usize = 4;

    fn config() -> Config {
        Config {
            coverage_probes: 8,
            cmp_sites: 0,
            tokens: Vec::new(),
            seeds: vec![vec![b"AAAA".to_vec()]],
            max_input_len: 4096,
            rng_seed: Some(42),
        }
    }

    /// Hand out the next inputs with the map reset and the entry marked, as `Engine::next` does.
    fn next(driver: &mut Box<dyn Driver>) -> Vec<Vec<u8>> {
        coverage::reset();
        coverage::hit(coverage::len() - 1);
        driver.next().unwrap()
    }

    #[test]
    fn awaiting_outcome_follows_the_pending_inputs() {
        let _lock = lock_map();
        let mut driver = build(config(), coverage::init(8)).unwrap();
        assert!(!driver.awaiting_outcome(), "nothing handed out yet");
        next(&mut driver);
        assert!(driver.awaiting_outcome(), "inputs are out");
        driver.report(Outcome::Ok).unwrap();
        assert!(!driver.awaiting_outcome(), "the inputs were reported");
    }

    #[test]
    #[should_panic(expected = "Engine::report checks the protocol")]
    fn out_of_protocol_call_is_unreachable() {
        // `Engine` rejects this call before it reaches the driver.
        let _lock = lock_map();
        let mut driver = build(config(), coverage::init(8)).unwrap();
        let _ = driver.report(Outcome::Ok);
    }

    #[test]
    fn keeps_producing_inputs_across_many_rounds() {
        // A round yields at most DEFAULT_MUTATIONAL_MAX_ITERATIONS inputs, so this many steps
        // crosses at least 10 round boundaries (`deinit`, then `init` of the next round).
        let _lock = lock_map();
        let mut driver = build(config(), coverage::init(8)).unwrap();
        for _ in 0..10 * DEFAULT_MUTATIONAL_MAX_ITERATIONS {
            next(&mut driver);
            driver.report(Outcome::Ok).unwrap();
        }
    }

    /// A driver seeded with `seeds` of one input.
    fn seeded(seeds: &[&[u8]]) -> Box<dyn Driver> {
        let seeds = seeds.iter().map(|seed| vec![seed.to_vec()]).collect();
        build(Config { seeds, ..config() }, coverage::init(8)).unwrap()
    }

    /// Run inputs that end with `outcome`. Returns the inputs and their verdict.
    fn run(driver: &mut Box<dyn Driver>, outcome: Outcome) -> (Vec<Vec<u8>>, Verdict) {
        let inputs = next(driver);
        (inputs, driver.report(outcome).unwrap())
    }

    #[test]
    fn seeds_run_first_as_they_are_and_in_order() {
        let _lock = lock_map();
        let mut driver = seeded(&[b"one", b"two", b"three"]);
        for seed in [&b"one"[..], b"two", b"three"] {
            assert_eq!(run(&mut driver, Outcome::Ok).0, [seed]);
        }
    }

    #[test]
    fn hands_out_a_seeds_inputs_in_order() {
        let _lock = lock_map();
        let seeds = vec![vec![b"one".to_vec(), b"two".to_vec()]];
        let mut driver = build(Config { seeds, ..config() }, coverage::init(8)).unwrap();
        assert_eq!(run(&mut driver, Outcome::Ok).0, [b"one", b"two"]);
    }

    #[test]
    fn mutations_keep_the_number_of_inputs_each_within_max_input_len() {
        let _lock = lock_map();
        let seeds = vec![vec![b"one".to_vec(), b"two".to_vec()]];
        let mut driver = build(
            Config {
                seeds,
                max_input_len: 16,
                ..config()
            },
            coverage::init(8),
        )
        .unwrap();
        for _ in 0..10 * DEFAULT_MUTATIONAL_MAX_ITERATIONS {
            let (inputs, _verdict) = run(&mut driver, Outcome::Ok);
            assert_eq!(inputs.len(), 2);
            assert!(inputs.iter().all(|input| input.len() <= 16), "{inputs:?}");
        }
    }

    #[test]
    fn seeds_join_the_corpus_only_with_new_coverage_without_being_new_finds() {
        let _lock = lock_map();
        let mut driver = seeded(&[b"one", b"two", b"three"]);
        assert_eq!(
            driver.stats().corpus,
            0,
            "nothing is in the corpus before it has run"
        );

        let verdicts = [
            run_reaching(&mut driver, &[0]),
            run_reaching(&mut driver, &[0, 1]),
            run_reaching(&mut driver, &[1]),
        ];

        assert_eq!(verdicts, [Verdict::None; 3], "a seed is not a new find");
        assert_eq!(driver.stats().corpus, 2, "the third reached nothing new");
    }

    #[test]
    fn a_failing_seed_is_a_solution() {
        let _lock = lock_map();
        let mut driver = seeded(&[b"one"]);
        assert_eq!(run(&mut driver, Outcome::Crash).1, Verdict::Solution);
        assert_eq!(driver.stats().solutions, 1);
        assert_eq!(
            driver.stats().corpus,
            0,
            "a failing seed is not a corpus entry"
        );
    }

    #[test]
    fn rounds_start_once_every_seed_has_run() {
        let _lock = lock_map();
        let mut driver = seeded(&[b"one", b"two"]);
        run_reaching(&mut driver, &[0]);
        run_reaching(&mut driver, &[1]);
        assert_eq!(driver.stats().corpus, 2);

        let inputs = run(&mut driver, Outcome::Ok).0;
        assert!(
            inputs == [b"one"] || inputs == [b"two"],
            "calibrating an entry"
        );
        assert_eq!(driver.stats().executions, 3);
    }

    /// Run the only seed and its calibration, so the next inputs are past calibration.
    fn run_the_seed(driver: &mut Box<dyn Driver>) {
        for _ in 0..=CALIBRATION_EXECS {
            run(driver, Outcome::Ok);
        }
    }

    /// The number of times the only seed, `seed`, is calibrated.
    fn calibration_execs(driver: &mut Box<dyn Driver>, seed: &[u8]) -> usize {
        run_reaching(driver, &[0]);
        let mut execs = 0;
        loop {
            let inputs = next(driver);
            if inputs != [seed] {
                return execs;
            }
            coverage::hit(0);
            assert_eq!(driver.report(Outcome::Ok).unwrap(), Verdict::None);
            execs += 1;
        }
    }

    #[test]
    fn an_entry_is_first_calibrated_by_executions_of_it() {
        let _lock = lock_map();
        let mut driver = seeded(&[b"a seed long enough for havoc to change it"]);
        assert_eq!(
            calibration_execs(&mut driver, b"a seed long enough for havoc to change it"),
            CALIBRATION_EXECS
        );
    }

    #[test]
    fn failing_calibration_executions_are_solutions() {
        let _lock = lock_map();
        let mut driver = seeded(&[b"AAAA"]);
        run(&mut driver, Outcome::Ok);

        assert_eq!(
            run(&mut driver, Outcome::Crash),
            (vec![b"AAAA".to_vec()], Verdict::Solution)
        );
        assert_eq!(
            run(&mut driver, Outcome::Timeout),
            (vec![b"AAAA".to_vec()], Verdict::Solution)
        );
        assert_eq!(driver.stats().solutions, 2);
    }

    /// Run inputs that hit each of `probes` once. Returns their verdict.
    fn run_reaching(driver: &mut Box<dyn Driver>, probes: &[usize]) -> Verdict {
        next(driver);
        for &probe in probes {
            coverage::hit(probe);
        }
        driver.report(Outcome::Ok).unwrap()
    }

    #[test]
    fn an_entry_is_calibrated_only_the_first_time_it_is_picked() {
        let _lock = lock_map();
        let seed = b"a seed long enough for havoc to change it";
        let mut driver = seeded(&[seed]);
        run(&mut driver, Outcome::Ok);
        // Enough inputs for several rounds on the only entry. Havoc can also yield
        // the seed unchanged, but not as many times in a row as calibration.
        let unchanged: Vec<bool> = (0..10 * DEFAULT_MUTATIONAL_MAX_ITERATIONS)
            .map(|_| run(&mut driver, Outcome::Ok).0 == [seed])
            .collect();
        let calibrations = unchanged
            .windows(CALIBRATION_EXECS)
            .filter(|execs| execs.iter().all(|&unchanged| unchanged))
            .count();
        assert_eq!(calibrations, 1);
    }

    /// The inputs handed out when executions of the seed `slow` take longer than the others.
    fn inputs_with_slow_seed(slow: &[u8]) -> Vec<Vec<Vec<u8>>> {
        let mut driver = seeded(&[b"one", b"two"]);
        run_reaching(&mut driver, &[0]);
        run_reaching(&mut driver, &[1]);
        (0..10 * DEFAULT_MUTATIONAL_MAX_ITERATIONS)
            .map(|_| {
                let inputs = next(&mut driver);
                if inputs == [slow] {
                    thread::sleep(Duration::from_millis(5));
                }
                driver.report(Outcome::Ok).unwrap();
                inputs
            })
            .collect()
    }

    #[test]
    fn a_seeded_run_does_not_depend_on_execution_times() {
        let _lock = lock_map();
        assert!(inputs_with_slow_seed(b"one") == inputs_with_slow_seed(b"two"));
    }

    #[test]
    fn crashes_and_timeouts_are_solutions() {
        let _lock = lock_map();
        let mut driver = seeded(&[b"AAAA"]);
        run_the_seed(&mut driver);

        assert_eq!(run(&mut driver, Outcome::Crash).1, Verdict::Solution);
        assert_eq!(run(&mut driver, Outcome::Timeout).1, Verdict::Solution);
        assert_eq!(driver.stats().solutions, 2);
    }

    /// Run inputs that hit probe 0 `hits` times. Returns their verdict.
    fn run_hitting(driver: &mut Box<dyn Driver>, hits: usize) -> Verdict {
        next(driver);
        for _ in 0..hits {
            coverage::hit(0);
        }
        driver.report(Outcome::Ok).unwrap()
    }

    #[test]
    fn hits_are_bucketed() {
        let _lock = lock_map();
        let mut driver = seeded(&[b"AAAA"]);
        // The seed and its calibration executions.
        for _ in 0..=CALIBRATION_EXECS {
            run_hitting(&mut driver, 5);
        }
        assert_eq!(
            run_hitting(&mut driver, 7),
            Verdict::None,
            "5 and 7 are both in the 4-7 bucket"
        );
        assert_eq!(
            run_hitting(&mut driver, 8),
            Verdict::Corpus,
            "8 starts the next bucket"
        );
    }

    #[test]
    fn a_round_traces_its_entry_after_calibration() {
        let _lock = lock_map();
        cmplog::init(1);
        let mut driver = build(
            Config {
                cmp_sites: 1,
                ..config()
            },
            coverage::init(8),
        )
        .unwrap();
        run_the_seed(&mut driver);

        assert_eq!(
            run(&mut driver, Outcome::Crash),
            (vec![b"AAAA".to_vec()], Verdict::Solution),
            "the entry, unchanged, and a crash is a solution"
        );
        assert_eq!(driver.stats().solutions, 1);
        assert_eq!(driver.stats().corpus, 1);
    }

    fn integers(left: u64, right: u64) -> Option<CmpValues> {
        cmp_values(&Operands::Integers {
            left,
            right,
            left_is_const: true,
        })
    }

    #[test]
    fn compared_integers_are_as_wide_as_the_larger_needs() {
        assert_eq!(integers(1, 255), Some(CmpValues::U8((1, 255, true))));
        assert_eq!(integers(1, 256), Some(CmpValues::U16((1, 256, true))));
        assert_eq!(integers(1, 70_000), Some(CmpValues::U32((1, 70_000, true))));
        assert_eq!(
            integers(1, 1 << 40),
            Some(CmpValues::U64((1, 1 << 40, true)))
        );
    }

    fn bytes(left: &[u8], right: &[u8]) -> Option<(Vec<u8>, Vec<u8>)> {
        match cmp_values(&Operands::Bytes(left.to_vec(), right.to_vec()))? {
            CmpValues::Bytes((left, right)) => {
                Some((left.to_slice().to_vec(), right.to_slice().to_vec()))
            }
            values => panic!("converted to {values:?}"),
        }
    }

    #[test]
    fn compared_bytes_are_cut_to_32() {
        assert_eq!(
            bytes(&[b'a'; 40], b"short"),
            Some((vec![b'a'; 32], b"short".to_vec()))
        );
    }

    #[test]
    fn compared_bytes_drop_what_both_share() {
        assert_eq!(
            bytes(b"type", b"tpye"),
            Some((b"yp".to_vec(), b"py".to_vec()))
        );
        assert_eq!(bytes(b"same", b"same"), None, "nothing to replace");
        assert_eq!(bytes(b"MAGIC", b"MAG"), None, "nothing to overwrite");
    }
}

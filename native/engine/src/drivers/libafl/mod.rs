//! The LibAFL driver.
//!
//! LibAFL hands out one input at a time and the caller runs it,
//! and each round runs fuzzbench's stages on one corpus entry.
//!
//! Ref: <https://github.com/AFLplusplus/LibAFL/blob/0.16.1/fuzzers/inprocess/fuzzbench/src/lib.rs>

mod mutational;

use std::{
    collections::VecDeque,
    sync::atomic::{AtomicU8, Ordering::Relaxed},
    time::{Duration, Instant},
};

use libafl::{
    HasMetadata, HasNamedMetadata, StdFuzzer,
    corpus::{Corpus, CorpusId, InMemoryCorpus, SchedulerTestcaseMetadata},
    events::NopEventManager,
    executors::ExitKind,
    feedback_or_fast,
    feedbacks::{CrashFeedback, MapFeedbackMetadata, MaxMapFeedback, TimeoutFeedback},
    fuzzer::{ExecuteInputResult, ExecutionProcessor, HasScheduler},
    inputs::{BytesInput, HasTargetBytes},
    mutators::{
        HavocScheduledMutator, I2SRandReplace, Mutator, Tokens, havoc_mutations, tokens_mutations,
    },
    observers::{
        CanTrack, CmpMap, CmpValues, CmpValuesMetadata, CmplogBytes, HitcountsMapObserver,
        ObserversTuple, StdMapObserver,
    },
    schedulers::{
        IndexesLenTimeMinimizerScheduler, Scheduler, StdWeightedScheduler,
        powersched::{PowerSchedule, SchedulerMetadata},
    },
    state::{HasCorpus, HasExecutions, HasMaxSize, HasRand, HasSolutions, StdState},
};
use libafl_bolts::{
    Named, ToSlice, current_nanos,
    rands::StdRand,
    tuples::{Merge, tuple_list},
};

use self::mutational::{Iterations, MutationalStage};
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

/// A trace run's comparison log, read by LibAFL as a [`CmpMap`].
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
    /// This entry is due for its trace run.
    Trace(CorpusId),
    /// The I2S stage is mutating this entry.
    I2s(CorpusId),
    /// The power stage is mutating this entry.
    Power(CorpusId),
}

/// The coverage map's name, which its feedback's metadata is stored under.
const MAP_NAME: &str = "coverage";

/// Calibration runs of an entry at first, and at most (LibAFL's `CAL_STAGE_START` and `CAL_STAGE_MAX`).
pub(crate) const CALIBRATION_RUNS: usize = 4;
const MAX_CALIBRATION_RUNS: usize = 8;

/// An entry's calibration so far.
#[derive(Debug, Default)]
struct Calibration {
    /// Runs to do. Grows by 2 per run, up to [`MAX_CALIBRATION_RUNS`].
    runs: usize,
    /// Runs reported.
    done: usize,
    /// When the pending run was handed out.
    started: Option<Instant>,
    /// Time from hand-out to report, summed over the runs.
    total: Duration,
    /// The first run's coverage map.
    first: Vec<u8>,
    /// Whether a later run's coverage differed from the first's.
    unstable: bool,
}

/// A scheduler whose entry weights can be rebuilt.
trait RefreshWeights<S> {
    /// Rebuild the weights from each entry's current data.
    fn refresh_weights(&self, state: &mut S) -> Result<(), libafl::Error>;
}

impl<C, O, M, S> RefreshWeights<S>
    for IndexesLenTimeMinimizerScheduler<StdWeightedScheduler<C, O>, BytesInput, M>
where
    C: Named,
    M: CanTrack,
    S: HasCorpus<BytesInput> + HasMetadata,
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
    calibration: Calibration,
    /// Number of comparison sites.
    cmp_sites: usize,
    /// Seeds not yet run. `next` hands out the front one, `report` pops it once done.
    seeds: VecDeque<BytesInput>,
    /// Input handed out by the last `next`, awaiting its outcome.
    pending: Option<BytesInput>,
    /// Where the current round is.
    round: Round,
}

// SAFETY: two parts aren't `Send`. The coverage observer's pointer to the map, which `coverage::init`
// leaks and never frees. And LibAFL's metadata maps, whose `dyn SerdeAny` values only hold owned data.
unsafe impl<Z, S, EM, OT, HM, IM> Send for LibAflDriver<Z, S, EM, OT, HM, IM> {}

impl<Z, S, EM, OT, HM, IM> Driver for LibAflDriver<Z, S, EM, OT, HM, IM>
where
    Z: ExecutionProcessor<EM, BytesInput, OT, S> + HasScheduler<BytesInput, S>,
    <Z as HasScheduler<BytesInput, S>>::Scheduler: RefreshWeights<S>,
    HM: Mutator<BytesInput, S>,
    IM: Mutator<BytesInput, S>,
    S: HasCorpus<BytesInput>
        + HasSolutions<BytesInput>
        + HasExecutions
        + HasMetadata
        + HasNamedMetadata
        + HasRand,
    OT: ObserversTuple<BytesInput, S>,
{
    /// Hand the finished run to LibAFL and work out what it did with the input.
    fn report(&mut self, outcome: Outcome) -> Result<Verdict, Error> {
        let input = self
            .pending
            .take()
            .expect("Engine::report checks the protocol against awaiting_outcome()");
        *self.state.executions_mut() += 1;

        let corpus_before = self.state.corpus().count();
        let solutions_before = self.state.solutions().count();
        let exit_kind = outcome.into();

        // Bucket the hit counts via the observers' post-run hook.
        self.observers
            .post_exec_all(&mut self.state, &input, &exit_kind)?;

        // Trace and calibration runs are only judged when they fail.
        match self.round {
            Round::Trace(id) => {
                // Log the comparisons for I2S, as `StdCmpObserver::post_exec` does.
                self.state
                    .metadata_or_insert_with(CmpValuesMetadata::new)
                    .add_from(self.cmp_sites, &mut CmpLog(cmplog::take()));
                let verdict = self.judge_failure(&input, exit_kind)?;
                self.start_i2s(id)?;
                return Ok(verdict);
            }
            Round::Calibrate(id) => {
                let verdict = self.judge_failure(&input, exit_kind)?;
                self.calibrate(id, exit_kind)?;
                return Ok(verdict);
            }
            _ => {}
        }

        let added = self.evaluate(&input, exit_kind)?;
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

    /// Hand out the next seed, or the next input of the current round.
    fn next(&mut self) -> Result<Vec<u8>, Error> {
        let input = match self.seeds.front() {
            Some(seed) => seed.clone(),
            None => self.next_input()?,
        };
        let bytes = input.target_bytes().to_slice().to_vec();
        self.pending = Some(input);
        Ok(bytes)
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
    OT: ObserversTuple<BytesInput, S>,
    Z: ExecutionProcessor<EM, BytesInput, OT, S> + HasScheduler<BytesInput, S>,
    <Z as HasScheduler<BytesInput, S>>::Scheduler: RefreshWeights<S>,
    HM: Mutator<BytesInput, S>,
    IM: Mutator<BytesInput, S>,
    S: HasCorpus<BytesInput>
        + HasSolutions<BytesInput>
        + HasExecutions
        + HasMetadata
        + HasNamedMetadata
        + HasRand,
{
    /// Add a run's input to the corpus if it reached new coverage, or to the solutions if it failed.
    fn evaluate(
        &mut self,
        input: &BytesInput,
        exit_kind: ExitKind,
    ) -> Result<Option<CorpusId>, Error> {
        // Count its path for the power schedule.
        self.fuzzer
            .scheduler_mut()
            .on_evaluation(&mut self.state, input, &self.observers)?;
        let (_result, added) = self.fuzzer.evaluate_execution(
            &mut self.state,
            &mut self.mgr,
            input,
            &self.observers,
            &exit_kind,
            true,
        )?;
        Ok(added)
    }

    /// Judge a failed run against the objective.
    fn judge_failure(&mut self, input: &BytesInput, exit_kind: ExitKind) -> Result<Verdict, Error> {
        if exit_kind == ExitKind::Ok {
            return Ok(Verdict::None);
        }
        let result = self.fuzzer.check_results(
            &mut self.state,
            &mut self.mgr,
            input,
            &self.observers,
            &exit_kind,
        )?;
        if !matches!(result, ExecuteInputResult::Solution) {
            return Ok(Verdict::None);
        }
        self.fuzzer.process_execution(
            &mut self.state,
            &mut self.mgr,
            input,
            &result,
            &exit_kind,
            &self.observers,
        )?;
        Ok(Verdict::Solution)
    }

    /// Get the next input of the current round, starting a new round when needed.
    fn next_input(&mut self) -> Result<BytesInput, Error> {
        loop {
            match self.round {
                Round::Idle => {
                    let id = self.fuzzer.scheduler_mut().next(&mut self.state)?;
                    // An entry is calibrated the first time it's picked.
                    if self.state.corpus().get(id)?.borrow().scheduled_count() == 0 {
                        self.calibration = Calibration {
                            runs: CALIBRATION_RUNS,
                            ..Calibration::default()
                        };
                        self.round = Round::Calibrate(id);
                    } else {
                        self.start_trace(id)?;
                    }
                }
                Round::Calibrate(id) => {
                    let input = self.state.corpus().cloned_input_for_id(id)?;
                    self.calibration.started = Some(Instant::now());
                    return Ok(input);
                }
                Round::Trace(id) => {
                    cmplog::enable();
                    return Ok(self.state.corpus().cloned_input_for_id(id)?);
                }
                Round::I2s(id) => match self.i2s.next(&mut self.state)? {
                    Some(input) => return Ok(input),
                    None => self.start_power(id)?,
                },
                Round::Power(id) => match self.power.next(&mut self.state)? {
                    Some(input) => return Ok(input),
                    None => self.end_round(id)?,
                },
            }
        }
    }

    /// Record a calibration run of entry `id`, and move on after the last.
    fn calibrate(&mut self, id: CorpusId, exit_kind: ExitKind) -> Result<(), Error> {
        let calibration = &mut self.calibration;
        if let Some(started) = calibration.started.take() {
            calibration.total += started.elapsed();
        }
        let map: Vec<u8> = self.map.iter().map(|count| count.load(Relaxed)).collect();

        if calibration.done == 0 {
            calibration.first = map.clone();
        } else if exit_kind != ExitKind::Timeout {
            // Coverage that varies between runs of the same input is never new coverage again.
            let history = self
                .state
                .named_metadata_map_mut()
                .get_mut::<MapFeedbackMetadata<u8>>(MAP_NAME)
                .expect("MaxMapFeedback adds its metadata when the state is created");
            if history.history_map.len() < map.len() {
                history.history_map.resize(map.len(), 0);
            }
            for (first, (current, seen)) in calibration
                .first
                .iter()
                .zip(map.iter().zip(history.history_map.iter_mut()))
            {
                if first != current && *seen != u8::MAX {
                    history.num_covered_map_indexes += usize::from(*seen == 0);
                    *seen = u8::MAX;
                    calibration.unstable = true;
                }
            }
            if calibration.unstable && calibration.runs < MAX_CALIBRATION_RUNS {
                calibration.runs += 2;
            }
        }

        calibration.done += 1;
        if calibration.done < calibration.runs {
            return Ok(());
        }
        self.record_calibration(id, &map)?;
        self.start_trace(id)
    }

    /// Record entry `id`'s run time and coverage for the power schedule, if one is in use.
    fn record_calibration(&mut self, id: CorpusId, map: &[u8]) -> Result<(), Error> {
        if !self.state.has_metadata::<SchedulerMetadata>() {
            return Ok(());
        }
        let bitmap_size = map.iter().filter(|&&count| count > 0).count() as u64;
        if bitmap_size < 1 {
            return Err(libafl::Error::invalid_corpus(
                "This testcase does not trigger any edges. Check your instrumentation!",
            )
            .into());
        }
        let Calibration { runs, total, .. } = self.calibration;

        let scheduler = self.state.metadata_mut::<SchedulerMetadata>()?;
        let handicap = scheduler.queue_cycles();
        scheduler.set_exec_time(scheduler.exec_time() + total);
        scheduler.set_cycles(scheduler.cycles() + runs as u64);
        scheduler.set_bitmap_size(scheduler.bitmap_size() + bitmap_size);
        scheduler.set_bitmap_size_log(scheduler.bitmap_size_log() + (bitmap_size as f64).log2());
        scheduler.set_bitmap_entries(scheduler.bitmap_entries() + 1);

        let corpus = self.state.corpus();
        let mut testcase = corpus.get(id)?.borrow_mut();
        testcase.set_exec_time(total / runs as u32);
        if !testcase.has_metadata::<SchedulerTestcaseMetadata>() {
            let depth = match testcase.parent_id() {
                Some(parent) => corpus
                    .get(parent)?
                    .borrow()
                    .metadata::<SchedulerTestcaseMetadata>()
                    .map_or(0, |parent| parent.depth() + 1),
                None => 0,
            };
            testcase.add_metadata(SchedulerTestcaseMetadata::new(depth));
        }
        let metadata = testcase.metadata_mut::<SchedulerTestcaseMetadata>()?;
        metadata.set_cycle_and_time((total, runs));
        metadata.set_bitmap_size(bitmap_size);
        metadata.set_handicap(handicap);
        drop(testcase);

        // NOTE: The scheduler only rebuilds its weights when an entry is added, which is before the entry is
        // calibrated, so it would keep a placeholder weight until the next one. Hence, we rebuild them now.
        self.fuzzer.scheduler().refresh_weights(&mut self.state)?;
        Ok(())
    }

    /// Start the trace run on corpus entry `id`, or havoc when there are no comparisons to trace.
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
    // and track which entries each input covers, for the scheduler's minimizer.
    let observer = HitcountsMapObserver::new(map).track_indices();
    let mut feedback = MaxMapFeedback::new(&observer);
    // A run is a bug if it crashed or timed out.
    let mut objective = feedback_or_fast!(CrashFeedback::new(), TimeoutFeedback::new());
    let rng = StdRand::with_seed(config.rng_seed.unwrap_or_else(current_nanos));
    let mut state = StdState::new(
        rng,
        InMemoryCorpus::<BytesInput>::new(),
        InMemoryCorpus::<BytesInput>::new(),
        &mut feedback,
        &mut objective,
    )?;
    state.set_max_size(config.max_input_len);
    if !config.tokens.is_empty() {
        state.add_metadata(Tokens::from(config.tokens));
    }

    let seeds: VecDeque<BytesInput> = if config.seeds.is_empty() {
        VecDeque::from([BytesInput::new(Vec::new())])
    } else {
        config.seeds.into_iter().map(BytesInput::new).collect()
    };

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
        calibration: Calibration::default(),
        cmp_sites: config.cmp_sites,
        seeds,
        pending: None,
        round: Round::Idle,
    }))
}

#[cfg(test)]
mod tests {
    use libafl::stages::mutational::DEFAULT_MUTATIONAL_MAX_ITERATIONS;

    use super::*;
    use crate::coverage;
    use crate::test::support::lock_map;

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

    /// Hand out the next input with the map reset and the entry marked, as `Engine::next` does.
    fn next(driver: &mut Box<dyn Driver>) -> Vec<u8> {
        coverage::reset();
        coverage::hit(coverage::len() - 1);
        driver.next().unwrap()
    }

    #[test]
    fn awaiting_outcome_follows_the_pending_input() {
        let _lock = lock_map();
        let mut driver = build(config(), coverage::init(8)).unwrap();
        assert!(!driver.awaiting_outcome(), "nothing handed out yet");
        next(&mut driver);
        assert!(driver.awaiting_outcome(), "an input is out");
        driver.report(Outcome::Ok).unwrap();
        assert!(!driver.awaiting_outcome(), "the input was reported");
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

    /// A driver seeded with `seeds`.
    fn seeded(seeds: &[&[u8]]) -> Box<dyn Driver> {
        let seeds = seeds.iter().map(|seed| seed.to_vec()).collect();
        build(Config { seeds, ..config() }, coverage::init(8)).unwrap()
    }

    /// Run one input that ends with `outcome`. Returns the input and its verdict.
    fn run(driver: &mut Box<dyn Driver>, outcome: Outcome) -> (Vec<u8>, Verdict) {
        let input = next(driver);
        (input, driver.report(outcome).unwrap())
    }

    #[test]
    fn seeds_run_first_as_they_are_and_in_order() {
        let _lock = lock_map();
        let mut driver = seeded(&[b"one", b"two", b"three"]);
        for seed in [&b"one"[..], b"two", b"three"] {
            assert_eq!(run(&mut driver, Outcome::Ok).0, seed);
        }
    }

    #[test]
    fn starts_from_an_empty_input_without_seeds() {
        let _lock = lock_map();
        let mut driver = seeded(&[]);
        assert_eq!(run(&mut driver, Outcome::Ok).0, b"");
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

        let input = run(&mut driver, Outcome::Ok).0;
        assert!(input == b"one" || input == b"two", "calibrating an entry");
        assert_eq!(driver.stats().executions, 3);
    }

    /// Run the only seed and its calibration, so the next input is past calibration.
    fn run_the_seed(driver: &mut Box<dyn Driver>) {
        for _ in 0..=CALIBRATION_RUNS {
            run(driver, Outcome::Ok);
        }
    }

    /// The number of times the only seed, `seed`, is calibrated, its second
    /// calibration run hitting probe 1 as well if `varies`.
    fn calibration_runs(driver: &mut Box<dyn Driver>, seed: &[u8], varies: bool) -> usize {
        run_reaching(driver, &[0]);
        let mut runs = 0;
        loop {
            let input = next(driver);
            if input != seed {
                return runs;
            }
            coverage::hit(0);
            if varies && runs == 1 {
                coverage::hit(1);
            }
            assert_eq!(driver.report(Outcome::Ok).unwrap(), Verdict::None);
            runs += 1;
        }
    }

    #[test]
    fn an_entry_is_first_calibrated_by_runs_of_it() {
        let _lock = lock_map();
        let mut driver = seeded(&[b"a seed long enough for havoc to change it"]);
        assert_eq!(
            calibration_runs(
                &mut driver,
                b"a seed long enough for havoc to change it",
                false
            ),
            CALIBRATION_RUNS
        );
    }

    #[test]
    fn failing_calibration_runs_are_solutions() {
        let _lock = lock_map();
        let mut driver = seeded(&[b"AAAA"]);
        run(&mut driver, Outcome::Ok);

        assert_eq!(
            run(&mut driver, Outcome::Crash),
            (b"AAAA".to_vec(), Verdict::Solution)
        );
        assert_eq!(
            run(&mut driver, Outcome::Timeout),
            (b"AAAA".to_vec(), Verdict::Solution)
        );
        assert_eq!(driver.stats().solutions, 2);
    }

    #[test]
    fn varying_coverage_extends_calibration() {
        let _lock = lock_map();
        let mut driver = seeded(&[b"a seed long enough for havoc to change it"]);
        assert_eq!(
            calibration_runs(
                &mut driver,
                b"a seed long enough for havoc to change it",
                true
            ),
            MAX_CALIBRATION_RUNS
        );
    }

    #[test]
    fn coverage_that_varied_while_calibrating_is_never_new() {
        let _lock = lock_map();
        let mut driver = seeded(&[b"a seed long enough for havoc to change it"]);
        calibration_runs(
            &mut driver,
            b"a seed long enough for havoc to change it",
            true,
        );
        driver.report(Outcome::Ok).unwrap();

        assert_eq!(
            run_reaching(&mut driver, &[0, 1]),
            Verdict::None,
            "probe 1 is unstable"
        );
        assert_eq!(
            run_reaching(&mut driver, &[0, 2]),
            Verdict::Corpus,
            "probe 2 is new"
        );
    }

    /// Run one input that hits each of `probes` once. Returns its verdict.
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
            .map(|_| run(&mut driver, Outcome::Ok).0 == seed)
            .collect();
        let calibrations = unchanged
            .windows(CALIBRATION_RUNS)
            .filter(|runs| runs.iter().all(|&unchanged| unchanged))
            .count();
        assert_eq!(calibrations, 1);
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

    /// Run one input that hits probe 0 `hits` times. Returns its verdict.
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
        // The seed and its calibration runs.
        for _ in 0..=CALIBRATION_RUNS {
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
    fn generated_inputs_respect_max_input_len() {
        let _lock = lock_map();
        let mut driver = build(
            Config {
                max_input_len: 16,
                ..config()
            },
            coverage::init(8),
        )
        .unwrap();
        for _ in 0..20_000 {
            let (input, _verdict) = run(&mut driver, Outcome::Ok);
            assert!(input.len() <= 16, "input of {} bytes", input.len());
        }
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
            (b"AAAA".to_vec(), Verdict::Solution),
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

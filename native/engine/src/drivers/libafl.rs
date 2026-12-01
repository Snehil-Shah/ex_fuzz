//! The LibAFL driver.
//!
//! LibAFL is driven through its public `PushStage` trait (`init` / `pre_exec` / `post_exec` / `deinit`),
//! the same way LibAFL's own `PushStageAdapter` drives it, except that the caller runs each input,
//! and each round runs fuzzbench's stages on one corpus entry: tracing, I2S, then havoc.

use std::{
    cell::{Cell, RefCell},
    collections::VecDeque,
    rc::Rc,
    sync::atomic::AtomicU8,
};

use libafl::{
    HasMetadata, StdFuzzer,
    corpus::{Corpus, CorpusId, InMemoryCorpus},
    events::NopEventManager,
    executors::ExitKind,
    feedback_or_fast,
    feedbacks::{CrashFeedback, MaxMapFeedback, TimeoutFeedback},
    fuzzer::{ExecuteInputResult, ExecutionProcessor, HasScheduler},
    inputs::{BytesInput, HasTargetBytes},
    mutators::{HavocScheduledMutator, I2SRandReplace, Tokens, havoc_mutations, tokens_mutations},
    observers::{
        CmpMap, CmpValues, CmpValuesMetadata, CmplogBytes, HitcountsMapObserver, ObserversTuple,
        StdMapObserver,
    },
    schedulers::{QueueScheduler, Scheduler},
    stages::push::{PushStage, StdMutationalPushStage},
    state::{HasCorpus, HasExecutions, HasMaxSize, HasRand, HasSolutions, StdState},
};
use libafl_bolts::{
    ToSlice, current_nanos,
    rands::StdRand,
    tuples::{Merge, tuple_list},
};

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
    /// This entry is out for its trace run.
    Trace(CorpusId),
    /// The I2S stage is mutating this entry.
    I2s(CorpusId),
    /// The havoc stage is mutating the entry.
    Havoc,
}

/// The engine's LibAFL parts, plus the state needed to drive the push stages step by step.
struct LibAflDriver<Z, S, EM, OT, HM, IM>
where
    S: HasCorpus<BytesInput>,
{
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
    /// The havoc stage.
    /// Maps to [`StdMutationalPushStage`] with havoc and token mutations.
    havoc: StdMutationalPushStage<EM, HM, BytesInput, OT, S, Z>,
    /// The input-to-state stage, replacing logged comparison operands.
    /// Maps to [`StdMutationalPushStage`] with [`I2SRandReplace`].
    i2s: StdMutationalPushStage<EM, IM, BytesInput, OT, S, Z>,
    /// Number of comparison sites.
    cmp_sites: usize,
    /// Seeds not yet run. `next` hands out the front one, `report` pops it once done.
    seeds: VecDeque<BytesInput>,
    /// Input handed out by the last `next`, awaiting its outcome.
    pending: Option<BytesInput>,
    /// Where the current round is.
    round: Round,
}

// SAFETY: LibAFL's push stages hold `Rc`s, which are `!Send` because clones could be used from
// two threads at once. Every such clone lives inside this one driver (created in `build`, never
// shared elsewhere) and is reachable only through `&mut self`, so moving the whole driver to another
// thread moves all clones together and no two threads can touch them concurrently.
unsafe impl<Z, S: HasCorpus<BytesInput>, EM, OT, HM, IM> Send
    for LibAflDriver<Z, S, EM, OT, HM, IM>
{
}

impl<Z, S, EM, OT, HM, IM> Driver for LibAflDriver<Z, S, EM, OT, HM, IM>
where
    Z: ExecutionProcessor<EM, BytesInput, OT, S> + HasScheduler<BytesInput, S>,
    StdMutationalPushStage<EM, HM, BytesInput, OT, S, Z>: PushStage<EM, BytesInput, OT, S, Z>,
    StdMutationalPushStage<EM, IM, BytesInput, OT, S, Z>: PushStage<EM, BytesInput, OT, S, Z>,
    S: HasCorpus<BytesInput> + HasSolutions<BytesInput> + HasExecutions + HasMetadata + HasRand,
    OT: ObserversTuple<BytesInput, S>,
{
    /// Hand the finished run to LibAFL and work out what it did with the input.
    fn report(&mut self, outcome: Outcome) -> Result<Verdict, Error> {
        let input = self
            .pending
            .take()
            .expect("Engine::report checks the protocol against awaiting_outcome()");
        *self.state.executions_mut() += 1;

        // Log the comparisons for I2S, as `StdCmpObserver::post_exec` does.
        if let Round::Trace(id) = self.round {
            self.state
                .metadata_or_insert_with(CmpValuesMetadata::new)
                .add_from(self.cmp_sites, &mut CmpLog(cmplog::take()));
            self.start_i2s(id)?;
            return Ok(Verdict::None);
        }

        let corpus_before = self.state.corpus().count();
        let solutions_before = self.state.solutions().count();
        let exit_kind = outcome.into();

        // Bucket the hit counts via the observers' post-run hook.
        self.observers
            .post_exec_all(&mut self.state, &input, &exit_kind)?;

        // Add to corpus if it's a seed.
        let seed = self.seeds.pop_front().is_some();
        if seed {
            self.add_seed(&input, exit_kind)?;
        } else if let Round::I2s(_) = self.round {
            self.i2s.post_exec(
                &mut self.fuzzer,
                &mut self.state,
                &mut self.mgr,
                &mut self.observers,
                input,
                exit_kind,
            )?;
        } else {
            self.havoc.post_exec(
                &mut self.fuzzer,
                &mut self.state,
                &mut self.mgr,
                &mut self.observers,
                input,
                exit_kind,
            )?;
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
    Z: ExecutionProcessor<EM, BytesInput, OT, S> + HasScheduler<BytesInput, S>,
    StdMutationalPushStage<EM, HM, BytesInput, OT, S, Z>: PushStage<EM, BytesInput, OT, S, Z>,
    StdMutationalPushStage<EM, IM, BytesInput, OT, S, Z>: PushStage<EM, BytesInput, OT, S, Z>,
    S: HasCorpus<BytesInput> + HasSolutions<BytesInput> + HasExecutions + HasMetadata + HasRand,
{
    /// Add a seed to the corpus after its run.
    fn add_seed(&mut self, input: &BytesInput, exit_kind: ExitKind) -> Result<(), Error> {
        let result = match self.fuzzer.check_results(
            &mut self.state,
            &mut self.mgr,
            input,
            &self.observers,
            &exit_kind,
        )? {
            ExecuteInputResult::None => ExecuteInputResult::Corpus,
            result => result,
        };
        self.fuzzer.process_execution(
            &mut self.state,
            &mut self.mgr,
            input,
            &result,
            &exit_kind,
            &self.observers,
        )?;
        Ok(())
    }

    /// Get the next input of the current round, starting a new round when needed.
    fn next_input(&mut self) -> Result<BytesInput, Error> {
        loop {
            match self.round {
                Round::Idle => {
                    let id = self.fuzzer.scheduler_mut().next(&mut self.state)?;
                    if self.cmp_sites == 0 {
                        self.start_havoc(id)?;
                        continue;
                    }
                    cmplog::enable();
                    self.round = Round::Trace(id);
                    return Ok(self.state.corpus().cloned_input_for_id(id)?);
                }
                Round::Trace(_) => {
                    unreachable!(
                        "Engine::next checks the protocol: the trace run is reported first"
                    )
                }
                Round::I2s(id) => {
                    // With nothing logged, every I2S input would be the entry unchanged.
                    let logged = self
                        .state
                        .metadata::<CmpValuesMetadata>()
                        .is_ok_and(|meta| !meta.list.is_empty());
                    let next = if logged {
                        self.i2s.pre_exec(
                            &mut self.fuzzer,
                            &mut self.state,
                            &mut self.mgr,
                            &mut self.observers,
                        )
                    } else {
                        None
                    };
                    match next {
                        Some(result) => return Ok(result?),
                        None => {
                            self.i2s.deinit(
                                &mut self.fuzzer,
                                &mut self.state,
                                &mut self.mgr,
                                &mut self.observers,
                            )?;
                            self.start_havoc(id)?;
                        }
                    }
                }
                Round::Havoc => match self.havoc.pre_exec(
                    &mut self.fuzzer,
                    &mut self.state,
                    &mut self.mgr,
                    &mut self.observers,
                ) {
                    Some(result) => return Ok(result?),
                    None => {
                        self.havoc.deinit(
                            &mut self.fuzzer,
                            &mut self.state,
                            &mut self.mgr,
                            &mut self.observers,
                        )?;
                        self.round = Round::Idle;
                    }
                },
            }
        }
    }

    /// Start the I2S stage on corpus entry `id`.
    fn start_i2s(&mut self, id: CorpusId) -> Result<(), Error> {
        self.i2s.set_current_corpus_id(id);
        self.i2s.init(
            &mut self.fuzzer,
            &mut self.state,
            &mut self.mgr,
            &mut self.observers,
        )?;
        self.round = Round::I2s(id);
        Ok(())
    }

    /// Start the havoc stage on corpus entry `id`.
    fn start_havoc(&mut self, id: CorpusId) -> Result<(), Error> {
        self.havoc.set_current_corpus_id(id);
        self.havoc.init(
            &mut self.fuzzer,
            &mut self.state,
            &mut self.mgr,
            &mut self.observers,
        )?;
        self.round = Round::Havoc;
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
            "coverage",
            counters.as_ptr().cast::<u8>().cast_mut(),
            counters.len(),
        )
    };
    // Bucket the counts, so a loop running one more time isn't new coverage.
    let observer = HitcountsMapObserver::new(map);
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

    let fuzzer = StdFuzzer::new(QueueScheduler::new(), feedback, objective);
    let havoc = StdMutationalPushStage::new(
        HavocScheduledMutator::new(havoc_mutations().merge(tokens_mutations())),
        // Only used by the `Iterator` path, which we don't use.
        Rc::new(RefCell::new(None)),
        Rc::new(Cell::new(None)),
    );
    let i2s = StdMutationalPushStage::new(
        HavocScheduledMutator::new(tuple_list!(I2SRandReplace::new())),
        Rc::new(RefCell::new(None)),
        Rc::new(Cell::new(None)),
    );
    Ok(Box::new(LibAflDriver {
        fuzzer,
        state,
        mgr: NopEventManager::new(),
        observers: tuple_list!(observer),
        havoc,
        i2s,
        cmp_sites: config.cmp_sites,
        seeds,
        pending: None,
        round: Round::Idle,
    }))
}

#[cfg(test)]
mod tests {
    use libafl::stages::push::mutational::DEFAULT_MUTATIONAL_MAX_ITERATIONS;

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

    #[test]
    fn awaiting_outcome_follows_the_pending_input() {
        let _lock = lock_map();
        let mut driver = build(config(), coverage::init(8)).unwrap();
        assert!(!driver.awaiting_outcome(), "nothing handed out yet");
        driver.next().unwrap();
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
            driver.next().unwrap();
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
        let input = driver.next().unwrap();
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
    fn every_seed_joins_the_corpus_without_being_a_new_find() {
        let _lock = lock_map();
        let mut driver = seeded(&[b"one", b"two", b"three"]);
        assert_eq!(
            driver.stats().corpus,
            0,
            "nothing is in the corpus before it has run"
        );

        let verdicts: Vec<Verdict> = (0..3).map(|_| run(&mut driver, Outcome::Ok).1).collect();

        assert_eq!(verdicts, [Verdict::None; 3], "a seed is not a new find");
        assert_eq!(
            driver.stats().corpus,
            3,
            "even though none reached new coverage"
        );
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
    fn mutation_starts_once_every_seed_has_run() {
        let _lock = lock_map();
        let mut driver = seeded(&[b"one", b"two"]);
        run(&mut driver, Outcome::Ok);
        run(&mut driver, Outcome::Ok);
        assert_eq!(driver.stats().corpus, 2);

        run(&mut driver, Outcome::Ok);
        assert_eq!(driver.stats().executions, 3, "the two seeds and a mutation");
    }

    #[test]
    fn crashes_and_timeouts_are_solutions() {
        let _lock = lock_map();
        let mut driver = seeded(&[b"AAAA"]);
        run(&mut driver, Outcome::Ok);

        assert_eq!(run(&mut driver, Outcome::Crash).1, Verdict::Solution);
        assert_eq!(run(&mut driver, Outcome::Timeout).1, Verdict::Solution);
        assert_eq!(driver.stats().solutions, 2);
    }

    /// Run one input that hits probe 0 `hits` times. Returns its verdict.
    fn run_hitting(driver: &mut Box<dyn Driver>, hits: usize) -> Verdict {
        driver.next().unwrap();
        coverage::reset();
        for _ in 0..hits {
            coverage::hit(0);
        }
        driver.report(Outcome::Ok).unwrap()
    }

    #[test]
    fn hits_are_bucketed() {
        let _lock = lock_map();
        let mut driver = seeded(&[b"AAAA"]);
        run_hitting(&mut driver, 5);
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
    fn a_round_starts_with_a_trace_run_of_its_entry_that_is_not_judged() {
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
        run(&mut driver, Outcome::Ok);

        assert_eq!(
            run(&mut driver, Outcome::Crash),
            (b"AAAA".to_vec(), Verdict::None),
            "the entry, unchanged, and a crash isn't a solution"
        );
        assert_eq!(driver.stats().solutions, 0);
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

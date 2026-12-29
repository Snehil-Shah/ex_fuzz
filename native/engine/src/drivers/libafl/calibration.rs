//! A calibration stage.
//!
//! A port of LibAFL's `CalibrationStage`.

use std::time::{Duration, Instant};

use libafl::{
    HasMetadata, HasNamedMetadata,
    corpus::{Corpus, CorpusId, SchedulerTestcaseMetadata},
    executors::ExitKind,
    feedbacks::MapFeedbackMetadata,
    schedulers::powersched::SchedulerMetadata,
    state::HasCorpus,
};

use super::MAP_NAME;
use crate::fuzzer::Error;

/// Calibration executions of an entry at first, and at most
/// (LibAFL's `CAL_STAGE_START` and `CAL_STAGE_MAX`).
const CALIBRATION_EXECS: usize = 4;
const MAX_CALIBRATION_EXECS: usize = 8;

/// The time an untimed execution counts as, so a seeded run schedules the same way every time.
const UNTIMED_EXEC: Duration = Duration::from_micros(1);

/// An entry's calibration so far.
#[derive(Debug, Default)]
pub(super) struct CalibrationStage {
    /// Executions to do. Grows by 2 per execution, up to [`MAX_CALIBRATION_EXECS`].
    execs: usize,
    /// Executions reported.
    done: usize,
    /// When the pending execution was handed out.
    started: Option<Instant>,
    /// Time from hand-out to report, summed over the executions.
    total: Duration,
    /// The first execution's coverage map.
    first: Vec<u8>,
    /// Whether a later execution's coverage differed from the first's.
    unstable: bool,
}

impl CalibrationStage {
    /// Start calibrating an entry.
    pub(super) fn start(&mut self) {
        *self = Self {
            execs: CALIBRATION_EXECS,
            ..Self::default()
        };
    }

    /// Time the execution being handed out, if `timed`.
    pub(super) fn handed_out(&mut self, timed: bool) {
        self.started = timed.then(Instant::now);
    }

    /// Record an execution that ended with coverage `map`. Returns whether it was the last.
    pub(super) fn report<S>(&mut self, state: &mut S, map: &[u8], exit_kind: ExitKind) -> bool
    where
        S: HasNamedMetadata,
    {
        self.total += self
            .started
            .take()
            .map_or(UNTIMED_EXEC, |started| started.elapsed());

        if self.done == 0 {
            self.first = map.to_vec();
        } else if exit_kind != ExitKind::Timeout {
            // Coverage that varies between executions of the same inputs is never new coverage again.
            let history = state
                .named_metadata_map_mut()
                .get_mut::<MapFeedbackMetadata<u8>>(MAP_NAME)
                .expect("MaxMapFeedback adds its metadata when the state is created");
            if history.history_map.len() < map.len() {
                history.history_map.resize(map.len(), 0);
            }
            for (first, (current, seen)) in self
                .first
                .iter()
                .zip(map.iter().zip(history.history_map.iter_mut()))
            {
                if first != current && *seen != u8::MAX {
                    history.num_covered_map_indexes += usize::from(*seen == 0);
                    *seen = u8::MAX;
                    self.unstable = true;
                }
            }
            if self.unstable && self.execs < MAX_CALIBRATION_EXECS {
                self.execs += 2;
            }
        }

        self.done += 1;
        self.done == self.execs
    }

    /// Record entry `id`'s execution time and coverage `map` for the power schedule.
    pub(super) fn finish<I, S>(&self, state: &mut S, id: CorpusId, map: &[u8]) -> Result<(), Error>
    where
        S: HasCorpus<I> + HasMetadata,
    {
        if !state.has_metadata::<SchedulerMetadata>() {
            return Ok(());
        }
        let bitmap_size = map.iter().filter(|&&count| count > 0).count() as u64;
        if bitmap_size < 1 {
            return Err(libafl::Error::invalid_corpus(
                "This testcase does not trigger any edges. Check your instrumentation!",
            )
            .into());
        }
        let Self { execs, total, .. } = *self;

        let scheduler = state.metadata_mut::<SchedulerMetadata>()?;
        let handicap = scheduler.queue_cycles();
        scheduler.set_exec_time(scheduler.exec_time() + total);
        scheduler.set_cycles(scheduler.cycles() + execs as u64);
        scheduler.set_bitmap_size(scheduler.bitmap_size() + bitmap_size);
        scheduler.set_bitmap_size_log(scheduler.bitmap_size_log() + (bitmap_size as f64).log2());
        scheduler.set_bitmap_entries(scheduler.bitmap_entries() + 1);

        let corpus = state.corpus();
        let mut testcase = corpus.get(id)?.borrow_mut();
        testcase.set_exec_time(total / execs as u32);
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
        metadata.set_cycle_and_time((total, execs));
        metadata.set_bitmap_size(bitmap_size);
        metadata.set_handicap(handicap);
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use libafl::{
        corpus::{InMemoryCorpus, Testcase},
        inputs::BytesInput,
        schedulers::powersched::PowerSchedule,
        state::StdState,
    };
    use libafl_bolts::rands::StdRand;

    use super::*;

    type State =
        StdState<InMemoryCorpus<BytesInput>, BytesInput, StdRand, InMemoryCorpus<BytesInput>>;

    /// A state with one corpus entry and the coverage feedback's metadata.
    fn state() -> (State, CorpusId) {
        let mut state = StdState::new(
            StdRand::with_seed(1),
            InMemoryCorpus::new(),
            InMemoryCorpus::new(),
            &mut (),
            &mut (),
        )
        .unwrap();
        state.add_named_metadata(MAP_NAME, MapFeedbackMetadata::<u8>::new(2));
        let id = state
            .corpus_mut()
            .add(Testcase::new(BytesInput::new(b"entry".to_vec())))
            .unwrap();
        (state, id)
    }

    /// Executions reported, of executions ending with `maps` in turn, until the stage says the last was.
    fn execs(state: &mut State, maps: &[&[u8]], exit_kind: ExitKind) -> usize {
        let mut stage = CalibrationStage::default();
        stage.start();
        (1..)
            .find(|run| stage.report(state, maps[(run - 1) % maps.len()], exit_kind))
            .unwrap()
    }

    #[test]
    fn stable_coverage_takes_the_first_executions() {
        let (mut state, _id) = state();
        assert_eq!(
            execs(&mut state, &[&[1, 0]], ExitKind::Ok),
            CALIBRATION_EXECS
        );
    }

    #[test]
    fn varying_coverage_takes_the_most_executions_and_is_never_new_again() {
        let (mut state, _id) = state();
        assert_eq!(
            execs(&mut state, &[&[1, 0], &[1, 1]], ExitKind::Ok),
            MAX_CALIBRATION_EXECS
        );
        let history = state
            .named_metadata_map()
            .get::<MapFeedbackMetadata<u8>>(MAP_NAME)
            .unwrap();
        assert_eq!(history.history_map, [0, u8::MAX]);
        assert_eq!(history.num_covered_map_indexes, 1);
    }

    #[test]
    fn timed_out_executions_are_not_compared() {
        let (mut state, _id) = state();
        assert_eq!(
            execs(&mut state, &[&[1, 0], &[1, 1]], ExitKind::Timeout),
            CALIBRATION_EXECS
        );
    }

    #[test]
    fn finish_records_what_the_power_schedule_reads() {
        let (mut state, id) = state();
        state.add_metadata(SchedulerMetadata::new(Some(PowerSchedule::explore())));
        let mut stage = CalibrationStage::default();
        stage.start();
        while !stage.report(&mut state, &[1, 1], ExitKind::Ok) {}
        stage.finish(&mut state, id, &[1, 1]).unwrap();

        let scheduler = state.metadata::<SchedulerMetadata>().unwrap();
        assert_eq!(scheduler.cycles(), CALIBRATION_EXECS as u64);
        assert_eq!(scheduler.bitmap_size(), 2);
        assert_eq!(scheduler.bitmap_entries(), 1);
        let testcase = state.corpus().get(id).unwrap().borrow();
        assert!(testcase.exec_time().is_some());
        let metadata = testcase.metadata::<SchedulerTestcaseMetadata>().unwrap();
        assert_eq!(metadata.bitmap_size(), 2);
        assert_eq!(metadata.cycle_and_time().1, CALIBRATION_EXECS);
    }

    #[test]
    fn finish_rejects_an_entry_that_covers_nothing() {
        let (mut state, id) = state();
        state.add_metadata(SchedulerMetadata::new(Some(PowerSchedule::explore())));
        let mut stage = CalibrationStage::default();
        stage.start();
        while !stage.report(&mut state, &[0, 0], ExitKind::Ok) {}
        assert!(stage.finish(&mut state, id, &[0, 0]).is_err());
    }

    #[test]
    fn finish_records_nothing_without_a_power_schedule() {
        let (mut state, id) = state();
        let mut stage = CalibrationStage::default();
        stage.start();
        while !stage.report(&mut state, &[1, 1], ExitKind::Ok) {}
        stage.finish(&mut state, id, &[1, 1]).unwrap();
        assert!(
            state
                .corpus()
                .get(id)
                .unwrap()
                .borrow()
                .exec_time()
                .is_none()
        );
    }
}

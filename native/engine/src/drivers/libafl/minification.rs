//! A minification stage.
//!
//! A port of LibAFL's `perform_minification`, the loop behind its `StdTMinMutationalStage`.

use libafl::{
    HasMetadata,
    corpus::{Corpus, CorpusId, SchedulerTestcaseMetadata, Testcase},
    executors::ExitKind,
    feedbacks::{Feedback, FeedbackFactory},
    fuzzer::{ExecutionProcessor, HasFeedback, HasScheduler},
    inputs::BytesInput,
    mutators::{MutationResult, Mutator},
    schedulers::RemovableScheduler,
    state::{HasCorpus, HasExecutions, HasMaxSize, HasSolutions},
};
use libafl_bolts::HasLen;

use crate::fuzzer::Error;

/// Mutations tried in a row without finding a shorter input before stopping.
const RUNS: usize = 128;

/// What the stage waits for next.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Step {
    /// The entry is out, to record its coverage.
    Original,
    /// Picking the next shorter mutation.
    Mutating,
    /// A shorter mutation is out.
    Candidate,
    /// The shortest input is out, to replace the entry.
    Final,
}

/// The entry being minified.
#[derive(Debug)]
struct Entry<F> {
    id: CorpusId,
    /// The shortest input with the entry's coverage so far.
    base: BytesInput,
    /// Whether `base` is shorter than the entry.
    shrunk: bool,
    /// Checks a run's coverage against the entry's.
    coverage: Option<F>,
    /// Mutations tried since the last shrink.
    tries: usize,
    /// The state's max input size.
    max_size: usize,
    step: Step,
}

/// A stage minifying one corpus entry at a time.
#[derive(Debug)]
pub(super) struct MinificationStage<M, FF, F> {
    mutator: M,
    factory: FF,
    current: Option<Entry<F>>,
}

impl<M, FF, F> MinificationStage<M, FF, F> {
    pub(super) fn new(mutator: M, factory: FF) -> Self {
        Self {
            mutator,
            factory,
            current: None,
        }
    }

    /// Start minifying corpus entry `id`.
    pub(super) fn start<S>(&mut self, state: &mut S, id: CorpusId) -> Result<(), Error>
    where
        S: HasCorpus<BytesInput> + HasMaxSize,
    {
        self.current = Some(Entry {
            id,
            base: state.corpus().cloned_input_for_id(id)?,
            shrunk: false,
            coverage: None,
            tries: 0,
            max_size: state.max_size(),
            step: Step::Original,
        });
        Ok(())
    }

    /// Whether the run out is a shorter mutation.
    pub(super) fn candidate_out(&self) -> bool {
        self.current
            .as_ref()
            .is_some_and(|entry| entry.step == Step::Candidate)
    }

    /// The next input to run, or `None` once the entry is done.
    pub(super) fn next<S>(&mut self, state: &mut S) -> Result<Option<BytesInput>, Error>
    where
        M: Mutator<BytesInput, S>,
        S: HasMaxSize,
    {
        let Some(entry) = &mut self.current else {
            return Ok(None);
        };
        if entry.step == Step::Original {
            return Ok(Some(entry.base.clone()));
        }
        while entry.tries < RUNS {
            // NOTE: LibAFL doesn't count a mutation that changed nothing, which never ends on an empty entry.
            entry.tries += 1;
            let len = entry.base.len();
            state.set_max_size(len);
            let mut input = entry.base.clone();
            if self.mutator.mutate(state, &mut input)? == MutationResult::Skipped {
                continue;
            }
            if input.len() < len {
                entry.step = Step::Candidate;
                return Ok(Some(input));
            }
            self.mutator.post_exec(state, None)?;
        }
        if entry.shrunk {
            entry.step = Step::Final;
            return Ok(Some(entry.base.clone()));
        }
        state.set_max_size(entry.max_size);
        self.current = None;
        Ok(None)
    }

    /// Judge a shorter mutation's run, and keep it as the shortest input if it covers what the entry does.
    pub(super) fn report_candidate<Z, S, EM, OT>(
        &mut self,
        fuzzer: &mut Z,
        state: &mut S,
        mgr: &mut EM,
        observers: &OT,
        input: BytesInput,
        exit_kind: ExitKind,
    ) -> Result<(), Error>
    where
        M: Mutator<BytesInput, S>,
        F: Feedback<EM, BytesInput, OT, S>,
        Z: ExecutionProcessor<EM, BytesInput, OT, S>,
        S: HasCorpus<BytesInput> + HasSolutions<BytesInput>,
    {
        let entry = self
            .current
            .as_mut()
            .expect("a candidate is out only while an entry is minified");
        let finds = state.corpus().count() + state.solutions().count();
        let (_result, added) =
            fuzzer.evaluate_execution(state, mgr, &input, observers, &exit_kind, false)?;
        // An input that's a find of its own isn't used to minify.
        if state.corpus().count() + state.solutions().count() == finds
            && entry
                .coverage
                .as_mut()
                .expect("the entry's run comes first")
                .is_interesting(state, mgr, &input, observers, &exit_kind)?
        {
            entry.base = input;
            entry.shrunk = true;
            entry.tries = 0;
        }
        self.mutator.post_exec(state, added)?;
        entry.step = Step::Mutating;
        Ok(())
    }

    /// Record the run of the entry, or of its shortest input, which then replaces it.
    pub(super) fn report_run<Z, S, EM, OT>(
        &mut self,
        fuzzer: &mut Z,
        state: &mut S,
        mgr: &mut EM,
        observers: &OT,
        exit_kind: ExitKind,
    ) -> Result<(), Error>
    where
        FF: FeedbackFactory<F, OT>,
        Z: HasFeedback + HasScheduler<BytesInput, S>,
        Z::Feedback: Feedback<EM, BytesInput, OT, S>,
        Z::Scheduler: RemovableScheduler<BytesInput, S>,
        S: HasCorpus<BytesInput> + HasExecutions + HasMaxSize,
    {
        let entry = self
            .current
            .as_mut()
            .expect("a run is out only while an entry is minified");
        if entry.step == Step::Original {
            entry.coverage = Some(self.factory.create_feedback(observers));
            entry.step = Step::Mutating;
            return Ok(());
        }

        let Entry {
            id, base, max_size, ..
        } = self.current.take().expect("checked above");
        fuzzer
            .feedback_mut()
            .is_interesting(state, mgr, &base, observers, &exit_kind)?;
        let mut testcase = Testcase::from(base);
        testcase.set_executions(*state.executions());
        testcase.set_parent_id(id);
        fuzzer
            .feedback_mut()
            .append_metadata(state, mgr, observers, &mut testcase)?;
        // NOTE: Unlike LibAFL, we keep the entry's scheduler metadata, as it covers the same paths. Without it,
        // calibration would look up the replacement's parent, which LibAFL sets to the entry itself.
        if let Ok(metadata) = previous_metadata(state, id) {
            testcase.add_metadata(metadata);
        }
        let previous = state.corpus_mut().replace(id, testcase)?;
        fuzzer.scheduler_mut().on_replace(state, id, &previous)?;
        state.set_max_size(max_size);
        Ok(())
    }
}

/// Entry `id`'s scheduler metadata.
fn previous_metadata<S>(state: &S, id: CorpusId) -> Result<SchedulerTestcaseMetadata, libafl::Error>
where
    S: HasCorpus<BytesInput>,
{
    Ok(state
        .corpus()
        .get(id)?
        .borrow()
        .metadata::<SchedulerTestcaseMetadata>()?
        .clone())
}

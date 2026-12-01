//! A mutational stage.
//!
//! A port of LibAFL's `perform_mutational`, the loop behind its `StdMutationalStage` and `StdPowerMutationalStage`.

use libafl::{
    HasMetadata,
    corpus::{Corpus, CorpusId},
    executors::ExitKind,
    fuzzer::{ExecutionProcessor, HasScheduler},
    inputs::BytesInput,
    mutators::{MutationResult, Mutator},
    observers::ObserversTuple,
    schedulers::{Scheduler, TestcaseScore, testcase_score::CorpusPowerTestcaseScore},
    stages::mutational::DEFAULT_MUTATIONAL_MAX_ITERATIONS,
    state::{HasCorpus, HasRand},
};
use libafl_bolts::{nonzero, rands::Rand};

use crate::fuzzer::Error;

/// How many mutations a stage makes of an entry.
#[derive(Debug, Clone, Copy)]
pub(super) enum Iterations {
    /// 1 to 128 at random, as `StdMutationalStage` does.
    Random,
    /// The entry's power score, as `StdPowerMutationalStage` does.
    Power,
}

/// A stage mutating one corpus entry at a time.
#[derive(Debug)]
pub(super) struct MutationalStage<M> {
    mutator: M,
    iterations: Iterations,
    /// The entry being mutated, and how many mutations are left.
    current: Option<(CorpusId, usize)>,
}

impl<M> MutationalStage<M> {
    pub(super) fn new(mutator: M, iterations: Iterations) -> Self {
        Self {
            mutator,
            iterations,
            current: None,
        }
    }

    /// Start mutating corpus entry `id`.
    pub(super) fn start<S>(&mut self, state: &mut S, id: CorpusId) -> Result<(), Error>
    where
        S: HasCorpus<BytesInput> + HasMetadata + HasRand,
    {
        let iterations = match self.iterations {
            Iterations::Random => {
                1 + state
                    .rand_mut()
                    .below(nonzero!(DEFAULT_MUTATIONAL_MAX_ITERATIONS))
            }
            Iterations::Power => {
                let mut testcase = state.corpus().get(id)?.borrow_mut();
                CorpusPowerTestcaseScore::compute(state, &mut testcase)? as usize
            }
        };
        self.current = Some((id, iterations));
        Ok(())
    }

    /// The next mutation of the entry, or `None` once they're all done.
    pub(super) fn next<S>(&mut self, state: &mut S) -> Result<Option<BytesInput>, Error>
    where
        M: Mutator<BytesInput, S>,
        S: HasCorpus<BytesInput>,
    {
        while let Some((id, left)) = &mut self.current {
            if *left == 0 {
                self.current = None;
                break;
            }
            *left -= 1;
            let mut input = state.corpus().cloned_input_for_id(*id)?;
            // A mutation that changed nothing isn't run.
            if self.mutator.mutate(state, &mut input)? == MutationResult::Mutated {
                return Ok(Some(input));
            }
        }
        Ok(None)
    }

    /// Judge a run of the last mutation, and tell the mutator what it added.
    pub(super) fn report<Z, S, EM, OT>(
        &mut self,
        fuzzer: &mut Z,
        state: &mut S,
        mgr: &mut EM,
        observers: &OT,
        input: &BytesInput,
        exit_kind: ExitKind,
    ) -> Result<(), Error>
    where
        M: Mutator<BytesInput, S>,
        Z: ExecutionProcessor<EM, BytesInput, OT, S> + HasScheduler<BytesInput, S>,
        OT: ObserversTuple<BytesInput, S>,
    {
        fuzzer
            .scheduler_mut()
            .on_evaluation(state, input, observers)?;
        let (_result, added) =
            fuzzer.evaluate_execution(state, mgr, input, observers, &exit_kind, true)?;
        self.mutator.post_exec(state, added)?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use std::borrow::Cow;

    use libafl::{
        corpus::{InMemoryCorpus, Testcase},
        state::StdState,
    };
    use libafl_bolts::{Named, rands::StdRand};

    use super::*;

    /// A mutator whose mutations change nothing.
    struct Unchanged;

    impl Named for Unchanged {
        fn name(&self) -> &Cow<'static, str> {
            &Cow::Borrowed("Unchanged")
        }
    }

    impl<S> Mutator<BytesInput, S> for Unchanged {
        fn mutate(
            &mut self,
            _state: &mut S,
            _input: &mut BytesInput,
        ) -> Result<MutationResult, libafl::Error> {
            Ok(MutationResult::Skipped)
        }

        fn post_exec(
            &mut self,
            _state: &mut S,
            _new_corpus_id: Option<CorpusId>,
        ) -> Result<(), libafl::Error> {
            Ok(())
        }
    }

    #[test]
    fn mutations_that_change_nothing_are_not_run() {
        let mut state = StdState::new(
            StdRand::with_seed(1),
            InMemoryCorpus::<BytesInput>::new(),
            InMemoryCorpus::<BytesInput>::new(),
            &mut (),
            &mut (),
        )
        .unwrap();
        let id = state
            .corpus_mut()
            .add(Testcase::new(BytesInput::new(b"entry".to_vec())))
            .unwrap();

        let mut stage = MutationalStage::new(Unchanged, Iterations::Random);
        stage.start(&mut state, id).unwrap();
        assert_eq!(stage.next(&mut state).unwrap(), None);
    }
}

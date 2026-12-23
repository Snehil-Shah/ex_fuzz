//! A length and time penalty.
//!
//! A port of LibAFL's `LenTimeMulTestcasePenalty`, over the inputs' total length.

// NOTE: LibAFL's needs the input to implement `HasLen`, which `MultipartInput` doesn't.

use libafl::{corpus::Testcase, schedulers::TestcasePenalty};

use super::Inputs;

/// Execution time in milliseconds times length, favoring small and quick entries.
#[derive(Debug, Clone)]
pub(super) struct LenTimePenalty;

impl<S> TestcasePenalty<Inputs, S> for LenTimePenalty {
    fn compute(_state: &S, entry: &mut Testcase<Inputs>) -> Result<f64, libafl::Error> {
        let len: usize = entry.input().as_ref().map_or(0, |input| {
            input
                .parts()
                .iter()
                .map(|(_, part)| part.as_ref().len())
                .sum()
        });
        Ok(entry.exec_time().map_or(1, |time| time.as_millis()) as f64 * len as f64)
    }
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use super::*;
    use crate::drivers::libafl::to_inputs;

    fn penalty(inputs: &[&[u8]], exec_time: Option<Duration>) -> f64 {
        let mut entry = Testcase::new(to_inputs(
            inputs.iter().map(|input| input.to_vec()).collect(),
        ));
        if let Some(time) = exec_time {
            entry.set_exec_time(time);
        }
        LenTimePenalty::compute(&(), &mut entry).unwrap()
    }

    #[test]
    fn multiplies_execution_time_in_milliseconds_by_the_inputs_total_length() {
        assert_eq!(
            penalty(&[b"ab", b"cde"], Some(Duration::from_millis(3))),
            15.0
        );
    }

    #[test]
    fn counts_an_execution_time_not_yet_measured_as_one_millisecond() {
        assert_eq!(penalty(&[b"ab", b"cde"], None), 5.0);
    }
}

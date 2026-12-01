//! The Erlang bindings.

use std::sync::{Mutex, MutexGuard};

use crate::cmplog::{self, Operands};
use crate::coverage;
use crate::fuzzer::{Config, Engine, Outcome, Verdict};
use rustler::types::tuple::get_tuple;
use rustler::{Atom, Binary, Encoder, Env, NewBinary, NifMap, NifResult, ResourceArc, Term};

mod atoms {
    rustler::atoms! { ok, crash, timeout, none, corpus, solution }
}

/// An engine held by Erlang as a resource (mutex allows one caller at a time).
struct EngineResource(Mutex<Engine>);

#[rustler::resource_impl]
impl rustler::Resource for EngineResource {}

/// Engine options, decoded from an Elixir map.
#[derive(NifMap)]
struct EngineOpts<'a> {
    coverage_probes: usize,
    cmp_sites: usize,
    tokens: Vec<Binary<'a>>,
    seeds: Vec<Binary<'a>>,
    max_input_len: usize,
    rng_seed: Option<u64>,
}

/// Engine stats, encoded as an Elixir map.
#[derive(NifMap)]
struct EngineStats {
    corpus: usize,
    solutions: usize,
    executions: u64,
}

// Engine

/// [`Engine::new`]: `{:ok, engine}` or `{:error, message}`.
#[rustler::nif]
fn new(opts: EngineOpts) -> Result<ResourceArc<EngineResource>, String> {
    let config = Config {
        coverage_probes: opts.coverage_probes,
        cmp_sites: opts.cmp_sites,
        tokens: opts
            .tokens
            .iter()
            .map(|token| token.as_slice().to_vec())
            .collect(),
        seeds: opts
            .seeds
            .iter()
            .map(|seed| seed.as_slice().to_vec())
            .collect(),
        max_input_len: opts.max_input_len,
        rng_seed: opts.rng_seed,
    };
    let engine = Engine::new(config).map_err(|e| e.to_string())?;
    Ok(ResourceArc::new(EngineResource(Mutex::new(engine))))
}

/// [`Engine::next`], returning the input as a binary.
#[rustler::nif]
fn next<'a>(env: Env<'a>, engine: ResourceArc<EngineResource>) -> NifResult<Binary<'a>> {
    let input = lock(&engine)?.next().map_err(|e| raise(&e.to_string()))?;
    Ok(binary(env, &input))
}

/// [`Engine::report`], returning the verdict as an atom.
#[rustler::nif]
fn report(engine: ResourceArc<EngineResource>, outcome: Atom) -> NifResult<Atom> {
    let outcome = decode_outcome(outcome)?;
    let verdict = lock(&engine)?
        .report(outcome)
        .map_err(|e| raise(&e.to_string()))?;
    Ok(encode_verdict(verdict))
}

/// [`Engine::stats`], as an Elixir map.
#[rustler::nif]
fn stats(engine: ResourceArc<EngineResource>) -> NifResult<EngineStats> {
    let stats = lock(&engine)?.stats();
    Ok(EngineStats {
        corpus: stats.corpus,
        solutions: stats.solutions,
        executions: stats.executions,
    })
}

/// `:ok | :crash | :timeout`.
fn decode_outcome(atom: Atom) -> NifResult<Outcome> {
    if atom == atoms::ok() {
        Ok(Outcome::Ok)
    } else if atom == atoms::crash() {
        Ok(Outcome::Crash)
    } else if atom == atoms::timeout() {
        Ok(Outcome::Timeout)
    } else {
        Err(rustler::Error::BadArg)
    }
}

/// `:none | :corpus | :solution`.
fn encode_verdict(verdict: Verdict) -> Atom {
    match verdict {
        Verdict::None => atoms::none(),
        Verdict::Corpus => atoms::corpus(),
        Verdict::Solution => atoms::solution(),
    }
}

/// Lock the engine for this call.
fn lock(engine: &EngineResource) -> NifResult<MutexGuard<'_, Engine>> {
    engine
        .0
        .lock()
        .map_err(|_| raise("engine mutex poisoned by an earlier panic"))
}

/// Raise `message` as an Erlang exception.
fn raise(message: &str) -> rustler::Error {
    rustler::Error::RaiseTerm(Box::new(message.to_string()))
}

// Probes

/// [`coverage::hit`], returning `:ok`. Instrumented code calls this at the start of every clause body.
#[rustler::nif]
fn coverage_hit(id: usize) -> Atom {
    coverage::hit(id);
    atoms::ok()
}

/// [`coverage::get`], as an integer.
#[rustler::nif]
fn coverage_get(id: usize) -> u8 {
    coverage::get(id)
}

/// [`cmplog::log`], returning `:ok`. Instrumented code calls this at each comparison of two runtime values.
#[rustler::nif]
fn cmp_pair(site: usize, left: Term, right: Term) -> Atom {
    if cmplog::enabled() {
        log_pair(site, left, right, false);
    }
    atoms::ok()
}

/// [`cmplog::log`], returning `:ok`. Instrumented code calls this at each comparison with a constant.
#[rustler::nif]
fn cmp_const(site: usize, constant: Term, value: Term) -> Atom {
    if cmplog::enabled() {
        log_pair(site, constant, value, true);
    }
    atoms::ok()
}

/// [`cmplog::log`] of the values at paths `left` and `right` in `term`, returning `:ok`.
/// Instrumented code calls this where patterns or guards compare two variables.
#[rustler::nif]
fn cmp_paths<'a>(site: usize, term: Term<'a>, left: Term<'a>, right: Term<'a>) -> Atom {
    if cmplog::enabled()
        && let (Some(left_value), Some(right_value)) = (at_path(term, left), at_path(term, right))
    {
        log_pair(site, left_value, right_value, false);
    }
    atoms::ok()
}

/// Logs `left` against `right`.
fn log_pair(site: usize, left: Term, right: Term, left_is_const: bool) {
    if let (Ok(left), Ok(right)) = (left.decode::<Binary>(), right.decode::<Binary>()) {
        cmplog::log(
            site,
            Operands::Bytes(left.as_slice().to_vec(), right.as_slice().to_vec()),
        );
    } else if let (Some(left), Some(right)) = (integer(left), integer(right)) {
        cmplog::log(
            site,
            Operands::Integers {
                left,
                right,
                left_is_const,
            },
        );
    }
    // A binary against a map or list.
    else if left.decode::<Binary>().is_ok() {
        log_expected(site, right, None, left);
    } else if right.decode::<Binary>().is_ok() {
        log_expected(site, left, None, right);
    }
}

/// [`cmplog::log`] for each entry, returning `:ok`. An entry `{path, literal}` compares a literal with the
/// whole term at `path` in `term`, and `{path, offset, literal}` with the bytes at `offset`.
/// Instrumented code calls this where patterns, guards, calls and map lookups compare with literals.
#[rustler::nif]
fn cmp_expected<'a>(first_site: usize, term: Term<'a>, literals: Term<'a>) -> Atom {
    if !cmplog::enabled() {
        return atoms::ok();
    }
    let Ok(literals) = literals.into_list_iterator() else {
        return atoms::ok();
    };
    for (i, entry) in literals.enumerate() {
        let (path, offset, literal) = match get_tuple(entry).as_deref() {
            Ok([path, literal]) => (*path, None, *literal),
            Ok([path, offset, literal]) => (*path, offset.decode::<i64>().ok(), *literal),
            _ => continue,
        };
        if let Some(found) = at_path(term, path) {
            log_expected(first_site + i, found, offset, literal);
        }
    }
    atoms::ok()
}

/// The term at `path` in `term`.
fn at_path<'a>(term: Term<'a>, path: Term<'a>) -> Option<Term<'a>> {
    path.into_list_iterator()
        .ok()?
        .try_fold(term, |term, step| {
            // Each step is a tuple position, a list position or a map key.
            if let Ok(elements) = get_tuple(term) {
                elements.get(step.decode::<usize>().ok()?).copied()
            } else if term.is_list() {
                term.into_list_iterator()
                    .ok()?
                    .nth(step.decode::<usize>().ok()?)
            } else {
                term.map_get(step).ok()
            }
        })
}

/// Logs `literal` against `found`.
fn log_expected(site: usize, found: Term, offset: Option<i64>, literal: Term) {
    if let Ok(literal) = literal.decode::<Binary>() {
        if let Ok(found) = found.decode::<Binary>() {
            let bytes = match offset {
                Some(offset) => window(found.as_slice(), offset, literal.len()),
                None => found.as_slice(),
            };
            cmplog::log(
                site,
                Operands::Bytes(literal.as_slice().to_vec(), bytes.to_vec()),
            );
        }
        // A binary against a map or list is compared with each of its keys or elements.
        else if let Ok(keys) = found.decode::<rustler::types::map::MapIterator>() {
            for (key, _value) in keys {
                log_bytes(site, &literal, key);
            }
        } else if let Ok(elements) = found.into_list_iterator() {
            for element in elements {
                log_bytes(site, &literal, element);
            }
        }
    } else if let (Some(left), Some(right)) = (integer(literal), integer(found)) {
        cmplog::log(
            site,
            Operands::Integers {
                left,
                right,
                left_is_const: true,
            },
        );
    }
}

fn log_bytes(site: usize, literal: &Binary, found: Term) {
    if let Ok(found) = found.decode::<Binary>() {
        cmplog::log(
            site,
            Operands::Bytes(literal.as_slice().to_vec(), found.as_slice().to_vec()),
        );
    }
}

/// The `len` bytes at `offset` in `bytes`.
fn window(bytes: &[u8], offset: i64, len: usize) -> &[u8] {
    let start = match usize::try_from(offset) {
        Ok(offset) => offset.min(bytes.len()),
        Err(_) => bytes.len().saturating_sub(offset.unsigned_abs() as usize),
    };
    &bytes[start..(start + len).min(bytes.len())]
}

/// An integer's 64 bits.
fn integer(term: Term) -> Option<u64> {
    term.decode::<u64>()
        .ok()
        .or_else(|| term.decode::<i64>().ok().map(|n| n as u64))
}

/// [`cmplog::get`], each comparison as `{left, right}`.
#[rustler::nif]
fn cmp_get(env: Env, site: usize) -> Vec<Term> {
    cmplog::get(site)
        .iter()
        .map(|operands| match operands {
            Operands::Bytes(left, right) => (binary(env, left), binary(env, right)).encode(env),
            Operands::Integers { left, right, .. } => (left, right).encode(env),
        })
        .collect()
}

/// `bytes` as an Erlang binary.
fn binary<'a>(env: Env<'a>, bytes: &[u8]) -> Binary<'a> {
    let mut binary = NewBinary::new(env, bytes.len());
    binary.as_mut_slice().copy_from_slice(bytes);
    binary.into()
}

rustler::init!("Elixir.ExFuzz.Engine");

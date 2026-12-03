//! The Erlang bindings.

use std::sync::{Mutex, MutexGuard};

use crate::cmplog::{self, Operands};
use crate::coverage;
use crate::fuzzer::{Config, Engine, Outcome, Verdict};
use rustler::codegen_runtime::{c_char, c_int, handle_nif_result};
use rustler::sys::{ErlNifEnv, ErlNifTerm, enif_get_uint64, enif_make_badarg};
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
    seeds: Vec<Vec<Binary<'a>>>,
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
            .map(|seed| seed.iter().map(|input| input.as_slice().to_vec()).collect())
            .collect(),
        max_input_len: opts.max_input_len,
        rng_seed: opts.rng_seed,
    };
    let engine = Engine::new(config).map_err(|e| e.to_string())?;
    Ok(ResourceArc::new(EngineResource(Mutex::new(engine))))
}

/// [`Engine::next`], returning the inputs as binaries.
#[rustler::nif]
fn next<'a>(env: Env<'a>, engine: ResourceArc<EngineResource>) -> NifResult<Vec<Binary<'a>>> {
    let input = lock(&engine)?.next().map_err(|e| raise(&e.to_string()))?;
    Ok(input.iter().map(|input| binary(env, input)).collect())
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

// NOTE: Probes run in the hot path inside instrumented code, hence implemented as raw NIFs.

/// Register `func` as the NIF `name`/`arity`.
macro_rules! raw_nif {
    ($name:literal, $arity:literal, $func:ident) => {
        rustler::codegen_runtime::inventory::submit!(rustler::Nif {
            name: concat!($name, "\0").as_ptr() as *const c_char,
            arity: $arity,
            flags: 0,
            raw_func: $func,
        });
    };
}

/// [`coverage::hit`], returning `:ok`. Instrumented code calls this at the start of every clause body.
unsafe extern "C" fn coverage_hit(
    env: *mut ErlNifEnv,
    _argc: c_int,
    argv: *const ErlNifTerm,
) -> ErlNifTerm {
    let mut id: u64 = 0;
    // SAFETY: the VM passes `argv` with the registered arity's terms.
    if unsafe { enif_get_uint64(env, *argv, &mut id) } == 0 || !coverage::hit(id as usize) {
        return unsafe { enif_make_badarg(env) };
    }
    atoms::ok().as_c_arg()
}
raw_nif!("coverage_hit", 1, coverage_hit);

/// [`coverage::get`], as an integer.
#[rustler::nif]
fn coverage_get(id: usize) -> u8 {
    coverage::get(id)
}

/// [`cmplog::log`], returning `:ok`.
unsafe fn cmp_probe(
    env: *mut ErlNifEnv,
    argc: c_int,
    argv: *const ErlNifTerm,
    log: for<'a> fn(&[Term<'a>]) -> NifResult<()>,
) -> ErlNifTerm {
    if !cmplog::enabled() {
        return atoms::ok().as_c_arg();
    }
    let lifetime = ();
    // SAFETY: the VM passes a live `env` and `argc` terms, as to any NIF.
    let env = unsafe { Env::new(&lifetime, env) };
    let args: Vec<Term> = unsafe { std::slice::from_raw_parts(argv, argc as usize) }
        .iter()
        .map(|&term| unsafe { Term::new(env, term) })
        .collect();
    let result = std::panic::catch_unwind(move || log(&args).map(|()| atoms::ok()));
    unsafe { handle_nif_result(result, env).apply(env) }
}

/// [`cmplog::log`], returning `:ok`. Instrumented code calls this at each comparison of two runtime values.
unsafe extern "C" fn cmp_pair(
    env: *mut ErlNifEnv,
    argc: c_int,
    argv: *const ErlNifTerm,
) -> ErlNifTerm {
    unsafe {
        cmp_probe(env, argc, argv, |args| {
            log_pair(args[0].decode()?, args[1], args[2], false);
            Ok(())
        })
    }
}
raw_nif!("cmp_pair", 3, cmp_pair);

/// [`cmplog::log`], returning `:ok`. Instrumented code calls this at each comparison with a constant.
unsafe extern "C" fn cmp_const(
    env: *mut ErlNifEnv,
    argc: c_int,
    argv: *const ErlNifTerm,
) -> ErlNifTerm {
    unsafe {
        cmp_probe(env, argc, argv, |args| {
            log_pair(args[0].decode()?, args[1], args[2], true);
            Ok(())
        })
    }
}
raw_nif!("cmp_const", 3, cmp_const);

/// [`cmplog::log`] of the values at paths `left` and `right` in `term`, returning `:ok`.
/// Instrumented code calls this where patterns or guards compare two variables.
unsafe extern "C" fn cmp_paths(
    env: *mut ErlNifEnv,
    argc: c_int,
    argv: *const ErlNifTerm,
) -> ErlNifTerm {
    unsafe {
        cmp_probe(env, argc, argv, |args| {
            if let (Some(left), Some(right)) =
                (at_path(args[1], args[2]), at_path(args[1], args[3]))
            {
                log_pair(args[0].decode()?, left, right, false);
            }
            Ok(())
        })
    }
}
raw_nif!("cmp_paths", 4, cmp_paths);

/// Logs `left` against `right`.
fn log_pair(site: usize, left: Term, right: Term, left_is_const: bool) {
    if let (Ok(left), Ok(right)) = (left.decode::<Binary>(), right.decode::<Binary>()) {
        cmplog::log(
            site,
            Operands::Bytes(left.as_slice().to_vec(), right.as_slice().to_vec()),
        );
    } else if let Some((left, right)) = numbers(left, right) {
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
unsafe extern "C" fn cmp_expected(
    env: *mut ErlNifEnv,
    argc: c_int,
    argv: *const ErlNifTerm,
) -> ErlNifTerm {
    unsafe {
        cmp_probe(env, argc, argv, |args| {
            let first_site: usize = args[0].decode()?;
            let Ok(literals) = args[2].into_list_iterator() else {
                return Ok(());
            };
            for (i, entry) in literals.enumerate() {
                let (path, offset, literal) = match get_tuple(entry).as_deref() {
                    Ok([path, literal]) => (*path, None, *literal),
                    Ok([path, offset, literal]) => (*path, offset.decode::<i64>().ok(), *literal),
                    _ => continue,
                };
                if let Some(found) = at_path(args[1], path) {
                    log_expected(first_site + i, found, offset, literal);
                }
            }
            Ok(())
        })
    }
}
raw_nif!("cmp_expected", 3, cmp_expected);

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
    } else if let Some((left, right)) = numbers(literal, found) {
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

/// Two numbers as 64-bit patterns.
fn numbers(left: Term, right: Term) -> Option<(u64, u64)> {
    if let (Some(left), Some(right)) = (integer(left), integer(right)) {
        return Some((left, right));
    }
    Some((float(left)?.to_bits(), float(right)?.to_bits()))
}

fn float(term: Term) -> Option<f64> {
    term.decode::<f64>()
        .ok()
        .or_else(|| term.decode::<i64>().ok().map(|n| n as f64))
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

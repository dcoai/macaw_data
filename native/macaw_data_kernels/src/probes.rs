//! The suite's probes (spec/04 §1.7), built only with the `probes` feature, which the Elixir
//! side turns on under `config :macaw_data, native_probes: true`, this project's test
//! configuration, so an adopter's build exports none.

/// Indexes past a slice: the bounds check panics, and Rustler raises the panic in the
/// caller as `:nif_panicked`, for the test that a kernel's panic is never silent.
#[rustler::nif]
fn panic_probe(n: usize) -> u32 {
    let held = [1u32, 2, 3];
    held[n]
}

use rustler::{Encoder, Env, Term};

use crate::buffers::{Allocs, Fault, answer};
use crate::{filter, finish, group, ladder};

// -- the allocation probes (macaw_data#101) ------------------------------------------------
//
// Each kernel that allocates, run with its allocations counted and the `fail_at`th failed
// (`0`, none): `{answer, allocations, live}`, `live` the blocks still held when it
// returned, which is 0 on every return.

fn probed<'a>(
    env: Env<'a>,
    fail_at: usize,
    kernel: impl FnOnce(&Allocs) -> Result<Term<'a>, Fault>,
) -> Term<'a> {
    let allocs = Allocs::new(fail_at);
    let result = answer(env, kernel(&allocs));
    (result, allocs.calls() as u64, allocs.live() as i64).encode(env)
}

#[rustler::nif]
#[allow(
    clippy::too_many_arguments,
    reason = "the kernel's own arguments, and fail_at"
)]
fn ladder_probe<'a>(
    env: Env<'a>,
    fail_at: usize,
    xform: u8,
    xdata: Term<'a>,
    xvalid: Term<'a>,
    yform: u8,
    ydata: Term<'a>,
    yvalid: Term<'a>,
    first: usize,
    count: usize,
    kind: u8,
    k: i64,
) -> Term<'a> {
    let args = ladder::Args {
        xform,
        xdata,
        xvalid,
        yform,
        ydata,
        yvalid,
        first,
        count,
        kind,
        k,
    };
    probed(env, fail_at, |allocs| ladder::ladder(env, &args, allocs))
}

// -- the timing probes (macaw_data#297) ---------------------------------------------------
//
// Each kernel a bound test times, run once with the CPU time of the scheduler thread that
// ran it read before and after: `{answer, ns}`. A thread's CPU clock stops while the OS
// runs another thread, so a loaded host does not reach it, as it reaches a wall clock read
// around the NIF; it is the kernel's own work, which spec/04 §1.7's 1 ms rule bounds.

/// The calling thread's own CPU time in nanoseconds (`CLOCK_THREAD_CPUTIME_ID`), read
/// through nix's safe wrapper. The clock is always there on the hosts the kernels build for,
/// so a failed read is a broken host, and panics, raised in the caller.
fn thread_ns() -> u64 {
    let now = nix::time::clock_gettime(nix::time::ClockId::CLOCK_THREAD_CPUTIME_ID)
        .expect("the thread's own CPU clock is readable");
    let secs = u64::try_from(now.tv_sec()).expect("a thread's CPU time is not negative");
    let nanos = u64::try_from(now.tv_nsec()).expect("a thread's CPU time is not negative");
    secs * 1_000_000_000 + nanos
}

fn timed<'a>(env: Env<'a>, kernel: impl FnOnce() -> Term<'a>) -> Term<'a> {
    let before = thread_ns();
    let result = kernel();
    let ns = thread_ns() - before;
    (result, ns).encode(env)
}

#[rustler::nif]
#[allow(clippy::too_many_arguments, reason = "the kernel's own arguments")]
fn ladder_timed<'a>(
    env: Env<'a>,
    xform: u8,
    xdata: Term<'a>,
    xvalid: Term<'a>,
    yform: u8,
    ydata: Term<'a>,
    yvalid: Term<'a>,
    first: usize,
    count: usize,
    kind: u8,
    k: i64,
) -> Term<'a> {
    let args = ladder::Args {
        xform,
        xdata,
        xvalid,
        yform,
        ydata,
        yvalid,
        first,
        count,
        kind,
        k,
    };
    timed(env, || {
        answer(env, ladder::ladder(env, &args, &Allocs::new(0)))
    })
}

#[rustler::nif]
#[allow(
    clippy::too_many_arguments,
    reason = "the kernel's own arguments, and fail_at"
)]
fn m4_finish_probe<'a>(
    env: Env<'a>,
    fail_at: usize,
    pieces: Term<'a>,
    k: i64,
    extent: u8,
    lo: Term<'a>,
    hi: Term<'a>,
    width: i64,
) -> Term<'a> {
    let args = finish::M4Args {
        k,
        extent,
        lo,
        hi,
        width,
    };
    probed(env, fail_at, |allocs| {
        finish::m4_finish(env, pieces, &args, allocs)
    })
}

#[rustler::nif]
fn lttb_finish_probe<'a>(env: Env<'a>, fail_at: usize, pieces: Term<'a>, n: i64) -> Term<'a> {
    probed(env, fail_at, |allocs| {
        finish::lttb_finish(env, pieces, n, allocs)
    })
}

#[rustler::nif]
fn m4_finish_timed<'a>(
    env: Env<'a>,
    pieces: Term<'a>,
    k: i64,
    extent: u8,
    lo: Term<'a>,
    hi: Term<'a>,
    width: i64,
) -> Term<'a> {
    let args = finish::M4Args {
        k,
        extent,
        lo,
        hi,
        width,
    };
    timed(env, || {
        answer(env, finish::m4_finish(env, pieces, &args, &Allocs::new(0)))
    })
}

#[rustler::nif]
fn lttb_finish_timed<'a>(env: Env<'a>, pieces: Term<'a>, n: i64) -> Term<'a> {
    timed(env, || {
        answer(env, finish::lttb_finish(env, pieces, n, &Allocs::new(0)))
    })
}

#[rustler::nif]
#[allow(
    clippy::too_many_arguments,
    reason = "the kernel's own arguments, and fail_at"
)]
fn group_sum_probe<'a>(
    env: Env<'a>,
    fail_at: usize,
    vform: u8,
    vdata: Term<'a>,
    vvalid: Term<'a>,
    grouped: bool,
    codes: Term<'a>,
    cvalid: Term<'a>,
    ncodes: usize,
    first: usize,
    count: usize,
    limit: usize,
) -> Term<'a> {
    let args = group::Args {
        vform,
        vdata,
        vvalid,
        grouped,
        codes,
        cvalid,
        ncodes,
        first,
        count,
        limit,
    };
    probed(env, fail_at, |allocs| group::group_sum(env, &args, allocs))
}

#[rustler::nif]
#[allow(clippy::too_many_arguments, reason = "the kernel's own arguments")]
fn group_sum_timed<'a>(
    env: Env<'a>,
    vform: u8,
    vdata: Term<'a>,
    vvalid: Term<'a>,
    grouped: bool,
    codes: Term<'a>,
    cvalid: Term<'a>,
    ncodes: usize,
    first: usize,
    count: usize,
    limit: usize,
) -> Term<'a> {
    let args = group::Args {
        vform,
        vdata,
        vvalid,
        grouped,
        codes,
        cvalid,
        ncodes,
        first,
        count,
        limit,
    };
    timed(env, || {
        answer(env, group::group_sum(env, &args, &Allocs::new(0)))
    })
}

#[rustler::nif]
#[allow(
    clippy::too_many_arguments,
    reason = "the kernel's own arguments, and fail_at"
)]
fn filter_mask_probe<'a>(
    env: Env<'a>,
    fail_at: usize,
    mode: u8,
    data: Term<'a>,
    validity: Term<'a>,
    first: usize,
    count: usize,
    cmp: u8,
    value: Term<'a>,
    present: bool,
    missing: bool,
    pass: Term<'a>,
    ncodes: usize,
) -> Term<'a> {
    let args = filter::MaskArgs {
        mode,
        data,
        validity,
        first,
        count,
        cmp,
        value,
        present,
        missing,
        pass,
        ncodes,
    };
    probed(env, fail_at, |allocs| {
        filter::filter_mask(env, &args, allocs)
    })
}

#[rustler::nif]
#[allow(clippy::too_many_arguments, reason = "the kernel's own arguments")]
fn filter_mask_timed<'a>(
    env: Env<'a>,
    mode: u8,
    data: Term<'a>,
    validity: Term<'a>,
    first: usize,
    count: usize,
    cmp: u8,
    value: Term<'a>,
    present: bool,
    missing: bool,
    pass: Term<'a>,
    ncodes: usize,
) -> Term<'a> {
    let args = filter::MaskArgs {
        mode,
        data,
        validity,
        first,
        count,
        cmp,
        value,
        present,
        missing,
        pass,
        ncodes,
    };
    timed(env, || {
        answer(env, filter::filter_mask(env, &args, &Allocs::new(0)))
    })
}

// A gather allocates only for indexes it is given as a list, which it collects
// (macaw_data#484): its allocation probes give it one.

#[rustler::nif]
fn take_probe<'a>(
    env: Env<'a>,
    fail_at: usize,
    data: Term<'a>,
    width: usize,
    indexes: Term<'a>,
    base: usize,
) -> Term<'a> {
    probed(env, fail_at, |allocs| {
        filter::take(env, data, width, indexes, base, allocs)
    })
}

#[rustler::nif]
fn take_bits_probe<'a>(
    env: Env<'a>,
    fail_at: usize,
    bitmap: Term<'a>,
    indexes: Term<'a>,
    base: usize,
) -> Term<'a> {
    probed(env, fail_at, |allocs| {
        filter::take_bits(env, bitmap, indexes, base, allocs)
    })
}

#[rustler::nif]
fn take_timed<'a>(
    env: Env<'a>,
    data: Term<'a>,
    width: usize,
    indexes: Term<'a>,
    base: usize,
) -> Term<'a> {
    timed(env, || {
        answer(
            env,
            filter::take(env, data, width, indexes, base, &Allocs::new(0)),
        )
    })
}

#[rustler::nif]
fn take_bits_timed<'a>(env: Env<'a>, bitmap: Term<'a>, indexes: Term<'a>, base: usize) -> Term<'a> {
    timed(env, || {
        answer(
            env,
            filter::take_bits(env, bitmap, indexes, base, &Allocs::new(0)),
        )
    })
}

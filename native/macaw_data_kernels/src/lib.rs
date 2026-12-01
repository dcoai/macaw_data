//! macaw_data's native kernels in Rust (spec/04 §1.7, macaw_data#476): each reads a column's
//! packed Arrow buffers (spec/01 §1.1) in place and answers exactly what the step's Elixir
//! path answers. Ported one for one from the Zig kernels, with the same names, arities and
//! answers, and a normal and a dirty-scheduler NIF for each.
//!
//! Safe Rust: a slice is bounds-checked and integer overflow panics in every build
//! (Cargo.toml's release profile), so a fault the checks catch panics rather than reading
//! past a buffer. Rustler catches the panic at the NIF's edge and raises `:nif_panicked` in
//! the calling process, loud, never a silent wrong answer. Floating point is IEEE without
//! reassociation or contraction, Rust's only mode, so an expression rounds as the Elixir
//! path's does.
//!
//! This file is the NIFs' surface alone; each family lives in its own file:
//! - `buffers.rs`: binaries in place, bitmaps, little-endian reads, the answers' faults,
//!   growing lists counted by the call's allocations, the one fresh binary;
//! - `ladder.rs`: the ladder partial (spec/04 §4.5.1);
//! - `finish.rs`: m4's columns and lttb's selection over packed pieces (§4.5.4);
//! - `group.rs`: the exact sum by group over dictionary codes (spec/04 §5.1);
//! - `filter.rs`: filter's mask and the gather of fixed-width slots and bits (§4.1.1);
//! - `extremes.rs`: a column's first least and greatest slot (spec/02 §2.2);
//! - `probes.rs`: the suite's probes, built only with the `probes` feature.

mod buffers;
mod extremes;
mod filter;
mod finish;
mod group;
mod ladder;
#[cfg(feature = "probes")]
mod probes;

use rustler::{Env, Term};

use buffers::{Allocs, answer};

/// The CRC-32 of `src/*.rs` in name order, computed by `build.rs` when the crate builds.
mod sources {
    include!(concat!(env!("OUT_DIR"), "/digest.rs"));
}

/// The kernels' interface version, read once at start (`Macaw.Data.Native`): the library
/// answers only when it is the version the Elixir side was compiled against. The same as
/// the Zig kernels', whose interface each ported kernel keeps.
#[rustler::nif]
fn abi() -> u32 {
    9
}

/// The CRC-32 of the kernels' own Rust sources (macaw_data#300): `Macaw.Data.Native`
/// computes the same of the files it was compiled beside, and the start refuses a library
/// whose sources differ, so a stale library can never answer.
#[rustler::nif]
fn digest() -> u32 {
    sources::DIGEST
}

/// The first least and greatest present slot of a view (`extremes.rs`).
#[rustler::nif(name = "extremes")]
fn extremes_normal<'a>(
    env: Env<'a>,
    form: u8,
    data: Term<'a>,
    validity: Term<'a>,
    first: usize,
    count: usize,
) -> Term<'a> {
    extremes::extremes(env, form, data, validity, first, count)
}

/// `extremes` on a dirty CPU scheduler, for a call past what a normal scheduler takes within
/// 1 ms (`Macaw.Data.Native.scheduler/1`).
#[rustler::nif(name = "extremes_dirty", schedule = "DirtyCpu")]
fn extremes_dirty<'a>(
    env: Env<'a>,
    form: u8,
    data: Term<'a>,
    validity: Term<'a>,
    first: usize,
    count: usize,
) -> Term<'a> {
    extremes::extremes(env, form, data, validity, first, count)
}

/// A view's piece of the ladder partial (`ladder.rs`).
#[rustler::nif(name = "ladder")]
#[allow(
    clippy::too_many_arguments,
    reason = "the NIF's arguments, as the Zig kernel takes them"
)]
fn ladder_normal<'a>(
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
    answer(env, ladder::ladder(env, &args, &Allocs::new(0)))
}

/// `ladder` on a dirty CPU scheduler.
#[rustler::nif(name = "ladder_dirty", schedule = "DirtyCpu")]
#[allow(
    clippy::too_many_arguments,
    reason = "the NIF's arguments, as the Zig kernel takes them"
)]
fn ladder_dirty<'a>(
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
    answer(env, ladder::ladder(env, &args, &Allocs::new(0)))
}

/// `M4.finish/3`'s refs from the merged partial's pieces (`finish.rs`).
#[rustler::nif(name = "m4_finish")]
fn m4_finish_normal<'a>(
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
    answer(env, finish::m4_finish(env, pieces, &args, &Allocs::new(0)))
}

/// `m4_finish` on a dirty CPU scheduler.
#[rustler::nif(name = "m4_finish_dirty", schedule = "DirtyCpu")]
fn m4_finish_dirty<'a>(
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
    answer(env, finish::m4_finish(env, pieces, &args, &Allocs::new(0)))
}

/// `Lttb.finish/3`'s refs from the merged partial's pieces (`finish.rs`).
#[rustler::nif(name = "lttb_finish")]
fn lttb_finish_normal<'a>(env: Env<'a>, pieces: Term<'a>, n: i64) -> Term<'a> {
    answer(env, finish::lttb_finish(env, pieces, n, &Allocs::new(0)))
}

/// `lttb_finish` on a dirty CPU scheduler.
#[rustler::nif(name = "lttb_finish_dirty", schedule = "DirtyCpu")]
fn lttb_finish_dirty<'a>(env: Env<'a>, pieces: Term<'a>, n: i64) -> Term<'a> {
    answer(env, finish::lttb_finish(env, pieces, n, &Allocs::new(0)))
}

/// `Aggregate.group_chunk/5`'s groups of an exact sum over dictionary codes (`group.rs`).
#[rustler::nif(name = "group_sum")]
#[allow(
    clippy::too_many_arguments,
    reason = "the NIF's arguments, as the Zig kernel takes them"
)]
fn group_sum_normal<'a>(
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
    answer(env, group::group_sum(env, &args, &Allocs::new(0)))
}

/// `group_sum` on a dirty CPU scheduler.
#[rustler::nif(name = "group_sum_dirty", schedule = "DirtyCpu")]
#[allow(
    clippy::too_many_arguments,
    reason = "the NIF's arguments, as the Zig kernel takes them"
)]
fn group_sum_dirty<'a>(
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
    answer(env, group::group_sum(env, &args, &Allocs::new(0)))
}

/// `Filter.chunk/3`'s selection of a view's rows (`filter.rs`).
#[rustler::nif(name = "filter_mask")]
#[allow(
    clippy::too_many_arguments,
    reason = "the NIF's arguments, as the Zig kernel takes them"
)]
fn filter_mask_normal<'a>(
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
    answer(env, filter::filter_mask(env, &args, &Allocs::new(0)))
}

/// `filter_mask` on a dirty CPU scheduler.
#[rustler::nif(name = "filter_mask_dirty", schedule = "DirtyCpu")]
#[allow(
    clippy::too_many_arguments,
    reason = "the NIF's arguments, as the Zig kernel takes them"
)]
fn filter_mask_dirty<'a>(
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
    answer(env, filter::filter_mask(env, &args, &Allocs::new(0)))
}

/// The `width`-byte slots of a buffer at packed indexes plus `base` (`filter.rs`).
#[rustler::nif(name = "take")]
fn take_normal<'a>(
    env: Env<'a>,
    data: Term<'a>,
    width: usize,
    indexes: Term<'a>,
    base: usize,
) -> Term<'a> {
    answer(
        env,
        filter::take(env, data, width, indexes, base, &Allocs::new(0)),
    )
}

/// `take` on a dirty CPU scheduler.
#[rustler::nif(name = "take_dirty", schedule = "DirtyCpu")]
fn take_dirty<'a>(
    env: Env<'a>,
    data: Term<'a>,
    width: usize,
    indexes: Term<'a>,
    base: usize,
) -> Term<'a> {
    answer(
        env,
        filter::take(env, data, width, indexes, base, &Allocs::new(0)),
    )
}

/// The bits of a bitmap at packed indexes plus `base`, packed (`filter.rs`).
#[rustler::nif(name = "take_bits")]
fn take_bits_normal<'a>(
    env: Env<'a>,
    bitmap: Term<'a>,
    indexes: Term<'a>,
    base: usize,
) -> Term<'a> {
    answer(
        env,
        filter::take_bits(env, bitmap, indexes, base, &Allocs::new(0)),
    )
}

/// `take_bits` on a dirty CPU scheduler.
#[rustler::nif(name = "take_bits_dirty", schedule = "DirtyCpu")]
fn take_bits_dirty<'a>(env: Env<'a>, bitmap: Term<'a>, indexes: Term<'a>, base: usize) -> Term<'a> {
    answer(
        env,
        filter::take_bits(env, bitmap, indexes, base, &Allocs::new(0)),
    )
}

rustler::init!("Elixir.Macaw.Data.Native.Kernels");

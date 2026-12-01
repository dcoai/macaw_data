//! The finishes over packed pieces (spec/04 §4.5.4): m4's pixel columns and lttb's
//! selection, read from the merged partial's `Ladder.Packed` pieces. Each answers
//! as the Elixir path does, operation for operation.

use rustler::{Encoder, Env, Term};

use crate::buffers::{Allocs, Fault, Grow, bytes, fallback};
use crate::ladder::{PACKED_BUCKET, PACKED_HEAD, PACKED_HEADER, TWO_63};

/// A number as the BEAM holds it: an integer, exact, or a float. Its arithmetic is Erlang's:
/// two integers stay an exact integer (here within int64); otherwise the integer is first
/// converted to the nearest float; `/` is a float's division. Where Erlang would go past
/// what this holds (an integer past int64), or raise (a result that is not a finite float, a
/// division by zero), it is `Fallback`, and the Elixir path answers.
#[derive(Debug, Clone, Copy, PartialEq)]
enum Num {
    Int(i64),
    Float(f64),
}

impl Num {
    /// The nearest float, as Erlang converts an integer within int64, ties to even.
    #[allow(clippy::cast_precision_loss, reason = "the nearest float, as Erlang's")]
    fn to_float(self) -> f64 {
        match self {
            Num::Int(i) => i as f64,
            Num::Float(f) => f,
        }
    }

    fn sub(self, b: Num) -> Result<Num, Fault> {
        match (self, b) {
            (Num::Int(x), Num::Int(y)) => x.checked_sub(y).map(Num::Int).ok_or(Fault::Fallback),
            _ => finite(self.to_float() - b.to_float()).map(Num::Float),
        }
    }

    fn mul(self, b: Num) -> Result<Num, Fault> {
        match (self, b) {
            (Num::Int(x), Num::Int(y)) => x.checked_mul(y).map(Num::Int).ok_or(Fault::Fallback),
            _ => finite(self.to_float() * b.to_float()).map(Num::Float),
        }
    }

    /// `/`: both converted to floats; a zero divisor raises in Erlang.
    fn div(self, b: Num) -> Result<f64, Fault> {
        let d = b.to_float();
        if d == 0.0 {
            return Err(Fault::Fallback);
        }
        finite(self.to_float() / d)
    }

    /// The float a product with a float operand is.
    fn float(self) -> f64 {
        self.to_float()
    }
}

fn finite(f: f64) -> Result<f64, Fault> {
    if f.is_finite() {
        Ok(f)
    } else {
        Err(Fault::Fallback)
    }
}

/// `floor/1` of a float, as an integer that fits; Erlang's floor answers any integer.
fn floor_of(f: f64) -> Result<i64, Fault> {
    let q = f.floor();
    if (-TWO_63..TWO_63).contains(&q) {
        #[allow(
            clippy::cast_possible_truncation,
            reason = "q is integral and in range"
        )]
        Ok(q as i64)
    } else {
        Err(Fault::Fallback)
    }
}

/// `2^k` exactly, for a float level, subnormals included; outside a float's powers of two,
/// `Fallback`.
fn power_of_two(k: i64) -> Result<f64, Fault> {
    match k {
        -1022..=1023 => Ok(f64::from_bits(
            u64::try_from(k + 1023).map_err(|_| Fault::Fallback)? << 52,
        )),
        -1074..=-1023 => Ok(f64::from_bits(
            1u64 << u32::try_from(k + 1074).map_err(|_| Fault::Fallback)?,
        )),
        _ => Err(Fault::Fallback),
    }
}

/// A point's coordinate or reading, of a type the piece's header names: Erlang's arithmetic
/// on it, its type known when the kernel compiles. Two integers stay an exact integer
/// within int64; an integer meeting a float is the nearest float; a result that is not
/// finite, or an integer past int64, is `Fallback`.
trait Number: Copy + PartialOrd {
    const ZERO: Self;
    fn read(b: [u8; 8]) -> Self;
    fn add(self, b: Self) -> Result<Self, Fault>;
    fn sub(self, b: Self) -> Result<Self, Fault>;
    fn float(self) -> f64;
}

impl Number for i64 {
    const ZERO: Self = 0;

    fn read(b: [u8; 8]) -> Self {
        i64::from_le_bytes(b)
    }

    fn add(self, b: Self) -> Result<Self, Fault> {
        self.checked_add(b).ok_or(Fault::Fallback)
    }

    fn sub(self, b: Self) -> Result<Self, Fault> {
        self.checked_sub(b).ok_or(Fault::Fallback)
    }

    #[allow(clippy::cast_precision_loss, reason = "the nearest float, as Erlang's")]
    fn float(self) -> f64 {
        self as f64
    }
}

impl Number for f64 {
    // A float sum from the integer 0 is a float sum from 0.0, as Erlang's `0 + x` converts.
    const ZERO: Self = 0.0;

    fn read(b: [u8; 8]) -> Self {
        f64::from_bits(u64::from_le_bytes(b))
    }

    fn add(self, b: Self) -> Result<Self, Fault> {
        finite(self + b)
    }

    fn sub(self, b: Self) -> Result<Self, Fault> {
        finite(self - b)
    }

    fn float(self) -> f64 {
        self
    }
}

/// A piece of a merged partial: its view and its packed bytes, read once for their counts.
#[derive(Clone, Copy)]
struct Piece<'b> {
    v: u32,
    bytes: &'b [u8],
    nseg: usize,
    buckets: usize,
}

fn u32_at(b: &[u8], at: usize) -> u32 {
    let mut word = [0u8; 4];
    word.copy_from_slice(&b[at..at + 4]);
    u32::from_le_bytes(word)
}

fn u32_len(b: &[u8], at: usize) -> usize {
    u32_at(b, at) as usize
}

/// The pieces of `{v, binary}` terms, checked: each `Ladder.Packed`'s packed form, its size
/// what its heads say. A piece kept as a term (mixed or past int64), or two pieces whose
/// points are of different types, is the Elixir path's. Answers the points' types, `None`
/// with no bucket in any piece.
fn read_pieces<'b>(list: Term<'b>, out: &mut Grow<Piece<'b>>) -> Result<Option<[u8; 2]>, Fault> {
    let mut types: Option<[u8; 2]> = None;
    let mut cell = list;
    while let Ok((head, tail)) = cell.list_get_cell() {
        cell = tail;
        let (view, binary): (Term, Term) = head.decode().map_err(|_| Fault::NotAPiece)?;
        let v: u32 = view.decode().map_err(|_| Fault::NotAPiece)?;
        let b = bytes(binary)?;
        if b.len() < PACKED_HEADER {
            return Err(Fault::ShortBuffer);
        }
        if b[0] == 2 {
            return Err(Fault::Fallback);
        }
        if b[0] != 1 || b[1] > 1 || b[2] > 1 {
            return Err(Fault::UnknownForm);
        }
        let nseg = u32_len(b, 4);
        let body = nseg
            .checked_mul(PACKED_HEAD)
            .and_then(|heads| heads.checked_add(PACKED_HEADER))
            .ok_or(Fault::ShortBuffer)?;
        if b.len() < body {
            return Err(Fault::ShortBuffer);
        }
        let mut n: usize = 0;
        for h in 0..nseg {
            let at = PACKED_HEADER + h * PACKED_HEAD;
            match b[at] {
                1 => n += u32_len(b, at + 4),
                0 => {}
                _ => return Err(Fault::UnknownForm),
            }
        }
        let size = n
            .checked_mul(PACKED_BUCKET)
            .and_then(|records| records.checked_add(body))
            .ok_or(Fault::ShortBuffer)?;
        if b.len() != size {
            return Err(Fault::ShortBuffer);
        }
        if n > 0 {
            let t = [b[1], b[2]];
            match types {
                Some(held) if held != t => return Err(Fault::Fallback),
                Some(_) => {}
                None => types = Some(t),
            }
        }
        out.push(Piece {
            v,
            bytes: b,
            nseg,
            buckets: n,
        })?;
    }
    Ok(types)
}

/// The buckets and segments the pieces hold, at least 1 each: what a finish's arrays hold
/// at most, allocated once.
fn sizes(pieces: &[Piece]) -> (usize, usize) {
    pieces
        .iter()
        .fold((1, 1), |(b, s), pc| (b + pc.buckets, s + pc.nseg))
}

/// A point with its ref, `view << 32 | row`: refs order as `{view, row}` does.
#[derive(Clone, Copy)]
struct Point<S, Y> {
    r: u64,
    s: S,
    y: Y,
}

#[derive(Clone, Copy)]
struct Bucket<S, Y> {
    b: i64,
    first: Point<S, Y>,
    last: Point<S, Y>,
    low: Point<S, Y>,
    high: Point<S, Y>,
}

/// A gap's ref, or a run of buckets: `start` and `len` into the joined buckets.
#[derive(Clone, Copy)]
enum Seg {
    Gap(u64),
    Run { start: usize, len: usize },
}

fn reference(v: u32, row: u32) -> u64 {
    (u64::from(v) << 32) | u64::from(row)
}

/// The bucket at `at`, its bytes taken as one record of `PACKED_BUCKET`, every offset in it
/// known when the kernel compiles.
fn bucket_at<S: Number, Y: Number>(pc: &Piece, at: usize) -> Bucket<S, Y> {
    let (raw, _) = pc.bytes[at..at + PACKED_BUCKET].as_chunks::<4>();
    // The record as 4-byte words: the bucket's i64, then 4 points of a u32 row and two
    // 8-byte numbers, each 5 words.
    let word8 = |w: usize| {
        let mut eight = [0u8; 8];
        eight[..4].copy_from_slice(&raw[w]);
        eight[4..].copy_from_slice(&raw[w + 1]);
        eight
    };
    let point = |j: usize| {
        let w = 2 + j * 5;
        Point {
            r: reference(pc.v, u32::from_le_bytes(raw[w])),
            s: S::read(word8(w + 1)),
            y: Y::read(word8(w + 3)),
        }
    };
    Bucket {
        b: i64::from_le_bytes(word8(0)),
        first: point(0),
        last: point(1),
        low: point(2),
        high: point(3),
    }
}

/// `Ladder.summary/2` over refs: the first and last by ref, the least and greatest by y, the
/// earlier ref on a tie.
fn merge<S: Number, Y: Number>(a: Bucket<S, Y>, b: Bucket<S, Y>) -> Bucket<S, Y> {
    Bucket {
        b: a.b,
        first: if a.first.r <= b.first.r {
            a.first
        } else {
            b.first
        },
        last: if a.last.r >= b.last.r { a.last } else { b.last },
        low: if a.low.y < b.low.y || (a.low.y == b.low.y && a.low.r <= b.low.r) {
            a.low
        } else {
            b.low
        },
        high: if a.high.y > b.high.y || (a.high.y == b.high.y && a.high.r <= b.high.r) {
            a.high
        } else {
            b.high
        },
    }
}

/// The merged partial read once, as `Ladder.runs/1` reads it: a gap ending one piece and
/// one starting the next are one gap, the first; a run ending one and one starting the next
/// are one run, the bucket they share merged; a run whose buckets fell out of order across
/// pieces is made ascending, each bucket once.
fn join<S: Number, Y: Number>(
    pieces: &[Piece],
    buckets: &mut Grow<Bucket<S, Y>>,
    segs: &mut Grow<Seg>,
) -> Result<(), Fault> {
    let mut open = false;
    let mut ordered = true;
    let mut start = 0;
    for pc in pieces {
        let mut at = PACKED_HEADER + pc.nseg * PACKED_HEAD;
        for h in 0..pc.nseg {
            let hd = PACKED_HEADER + h * PACKED_HEAD;
            let value = u32_at(pc.bytes, hd + 4);
            if pc.bytes[hd] == 0 {
                if open {
                    close_run(buckets, segs, start, ordered)?;
                    open = false;
                }
                if !matches!(segs.as_slice().last(), Some(Seg::Gap(_))) {
                    segs.push(Seg::Gap(reference(pc.v, value)))?;
                }
                continue;
            }
            if !open {
                open = true;
                ordered = true;
                start = buckets.len();
            }
            for _ in 0..value {
                let bk = bucket_at::<S, Y>(pc, at);
                at += PACKED_BUCKET;
                let n = buckets.len();
                let last = if n > start {
                    buckets.as_slice().last().copied()
                } else {
                    None
                };
                match last {
                    Some(held) if held.b == bk.b => buckets.as_mut_slice()[n - 1] = merge(held, bk),
                    held => {
                        if held.is_some_and(|held| bk.b <= held.b) {
                            ordered = false;
                        }
                        buckets.push(bk)?;
                    }
                }
            }
        }
    }
    if open {
        close_run(buckets, segs, start, ordered)?;
    }
    Ok(())
}

fn close_run<S: Number, Y: Number>(
    buckets: &mut Grow<Bucket<S, Y>>,
    segs: &mut Grow<Seg>,
    start: usize,
    ordered: bool,
) -> Result<(), Fault> {
    if !ordered {
        let held = &mut buckets.as_mut_slice()[start..];
        held.sort_unstable_by_key(|bucket| bucket.b);
        let mut w = 0;
        for i in 1..held.len() {
            if held[i].b == held[w].b {
                held[w] = merge(held[w], held[i]);
            } else {
                w += 1;
                held[w] = held[i];
            }
        }
        buckets.truncate(start + w + 1);
    }
    segs.push(Seg::Run {
        start,
        len: buckets.len() - start,
    })
}

/// The refs as `[{view, row}]`, built from the end.
fn ref_list<'a>(env: Env<'a>, refs: &[u64]) -> Term<'a> {
    refs.iter()
        .rev()
        .fold(Term::list_new_empty(env), |list, &r| {
            #[allow(clippy::cast_possible_truncation, reason = "a ref's halves are u32s")]
            let pair = ((r >> 32) as u32, (r & 0xFFFF_FFFF) as u32);
            list.list_prepend(pair)
        })
}

/// A number term as a `Num`: an integer within int64 or a float; any other is `None`.
fn num_of(term: Term) -> Option<Num> {
    if let Ok(i) = term.decode::<i64>() {
        return Some(Num::Int(i));
    }
    if term.is_float() {
        return term.decode::<f64>().ok().map(Num::Float);
    }
    None
}

/// The pieces of a merged partial, read and checked, and their points' types; with no
/// bucket in any piece, the gaps alone, typed as integers. A fallback among them answers
/// `:fallback`.
fn pieces_of<'b>(
    pieces: Term<'b>,
    list: &mut Grow<Piece<'b>>,
) -> Result<Result<[u8; 2], ()>, Fault> {
    match read_pieces(pieces, list) {
        Ok(types) => Ok(Ok(types.unwrap_or([0, 0]))),
        Err(Fault::Fallback) => Ok(Err(())),
        Err(other) => Err(other),
    }
}

/// A finish's answer: its refs, or `:fallback` where the Elixir path answers.
fn refs_or_fallback<'a>(env: Env<'a>, result: Result<Term<'a>, Fault>) -> Result<Term<'a>, Fault> {
    match result {
        Err(Fault::Fallback) => Ok(fallback().encode(env)),
        other => other,
    }
}

// -- m4 ---------------------------------------------------------------------------------

/// `M4.finish/3`'s arguments past the pieces: the level, the extent's form, its ends and
/// the columns.
pub struct M4Args<'a> {
    pub k: i64,
    pub extent: u8,
    pub lo: Term<'a>,
    pub hi: Term<'a>,
    pub width: i64,
}

#[derive(Clone, Copy)]
struct Columns {
    k: i64,
    lo: Num,
    hi: Num,
    extent: bool,
    width: i64,
}

/// What `column_of/3` computes the same for every bucket: `2^k`, an integer for a level at
/// least 0, and `hi - lo`. Computed once, where some bucket needs them.
#[derive(Clone, Copy)]
struct Scale {
    factor: Num,
    span: Num,
}

fn scale_of(at: Columns) -> Result<Scale, Fault> {
    let factor = if at.k >= 0 {
        if at.k > 62 {
            return Err(Fault::Fallback);
        }
        Num::Int(1i64 << at.k)
    } else {
        Num::Float(power_of_two(at.k)?)
    };
    Ok(Scale {
        factor,
        span: at.hi.sub(at.lo)?,
    })
}

/// `M4`'s `column_of/3`: the pixel column bucket `b`'s start lies in, `floor((b * 2^k - lo)
/// / (hi - lo) * width)` clamped to the columns, operation for operation; 0 for every bucket
/// where the extent is a point or none.
fn column(b: i64, at: Columns, sc: Scale) -> Result<i64, Fault> {
    if !at.extent {
        return Ok(0);
    }
    let start = Num::Int(b).mul(sc.factor)?;
    let q = Num::Float(start.sub(at.lo)?.div(sc.span)?).mul(Num::Int(at.width))?;
    let f = q.float();
    if f < 0.0 {
        return Ok(0);
    }
    if f >= Num::Int(at.width).to_float() {
        return Ok(at.width - 1);
    }
    floor_of(f)
}

/// `M4.finish/3`'s refs from the merged partial's pieces (`[{view, binary}]`) at level `k`:
/// each run's buckets folded into the pixel column their start lies in, over `[lo, hi]` in
/// `width` columns (`extent` 0: every bucket column 0), each column's first, least, greatest
/// and last rows, and each gap's first; `:fallback` where the Elixir path would answer
/// otherwise than a kernel can (a piece kept as a term, an integer past 64 bits, a raise).
pub fn m4_finish<'a>(
    env: Env<'a>,
    pieces: Term<'a>,
    args: &M4Args<'a>,
    allocs: &Allocs,
) -> Result<Term<'a>, Fault> {
    let mut list = Grow::new(16, allocs)?;
    let Ok(types) = pieces_of(pieces, &mut list)? else {
        return Ok(fallback().encode(env));
    };
    let (Some(lo), Some(hi)) = (num_of(args.lo), num_of(args.hi)) else {
        return Ok(fallback().encode(env));
    };
    let at = Columns {
        k: args.k,
        lo,
        hi,
        extent: args.extent == 1,
        width: args.width,
    };
    let list = list.as_slice();
    let result = match types {
        [0, 0] => m4::<i64, i64>(env, list, at, allocs),
        [0, _] => m4::<i64, f64>(env, list, at, allocs),
        [_, 0] => m4::<f64, i64>(env, list, at, allocs),
        _ => m4::<f64, f64>(env, list, at, allocs),
    };
    refs_or_fallback(env, result)
}

/// Each run's buckets folded into their pixel columns in one pass, each column's first,
/// least, greatest and last refs kept, and each gap's ref, as `M4.finish/3`.
fn m4<'a, S: Number, Y: Number>(
    env: Env<'a>,
    pieces: &[Piece],
    at: Columns,
    allocs: &Allocs,
) -> Result<Term<'a>, Fault> {
    let (nb, ns) = sizes(pieces);
    let mut buckets = Grow::<Bucket<S, Y>>::new(nb, allocs)?;
    let mut segs = Grow::new(ns, allocs)?;
    join(pieces, &mut buckets, &mut segs)?;

    let mut refs = Grow::new(256, allocs)?;
    let sc = if at.extent && buckets.len() > 0 {
        scale_of(at)?
    } else {
        Scale {
            factor: Num::Int(0),
            span: Num::Int(0),
        }
    };
    let buckets = buckets.as_slice();
    for seg in segs.as_slice() {
        let (start, len) = match *seg {
            Seg::Gap(r) => {
                refs.push(r)?;
                continue;
            }
            Seg::Run { start, len } => (start, len),
        };
        let run = &buckets[start..start + len];
        let mut held = run[0];
        let mut c = column(held.b, at, sc)?;
        for &bk in &run[1..] {
            let next = column(bk.b, at, sc)?;
            if next == c {
                held = merge(held, bk);
            } else {
                keep_column(&mut refs, held)?;
                held = bk;
                c = next;
            }
        }
        keep_column(&mut refs, held)?;
    }
    Ok(ref_list(env, refs.as_slice()))
}

fn keep_column<S: Number, Y: Number>(
    refs: &mut Grow<u64>,
    held: Bucket<S, Y>,
) -> Result<(), Fault> {
    refs.push(held.first.r)?;
    refs.push(held.low.r)?;
    refs.push(held.high.r)?;
    refs.push(held.last.r)
}

// -- lttb -------------------------------------------------------------------------------

/// A candidate: a gap's first row, or a point.
#[derive(Clone, Copy)]
struct Candidate<S, Y> {
    gap: bool,
    r: u64,
    s: S,
    y: Y,
}

fn point<S: Number, Y: Number>(p: Point<S, Y>) -> Candidate<S, Y> {
    Candidate {
        gap: false,
        r: p.r,
        s: p.s,
        y: p.y,
    }
}

/// `Lttb.candidates/1` for every segment: a gap as itself; a run's first and last points and
/// each bucket's least and greatest, each once, in input order.
fn candidates<S: Number, Y: Number>(
    segs: &[Seg],
    buckets: &[Bucket<S, Y>],
    out: &mut Grow<Candidate<S, Y>>,
) -> Result<(), Fault> {
    for seg in segs {
        let (start, len) = match *seg {
            Seg::Gap(r) => {
                out.push(Candidate {
                    gap: true,
                    r,
                    s: S::ZERO,
                    y: Y::ZERO,
                })?;
                continue;
            }
            Seg::Run { start, len } => (start, len),
        };
        let run = &buckets[start..start + len];
        let from = out.len();
        let mut first = run[0].first;
        let mut last = run[0].last;
        // The run's first point leads, its slot held until it is known.
        out.push(point(first))?;
        let mut ordered = true;
        let mut prev = 0;
        for (at, bk) in run.iter().enumerate() {
            if bk.first.r < first.r {
                first = bk.first;
            }
            if bk.last.r > last.r {
                last = bk.last;
            }
            let (a, b) = if bk.low.r <= bk.high.r {
                (bk.low, bk.high)
            } else {
                (bk.high, bk.low)
            };
            if at > 0 && a.r < prev {
                ordered = false;
            }
            prev = b.r;
            out.push(point(a))?;
            out.push(point(b))?;
        }
        out.as_mut_slice()[from] = point(first);
        out.push(point(last))?;
        let held = &mut out.as_mut_slice()[from..];
        // Buckets in ref order, as a sorted x's are, need no sort: the run's first ref is at
        // most and its last at least every bucket's.
        if !ordered {
            held.sort_unstable_by_key(|c| c.r);
        }
        let mut w = 0;
        for i in 1..held.len() {
            if held[i].r != held[w].r {
                w += 1;
                held[w] = held[i];
            }
        }
        out.truncate(from + w + 1);
    }
    Ok(())
}

/// `Lttb.finish/3`'s refs from the merged partial's pieces: the candidates (each run's first
/// and last, each bucket's least and greatest, each gap), then `Reduce.lttb/3` to `n` over
/// them, operation for operation, the refs it keeps in order; `:fallback` as `m4_finish`.
pub fn lttb_finish<'a>(
    env: Env<'a>,
    pieces: Term<'a>,
    n: i64,
    allocs: &Allocs,
) -> Result<Term<'a>, Fault> {
    let mut list = Grow::new(16, allocs)?;
    let Ok(types) = pieces_of(pieces, &mut list)? else {
        return Ok(fallback().encode(env));
    };
    if n < 3 {
        return Err(Fault::UnknownForm);
    }
    let list = list.as_slice();
    let result = match types {
        [0, 0] => lttb::<i64, i64>(env, list, n, allocs),
        [0, _] => lttb::<i64, f64>(env, list, n, allocs),
        [_, 0] => lttb::<f64, i64>(env, list, n, allocs),
        _ => lttb::<f64, f64>(env, list, n, allocs),
    };
    refs_or_fallback(env, result)
}

/// `Reduce.lttb/3` over the candidates, `n` the rows kept, accessor `{s, y}`: the refs of
/// the candidates it keeps, in order.
fn lttb<'a, S: Number, Y: Number>(
    env: Env<'a>,
    pieces: &[Piece],
    n: i64,
    allocs: &Allocs,
) -> Result<Term<'a>, Fault> {
    let (nb, ns) = sizes(pieces);
    let mut buckets = Grow::<Bucket<S, Y>>::new(nb, allocs)?;
    let mut segs = Grow::new(ns, allocs)?;
    join(pieces, &mut buckets, &mut segs)?;

    let mut cands = Grow::new(2 * nb + 2 * ns, allocs)?;
    candidates(segs.as_slice(), buckets.as_slice(), &mut cands)?;
    let cs = cands.as_slice();

    // `n` is at least 3 here.
    let kept = usize::try_from(n).unwrap_or(usize::MAX);
    let mut refs = Grow::new(cs.len().min(kept.saturating_add(16)).max(1), allocs)?;

    if cs.len() <= kept {
        for c in cs {
            refs.push(c.r)?;
        }
        return Ok(ref_list(env, refs.as_slice()));
    }

    // The defined points, counted over every run, a run of gaps its first only.
    let defined = cs.iter().filter(|c| !c.gap).count();
    let defined = i64::try_from(defined).map_err(|_| Fault::Fallback)?;

    let mut i = 0;
    while i < cs.len() {
        if cs[i].gap {
            refs.push(cs[i].r)?;
            i += 1;
            while i < cs.len() && cs[i].gap {
                i += 1;
            }
            continue;
        }
        let mut j = i;
        while j < cs.len() && !cs[j].gap {
            j += 1;
        }
        segment(&cs[i..j], n, defined, &mut refs)?;
        i = j;
    }
    Ok(ref_list(env, refs.as_slice()))
}

/// One run's share: `max(min(len, 2), floor(n * len / defined))` points, all of them, its
/// two ends, or the canonical algorithm's.
fn segment<S: Number, Y: Number>(
    pts: &[Candidate<S, Y>],
    n: i64,
    defined: i64,
    refs: &mut Grow<u64>,
) -> Result<(), Fault> {
    let len = i64::try_from(pts.len()).map_err(|_| Fault::Fallback)?;
    let share = floor_of(Num::Int(n).mul(Num::Int(len))?.div(Num::Int(defined))?)?;
    let budget = len.min(2).max(share);
    if budget >= len {
        for p in pts {
            refs.push(p.r)?;
        }
        Ok(())
    } else if budget == 2 {
        refs.push(pts[0].r)?;
        refs.push(pts[pts.len() - 1].r)
    } else {
        select_run(pts, len, budget, refs)
    }
}

/// `floor(i * every) + 1`, a bucket's first point.
fn edge(i: i64, every: Num) -> Result<usize, Fault> {
    let at = floor_of(Num::Int(i).mul(every)?.float())?;
    usize::try_from(at)
        .map_err(|_| Fault::Fallback)
        .map(|at| at + 1)
}

/// `Reduce.lttb_run/3`: the ends kept, the interior in `count - 2` buckets of `every`
/// points, each bucket's point making the largest triangle with the point kept before it
/// and the next bucket's mean point, earliest on a tie.
fn select_run<S: Number, Y: Number>(
    pts: &[Candidate<S, Y>],
    len: i64,
    count: i64,
    refs: &mut Grow<u64>,
) -> Result<(), Fault> {
    let every = Num::Float(Num::Int(len - 2).div(Num::Int(count - 2))?);
    refs.push(pts[0].r)?;
    let mut a = 0;
    // `floor(i * every) + 1` for i, i + 1 and i + 2, each computed once: the bucket
    // [from, to) and the next, [to, next_to), whose `to` is the next one's `from`.
    let mut from = edge(0, every)?;
    let mut to = edge(1, every)?;
    let n = usize::try_from(len).map_err(|_| Fault::Fallback)?;
    for i in 0..count - 2 {
        let reach = edge(i + 2, every)?;
        let next_to = reach.min(n);

        // The mean point of [to, next_to), summed from the integer 0.
        if next_to > pts.len() || to > next_to {
            return Err(Fault::Fallback);
        }
        let (mut sx, mut sy) = (S::ZERO, Y::ZERO);
        for p in &pts[to..next_to] {
            sx = sx.add(p.s)?;
            sy = sy.add(p.y)?;
        }
        if next_to == to {
            return Err(Fault::Fallback);
        }
        let k = Num::Int(i64::try_from(next_to - to).map_err(|_| Fault::Fallback)?).to_float();
        let cx = finite(sx.float() / k)?;
        let cy = finite(sy.float() / k)?;

        let (ax, ay) = (pts[a].s, pts[a].y);
        let mut best = from;
        if to > pts.len() || from > to {
            return Err(Fault::Fallback);
        }
        if from < to {
            // abs((ax - cx) * (y - ay) - (ax - x) * (cy - ay)): `ax - cx` and `cy - ay` are
            // the bucket's, the same for each of its points. The greatest starts below every
            // area, as Erlang's -1 does.
            let dx = finite(ax.float() - cx)?;
            let dy = finite(cy - ay.float())?;
            let mut best_area = -1.0;
            for (j, p) in pts.iter().enumerate().take(to).skip(from) {
                let left = finite(dx * p.y.sub(ay)?.float())?;
                let right = finite(ax.sub(p.s)?.float() * dy)?;
                let area = finite(left - right)?.abs();
                if area > best_area {
                    best = j;
                    best_area = area;
                }
            }
        }
        refs.push(pts[best].r)?;
        a = best;
        from = to;
        to = reach;
    }
    refs.push(pts[pts.len() - 1].r)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn erlang_arithmetic_stays_exact_or_falls_back() {
        assert_eq!(Num::Int(3).sub(Num::Int(5)), Ok(Num::Int(-2)));
        assert_eq!(Num::Int(i64::MIN).sub(Num::Int(1)), Err(Fault::Fallback));
        assert_eq!(Num::Int(2).mul(Num::Float(1.5)), Ok(Num::Float(3.0)));
        assert_eq!(Num::Int(1).div(Num::Int(0)), Err(Fault::Fallback));
        assert_eq!(Num::Float(f64::MAX).mul(Num::Int(2)), Err(Fault::Fallback));
        assert_eq!(floor_of(-0.5), Ok(-1));
        assert_eq!(floor_of(1.0e19), Err(Fault::Fallback));
    }

    #[test]
    fn powers_of_two_are_exact_down_to_the_least_subnormal() {
        assert_eq!(power_of_two(-1), Ok(0.5));
        assert_eq!(power_of_two(-1074), Ok(f64::from_bits(1)));
        assert_eq!(power_of_two(-1022), Ok(f64::MIN_POSITIVE));
        assert_eq!(power_of_two(-1075), Err(Fault::Fallback));
    }

    #[test]
    fn edges_floor_and_step_past_the_first_point() {
        assert_eq!(edge(0, Num::Float(2.5)), Ok(1));
        assert_eq!(edge(3, Num::Float(2.5)), Ok(8));
    }
}

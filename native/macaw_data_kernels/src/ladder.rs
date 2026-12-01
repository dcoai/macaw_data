//! The ladder partial (spec/04 §4.5.1): one view's walk over its x and y buffers into the
//! packed piece `Ladder.Packed` writes. Byte for byte the piece the Elixir walk packs.

use rustler::{Encoder, Env, Term};

use crate::buffers::{Allocs, Fault, Grow, Slot, bit, bytes, fallback, fresh, put};

/// `Ladder.Packed`'s sizes: the header, a segment's head and a bucket's record.
pub const PACKED_HEADER: usize = 8;
pub const PACKED_HEAD: usize = 8;
pub const PACKED_BUCKET: usize = 8 + 4 * (4 + 8 + 8);

/// The ladder's arguments, as the NIF takes them.
pub struct Args<'a> {
    pub xform: u8,
    pub xdata: Term<'a>,
    pub xvalid: Term<'a>,
    pub yform: u8,
    pub ydata: Term<'a>,
    pub yvalid: Term<'a>,
    pub first: usize,
    pub count: usize,
    pub kind: u8,
    pub k: i64,
}

/// A view's piece of the ladder partial, as `Ladder.partial/4`'s Elixir walk computes it and
/// `Ladder.Packed.pack/1` packs it, byte for byte: its segments in row order, each run's
/// buckets ascending, each once, every point's row counted within the view; `:fallback`
/// where the Elixir path would answer with an integer past 64 bits or raise, so it answers
/// instead. The x form is int64 (0), float64 (1), timestamp[us] (2) or date32 (3); the y
/// form int64 (0) or float64 (1); the kind linear (0) or time (1).
pub fn ladder<'a>(env: Env<'a>, args: &Args<'a>, allocs: &Allocs) -> Result<Term<'a>, Fault> {
    if args.xform > 3 || args.yform > 1 || args.kind > 1 {
        return Err(Fault::UnknownForm);
    }
    let buf = Buffers {
        x: bytes(args.xdata)?,
        xv: bytes(args.xvalid)?,
        y: bytes(args.ydata)?,
        yv: bytes(args.yvalid)?,
        first: args.first,
        count: args.count,
    };
    let time = args.kind == 1;
    let (k, floats) = (args.k, args.yform == 1);

    macro_rules! walk {
        ($x:ty) => {
            if floats {
                run::<$x, f64>(env, &buf, k, allocs)
            } else {
                run::<$x, i64>(env, &buf, k, allocs)
            }
        };
    }

    match (args.xform, time) {
        (0, false) => walk!(Int64Linear),
        (0, true) => walk!(Int64Time),
        (1, false) => walk!(Float64Linear),
        (1, true) => walk!(Float64Time),
        (2, false) => walk!(MicrosLinear),
        (2, true) => walk!(MicrosTime),
        (3, false) => walk!(DaysLinear),
        _ => walk!(DaysTime),
    }
}

struct Buffers<'b> {
    x: &'b [u8],
    xv: &'b [u8],
    y: &'b [u8],
    yv: &'b [u8],
    first: usize,
    count: usize,
}

/// 2^63, exactly: the bound of an integer the quotient's floor converts to.
pub const TWO_63: f64 = f64::from_bits(0x43E0_0000_0000_0000);

/// A value of the scale's space: an integer where it stays one, else a float, as the Elixir
/// path's `space/3` answers it.
trait Space: Copy {
    const INTEGER: bool;
    /// `floor(s / 2^k)`, exactly, as `Ladder.bucket/2`: an arithmetic shift for an integer,
    /// a floor of the quotient for a float (`width` is `2^k`).
    fn bucket(self, k: i64, width: f64) -> Result<i64, Fault>;
    fn le(self) -> [u8; 8];
}

impl Space for i64 {
    const INTEGER: bool = true;

    fn bucket(self, k: i64, _width: f64) -> Result<i64, Fault> {
        if k >= 0 {
            // An arithmetic shift past 63 is the sign, as `>>` of 63 answers.
            return Ok(self >> k.min(63));
        }
        if self == 0 {
            return Ok(0);
        }
        if k <= -63 {
            return Err(Fault::Fallback);
        }
        // `-k` is within 1..=62 here. Shifted bits that change the value are past 64 bits.
        let n = u32::try_from(-k).map_err(|_| Fault::Fallback)?;
        let shifted = self.wrapping_shl(n);
        if shifted >> n == self {
            Ok(shifted)
        } else {
            Err(Fault::Fallback)
        }
    }

    fn le(self) -> [u8; 8] {
        self.to_le_bytes()
    }
}

impl Space for f64 {
    const INTEGER: bool = false;

    fn bucket(self, _k: i64, width: f64) -> Result<i64, Fault> {
        let q = (self / width).floor();
        if (-TWO_63..TWO_63).contains(&q) {
            // In range and integral: the conversion is exact.
            #[allow(
                clippy::cast_possible_truncation,
                reason = "q is integral and in range"
            )]
            Ok(q as i64)
        } else {
            Err(Fault::Fallback)
        }
    }

    fn le(self) -> [u8; 8] {
        self.to_bits().to_le_bytes()
    }
}

/// A y reading: int64 or float64, written as its bits.
trait Reading: Slot {
    const INTEGER: bool;
    fn le(self) -> [u8; 8];
}

impl Reading for i64 {
    const INTEGER: bool = true;

    fn le(self) -> [u8; 8] {
        self.to_le_bytes()
    }
}

impl Reading for f64 {
    const INTEGER: bool = false;

    fn le(self) -> [u8; 8] {
        self.to_bits().to_le_bytes()
    }
}

/// An x form under a kind: its slot width and its row's value in the scale's space, as
/// `Ladder.space/3` reads it; `Fallback` where the Elixir path answers otherwise.
trait XRead {
    type S: Space;
    const WIDTH: usize;
    fn space(slot: &[u8]) -> Result<Self::S, Fault>;
}

struct Int64Linear;
struct Int64Time;
struct Float64Linear;
struct Float64Time;
struct MicrosLinear;
struct MicrosTime;
struct DaysLinear;
struct DaysTime;

impl XRead for Int64Linear {
    type S = i64;
    const WIDTH: usize = 8;

    fn space(slot: &[u8]) -> Result<i64, Fault> {
        Ok(i64::read(slot))
    }
}

impl XRead for Int64Time {
    type S = i64;
    const WIDTH: usize = 8;

    fn space(slot: &[u8]) -> Result<i64, Fault> {
        i64::read(slot)
            .checked_mul(1_000_000)
            .ok_or(Fault::Fallback)
    }
}

impl XRead for Float64Linear {
    type S = f64;
    const WIDTH: usize = 8;

    fn space(slot: &[u8]) -> Result<f64, Fault> {
        finite(f64::read(slot))
    }
}

impl XRead for Float64Time {
    type S = f64;
    const WIDTH: usize = 8;

    fn space(slot: &[u8]) -> Result<f64, Fault> {
        finite(f64::read(slot) * 1_000_000.0)
    }
}

impl XRead for MicrosLinear {
    type S = f64;
    const WIDTH: usize = 8;

    fn space(slot: &[u8]) -> Result<f64, Fault> {
        // The microseconds as the nearest float, as Erlang's `/` converts an integer.
        #[allow(clippy::cast_precision_loss, reason = "the nearest float, as Erlang's")]
        Ok(i64::read(slot) as f64 / 1_000_000.0)
    }
}

impl XRead for MicrosTime {
    type S = i64;
    const WIDTH: usize = 8;

    fn space(slot: &[u8]) -> Result<i64, Fault> {
        Ok(i64::read(slot))
    }
}

impl XRead for DaysLinear {
    type S = f64;
    const WIDTH: usize = 4;

    fn space(slot: &[u8]) -> Result<f64, Fault> {
        Ok(f64::from(i32::read(slot)) * 86_400.0)
    }
}

impl XRead for DaysTime {
    type S = i64;
    const WIDTH: usize = 4;

    fn space(slot: &[u8]) -> Result<i64, Fault> {
        i64::from(i32::read(slot))
            .checked_mul(86_400_000_000)
            .ok_or(Fault::Fallback)
    }
}

fn finite(s: f64) -> Result<f64, Fault> {
    if s.is_finite() {
        Ok(s)
    } else {
        Err(Fault::Fallback)
    }
}

#[derive(Clone, Copy)]
struct Point<S, Y> {
    row: u32,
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

impl<S: Copy, Y: Copy> Bucket<S, Y> {
    fn of(b: i64, p: Point<S, Y>) -> Self {
        Self {
            b,
            first: p,
            last: p,
            low: p,
            high: p,
        }
    }
}

/// A gap's first row, or a run of buckets: `start` and `len` into the walk's buckets.
#[derive(Clone, Copy)]
enum Segment {
    Gap(u32),
    Run { start: usize, len: usize },
}

/// The bucket's width at level `k`, `2^k`, for a float space: its exact power of two, built
/// from its exponent's bits. Outside a float's normal powers of two the Elixir path raises
/// or answers past 64 bits.
fn width(k: i64) -> Result<f64, Fault> {
    if (-1022..=1023).contains(&k) {
        let exponent = u64::try_from(k + 1023).map_err(|_| Fault::Fallback)?;
        Ok(f64::from_bits(exponent << 52))
    } else {
        Err(Fault::Fallback)
    }
}

fn run<'a, X: XRead, Y: Reading>(
    env: Env<'a>,
    buf: &Buffers,
    k: i64,
    allocs: &Allocs,
) -> Result<Term<'a>, Fault> {
    let end = buf.first.checked_add(buf.count).ok_or(Fault::ShortBuffer)?;
    let x_end = end.checked_mul(X::WIDTH).ok_or(Fault::ShortBuffer)?;
    let y_end = end.checked_mul(8).ok_or(Fault::ShortBuffer)?;
    if buf.x.len() < x_end || buf.y.len() < y_end {
        return Err(Fault::ShortBuffer);
    }
    if buf.xv.len() < end.div_ceil(8) || buf.yv.len() < end.div_ceil(8) {
        return Err(Fault::ShortBuffer);
    }
    if u32::try_from(buf.count).is_err() {
        return Err(Fault::ShortBuffer);
    }

    let width = if X::S::INTEGER { Ok(0.0) } else { width(k) };
    let Ok(width) = width else {
        return Ok(fallback().encode(env));
    };

    let mut buckets = Grow::new(64, allocs)?;
    let mut segments = Grow::new(8, allocs)?;
    match walk::<X, Y>(buf, k, width, &mut buckets, &mut segments) {
        Ok(()) => build(env, segments.as_slice(), buckets.as_slice()),
        Err(Fault::Fallback) => Ok(fallback().encode(env)),
        Err(other) => Err(other),
    }
}

/// One pass over the rows: the buckets of each run in `buckets`, the segments in
/// `segments`. A run whose buckets did not close in ascending order (x not sorted) is made
/// ascending, a bucket's summaries merged. The names are the walk's own, short as the arithmetic.
#[allow(
    clippy::many_single_char_names,
    reason = "the walk's names, short as its arithmetic"
)]
fn walk<X: XRead, Y: Reading>(
    buf: &Buffers,
    k: i64,
    width: f64,
    buckets: &mut Grow<Bucket<X::S, Y>>,
    segments: &mut Grow<Segment>,
) -> Result<(), Fault> {
    let mut open: Option<Bucket<X::S, Y>> = None;
    let mut run_start = 0;
    let mut ordered = true;

    let xs = buf.x[buf.first * X::WIDTH..].chunks_exact(X::WIDTH);
    let (ys, _rest) = buf.y[buf.first * 8..].as_chunks::<8>();
    for (row, (xslot, yslot)) in (0u32..).zip(xs.zip(ys)).take(buf.count) {
        let r = buf.first + row as usize;

        if !bit(buf.xv, r) || !bit(buf.yv, r) {
            if let Some(o) = open.take() {
                close(buckets, o, run_start, &mut ordered)?;
                close_run(buckets, segments, run_start, ordered)?;
            }
            if !matches!(segments.as_slice().last(), Some(Segment::Gap(_))) {
                segments.push(Segment::Gap(row))?;
            }
            continue;
        }

        let s = X::space(xslot)?;
        let y = Y::read(yslot);
        let b = s.bucket(k, width)?;
        let p = Point { row, s, y };

        match &mut open {
            Some(o) if o.b == b => {
                o.last = p;
                if y < o.low.y {
                    o.low = p;
                }
                if y > o.high.y {
                    o.high = p;
                }
            }
            Some(o) => {
                let done = std::mem::replace(o, Bucket::of(b, p));
                close(buckets, done, run_start, &mut ordered)?;
            }
            None => {
                run_start = buckets.len();
                ordered = true;
                open = Some(Bucket::of(b, p));
            }
        }
    }

    if let Some(o) = open {
        close(buckets, o, run_start, &mut ordered)?;
        close_run(buckets, segments, run_start, ordered)?;
    }
    Ok(())
}

/// A bucket closed into its run: the run stays ordered while each bucket closed is above the
/// one before, as the walk's `put_open/2` keeps it.
fn close<S: Copy, Y: Copy>(
    buckets: &mut Grow<Bucket<S, Y>>,
    o: Bucket<S, Y>,
    run_start: usize,
    ordered: &mut bool,
) -> Result<(), Fault> {
    if buckets.len() > run_start && buckets.as_slice().last().is_some_and(|last| o.b <= last.b) {
        *ordered = false;
    }
    buckets.push(o)
}

/// A run closed into its segment, its buckets made ascending, each once where they are not:
/// sorted by bucket, then each bucket's summaries merged (`Ladder.summary/2`, commutative, so
/// their order is free). The sort is in place.
fn close_run<S: Copy, Y: Reading>(
    buckets: &mut Grow<Bucket<S, Y>>,
    segments: &mut Grow<Segment>,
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
    segments.push(Segment::Run {
        start,
        len: buckets.len() - start,
    })
}

/// `Ladder.summary/2`: the first and last by row, the least and greatest by y, the earlier
/// row on a tie.
fn merge<S: Copy, Y: Reading>(a: Bucket<S, Y>, b: Bucket<S, Y>) -> Bucket<S, Y> {
    Bucket {
        b: a.b,
        first: if a.first.row <= b.first.row {
            a.first
        } else {
            b.first
        },
        last: if a.last.row >= b.last.row {
            a.last
        } else {
            b.last
        },
        low: if a.low.y < b.low.y || (a.low.y == b.low.y && a.low.row <= b.low.row) {
            a.low
        } else {
            b.low
        },
        high: if a.high.y > b.high.y || (a.high.y == b.high.y && a.high.row <= b.high.row) {
            a.high
        } else {
            b.high
        },
    }
}

/// The piece as `Ladder.Packed.pack/1` writes the walk's segments, byte for byte: a header
/// with the points' types, a head per segment, then 88 bytes a bucket. One fresh binary; no
/// term is built a bucket.
fn build<'a, S: Space, Y: Reading>(
    env: Env<'a>,
    segments: &[Segment],
    buckets: &[Bucket<S, Y>],
) -> Result<Term<'a>, Fault> {
    let size = PACKED_HEADER + segments.len() * PACKED_HEAD + buckets.len() * PACKED_BUCKET;
    let count = u32::try_from(segments.len()).map_err(|_| Fault::ShortBuffer)?;

    fresh(env, size, |out| {
        // With no bucket there is no point to type, and the walk's packing writes 0, 0.
        out[0] = 1;
        out[1] = u8::from(!(buckets.is_empty() || S::INTEGER));
        out[2] = u8::from(!(buckets.is_empty() || Y::INTEGER));
        out[3] = 0;
        put(out, 4, &count.to_le_bytes());

        let mut at = PACKED_HEADER;
        for seg in segments {
            let (tag, n) = match *seg {
                Segment::Gap(row) => (0, row),
                // A run holds at most a bucket a row, and the rows fit a u32.
                Segment::Run { len, .. } => (1, u32::try_from(len).unwrap_or(u32::MAX)),
            };
            out[at..at + 4].copy_from_slice(&[tag, 0, 0, 0]);
            put(out, at + 4, &n.to_le_bytes());
            at += PACKED_HEAD;
        }

        for seg in segments {
            let Segment::Run { start, len } = *seg else {
                continue;
            };
            for bk in &buckets[start..start + len] {
                put(out, at, &bk.b.to_le_bytes());
                at += 8;
                for p in [bk.first, bk.last, bk.low, bk.high] {
                    put(out, at, &p.row.to_le_bytes());
                    put(out, at + 4, &p.s.le());
                    put(out, at + 12, &p.y.le());
                    at += 20;
                }
            }
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_integer_bucket_shifts_exactly_or_falls_back() {
        assert_eq!(7i64.bucket(1, 0.0), Ok(3));
        assert_eq!((-7i64).bucket(1, 0.0), Ok(-4));
        assert_eq!((-7i64).bucket(200, 0.0), Ok(-1));
        assert_eq!(3i64.bucket(-2, 0.0), Ok(12));
        assert_eq!(0i64.bucket(-100, 0.0), Ok(0));
        assert_eq!(1i64.bucket(-63, 0.0), Err(Fault::Fallback));
        assert_eq!((i64::MAX / 2).bucket(-2, 0.0), Err(Fault::Fallback));
        assert_eq!((-(1i64 << 61)).bucket(-2, 0.0), Ok(i64::MIN));
    }

    #[test]
    fn a_float_bucket_floors_its_quotient_within_an_integer() {
        assert_eq!(width(-1), Ok(0.5));
        assert_eq!(width(10), Ok(1024.0));
        assert_eq!(width(1024), Err(Fault::Fallback));
        assert_eq!(width(-1023), Err(Fault::Fallback));
        assert_eq!(2.5f64.bucket(0, 1.0), Ok(2));
        assert_eq!((-2.5f64).bucket(0, 1.0), Ok(-3));
        assert_eq!(1.0e19f64.bucket(0, 1.0), Err(Fault::Fallback));
    }
}

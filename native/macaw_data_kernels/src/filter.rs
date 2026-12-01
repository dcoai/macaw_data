//! `filter`'s mask and the gather of the rows it keeps (spec/04 §4.1.1): a view's rows
//! tested from a column's packed buffers in place, and fixed-width slots and bitmap bits
//! copied at a list of indexes, as `Column.gather/2` copies them. Ported from `filter.zig`.

use std::cmp::Ordering;

use rustler::{Encoder, Env, Term};

use crate::buffers::{
    Allocs, Fault, Grow, Slot, all, bit, bytes, fallback, fresh, none, rows, run,
};
use crate::ladder::TWO_63;

/// The value a number is compared with: an integer within int64 or a float.
#[derive(Clone, Copy)]
enum Value {
    Int(i64),
    Float(f64),
}

/// `filter_mask`'s arguments, as the NIF takes them. `mode` is how a row is tested:
/// constant (0), a present row passing as `present` says; int64 (1) and float64 (2), the
/// reading compared with `value` by `cmp` (eq, ne, lt, lte, gt, gte: 0 to 5); codes (3), a
/// dictionary code's answer read from `pass`, a bitmap over the dictionary's `ncodes`. A
/// missing row passes as `missing` says, in every mode.
pub struct MaskArgs<'a> {
    pub mode: u8,
    pub data: Term<'a>,
    pub validity: Term<'a>,
    pub first: usize,
    pub count: usize,
    pub cmp: u8,
    pub value: Term<'a>,
    pub present: bool,
    pub missing: bool,
    pub pass: Term<'a>,
    pub ncodes: usize,
}

fn value_of(term: Term) -> Option<Value> {
    if let Ok(i) = term.decode::<i64>() {
        return Some(Value::Int(i));
    }
    if term.is_float() {
        return term.decode::<f64>().ok().map(Value::Float);
    }
    None
}

/// Whether an ordering of a reading against the value passes test `cmp`.
fn holds(o: Ordering, cmp: u8) -> bool {
    match cmp {
        0 => o == Ordering::Equal,
        1 => o != Ordering::Equal,
        2 => o == Ordering::Less,
        3 => o != Ordering::Greater,
        4 => o == Ordering::Greater,
        _ => o != Ordering::Less,
    }
}

/// An integer against a number, exactly, as Erlang compares an integer with a float (the
/// less precise converted to the other, which for every pair answers the exact order).
fn cmp_int(a: i64, x: Value) -> Ordering {
    match x {
        Value::Int(b) => a.cmp(&b),
        Value::Float(f) => int_float(a, f),
    }
}

/// A finite float against a number.
fn cmp_float(a: f64, x: Value) -> Ordering {
    match x {
        // Both finite: a partial order that is total here.
        Value::Float(b) => a.partial_cmp(&b).unwrap_or(Ordering::Equal),
        Value::Int(b) => int_float(b, a).reverse(),
    }
}

/// `i` against a finite float `f`, exactly: against `f`'s floor, then its fraction.
fn int_float(i: i64, f: f64) -> Ordering {
    if f >= TWO_63 {
        return Ordering::Less;
    }
    if f < -TWO_63 {
        return Ordering::Greater;
    }
    let fl = f.floor();
    // Within int64 and integral: the conversion is exact.
    #[allow(
        clippy::cast_possible_truncation,
        reason = "fl is integral and in range"
    )]
    let t = fl as i64;
    match i.cmp(&t) {
        Ordering::Equal if f > fl => Ordering::Less,
        other => other,
    }
}

/// `Filter.chunk/3`'s selection of `count` rows of the view from `first`: `:all`, `:none`,
/// `{:run, a, n}` where the rows kept are consecutive, else `{:rows, indexes}`, ascending;
/// `:fallback` where a float in the column is not finite (the Elixir path raises reading
/// it), or a code is past the dictionary.
#[allow(
    clippy::many_single_char_names,
    reason = "the Zig kernel's names, line for line"
)]
pub fn filter_mask<'a>(
    env: Env<'a>,
    args: &MaskArgs<'a>,
    allocs: &Allocs,
) -> Result<Term<'a>, Fault> {
    let mode = args.mode;
    if mode > 3 || args.cmp > 5 {
        return Err(Fault::UnknownForm);
    }
    let d = bytes(args.data)?;
    let v = bytes(args.validity)?;
    let p = bytes(args.pass)?;
    let (first, count) = (args.first, args.count);
    let end = first.checked_add(count).ok_or(Fault::ShortBuffer)?;
    if v.len() < end.div_ceil(8) || u32::try_from(count).is_err() {
        return Err(Fault::ShortBuffer);
    }
    let short = match mode {
        1 | 2 => d.len() < end.checked_mul(8).ok_or(Fault::ShortBuffer)?,
        3 => {
            d.len() < end.checked_mul(4).ok_or(Fault::ShortBuffer)?
                || p.len() < args.ncodes.div_ceil(8)
        }
        _ => false,
    };
    if short {
        return Err(Fault::ShortBuffer);
    }
    let x = match (value_of(args.value), mode) {
        (Some(x), _) => x,
        (None, 1 | 2) => return Err(Fault::UnknownForm),
        (None, _) => Value::Int(0),
    };

    let mut kept: Grow<u32> = Grow::new(256, allocs)?;
    for (i, r) in (0u32..).zip(first..end) {
        let passes = if bit(v, r) {
            match mode {
                0 => args.present,
                1 => holds(cmp_int(i64::read(&d[r * 8..r * 8 + 8]), x), args.cmp),
                2 => {
                    let f = f64::read(&d[r * 8..r * 8 + 8]);
                    if !f.is_finite() {
                        return Ok(fallback().encode(env));
                    }
                    holds(cmp_float(f, x), args.cmp)
                }
                _ => {
                    let c = u32::from_le_bytes(array4(&d[r * 4..r * 4 + 4])) as usize;
                    if c >= args.ncodes {
                        return Ok(fallback().encode(env));
                    }
                    bit(p, c)
                }
            }
        } else {
            args.missing
        };
        if passes {
            kept.push(i)?;
        }
    }
    selection(env, kept.as_slice(), count)
}

fn array4(b: &[u8]) -> [u8; 4] {
    let mut word = [0u8; 4];
    word.copy_from_slice(b);
    word
}

/// The rows kept as `Filter`'s `selected/2` answers them: `{:rows, indexes}` packed, the
/// little-endian u32 indexes the gathers read in place (`Indexes`, macaw_data#484), one
/// fresh binary, no term built an index.
fn selection<'a>(env: Env<'a>, kept: &[u32], count: usize) -> Result<Term<'a>, Fault> {
    let (Some(&lo), Some(&hi)) = (kept.first(), kept.last()) else {
        return Ok(none().encode(env));
    };
    if kept.len() == count {
        return Ok(all().encode(env));
    }
    if (hi - lo) as usize == kept.len() - 1 {
        return Ok((run(), lo, kept.len() as u64).encode(env));
    }
    let size = kept.len().checked_mul(4).ok_or(Fault::OutOfMemory)?;
    let packed = fresh(env, size, |out| {
        for (slot, i) in out.as_chunks_mut::<4>().0.iter_mut().zip(kept) {
            *slot = i.to_le_bytes();
        }
    })?;
    Ok((rows(), packed).encode(env))
}

// -- the gather (`Column.gather/3`) ----------------------------------------------------------

/// A gather's indexes (`Indexes`, macaw_data#484): packed, little-endian u32 read in place,
/// each with `base` added, so no term is read an index; or a list, as a step computed in
/// Elixir holds them, collected once (its cells are the caller's either way).
enum At<'b, 'c> {
    Packed(&'b [[u8; 4]], usize),
    Listed(Grow<'c, u32>),
}

impl At<'_, '_> {
    fn len(&self) -> usize {
        match self {
            At::Packed(words, _) => words.len(),
            At::Listed(list) => list.len(),
        }
    }

    fn get(&self, j: usize) -> usize {
        match self {
            At::Packed(words, base) => u32::from_le_bytes(words[j]) as usize + base,
            At::Listed(list) => list.as_slice()[j] as usize,
        }
    }
}

/// The indexes of a gather, each checked against `limit` slots: a packed binary, its
/// length a whole number of indexes; else a list, proper.
fn indexes_of<'b, 'c>(
    indexes: Term<'b>,
    base: usize,
    limit: usize,
    allocs: &'c Allocs,
) -> Result<At<'b, 'c>, Fault> {
    if let Ok(packed) = bytes(indexes) {
        let (words, rest) = packed.as_chunks::<4>();
        if !rest.is_empty() {
            return Err(Fault::ShortBuffer);
        }
        for word in words {
            let at = (u32::from_le_bytes(*word) as usize)
                .checked_add(base)
                .ok_or(Fault::ShortBuffer)?;
            if at >= limit {
                return Err(Fault::ShortBuffer);
            }
        }
        return Ok(At::Packed(words, base));
    }
    let mut out: Grow<u32> = Grow::new(256, allocs)?;
    let mut cell = indexes;
    while let Ok((head, tail)) = cell.list_get_cell() {
        cell = tail;
        let i: u32 = head.decode().map_err(|_| Fault::ShortBuffer)?;
        let at = (i as usize).checked_add(base).ok_or(Fault::ShortBuffer)?;
        if at >= limit {
            return Err(Fault::ShortBuffer);
        }
        out.push(u32::try_from(at).map_err(|_| Fault::ShortBuffer)?)?;
    }
    if cell.is_empty_list() {
        Ok(At::Listed(out))
    } else {
        Err(Fault::NotAPiece)
    }
}

/// The `width`-byte slots of `data` at `indexes`, each with `base` added, in order, as
/// `Column`'s `take/4`: one fresh binary.
pub fn take<'a>(
    env: Env<'a>,
    data: Term<'a>,
    width: usize,
    indexes: Term<'a>,
    base: usize,
    allocs: &Allocs,
) -> Result<Term<'a>, Fault> {
    let d = bytes(data)?;
    if width == 0 {
        return Err(Fault::UnknownForm);
    }
    let at = indexes_of(indexes, base, d.len() / width, allocs)?;
    let size = at.len().checked_mul(width).ok_or(Fault::OutOfMemory)?;
    fresh(env, size, |out| {
        for (j, slot) in out.chunks_exact_mut(width).enumerate() {
            let i = at.get(j);
            slot.copy_from_slice(&d[i * width..(i + 1) * width]);
        }
    })
}

/// The bits of an LSB-first bitmap at `indexes`, each with `base` added, in order, packed
/// LSB-first with zero padding, as `Bitmap.take/4`: one fresh binary.
pub fn take_bits<'a>(
    env: Env<'a>,
    bitmap: Term<'a>,
    indexes: Term<'a>,
    base: usize,
    allocs: &Allocs,
) -> Result<Term<'a>, Fault> {
    let b = bytes(bitmap)?;
    let at = indexes_of(indexes, base, b.len().saturating_mul(8), allocs)?;
    let n = at.len();
    fresh(env, n.div_ceil(8), |out| {
        out.fill(0);
        for j in 0..n {
            if bit(b, at.get(j)) {
                out[j >> 3] |= 1 << (j & 7);
            }
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_integer_and_a_float_compare_exactly() {
        assert_eq!(int_float(3, 3.0), Ordering::Equal);
        assert_eq!(int_float(3, 3.5), Ordering::Less);
        assert_eq!(int_float(4, 3.5), Ordering::Greater);
        assert_eq!(int_float(-4, -3.5), Ordering::Less);
        assert_eq!(
            int_float(i64::MAX, f64::from_bits(TWO_63.to_bits() - 1)),
            Ordering::Greater
        );
        assert_eq!(int_float(i64::MIN, -TWO_63), Ordering::Equal);
        assert_eq!(cmp_float(2.0, Value::Int(3)), Ordering::Less);
        assert!(holds(Ordering::Less, 3) && !holds(Ordering::Greater, 3));
    }
}

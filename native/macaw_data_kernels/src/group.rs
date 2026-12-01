//! The exact sum by group (spec/04 §5, `Macaw.Data.Exact`): one view's readings of an int64
//! or float64 column summed by the dictionary code of its group, each group's state the
//! exact sum the Elixir path's fold builds, integer for integer: the integers' sum, and the
//! floats' signed mantissas summed by biased exponent. As the Elixir path's fold.

use rustler::types::atom::nil;
use rustler::{Encoder, Env, Term};

use crate::buffers::{Allocs, Fault, Grow, bit, bytes, dirty, fallback};

/// A code's group index, `NONE` until it appears; an empty slot of the sums' index too.
const NONE: u32 = u32::MAX;

/// One group: its code (`None`, a missing key), its first row in the view and its count of
/// rows, its count of readings (values present), the integers' sum, and whether a float was
/// added (`Exact`'s floats map, `nil` until one is); and its last float's exponent and where
/// that exponent's sum is held, as a run of readings mostly shares one.
#[derive(Clone, Copy)]
struct Group {
    code: Option<u32>,
    first: u32,
    rows: u32,
    readings: u32,
    ints: i128,
    floats: bool,
    exp: u32,
    at: u32,
}

/// A float exponent's sum of a group: `key` the group's index times 2048 plus the biased
/// exponent.
#[derive(Clone, Copy)]
struct Mantissas {
    key: u64,
    sum: i128,
}

/// `group_sum`'s arguments, as the NIF takes them.
pub struct Args<'a> {
    pub vform: u8,
    pub vdata: Term<'a>,
    pub vvalid: Term<'a>,
    pub grouped: bool,
    pub codes: Term<'a>,
    pub cvalid: Term<'a>,
    pub ncodes: usize,
    pub first: usize,
    pub count: usize,
    pub limit: usize,
}

fn u32_at(b: &[u8], at: usize) -> u32 {
    let mut word = [0u8; 4];
    word.copy_from_slice(&b[at..at + 4]);
    u32::from_le_bytes(word)
}

fn u64_at(b: &[u8], at: usize) -> u64 {
    let mut word = [0u8; 8];
    word.copy_from_slice(&b[at..at + 8]);
    u64::from_le_bytes(word)
}

/// `Aggregate.group_chunk/5`'s groups for an exact sum, over `count` rows of the view from
/// `first`: the value column (`vform` int64 0 or float64 1, its data and validity) and, when
/// `grouped`, the dictionary codes, their validity and the dictionary's size. A list of the
/// groups in order of first appearance, each `{code | nil, first, rows, readings, ints,
/// floats}`, `floats` `nil` or a map of biased exponent to mantissa sum; `:fallback` where
/// the Elixir path raises (a code past the dictionary, a value not a finite float); `:dirty`
/// past `limit` entries, groups and their exponents' sums (0: no limit), for the call to be
/// made on a dirty scheduler.
#[allow(
    clippy::many_single_char_names,
    reason = "the kernel's names, short as its arithmetic"
)]
pub fn group_sum<'a>(env: Env<'a>, args: &Args<'a>, allocs: &Allocs) -> Result<Term<'a>, Fault> {
    if args.vform > 1 {
        return Err(Fault::UnknownForm);
    }
    let floats = args.vform == 1;
    let v = bytes(args.vdata)?;
    let vv = bytes(args.vvalid)?;
    let c = bytes(args.codes)?;
    let cv = bytes(args.cvalid)?;
    let (first, count, ncodes) = (args.first, args.count, args.ncodes);
    let end = first.checked_add(count).ok_or(Fault::ShortBuffer)?;
    if v.len() < end.checked_mul(8).ok_or(Fault::ShortBuffer)? || vv.len() < end.div_ceil(8) {
        return Err(Fault::ShortBuffer);
    }
    if args.grouped
        && (c.len() < end.checked_mul(4).ok_or(Fault::ShortBuffer)? || cv.len() < end.div_ceil(8))
    {
        return Err(Fault::ShortBuffer);
    }
    let Ok(ncodes32) = u32::try_from(ncodes) else {
        return Err(Fault::ShortBuffer);
    };
    if u32::try_from(count).is_err() {
        return Err(Fault::ShortBuffer);
    }

    // A code's group index; the last slot is a missing key's.
    let slots = if args.grouped { ncodes + 1 } else { 1 };
    let mut slot = Grow::filled(slots, NONE, allocs)?;
    let mut groups: Grow<Group> = Grow::new(16, allocs)?;
    let mut table = Table::new(allocs)?;

    for (i, r) in (0u32..).zip(first..end) {
        let (key, code) = if !args.grouped {
            (0, None)
        } else if bit(cv, r) {
            let cd = u32_at(c, r * 4);
            if cd >= ncodes32 {
                return Ok(fallback().encode(env));
            }
            (cd as usize, Some(cd))
        } else {
            (ncodes, None)
        };
        let mut g = slot.as_slice()[key];
        if g == NONE {
            g = u32::try_from(groups.len()).map_err(|_| Fault::ShortBuffer)?;
            slot.as_mut_slice()[key] = g;
            groups.push(Group {
                code,
                first: i,
                rows: 0,
                readings: 0,
                ints: 0,
                floats: false,
                exp: NONE,
                at: 0,
            })?;
        }
        let grp = &mut groups.as_mut_slice()[g as usize];
        grp.rows += 1;
        if !bit(vv, r) {
            continue;
        }
        grp.readings += 1;
        let w = u64_at(v, r * 8);
        if !floats {
            grp.ints += i128::from(w.cast_signed());
            continue;
        }
        // The biased exponent is 11 bits: it fits.
        let exp = u32::try_from((w >> 52) & 0x7FF).map_err(|_| Fault::Fallback)?;
        if exp == 0x7FF {
            return Ok(fallback().encode(env));
        }
        let frac = i128::from(w & 0xF_FFFF_FFFF_FFFF);
        let mag = if exp == 0 { frac } else { frac | (1i128 << 52) };
        let m = if w >> 63 == 1 { -mag } else { mag };
        grp.floats = true;
        if exp == grp.exp {
            table.sums.as_mut_slice()[grp.at as usize].sum += m;
        } else {
            grp.at = table.add(u64::from(g) * 2048 + u64::from(exp), m)?;
            grp.exp = exp;
        }
    }
    // The answer's terms, tens of nanoseconds each, are what a call past `limit` entries
    // spends past 1 ms: it is handed to a dirty scheduler before any is built.
    if args.limit > 0 && groups.len() + table.sums.len() > args.limit {
        return Ok(dirty().encode(env));
    }
    build(env, groups.as_slice(), &mut table, allocs)
}

/// The groups' mantissa sums by `key`: an open-addressed index into a list of sums, doubled
/// at half full. Its cost follows the (group, exponent) pairs seen, a handful a group, not
/// the rows.
struct Table<'c> {
    index: Grow<'c, u32>,
    sums: Grow<'c, Mantissas>,
    allocs: &'c Allocs,
}

fn hash(key: u64, mask: usize) -> usize {
    // The product's high half, truncated to the mask: the index is a power of two.
    #[allow(
        clippy::cast_possible_truncation,
        reason = "masked to the index's size"
    )]
    let h = (key.wrapping_mul(0x9E37_79B9_7F4A_7C15) >> 32) as usize;
    h & mask
}

impl<'c> Table<'c> {
    fn new(allocs: &'c Allocs) -> Result<Self, Fault> {
        Ok(Self {
            index: Grow::filled(64, NONE, allocs)?,
            sums: Grow::new(32, allocs)?,
            allocs,
        })
    }

    /// `m` added to `key`'s sum; answers where that sum is held.
    fn add(&mut self, key: u64, m: i128) -> Result<u32, Fault> {
        let mask = self.index.len() - 1;
        let mut h = hash(key, mask);
        loop {
            let at = self.index.as_slice()[h];
            if at == NONE {
                break;
            }
            let held = &mut self.sums.as_mut_slice()[at as usize];
            if held.key == key {
                held.sum += m;
                return Ok(at);
            }
            h = (h + 1) & mask;
        }
        let at = u32::try_from(self.sums.len()).map_err(|_| Fault::OutOfMemory)?;
        self.index.as_mut_slice()[h] = at;
        self.sums.push(Mantissas { key, sum: m })?;
        if self.sums.len() * 2 > self.index.len() {
            self.grow()?;
        }
        Ok(at)
    }

    fn grow(&mut self) -> Result<(), Fault> {
        let cap = self.index.len() * 2;
        let mut index = Grow::filled(cap, NONE, self.allocs)?;
        let mask = cap - 1;
        let slots = index.as_mut_slice();
        for (at, s) in (0u32..).zip(self.sums.as_slice()) {
            let mut h = hash(s.key, mask);
            while slots[h] != NONE {
                h = (h + 1) & mask;
            }
            slots[h] = at;
        }
        self.index = index;
        Ok(())
    }
}

/// The groups as terms, built from the end: each group's floats map made from its
/// exponents' sums, which the table holds grouped by nothing in particular, so they are
/// first sorted by key.
fn build<'a>(
    env: Env<'a>,
    groups: &[Group],
    table: &mut Table,
    allocs: &Allocs,
) -> Result<Term<'a>, Fault> {
    let sums = table.sums.as_mut_slice();
    sums.sort_unstable_by_key(|s| s.key);
    let sums = &*sums;

    let mut keys: Grow<Term<'a>> = Grow::new(64, allocs)?;
    let mut values: Grow<Term<'a>> = Grow::new(64, allocs)?;

    // Each group's run of sums, from the end of the sorted list backwards.
    let mut at = sums.len();
    let mut out = Term::list_new_empty(env);
    for (g, grp) in groups.iter().enumerate().rev() {
        let mut floats = nil().encode(env);
        if grp.floats {
            keys.truncate(0);
            values.truncate(0);
            let base = u64::try_from(g).map_err(|_| Fault::OutOfMemory)? * 2048;
            while at > 0 && sums[at - 1].key >= base {
                at -= 1;
                keys.push((sums[at].key - base).encode(env))?;
                values.push(integer(env, sums[at].sum))?;
            }
            floats = Term::map_from_term_arrays(env, keys.as_slice(), values.as_slice())
                .map_err(|_| Fault::UnknownForm)?;
        }
        let code = grp.code.map_or(nil().encode(env), |cd| cd.encode(env));
        let tuple = (
            code,
            grp.first,
            grp.rows,
            grp.readings,
            integer(env, grp.ints),
            floats,
        );
        out = out.list_prepend(tuple);
    }
    Ok(out)
}

/// An integer term for an `i128`: a small one directly; one past int64 as the bignum its
/// external term format spells (`SMALL_BIG_EXT`: sign, then its little-endian bytes, as
/// few as it has).
fn integer(env: Env<'_>, n: i128) -> Term<'_> {
    if let Ok(small) = i64::try_from(n) {
        return small.encode(env);
    }
    let magnitude = n.unsigned_abs().to_le_bytes();
    let len = 16
        - magnitude
            .iter()
            .rev()
            .take_while(|byte| **byte == 0)
            .count();
    let mut etf = [0u8; 4 + 16];
    etf[0] = 131;
    etf[1] = 110;
    // At most 16 bytes: it fits.
    etf[2] = u8::try_from(len).unwrap_or(16);
    etf[3] = u8::from(n < 0);
    etf[4..4 + len].copy_from_slice(&magnitude[..len]);
    // A well-formed SMALL_BIG_EXT always decodes; the runtime refusing it is a broken
    // runtime, and raises in the caller.
    let (term, _) = env
        .binary_to_term(&etf[..4 + len])
        .expect("a SMALL_BIG_EXT bignum decodes");
    term
}

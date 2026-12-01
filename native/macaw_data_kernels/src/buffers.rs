//! The buffers a kernel reads, in place, the faults it answers, the memory it grows and
//! the one binary it answers.

use std::cell::Cell;

use rustler::{Binary, Encoder, Env, OwnedBinary, Term};

rustler::atoms! {
    fallback,
    fault,
    short_buffer,
    not_a_binary,
    not_a_piece,
    unknown_form,
    out_of_memory,
    dirty,
    none,
    all,
    run,
    rows,
}

/// What a kernel can't read (spec/04 §1.7, macaw_data#101): answered as `{:fault, reason}`,
/// which the Elixir side raises as a defect in its own packing, never as a raise here. Out of
/// memory is answered by the Elixir path instead. `Fallback` is the Elixir path's to answer
/// where it would answer otherwise than a kernel can (a float that is not finite, an integer
/// past 64 bits, a raise).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Fault {
    Fallback,
    ShortBuffer,
    NotABinary,
    #[allow(
        dead_code,
        reason = "answered by the finishes, ported in macaw_data#479"
    )]
    NotAPiece,
    UnknownForm,
    OutOfMemory,
}

/// A kernel's answer as a term: its own, or its fault's.
pub fn answer<'a>(env: Env<'a>, result: Result<Term<'a>, Fault>) -> Term<'a> {
    match result {
        Ok(term) => term,
        Err(Fault::Fallback) => fallback().encode(env),
        Err(other) => {
            let reason = match other {
                Fault::ShortBuffer => short_buffer(),
                Fault::NotABinary => not_a_binary(),
                Fault::NotAPiece => not_a_piece(),
                Fault::UnknownForm => unknown_form(),
                Fault::OutOfMemory | Fault::Fallback => out_of_memory(),
            };
            (fault(), reason).encode(env)
        }
    }
}

/// A binary's bytes, in place: the term's own data, borrowed for the call, never copied.
pub fn bytes(term: Term<'_>) -> Result<&[u8], Fault> {
    Binary::from_term(term)
        .map(|binary| binary.as_slice())
        .map_err(|_| Fault::NotABinary)
}

/// Bit `i` of an LSB-first bitmap (Arrow's): bit `i % 8` of byte `i / 8`.
#[inline]
pub fn bit(bitmap: &[u8], i: usize) -> bool {
    (bitmap[i >> 3] >> (i & 7)) & 1 == 1
}

/// A fixed-width little-endian slot of a buffer: int64, float64 or int32.
pub trait Slot: Copy + PartialOrd {
    /// The slot's width in bytes.
    const WIDTH: usize;

    /// The value of a slot of exactly `WIDTH` bytes.
    fn read(slot: &[u8]) -> Self;

    /// Whether the kernel reads the value as the Elixir path does: a float that is not finite
    /// is the Elixir path's.
    fn finite(self) -> bool {
        true
    }
}

/// `slot`'s bytes as an array of `N`: every slot comes from `chunks_exact(N)`.
fn array<const N: usize>(slot: &[u8]) -> [u8; N] {
    let mut out = [0u8; N];
    out.copy_from_slice(slot);
    out
}

impl Slot for i64 {
    const WIDTH: usize = 8;

    fn read(slot: &[u8]) -> Self {
        i64::from_le_bytes(array(slot))
    }
}

impl Slot for f64 {
    const WIDTH: usize = 8;

    fn read(slot: &[u8]) -> Self {
        f64::from_bits(u64::from_le_bytes(array(slot)))
    }

    fn finite(self) -> bool {
        self.is_finite()
    }
}

impl Slot for i32 {
    const WIDTH: usize = 4;

    fn read(slot: &[u8]) -> Self {
        i32::from_le_bytes(array(slot))
    }
}

/// One kernel call's allocations (spec/04 §1.7, macaw_data#101): how many were asked for, how
/// many blocks are live, and which one fails (the `fail_at`th, `0` none). A kernel is handed
/// one, `Allocs::new(0)` for every call but a probe's (`probes.rs`), so its allocations are
/// counted and any one can be failed, with no state outside the call.
#[derive(Debug, Default)]
pub struct Allocs {
    fail_at: usize,
    calls: Cell<usize>,
    live: Cell<isize>,
}

impl Allocs {
    /// The allocations of a call that fails its `fail_at`th, `0` none.
    pub fn new(fail_at: usize) -> Self {
        Self {
            fail_at,
            ..Self::default()
        }
    }

    /// How many allocations the call asked for.
    #[cfg_attr(
        not(feature = "probes"),
        allow(dead_code, reason = "read by the probes")
    )]
    pub fn calls(&self) -> usize {
        self.calls.get()
    }

    /// How many blocks are still held: 0 on every return.
    #[cfg_attr(
        not(feature = "probes"),
        allow(dead_code, reason = "read by the probes")
    )]
    pub fn live(&self) -> isize {
        self.live.get()
    }

    /// An allocation asked for: `OutOfMemory` when it is the one to fail.
    fn ask(&self) -> Result<(), Fault> {
        let n = self.calls.get() + 1;
        self.calls.set(n);
        if n == self.fail_at {
            Err(Fault::OutOfMemory)
        } else {
            Ok(())
        }
    }
}

/// A growing list of `T`, doubled as it fills, so its cost follows what it holds, not the
/// rows read. Its first block and each growth are allocations of the call's `Allocs`, each
/// fallible (`Vec::try_reserve_exact`), so memory it can't get is `OutOfMemory`, answered by
/// the Elixir path, never an abort. Its block is freed when it drops, on every return.
pub struct Grow<'c, T> {
    items: Vec<T>,
    allocs: &'c Allocs,
}

impl<'c, T> Grow<'c, T> {
    /// A list with room for `cap` items, one block.
    pub fn new(cap: usize, allocs: &'c Allocs) -> Result<Self, Fault> {
        allocs.ask()?;
        let mut items = Vec::new();
        items
            .try_reserve_exact(cap)
            .map_err(|_| Fault::OutOfMemory)?;
        allocs.live.set(allocs.live.get() + 1);
        Ok(Self { items, allocs })
    }

    /// A list of `len` copies of `value`, one block of exactly that room.
    pub fn filled(len: usize, value: T, allocs: &'c Allocs) -> Result<Self, Fault>
    where
        T: Clone,
    {
        let mut grow = Self::new(len, allocs)?;
        grow.items.resize(len, value);
        Ok(grow)
    }

    /// `value` pushed, the block doubled first where it is full.
    pub fn push(&mut self, value: T) -> Result<(), Fault> {
        if self.items.len() == self.items.capacity() {
            self.allocs.ask()?;
            let more = self.items.capacity().max(1);
            self.items
                .try_reserve_exact(more)
                .map_err(|_| Fault::OutOfMemory)?;
        }
        self.items.push(value);
        Ok(())
    }

    pub fn len(&self) -> usize {
        self.items.len()
    }

    /// The list cut to its first `len` items; never grows it.
    pub fn truncate(&mut self, len: usize) {
        self.items.truncate(len);
    }

    pub fn as_slice(&self) -> &[T] {
        &self.items
    }

    pub fn as_mut_slice(&mut self) -> &mut [T] {
        &mut self.items
    }
}

impl<T> Drop for Grow<'_, T> {
    fn drop(&mut self) {
        self.allocs.live.set(self.allocs.live.get() - 1);
    }
}

/// The one fresh binary a kernel answers, `size` bytes, filled by `fill`: off the process
/// heap past 64 bytes, and no term built for what it holds. A binary the runtime can't give
/// is `OutOfMemory`.
pub fn fresh(env: Env<'_>, size: usize, fill: impl FnOnce(&mut [u8])) -> Result<Term<'_>, Fault> {
    let mut owned = OwnedBinary::new(size).ok_or(Fault::OutOfMemory)?;
    fill(owned.as_mut_slice());
    Ok(owned.release(env).encode(env))
}

/// `bytes` written little-endian into `out` at `at`.
#[inline]
pub fn put(out: &mut [u8], at: usize, bytes: &[u8]) {
    out[at..at + bytes.len()].copy_from_slice(bytes);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_grow_counts_its_blocks_and_fails_the_one_asked() {
        let allocs = Allocs::new(0);
        {
            let mut grow = Grow::new(1, &allocs).unwrap();
            for i in 0..5 {
                grow.push(i).unwrap();
            }
            assert_eq!(grow.as_slice(), &[0, 1, 2, 3, 4]);
            assert_eq!(allocs.live(), 1);
        }
        // One block, then 1 → 2 → 4 → 8: three growths.
        assert_eq!((allocs.calls(), allocs.live()), (4, 0));

        for fail_at in 1..=4 {
            let allocs = Allocs::new(fail_at);
            let result = Grow::new(1, &allocs).and_then(|mut grow| {
                (0..5).try_for_each(|i| grow.push(i))?;
                Ok(grow.len())
            });
            assert_eq!(result, Err(Fault::OutOfMemory));
            assert_eq!((allocs.calls(), allocs.live()), (fail_at, 0));
        }
    }

    #[test]
    fn bits_are_lsb_first() {
        let bitmap = [0b0000_0101, 0b1000_0000];
        let bits: Vec<bool> = (0..16).map(|i| bit(&bitmap, i)).collect();
        assert_eq!(bits.iter().filter(|b| **b).count(), 3);
        assert!(bit(&bitmap, 0) && !bit(&bitmap, 1) && bit(&bitmap, 2) && bit(&bitmap, 15));
    }

    #[test]
    fn slots_are_little_endian() {
        assert_eq!(i64::read(&(-2i64).to_le_bytes()), -2);
        assert_eq!(i32::read(&7i32.to_le_bytes()), 7);
        assert_eq!(f64::read(&1.5f64.to_le_bytes()).to_bits(), 1.5f64.to_bits());
        assert!(!f64::NAN.finite() && !f64::INFINITY.finite() && 0.0f64.finite());
    }
}

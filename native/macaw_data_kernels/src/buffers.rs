//! The buffers a kernel reads, in place, and the faults it answers.

use rustler::{Binary, Encoder, Env, Term};

rustler::atoms! {
    fallback,
    fault,
    short_buffer,
    not_a_binary,
    not_a_piece,
    unknown_form,
    out_of_memory,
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
    #[allow(
        dead_code,
        reason = "answered by the kernels that allocate, ported in #478-#480"
    )]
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

#[cfg(test)]
mod tests {
    use super::*;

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

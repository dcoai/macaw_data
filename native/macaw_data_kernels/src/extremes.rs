//! A column's least and greatest reading (`Macaw.Data.Derived.Columns`' `min/2` and `max/2`,
//! spec/02 §2.2): one view's slots of an int64, float64 or int32 buffer read in place where
//! the validity bit is set, and the first least and the first greatest slot answered by
//! index, so the Elixir side decodes one slot each, whatever its type. Ported from
//! `extremes.zig`, answer for answer.

use rustler::{Encoder, Env, Term};

use crate::buffers::{Fault, Slot, answer, bit, bytes};

/// What a view's scan finds: no present slot, or the first least's and the first
/// greatest's index, each counted from the view's first row.
#[derive(Debug, PartialEq, Eq)]
enum Found {
    Nothing,
    At(usize, usize),
}

/// The first least and the first greatest present slot of the `count` rows of the view from
/// `first`, each counted from `first`: `{least, greatest}`, `nil` when no slot is present,
/// `:fallback` where a float is not finite (the Elixir path reads it as it is). A form,
/// buffer or view it can't read is `{:fault, reason}`.
pub fn extremes<'a>(
    env: Env<'a>,
    form: u8,
    data: Term<'a>,
    validity: Term<'a>,
    first: usize,
    count: usize,
) -> Term<'a> {
    let found = (|| {
        let width = match form {
            0 | 1 => 8,
            2 => 4,
            _ => return Err(Fault::UnknownForm),
        };
        let data = bytes(data)?;
        let validity = bytes(validity)?;
        let view = view(data, validity, first, count, width)?;
        match form {
            0 => scan::<i64>(view, validity, first),
            1 => scan::<f64>(view, validity, first),
            _ => scan::<i32>(view, validity, first),
        }
    })();

    answer(
        env,
        found.map(|found| match found {
            Found::Nothing => rustler::types::atom::nil().encode(env),
            Found::At(lo, hi) => (lo as u64, hi as u64).encode(env),
        }),
    )
}

/// The view's bytes of a buffer of `width`-byte slots, once the buffer and its validity
/// bitmap are known to hold its rows: `ShortBuffer` where either is short, or where the
/// view's end is past what a size can count.
fn view<'a>(
    data: &'a [u8],
    validity: &[u8],
    first: usize,
    count: usize,
    width: usize,
) -> Result<&'a [u8], Fault> {
    let end = first.checked_add(count).ok_or(Fault::ShortBuffer)?;
    let bytes_end = end.checked_mul(width).ok_or(Fault::ShortBuffer)?;
    if data.len() < bytes_end || validity.len() < end.div_ceil(8) {
        return Err(Fault::ShortBuffer);
    }
    Ok(&data[first * width..bytes_end])
}

/// The scan of a view's slots (`view`), its validity read from row `first`: a float that is
/// not finite ends it with `Fallback`. Strictly: a tie keeps the first, as the Elixir path's
/// `<` and `>` do.
fn scan<T: Slot>(view: &[u8], validity: &[u8], first: usize) -> Result<Found, Fault> {
    let mut best: Option<(T, usize, T, usize)> = None;
    for (i, slot) in view.chunks_exact(T::WIDTH).enumerate() {
        if !bit(validity, first + i) {
            continue;
        }
        let x = T::read(slot);
        if !x.finite() {
            return Err(Fault::Fallback);
        }
        match &mut best {
            None => best = Some((x, i, x, i)),
            Some((least, lo, greatest, hi)) => {
                if x < *least {
                    *least = x;
                    *lo = i;
                }
                if x > *greatest {
                    *greatest = x;
                    *hi = i;
                }
            }
        }
    }
    Ok(best.map_or(Found::Nothing, |(_, lo, _, hi)| Found::At(lo, hi)))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn int64s(values: &[i64]) -> Vec<u8> {
        values.iter().flat_map(|v| v.to_le_bytes()).collect()
    }

    #[test]
    fn the_first_least_and_greatest_present_slot() {
        let data = int64s(&[5, 1, 9, 1, 9, -3]);
        // Row 5 (-3) is absent: the least is the first 1, the greatest the first 9.
        let validity = [0b0001_1111];
        let view = view(&data, &validity, 0, 6, 8).unwrap();
        assert_eq!(scan::<i64>(view, &validity, 0), Ok(Found::At(1, 2)));
        // From row 2, counted from it.
        let view = super::view(&data, &validity, 2, 3, 8).unwrap();
        assert_eq!(scan::<i64>(view, &validity, 2), Ok(Found::At(1, 0)));
    }

    #[test]
    fn no_present_slot_is_nothing_and_a_float_not_finite_falls_back() {
        let validity = [0u8];
        let data = int64s(&[1, 2]);
        let view = view(&data, &validity, 0, 2, 8).unwrap();
        assert_eq!(scan::<i64>(view, &validity, 0), Ok(Found::Nothing));

        let floats: Vec<u8> = [1.0f64, f64::NAN]
            .iter()
            .flat_map(|v| v.to_le_bytes())
            .collect();
        let view = super::view(&floats, &[0b11], 0, 2, 8).unwrap();
        assert_eq!(scan::<f64>(view, &[0b11], 0), Err(Fault::Fallback));
    }

    #[test]
    fn a_short_buffer_or_an_overflowing_view_is_a_fault() {
        assert_eq!(view(&[], &[], 0, 10, 8), Err(Fault::ShortBuffer));
        assert_eq!(view(&[0; 16], &[], 0, 2, 8), Err(Fault::ShortBuffer));
        assert_eq!(view(&[], &[], usize::MAX, 1, 8), Err(Fault::ShortBuffer));
        assert_eq!(
            view(&[], &[], usize::MAX / 4, 0, 8),
            Err(Fault::ShortBuffer)
        );
    }
}

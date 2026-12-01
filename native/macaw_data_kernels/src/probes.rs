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

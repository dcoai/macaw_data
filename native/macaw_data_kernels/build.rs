//! The digest of the kernels' sources (spec/04 §1.7, macaw_data#300): the CRC-32 of the
//! crate's `src/*.rs` in name order, as `Macaw.Data.Native` computes it of the files it was
//! compiled beside, written to `$OUT_DIR/digest.rs` for `digest/0` to answer. The start
//! refuses a library built from other sources.

use std::{env, fs, path::Path};

fn main() {
    let src = Path::new("src");
    println!("cargo::rerun-if-changed=src");

    let mut files: Vec<_> = fs::read_dir(src)
        .expect("the crate's src directory is readable")
        .map(|entry| entry.expect("an entry of src is readable").path())
        .filter(|path| path.extension().is_some_and(|ext| ext == "rs"))
        .collect();
    files.sort_by(|a, b| a.file_name().cmp(&b.file_name()));

    let mut crc = Crc32::new();
    for file in &files {
        crc.update(&fs::read(file).expect("a source file is readable"));
    }

    let out = Path::new(&env::var("OUT_DIR").expect("cargo sets OUT_DIR")).join("digest.rs");
    let digest = crc.finish();
    let code = format!(
        "/// The CRC-32 of `src/*.rs` in name order.\npub const DIGEST: u32 = 0x{:04x}_{:04x};\n",
        digest >> 16,
        digest & 0xFFFF
    );
    fs::write(out, code).expect("OUT_DIR is writable");
}

/// CRC-32 (IEEE 802.3, reflected, as zlib and `:erlang.crc32/1` compute it).
struct Crc32 {
    table: [u32; 256],
    crc: u32,
}

impl Crc32 {
    fn new() -> Self {
        let mut table = [0u32; 256];
        for (n, entry) in (0u32..).zip(table.iter_mut()) {
            let mut c = n;
            for _ in 0..8 {
                c = if c & 1 == 1 {
                    0xEDB8_8320 ^ (c >> 1)
                } else {
                    c >> 1
                };
            }
            *entry = c;
        }
        Self {
            table,
            crc: 0xFFFF_FFFF,
        }
    }

    fn update(&mut self, bytes: &[u8]) {
        for &byte in bytes {
            self.crc = self.table[((self.crc ^ u32::from(byte)) & 0xFF) as usize] ^ (self.crc >> 8);
        }
    }

    fn finish(&self) -> u32 {
        self.crc ^ 0xFFFF_FFFF
    }
}

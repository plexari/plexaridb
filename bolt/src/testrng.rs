// Copyright (c) The PlexariDB Authors
//
// This file is part of PlexariDB and is licensed under
// the Apache License 2.0. See LICENSE and NOTICE in the repository root.
//
// SPDX-License-Identifier: Apache-2.0

//! A small deterministic random number generator for the tests that feed
//! the decoders generated and mutated input.  The same seed gives the same
//! cases, so a failing case reproduces.

pub struct Rng(u64);

impl Rng {
    pub fn new(seed: u64) -> Rng {
        Rng(seed | 1)
    }

    pub fn next(&mut self) -> u64 {
        // The xorshift64* generator.
        self.0 ^= self.0 >> 12;
        self.0 ^= self.0 << 25;
        self.0 ^= self.0 >> 27;
        self.0.wrapping_mul(0x2545_F491_4F6C_DD1D)
    }

    pub fn below(&mut self, n: usize) -> usize {
        if n == 0 { 0 } else { (self.next() % n as u64) as usize }
    }

    pub fn bytes(&mut self, n: usize) -> Vec<u8> {
        (0..n).map(|_| self.next() as u8).collect()
    }

    /// Returns a copy of `seed` with a few bytes changed, inserted or
    /// removed, or with its tail cut off.
    pub fn mutate(&mut self, seed: &[u8]) -> Vec<u8> {
        let mut b = seed.to_vec();
        for _ in 0..1 + self.below(4) {
            match self.below(5) {
                0 if !b.is_empty() => {
                    let i = self.below(b.len());
                    b[i] = self.next() as u8;
                }
                1 => {
                    let i = self.below(b.len() + 1);
                    b.insert(i, self.next() as u8);
                }
                2 if !b.is_empty() => {
                    let i = self.below(b.len());
                    b.remove(i);
                }
                3 if !b.is_empty() => {
                    let n = self.below(b.len());
                    b.truncate(n);
                }
                _ => {
                    // Insert a byte that sits on a decoding boundary,
                    // such as a type marker or a length's high byte.
                    let i = self.below(b.len() + 1);
                    let v = [0x00, 0x7F, 0x80, 0xC0, 0xD6, 0xDA, 0xFF][self.below(7)];
                    b.insert(i, v);
                }
            }
        }
        b
    }
}

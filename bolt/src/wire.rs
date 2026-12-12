// Copyright (c) The PlexariDB Authors
//
// This file is part of PlexariDB and is licensed under
// the Apache License 2.0. See LICENSE and NOTICE in the repository root.
//
// SPDX-License-Identifier: Apache-2.0

//! Bolt's framing: the version handshake a connection opens with, and the
//! chunks every message after it is split into.

use tokio::io::{AsyncRead, AsyncReadExt};

pub const MAGIC: [u8; 4] = [0x60, 0x60, 0xB0, 0x17];
/// Largest message a client may send once authenticated.
pub const MAX_MESSAGE: usize = 16 << 20;
/// Largest message before authentication.
pub const MAX_MESSAGE_BEFORE_AUTH: usize = 64 << 10;
const MAX_CHUNK: usize = 0xFFFF;

/// The Bolt protocol version a connection agreed on.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Version {
    pub major: u8,
    pub minor: u8,
}

impl Version {
    /// From 5.1 on, HELLO carries no credentials: a separate LOGON
    /// message does.
    pub fn split_logon(self) -> bool {
        self >= Version { major: 5, minor: 1 }
    }

    pub fn v5(self) -> bool {
        self.major >= 5
    }
}

fn supported(major: u8, minor: u8) -> bool {
    match major {
        4 => matches!(minor, 1 | 3 | 4),
        // Version 5.7 expects FAILURE metadata as GQL status objects, which
        // this server does not send, so it is not offered.
        5 => minor <= 6,
        _ => false,
    }
}

/// Returns a version this server supports, taken from the earliest of the
/// client's four proposals that offers one.  Each proposal is `[reserved, range, minor, major]` and
/// offers its minor version and the `range` minors below it, tried highest
/// first.  Returns None when no proposal offers a supported version.
pub fn negotiate(proposals: &[u8; 16]) -> Option<Version> {
    for p in proposals.chunks_exact(4) {
        let (range, minor, major) = (p[1], p[2], p[3]);
        for m in (minor.saturating_sub(range)..=minor).rev() {
            if supported(major, m) {
                return Some(Version { major, minor: m });
            }
        }
    }
    None
}

/// Encodes the reply to a handshake: the chosen version, or four zeros
/// when there is none.
pub fn handshake_reply(v: Option<Version>) -> [u8; 4] {
    match v {
        Some(v) => [0, 0, v.minor, v.major],
        None => [0; 4],
    }
}

#[derive(Debug)]
pub enum ReadError {
    Io(std::io::Error),
    /// The connection ended between messages.
    Closed,
    TooLarge(usize),
}

impl From<std::io::Error> for ReadError {
    fn from(e: std::io::Error) -> Self {
        if e.kind() == std::io::ErrorKind::UnexpectedEof {
            ReadError::Closed
        } else {
            ReadError::Io(e)
        }
    }
}

/// Reads one message and joins its chunks.  Zero-length chunks before the
/// message are no-ops and are skipped.  A message longer than `max` bytes
/// is refused before the bytes past the limit are read.
pub async fn read_message<R: AsyncRead + Unpin>(r: &mut R, max: usize) -> Result<Vec<u8>, ReadError> {
    let mut msg = Vec::new();
    loop {
        let n = r.read_u16().await? as usize;
        if n == 0 {
            if msg.is_empty() {
                continue;
            }
            return Ok(msg);
        }
        if msg.len() + n > max {
            return Err(ReadError::TooLarge(max));
        }
        let at = msg.len();
        msg.resize(at + n, 0);
        r.read_exact(&mut msg[at..]).await?;
    }
}

/// Appends `msg` to `out` as chunks followed by the zero-length end
/// marker.
pub fn frame(out: &mut Vec<u8>, msg: &[u8]) {
    for c in msg.chunks(MAX_CHUNK) {
        out.extend_from_slice(&(c.len() as u16).to_be_bytes());
        out.extend_from_slice(c);
    }
    out.extend_from_slice(&[0, 0]);
}

#[cfg(test)]
mod tests {
    use super::*;

    fn props(p: &[[u8; 4]]) -> [u8; 16] {
        let mut o = [0u8; 16];
        for (i, x) in p.iter().enumerate() {
            o[i * 4..i * 4 + 4].copy_from_slice(x);
        }
        o
    }

    #[test]
    fn ranges_are_read_from_their_own_byte() {
        // 5.8 with a range of 8: 5.8 and 5.7 are not served, 5.6 is.
        assert_eq!(negotiate(&props(&[[0, 8, 8, 5]])), Some(Version { major: 5, minor: 6 }));
        // 5.7 alone is not taken for 5.6, which the client did not offer.
        assert_eq!(negotiate(&props(&[[0, 0, 7, 5], [0, 0, 4, 4]])), Some(Version { major: 4, minor: 4 }));
        assert_eq!(negotiate(&props(&[[0, 2, 4, 4]])), Some(Version { major: 4, minor: 4 }));
        assert_eq!(negotiate(&props(&[[0, 0, 2, 4]])), None);
        assert_eq!(negotiate(&props(&[[0, 1, 2, 4]])), Some(Version { major: 4, minor: 1 }));
        assert_eq!(negotiate(&props(&[[0, 0, 0, 3]])), None);
        // The manifest proposal, which versions from 5.7 use, is not served.
        assert_eq!(negotiate(&props(&[[0, 0, 1, 0xFF]])), None);
        assert_eq!(handshake_reply(Some(Version { major: 5, minor: 4 })), [0, 0, 4, 5]);
    }

    #[tokio::test]
    async fn messages_join_their_chunks_and_respect_the_cap() {
        let mut wire = Vec::new();
        wire.extend_from_slice(&[0, 0]); // a no-op
        frame(&mut wire, &vec![7u8; 70_000]);
        let mut r = &wire[..];
        assert_eq!(read_message(&mut r, MAX_MESSAGE).await.unwrap(), vec![7u8; 70_000]);
        let mut r = &wire[..];
        assert!(matches!(read_message(&mut r, 1000).await, Err(ReadError::TooLarge(1000))));
        let mut r = &[0u8, 5, 1, 2][..];
        assert!(matches!(read_message(&mut r, MAX_MESSAGE).await, Err(ReadError::Closed)));
    }
}

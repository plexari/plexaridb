#!/bin/sh
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# Installs the Rust toolchain the Bolt server builds with: rustup from its
# release archive, checked against the hash pinned here, then the toolchain
# bolt/rust-toolchain.toml names, minimal profile.  POSIX sh (the alpine
# builder has no bash).
#
#   scripts/install-rust.sh [path/to/rust-toolchain.toml]
#
# Installs to RUSTUP_HOME and CARGO_HOME (default /usr/local/rustup and
# /usr/local/cargo); put $CARGO_HOME/bin on PATH.  The toolchain itself is
# checked by rustup.  To move rustup to a new release, take its hashes from
# https://static.rust-lang.org/rustup/archive/<version>/<target>/rustup-init.sha256
# and confirm them against a second download.
set -eu

RUSTUP_VERSION=1.29.3
TOML=${1:-bolt/rust-toolchain.toml}
export RUSTUP_HOME=${RUSTUP_HOME:-/usr/local/rustup}
export CARGO_HOME=${CARGO_HOME:-/usr/local/cargo}

case "$(uname -m)" in
    x86_64) arch=x86_64 ;;
    aarch64 | arm64) arch=aarch64 ;;
    *) echo "install-rust: no pinned rustup for $(uname -m)" >&2; exit 1 ;;
esac
if ldd --version 2>&1 | grep -qi musl; then libc=musl; else libc=gnu; fi
target="$arch-unknown-linux-$libc"
case "$target" in
    x86_64-unknown-linux-gnu)   sum=b1c8cb14e30889e7e2999e6b69e62d9e9b9ffc0f4df8180564d306d9680e6c55 ;;
    aarch64-unknown-linux-gnu)  sum=9f608c142e0e38a78957d0661ba1dfaf0b6fb37184cfaa4b9a0aa57af6184282 ;;
    x86_64-unknown-linux-musl)  sum=1552169aba2836777136ccff7a381e95c17233b5d8250cd5e10ae3cb971bfcfc ;;
    aarch64-unknown-linux-musl) sum=956deacdc27ab82ae7ac821d5d3e9e95e4795d476d17efe99743bb8531ca1031 ;;
esac

toolchain=$(sed -n 's/^channel *= *"\(.*\)"/\1/p' "$TOML")
if [ -z "$toolchain" ]; then
    echo "install-rust: no channel in $TOML" >&2
    exit 1
fi

work=$(mktemp -d)
trap 'rm -f "$work/rustup-init"; rmdir "$work"' EXIT
curl -fsSL --proto '=https' --tlsv1.2 -o "$work/rustup-init" \
    "https://static.rust-lang.org/rustup/archive/$RUSTUP_VERSION/$target/rustup-init"
echo "$sum  $work/rustup-init" | sha256sum -c - >/dev/null || {
    echo "install-rust: rustup-init for $target does not match its pinned hash" >&2
    exit 1
}
chmod +x "$work/rustup-init"
"$work/rustup-init" -y --no-modify-path --profile minimal --default-toolchain "$toolchain"
"$CARGO_HOME/bin/rustc" --version

#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""
Generate the RS256 JWT test fixtures used by
test/sql/plexaridb_license_check.sql and, from a run of its own (TEST_PUB,
NO_FEATURES and EXPIRED), test/sql/plexaridb_license_ungated.sql.

Each run mints a throwaway RSA keypair, signs the fixtures with it, and
prints, in `\\set NAME 'value'` form ready to paste into the regression
test header:

  - TEST_PUB: the keypair's public half, which the test sets through
    plexaridb.license_pubkey_pem before it installs anything;
  - the seven tokens (VALID / TEAM / BUSINESS / NO_FEATURES / EXPIRED /
    WRONG_ISS / TAMPERED);
  - NOT_JSON, NOT_OBJECT, NUL_INSIDE, BAD_UTF8, BIG_EXPONENT and DEEP:
    tokens whose signature is good but whose payload is not JSON, not an
    object, holds a NUL, is not UTF-8, spells a number numeric cannot
    hold, or nests past the verifier's cap of 100 levels, so pdb_jwt_verify_rs256 must answer
    NULL after the signature check passes.

The private half is not kept, and the production signing key is never
used: the test tokens are no license anywhere the embedded default key
verifies, which the test pins.

The test tokens' exp is in the year 2128, so the regression test
doesn't start failing within any reasonable maintenance window.

Requires PyJWT and cryptography (`pip install pyjwt cryptography`).

Usage:
  python3 tools/gen_license_for_tests.py > /tmp/test_tokens.txt
  # then paste the fourteen lines into the test SQL header
"""

import base64
import sys

try:
    import jwt
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import padding, rsa
except ImportError:
    sys.exit("PyJWT and cryptography are required: pip install pyjwt cryptography")


def b64url(raw):
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode()


def tamper(token):
    """Change one character in the middle of the signature segment.

    The last characters of an unpadded base64url signature can carry
    only padding bits, and they may already hold any chosen replacement,
    so changing them can leave the decoded signature unchanged.  A
    character in the middle always carries six signature bits, and it is
    replaced by one that differs from it.
    """
    head, sig = token.rsplit(".", 1)
    i = len(sig) // 2
    new = "B" if sig[i] == "A" else "A"
    tampered = head + "." + sig[:i] + new + sig[i + 1:]
    assert tampered != token
    return tampered


def main():
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    privkey = key.private_bytes(
        serialization.Encoding.PEM,
        serialization.PrivateFormat.PKCS8,
        serialization.NoEncryption(),
    )
    pubkey = key.public_key().public_bytes(
        serialization.Encoding.PEM,
        serialization.PublicFormat.SubjectPublicKeyInfo,
    ).decode()
    print("\\set TEST_PUB '" + pubkey.strip().replace("\n", "\\n") + "'")

    fixtures = {
        "VALID": {
            "iss": "plexari.com",
            "aud": "plexaridb-enterprise",
            "iat": 1700000000,
            "exp": 5000000000,  # year 2128
            "license_id": "regress-test-valid-001",
            "customer": "Regress Test Corp",
            "tier": "enterprise",
            "max_nodes": None,
            "features": ["clustering", "rbac"],
        },
        "TEAM": {
            "iss": "plexari.com",
            "aud": "plexaridb-enterprise",
            "iat": 1700000000,
            "exp": 5000000000,
            "license_id": "regress-test-team-001",
            "customer": "Small Team Corp",
            "tier": "team",
            "max_nodes": 3,
            "features": ["rbac"],
        },
        "BUSINESS": {
            "iss": "plexari.com",
            "aud": "plexaridb-enterprise",
            "iat": 1700000000,
            "exp": 5000000000,
            "license_id": "regress-test-business-001",
            "customer": "Mid-Market Inc",
            "tier": "business",
            "max_nodes": 10,
            "features": ["rbac", "audit_siem"],
        },
        # A valid license of a tier that is not 'enterprise' listing no
        # features, for test/sql/plexaridb_license_ungated.sql.
        "NO_FEATURES": {
            "iss": "plexari.com",
            "aud": "plexaridb-enterprise",
            "iat": 1700000000,
            "exp": 5000000000,
            "license_id": "regress-test-no-features-001",
            "customer": "No Features Corp",
            "tier": "community",
            "max_nodes": 3,
            "features": [],
        },
        "EXPIRED": {
            "iss": "plexari.com",
            "aud": "plexaridb-enterprise",
            "iat": 100,
            "exp": 200,  # 1970 — long past
            "license_id": "regress-test-expired-001",
            "customer": "Expired Corp",
            "tier": "enterprise",
            "features": [],
        },
        "WRONG_ISS": {
            "iss": "evil.example.com",
            "aud": "plexaridb-enterprise",
            "iat": 1700000000,
            "exp": 5000000000,
            "license_id": "evil-001",
            "customer": "Evil",
            "tier": "enterprise",
            "features": [],
        },
    }

    for name, payload in fixtures.items():
        tok = jwt.encode(payload, privkey, algorithm="RS256")
        print(f"\\set {name} '{tok}'")

    # TAMPERED is VALID with one signature character changed, so the
    # signature check refuses it.
    valid_tok = jwt.encode(fixtures["VALID"], privkey, algorithm="RS256")
    print(f"\\set TAMPERED '{tamper(valid_tok)}'")

    # Tokens whose signature is good but whose payload pdb_jwt_verify_rs256
    # must answer NULL for, signed by hand: PyJWT encodes only JSON objects.
    header = b64url(b'{"alg":"RS256","typ":"JWT"}')
    raw_payloads = {
        "NOT_JSON": b"this payload is not JSON {",
        "NOT_OBJECT": b"[1, 2]",
        "NUL_INSIDE": b'{"a": 1}\x00{"tier": "enterprise"}',
        "BAD_UTF8": b'{"a": "\xff\xfe"}',
        "BIG_EXPONENT": b'{"a": 1e200000}',
        # One level past the verifier's nesting cap of 100 (the object
        # itself is the first level).
        "DEEP": b'{"a": ' + b"[" * 100 + b"]" * 100 + b"}",
    }
    for name, raw in raw_payloads.items():
        signing_input = header + "." + b64url(raw)
        sig = key.sign(signing_input.encode(), padding.PKCS1v15(), hashes.SHA256())
        print(f"\\set {name} '{signing_input}.{b64url(sig)}'")


if __name__ == "__main__":
    main()

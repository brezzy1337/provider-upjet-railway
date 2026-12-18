"""Check a ServiceAccount token as a context bundle's server would.

For hack/native-cluster.sh verify (workload_context_identity_is and
workload_context_identity_refused), which mints a token on the plane for the
ServiceAccount the hermes preset composed and hands it over in a file. Python 3
standard library only. Harness only: a real server should use a maintained JWT
library instead of this.

    python3 context-identity-check.py TOKEN_FILE KEYS_FILE AUDIENCE SUBJECT SECONDS

KEYS_FILE is what hack/cluster-identity-keys.sh printed. The token must be
signed (RS256) by the one key of that file its header names, come from that
file's issuer, have exactly the audience AUDIENCE and the subject SUBJECT, live
exactly SECONDS from iat to exp, and be valid now.

Prints one line and nothing of the token: "ok" (exit 0) or "refused: <what>"
(exit 1), <what> one of keys, malformed, algorithm, key, signature, issuer,
audience, subject, lifetime, expired. The order is the order of the checks, so
"refused: audience" also says that the signature and the issuer were good.
"""
import base64
import hashlib
import hmac
import json
import re
import sys
import time

# DER prefix of a SHA-256 DigestInfo (RFC 8017, section 9.2, note 1).
SHA256_PREFIX = bytes.fromhex("3031300d060960864801650304020105000420")
# The public members of a key. The source is hack/cluster-identity-keys.sh,
# COMMON and the two lists of PUBLIC there: a member added there is added here.
PUBLIC = {"kty", "kid", "use", "alg", "n", "e", "crv", "x", "y"}


class Refused(Exception):
    pass


def decode(text):
    # Unpadded base64url, nothing else in it (b64decode would skip it).
    if not re.fullmatch(r"[A-Za-z0-9_-]+", text):
        raise ValueError("not base64url")
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


def load_keys(path):
    try:
        with open(path, encoding="utf-8") as handle:
            data = json.load(handle)
        if set(data) != {"issuer", "jwks"} or set(data["jwks"]) != {"keys"}:
            raise Refused("keys")
        keys = data["jwks"]["keys"]
        if not data["issuer"] or not keys or any(set(key) - PUBLIC for key in keys):
            raise Refused("keys")
    except (OSError, ValueError, TypeError):
        raise Refused("keys")
    return data["issuer"], keys


def signed_by(key, message, signature):
    # RSASSA-PKCS1-v1_5 with SHA-256: the whole padded block is rebuilt and
    # compared, not parsed.
    modulus = int.from_bytes(decode(key["n"]), "big")
    exponent = int.from_bytes(decode(key["e"]), "big")
    size = (modulus.bit_length() + 7) // 8
    if size < 256 or len(signature) != size:
        return False
    block = pow(int.from_bytes(signature, "big"), exponent, modulus).to_bytes(size, "big")
    digest = SHA256_PREFIX + hashlib.sha256(message).digest()
    want = b"\x00\x01" + b"\xff" * (size - len(digest) - 3) + b"\x00" + digest
    return hmac.compare_digest(block, want)


def check(token, issuer, keys, audience, subject, seconds):
    parts = token.split(".")
    if len(parts) != 3:
        raise Refused("malformed")
    try:
        header, claims = json.loads(decode(parts[0])), json.loads(decode(parts[1]))
        signature = decode(parts[2])
    except ValueError:
        raise Refused("malformed")
    if not isinstance(header, dict) or not isinstance(claims, dict):
        raise Refused("malformed")
    if header.get("alg") != "RS256":
        raise Refused("algorithm")
    named = [key for key in keys if key.get("kid") == header.get("kid") and key.get("kty") == "RSA"]
    if len(named) != 1:
        raise Refused("key")
    if not signed_by(named[0], (parts[0] + "." + parts[1]).encode("ascii"), signature):
        raise Refused("signature")
    if claims.get("iss") != issuer:
        raise Refused("issuer")
    if claims.get("aud") != [audience]:
        raise Refused("audience")
    if claims.get("sub") != subject:
        raise Refused("subject")
    issued, expires = claims.get("iat"), claims.get("exp")
    if not isinstance(issued, int) or not isinstance(expires, int) or expires - issued != seconds:
        raise Refused("lifetime")
    if not issued - 60 <= time.time() < expires:
        raise Refused("expired")


def main():
    if len(sys.argv) != 6:
        print("usage: context-identity-check.py TOKEN_FILE KEYS_FILE AUDIENCE SUBJECT SECONDS", file=sys.stderr)
        return 2
    try:
        try:
            with open(sys.argv[1], encoding="ascii") as handle:
                token = handle.read().strip()
        except (OSError, ValueError):
            raise Refused("malformed")
        issuer, keys = load_keys(sys.argv[2])
        check(token, issuer, keys, sys.argv[3], sys.argv[4], int(sys.argv[5]))
    except Refused as refusal:
        print("refused: " + str(refusal))
        return 1
    print("ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())

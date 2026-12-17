#!/usr/bin/env bash
# ==============================================================================
# Print the public keys a cluster signs its ServiceAccount tokens with.
#
#   hack/cluster-identity-keys.sh --kubeconfig FILE
#
# FILE is the kubeconfig of the TARGET cluster, the one the pods run in, not
# the plane's (unless the plane itself is the cluster in question, as in
# hack/native-cluster.sh verify). One JSON object goes to stdout:
#
#   {"issuer": "https://...", "jwks": {"keys": [{"kty": "RSA", ...}]}}
#
# What for: a Workload with spec.hermes.contextBundle fetches its bundle with
# the pod's own ServiceAccount token. The server of the bundle checks such a
# token against the issuer and the keys of the cluster that signed it, so they
# are registered with that server beforehand; this is what to register. Run it
# again when the cluster's signing key is rotated or the cluster is re-created.
#
# Everything printed is public. The two documents are the cluster's own OIDC
# discovery documents, read through the API server with the kubeconfig
# (`kubectl get --raw`); the jwks_uri in the first is not followed, since it
# may name an address only the cluster reaches. Only the known public members
# of a key are copied, and a key set that holds a private member is refused as
# a whole: that cluster publishes a secret, and registering the rest of it
# would hide that. No token and no Secret is read.
#
# Requirements: bash, kubectl, python3 (standard library only).
# ==============================================================================
set -euo pipefail

KUBECTL="${KUBECTL:-kubectl}"
TIMEOUT=10s

usage() {
  cat <<'EOF'
usage: hack/cluster-identity-keys.sh --kubeconfig FILE

Prints one JSON object, {"issuer": "...", "jwks": {"keys": [...]}}: the issuer
and the public keys the cluster of FILE signs its ServiceAccount tokens with.

  --kubeconfig FILE  a kubeconfig of the target cluster that may read
                     /.well-known/openid-configuration and /openid/v1/jwks
                     (a cluster admin, or a subject bound to the ClusterRole
                     system:service-account-issuer-discovery)
  -h, --help         this text

Environment:
  KUBECTL            the kubectl binary (default: kubectl)

Exit status: 0 when the object was printed; 1 when a document could not be
read, holds no key, or holds a private key member (nothing is printed then);
2 for a usage error. Needs kubectl and python3.
EOF
}

die() { printf 'cluster-identity-keys: %s\n' "$*" >&2; exit 1; }
usage_error() { printf 'cluster-identity-keys: %s\n' "$*" >&2; usage >&2; exit 2; }

KUBECONFIG_FILE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --kubeconfig)   [ $# -ge 2 ] || usage_error "--kubeconfig needs a file"; KUBECONFIG_FILE="$2"; shift 2 ;;
    --kubeconfig=*) KUBECONFIG_FILE="${1#*=}"; shift ;;
    --help|-h)      usage; exit 0 ;;
    *)              usage_error "unknown argument: $1" ;;
  esac
done
# No default on purpose: the keys of the wrong cluster look just as good.
[ -n "${KUBECONFIG_FILE}" ] || usage_error "--kubeconfig is required (the kubeconfig of the target cluster)"
[ -r "${KUBECONFIG_FILE}" ] || die "cannot read the kubeconfig ${KUBECONFIG_FILE}"
command -v "${KUBECTL}" >/dev/null 2>&1 || die "kubectl (${KUBECTL}) is not installed or not executable; install kubectl or set KUBECTL"
command -v python3 >/dev/null 2>&1 || die "python3 is not installed; install it and run again"

# read_raw PATH: one raw GET. kubectl's own message stays on stderr.
read_raw() {
  "${KUBECTL}" --kubeconfig "${KUBECONFIG_FILE}" "--request-timeout=${TIMEOUT}" get --raw "$1"
}
hint="check that the cluster answers and that this identity may read it (ClusterRole system:service-account-issuer-discovery)"
CONFIG="$(read_raw /.well-known/openid-configuration)" || die "could not read /.well-known/openid-configuration; ${hint}"
JWKS="$(read_raw /openid/v1/jwks)" || die "could not read /openid/v1/jwks; ${hint}"

# The selection. Messages name members and positions, never a value, so a
# private member does not reach the terminal either. The object is built whole
# and printed last: a refusal prints nothing on stdout.
read -r -d '' SELECT <<'PY' || true
import json
import sys

COMMON = ("kty", "kid", "use", "alg")
PUBLIC = {"RSA": ("n", "e"), "EC": ("crv", "x", "y")}
PRIVATE = ("d", "p", "q", "dp", "dq", "qi", "k")


def refuse(message):
    print("cluster-identity-keys: " + message, file=sys.stderr)
    sys.exit(1)


def document(path, what):
    try:
        with open(path, encoding="utf-8") as handle:
            value = json.load(handle)
    except (OSError, ValueError):
        refuse(what + " is not a JSON document")
    if not isinstance(value, dict):
        refuse(what + " is not a JSON object")
    return value


config = document(sys.argv[1], "/.well-known/openid-configuration")
jwks = document(sys.argv[2], "/openid/v1/jwks")
issuer = config.get("issuer")
if not isinstance(issuer, str) or not issuer:
    refuse("/.well-known/openid-configuration names no issuer")
found = jwks.get("keys")
if not isinstance(found, list) or not found:
    refuse("/openid/v1/jwks holds no key")
keys = []
for position, key in enumerate(found, 1):
    where = "key " + str(position) + " of /openid/v1/jwks "
    if not isinstance(key, dict):
        refuse(where + "is not a JSON object")
    private = [name for name in PRIVATE if name in key]
    if private:
        refuse(where + "holds private members (" + ", ".join(private) + "); nothing is printed, and that key must be treated as disclosed")
    kty = key.get("kty")
    if not isinstance(kty, str) or kty not in PUBLIC:
        refuse(where + "is neither an RSA nor an EC key")
    for name in ("kid",) + PUBLIC[kty]:
        if not isinstance(key.get(name), str) or not key[name]:
            refuse(where + "has no " + name)
    keys.append({name: key[name] for name in COMMON + PUBLIC[kty] if name in key})
print(json.dumps({"issuer": issuer, "jwks": {"keys": keys}}))
PY

python3 -I -c "${SELECT}" <(printf '%s' "${CONFIG}") <(printf '%s' "${JWKS}")

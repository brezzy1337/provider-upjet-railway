#!/usr/bin/env bash
# ==============================================================================
# Run hack/native-cluster.sh with the three secrets read from files.
#
#   hack/native-cluster-from-files.sh KEYFILE RAILWAY_TOKENFILE DIGITALOCEAN_TOKENFILE \
#     up|verify|...
#
# KEYFILE holds CONTROL_PLANE_ENCRYPTION_KEY (openssl rand -base64 32), RAILWAY_TOKENFILE
# holds RAILWAY_TOKEN and DIGITALOCEAN_TOKENFILE holds DIGITALOCEAN_TOKEN (the
# documented fake tokens, fake_token-for-b4-test and fake_do_token-for-item2-test,
# unless the run must reach Railway or DigitalOcean). All three files are
# required, so a run cannot silently leave one provider without credentials.
# Why a wrapper: the harness takes the values from the environment, and
# `verify` fails the run when a token appears on any process command line, so
# an `RAILWAY_TOKEN=... hack/native-cluster.sh up` invocation defeats its own
# check. Reading the files here keeps the values off every command line and
# out of the shell history. Everything else (CONTROL_PLANE_*, RAILWAY_* simulation
# variables) passes through from the caller's environment unchanged.
#
# Key rotation: name the file that holds the key the state is currently under
# in CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS_FILE (a path, so it may be on the
# command line) and give the new key as KEYFILE; the old key then reaches the
# supervisor as CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS, from the file, like the
# three above. Unset for every other run. Once a boot has completed the
# rotation the old key is no longer needed: remove its file, or keep it as
# tightly as the current one. This wrapper checks that the file is readable,
# not its mode.
# ==============================================================================
set -euo pipefail
[ $# -ge 4 ] || { echo "usage: $0 KEYFILE RAILWAY_TOKENFILE DIGITALOCEAN_TOKENFILE <native-cluster.sh arguments>" >&2; exit 2; }
keyfile="$1" railway_tokenfile="$2" digitalocean_tokenfile="$3"; shift 3
[ -r "${keyfile}" ]                || { echo "cannot read key file ${keyfile}" >&2; exit 2; }
[ -r "${railway_tokenfile}" ]      || { echo "cannot read Railway token file ${railway_tokenfile}" >&2; exit 2; }
[ -r "${digitalocean_tokenfile}" ] || { echo "cannot read DigitalOcean token file ${digitalocean_tokenfile}" >&2; exit 2; }
CONTROL_PLANE_ENCRYPTION_KEY="$(cat "${keyfile}")";                 export CONTROL_PLANE_ENCRYPTION_KEY
RAILWAY_TOKEN="$(cat "${railway_tokenfile}")";           export RAILWAY_TOKEN
DIGITALOCEAN_TOKEN="$(cat "${digitalocean_tokenfile}")"; export DIGITALOCEAN_TOKEN
if [ -n "${CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS_FILE:-}" ]; then
  [ -r "${CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS_FILE}" ] \
    || { echo "cannot read the previous key file ${CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS_FILE} (CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS_FILE)" >&2; exit 2; }
  CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS="$(cat "${CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS_FILE}")"; export CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS
fi
exec "$(dirname "$0")/native-cluster.sh" "$@"

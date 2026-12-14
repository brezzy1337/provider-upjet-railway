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
#
# Plane keys stored wrapped: name the file that holds the wrap key
# (openssl rand -base64 32, a key of its own: the supervisor refuses the value
# of KEYFILE) in CONTROL_PLANE_PKI_KEY_FILE, again a path; the key then
# reaches the supervisor as CONTROL_PLANE_PKI_KEY, from the file. Give `verify`
# the same variable and it also checks the key's fingerprint against the state
# root's record and that the value is on no command line. To rotate the wrap
# key, name the new key's file in CONTROL_PLANE_PKI_KEY_FILE and the current
# one's in CONTROL_PLANE_PKI_KEY_PREVIOUS_FILE (it reaches the supervisor as
# CONTROL_PLANE_PKI_KEY_PREVIOUS) for one boot. Both unset: the plane's keys
# stay plain files in the state root, as before. A state root that holds
# pki.sealed boots only with its wrap key.
# ==============================================================================
set -euo pipefail
[ $# -ge 4 ] || { echo "usage: $0 KEYFILE RAILWAY_TOKENFILE DIGITALOCEAN_TOKENFILE <native-cluster.sh arguments>" >&2; exit 2; }
KEYFILE="$1" railway_tokenfile="$2" digitalocean_tokenfile="$3"; shift 3

# key_from_file VAR FILEVAR WHAT [required]: read the key in the file whose
# path the variable FILEVAR holds into the variable VAR and export it, so the
# value travels to the harness through the environment only: the file's path
# is the one thing on a command line (cat's), the value is assigned by a
# builtin and never printed. FILEVAR unset or empty: nothing to do, unless the
# key is `required`. A file that cannot be read stops the run (exit 2) with
# WHAT, the path and the name of FILEVAR, before the harness is started.
key_from_file() {
  local var="$1" filevar="$2" what="$3" file="${!2:-}" value
  if [ -z "${file}" ] && [ "${4:-}" != required ]; then return 0; fi
  [ -r "${file}" ] || { echo "cannot read the ${what} file ${file} (${filevar})" >&2; exit 2; }
  # Assigned on a line of its own, so a failed read is not masked by `local`.
  value="$(cat "${file}")"
  printf -v "${var}" '%s' "${value}"
  export "${var?}"
}

# The key file first, then the two token files, as before: all three are
# checked before the harness starts.
key_from_file CONTROL_PLANE_ENCRYPTION_KEY KEYFILE "key" required
[ -r "${railway_tokenfile}" ]      || { echo "cannot read Railway token file ${railway_tokenfile}" >&2; exit 2; }
[ -r "${digitalocean_tokenfile}" ] || { echo "cannot read DigitalOcean token file ${digitalocean_tokenfile}" >&2; exit 2; }
RAILWAY_TOKEN="$(cat "${railway_tokenfile}")";           export RAILWAY_TOKEN
DIGITALOCEAN_TOKEN="$(cat "${digitalocean_tokenfile}")"; export DIGITALOCEAN_TOKEN
key_from_file CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS_FILE "previous key"
key_from_file CONTROL_PLANE_PKI_KEY                 CONTROL_PLANE_PKI_KEY_FILE                 "plane-key wrap key"
key_from_file CONTROL_PLANE_PKI_KEY_PREVIOUS        CONTROL_PLANE_PKI_KEY_PREVIOUS_FILE        "previous plane-key wrap key"
exec "$(dirname "$0")/native-cluster.sh" "$@"

#!/usr/bin/env bash
# ==============================================================================
# Self-test of the wrapped plane keys (pki.sealed, format pki-seal-v1).
#
#   hack/pki-seal-selftest.sh          # or: hack/native-cluster.sh selftest
#
# Needs no running plane and none of the downloaded binaries: bash, openssl,
# tar and coreutils only. It sources the supervisor
# (cluster/images/control-plane/control-plane.sh) the way hack/native-cluster.sh
# does for one_door_run (sourcing only defines settings and functions, see the
# supervisor's header) and calls the functions of its "Step 0a" directly, so
# what is tested is the code that ships, not a copy of the format.
#
# Everything happens under one `mktemp -d` directory, removed on exit:
# CONTROL_PLANE_HOME, CONTROL_PLANE_STATE_DIR, CONTROL_PLANE_RUN_DIR,
# CONTROL_PLANE_LOG_DIR and CONTROL_PLANE_BIN_DIR point into it, and every
# other CONTROL_PLANE_* variable of the caller is unset first, so the run does
# not depend on the caller's environment and touches no real state root.
#
# No real key is involved. The files that stand for the plane's keys are dummy
# text named after PKI_PERSISTENT; the two wrap keys are generated here with
# `openssl rand -base64 32` into shell variables, live for this run only, are
# never written to a file and never printed. They are arguments of shell
# functions only, never of a process; a traced shell (set -x) would print
# them, so it is refused.
#
# What it covers (the PASS lines are the list): the round trip, the shape of
# the file, a changed ciphertext byte, tag digit or version line, a truncated
# or extended file, another key, a rotation, the fresh salt of every seal,
# an archive holding an entry that does not belong (a stranger, a symlink, a
# name twice), pki_dir_only_persistent, the two lists that classify the
# working directory, pki_keys_differ, pki_refuse_missing_sealed, the host
# check pki_seal_require_tools and the refusal of a traced source.
#
# Prints PASS/FAIL lines in the format of `hack/native-cluster.sh verify`,
# then one count line; exits 1 when a check failed, 2 when it could not start.
# ==============================================================================
set -euo pipefail

case "$-" in
  *x*) echo "refusing to run traced (set -x, bash -x): the trace would print the test wrap keys. Run it untraced" >&2; exit 2 ;;
esac

REPO="$(cd "$(dirname "$0")/.." && pwd)"
ST_SUPERVISOR="${REPO}/cluster/images/control-plane/control-plane.sh"

for st_t in openssl tar od sha256sum stat mktemp readlink head tail; do
  command -v "${st_t}" >/dev/null 2>&1 || { echo "missing on PATH: ${st_t} (the self-test needs bash, openssl, tar and coreutils)" >&2; exit 2; }
done
[ -r "${ST_SUPERVISOR}" ] || { echo "cannot read ${ST_SUPERVISOR}" >&2; exit 2; }

# As the executed supervisor: everything written here stands for key material.
umask 077

ST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/pki-seal-selftest.XXXXXX")"
# Removed on every way out. Checked by shape, so an empty or odd value never
# reaches rm -rf. A subshell does not run this trap.
st_cleanup() {
  case "${ST_TMP:-}" in
    */pki-seal-selftest.??????) rm -rf -- "${ST_TMP}" 2>/dev/null || true ;;
  esac
}
trap st_cleanup EXIT

# The caller's settings must not reach the sourced supervisor: a wrap key or
# an odd CONTROL_PLANE_PKI_DIR in the environment would change what is tested.
for st_v in $(compgen -v CONTROL_PLANE_ || true); do unset "${st_v}"; done
unset st_v st_t
export CONTROL_PLANE_HOME="${ST_TMP}/home"
export CONTROL_PLANE_STATE_DIR="${CONTROL_PLANE_HOME}/state"
export CONTROL_PLANE_RUN_DIR="${CONTROL_PLANE_HOME}/run"
export CONTROL_PLANE_LOG_DIR="${CONTROL_PLANE_HOME}/log"
export CONTROL_PLANE_BIN_DIR="${ST_TMP}/bin"
mkdir -p "${CONTROL_PLANE_STATE_DIR}" "${CONTROL_PLANE_RUN_DIR}" "${CONTROL_PLANE_LOG_DIR}" "${CONTROL_PLANE_BIN_DIR}"

# shellcheck source=cluster/images/control-plane/control-plane.sh
source "${ST_SUPERVISOR}" || { echo "could not source ${ST_SUPERVISOR} (it refused a setting; its message is above)" >&2; exit 2; }

# ------------------------------------------------------------------------------
# Helpers. Everything here is prefixed st_ / ST_, so nothing replaces a
# function or a variable of the sourced supervisor (it has its own log, fail).
# ------------------------------------------------------------------------------
st_pass=0
st_fails=0
st_say() { printf '\n=== %s\n' "$*" >&2; }
st_ok()  { printf 'PASS  %s\n' "$1"; st_pass=$((st_pass+1)); }
# st_bad DESC [WHY]: WHY goes to stderr under the line, like verify's details.
st_bad() {
  printf 'FAIL  %s\n' "$1"; st_fails=$((st_fails+1))
  [ -z "${2:-}" ] || printf '      %s\n' "$2" >&2
  return 0
}
st_finish() {
  printf '\npki-seal self-test: %s passed, %s failed\n' "${st_pass}" "${st_fails}"
  [ "${st_fails}" -eq 0 ] || exit 1
  exit 0
}
# st_die WHY: a step the cases depend on could not be done; counted as a FAIL.
st_die() { st_bad "self-test setup" "$1"; st_finish; }

# st_rc CMD...: run CMD in a subshell, output dropped, its status in ST_RC. A
# subshell because several supervisor functions end in `fail`, which exits.
ST_RC=0
st_rc() { ST_RC=0; ( "$@" ) >/dev/null 2>&1 || ST_RC=$?; }
# st_run CMD...: the same, with stdout and stderr kept in ST_OUT (never
# printed: only matched against fixed texts).
ST_OUT=""
st_run() { ST_RC=0; ST_OUT="$("$@" 2>&1)" || ST_RC=$?; }
# st_check DESC CMD...: PASS when CMD succeeds (run in a subshell).
st_check() {
  local desc="$1"; shift
  st_rc "$@"
  if [ "${ST_RC}" -eq 0 ]; then st_ok "${desc}"; else st_bad "${desc}" "status ${ST_RC}"; fi
}
# st_check_rc DESC WANT CMD...: PASS when CMD returns exactly WANT.
st_check_rc() {
  local desc="$1" want="$2"; shift 2
  st_rc "$@"
  if [ "${ST_RC}" -eq "${want}" ]; then st_ok "${desc}"; else st_bad "${desc}" "status ${ST_RC}, wanted ${want}"; fi
}
# st_check_refused DESC CMD...: PASS when CMD returns anything but 0.
st_check_refused() {
  local desc="$1"; shift
  st_rc "$@"
  if [ "${ST_RC}" -ne 0 ]; then st_ok "${desc}"; else st_bad "${desc}" "status 0, wanted a refusal"; fi
}
# st_check_fatal DESC TEXT... : after st_run of a function that must stop with
# `fail`: the status is not 0 and the output holds "plane keys:" and every
# TEXT (fixed strings).
st_check_fatal() {
  local desc="$1" t; shift
  if [ "${ST_RC}" -eq 0 ]; then st_bad "${desc}" "status 0, wanted a refusal"; return 0; fi
  for t in "plane keys:" "$@"; do
    case "${ST_OUT}" in
      *"${t}"*) ;;
      *) st_bad "${desc}" "status ${ST_RC}, but the message lacks: ${t}"; return 0 ;;
    esac
  done
  st_ok "${desc}"
}

st_size() { stat -c %s "$1"; }
st_sha() { sha256sum < "$1" | cut -c1-64; }
# st_gone DIR: DIR is absent, or an empty directory.
st_gone() {
  if [ ! -e "$1" ] && [ ! -L "$1" ]; then return 0; fi
  [ -d "$1" ] && [ ! -L "$1" ] && [ -z "$(ls -A "$1" 2>/dev/null)" ]
}
# st_same_keys DIR_A DIR_B: both directories hold the same persistent files
# (pki_digest, the supervisor's own comparison).
st_same_keys() {
  local a b
  a="$(pki_digest "$1")" || return 1
  b="$(pki_digest "$2")" || return 1
  [[ "${a}" =~ ^[0-9a-f]{64}$ ]] && [ "${a}" = "${b}" ]
}
# st_unpacked_shape DIR: a real directory of mode 700 holding every
# PKI_PERSISTENT name as a regular file of mode 600 and nothing else.
st_unpacked_shape() {
  local d="$1" f n=0
  [ -d "${d}" ] && [ ! -L "${d}" ] && [ "$(stat -c %a "${d}")" = 700 ] || return 1
  for f in ${PKI_PERSISTENT}; do
    [ -f "${d}/${f}" ] && [ ! -L "${d}/${f}" ] && [ "$(stat -c %a "${d}/${f}")" = 600 ] || return 1
    n=$((n+1))
  done
  [ "$(ls -A "${d}" | wc -l | tr -d ' ')" = "${n}" ]
}
# st_new_dir NAME: a fresh copy of the dummy source under dirs/NAME, in ST_D.
ST_D=""
st_new_dir() {
  ST_D="${ST_TMP}/dirs/$1"
  mkdir -p "${ST_D}" && cp -p "${ST_SRC}"/* "${ST_D}"/ || st_die "could not copy the dummy files to ${ST_D}"
}
# st_seal_with_list LIST KEY DIR OUT: pki_seal_write as an image whose
# PKI_PERSISTENT is LIST would run it (the local is what the function reads,
# through bash's dynamic scope). This is how an archive with an entry this
# image does not accept is made without re-implementing the format.
st_seal_with_list() {
  local PKI_PERSISTENT="$1"
  pki_seal_write "$2" "$3" "$4"
}

# The makers of altered copies. Each returns 0 only when the copy exists and
# is what its name says; pipelines are arranged so no reader closes early
# (pipefail is on).
# st_flip_byte IN OUT POS: OUT is IN with the byte at POS (counted from 1)
# XORed with 1; same size, other content.
st_flip_byte() {
  local in="$1" out="$2" pos="$3" old new
  [ "${pos}" -ge 1 ] && [ "${pos}" -le "$(st_size "${in}")" ] || return 1
  old="$(head -c "${pos}" "${in}" | tail -c 1 | od -An -tx1 | tr -d ' \n')" || return 1
  [[ "${old}" =~ ^[0-9a-f]{2}$ ]] || return 1
  printf -v new '%02x' $(( 0x${old} ^ 1 ))
  # shellcheck disable=SC2059
  { head -c $(( pos - 1 )) "${in}"; printf "\\x${new}"; tail -c "+$(( pos + 1 ))" "${in}"; } > "${out}" || return 1
  [ "$(st_size "${out}")" = "$(st_size "${in}")" ] && [ "$(st_sha "${in}")" != "$(st_sha "${out}")" ]
}
# st_reheader IN OUT VERSION TAG: the ciphertext of IN behind another header.
st_reheader() {
  { printf '%s\n%s\n' "$3" "$4"; tail -c "+${PKI_SEAL_OFFSET}" "$1"; } > "$2"
}
# st_keep IN OUT BYTES: the first BYTES bytes of IN.
st_keep() { [ "$3" -ge 0 ] && head -c "$3" "$1" > "$2" && [ "$(st_size "$2")" = "$3" ]; }
# st_extend IN OUT: IN with one byte appended.
st_extend() { { cat "$1"; printf 'x'; } > "$2" && [ "$(st_size "$2")" = "$(( $(st_size "$1") + 1 ))" ]; }
st_empty() { : > "$1"; }

# st_refused FILE: FILE exists and does not verify under key A. The supervisor
# unpacks only what verifies (prepare_pki_store, pki_seal_commit), so this is
# the refusal that keeps an altered file from ever being decrypted.
st_refused() { [ -f "$1" ] && ! pki_sealed_verifies "${ST_KEY_A}" "$1"; }
# st_tamper_case DESC FILE MAKER...: make the altered copy FILE with MAKER,
# then require st_refused. A copy that could not be made is a FAIL, never a
# pass by absence.
st_tamper_case() {
  local desc="$1" file="$2"; shift 2
  st_rc "$@"
  if [ "${ST_RC}" -ne 0 ] || [ ! -f "${file}" ]; then st_bad "${desc}" "the altered copy could not be made"; return 0; fi
  st_check "${desc}" st_refused "${file}"
}
# st_unexpected_case DESC FILE DIR: FILE verifies under key A (it was written
# with the key) and pki_sealed_extract returns 2 for it, leaving DIR absent or
# empty.
st_unexpected_case() {
  local desc="$1" file="$2" dir="$3"
  if [ ! -f "${file}" ]; then st_bad "${desc}" "the archive could not be made"; return 0; fi
  st_rc pki_sealed_verifies "${ST_KEY_A}" "${file}"
  if [ "${ST_RC}" -ne 0 ]; then st_bad "${desc}" "the archive does not verify under the key it was written with (status ${ST_RC})"; return 0; fi
  st_rc pki_sealed_extract "${ST_KEY_A}" "${file}" "${dir}"
  if [ "${ST_RC}" -ne 2 ]; then st_bad "${desc}" "pki_sealed_extract returned ${ST_RC}, wanted 2"; return 0; fi
  if st_gone "${dir}"; then st_ok "${desc}"; else st_bad "${desc}" "pki_sealed_extract returned 2 but left files in its target directory"; fi
}

# ------------------------------------------------------------------------------
# Setup
# ------------------------------------------------------------------------------
for st_f in pki_subkey pki_tag pki_sealed_tag pki_sealed_verifies pki_seal_write pki_sealed_extract \
            pki_dir_only_persistent pki_name_in pki_classify_or_fail pki_digest pki_refuse_missing_sealed \
            pki_keys_differ pki_seal_require_tools pki_key_traced pki_private_dir key_ok; do
  declare -F "${st_f}" >/dev/null || st_die "the supervisor defines no function ${st_f}"
done
[ -n "${PKI_PERSISTENT:-}" ] && [ -n "${PKI_PER_BOOT:-}" ] && [ -n "${PKI_SEAL_VERSION:-}" ] \
  && [[ "${PKI_SEAL_OFFSET:-}" =~ ^[0-9]+$ ]] && [[ "${PKI_SEAL_ITER:-}" =~ ^[0-9]+$ ]] && [ -n "${PKI_SCRATCH_DIR:-}" ] \
  || st_die "the supervisor does not define PKI_PERSISTENT, PKI_PER_BOOT, PKI_SEAL_VERSION, PKI_SEAL_OFFSET, PKI_SEAL_ITER and PKI_SCRATCH_DIR"

# Dummy files, one per PKI_PERSISTENT name: a marker line and the name. Not
# keys, not certificates.
ST_MARK="SELFTEST-PLAINTEXT-MARKER"
ST_SRC="${ST_TMP}/src"
ST_SEALS="${ST_TMP}/sealed"
mkdir -p "${ST_SRC}" "${ST_SEALS}" "${ST_TMP}/dirs"
for st_f in ${PKI_PERSISTENT}; do
  printf '%s %s\n' "${ST_MARK}" "${st_f}" > "${ST_SRC}/${st_f}" || st_die "could not write the dummy file ${st_f}"
done
# The two test wrap keys of this run. Shell variables only.
ST_KEY_A="$(openssl rand -base64 32)" || st_die "openssl rand failed"
ST_KEY_B="$(openssl rand -base64 32)" || st_die "openssl rand failed"
key_ok "${ST_KEY_A}" && key_ok "${ST_KEY_B}" && [ "${ST_KEY_A}" != "${ST_KEY_B}" ] \
  || st_die "openssl rand -base64 32 did not give two different keys of the supervisor's format (key_ok)"
# pki_seal_write puts its ciphertext here before the header goes in front.
pki_private_dir "${PKI_SCRATCH_DIR}" || st_die "could not make ${PKI_SCRATCH_DIR}"
# Where the cases unpack: under the run dir, as every caller in the supervisor
# does (pki_scratch_discard removes a refused unpack only there).
ST_OUT_BASE="${CONTROL_PLANE_RUN_DIR}"

# ------------------------------------------------------------------------------
st_say "the host check (pki_seal_require_tools)"
# ------------------------------------------------------------------------------
# st_tools_at RUN_DIR [REQUIRE_PERSISTENT]: the check as a plane with that run
# directory would make it. Called through st_run, so the settings changed here
# stay in its subshell.
st_tools_at() {
  CONTROL_PLANE_RUN_DIR="$1"
  PKI_WORK_DIR="${CONTROL_PLANE_RUN_DIR}/pki"
  CONTROL_PLANE_REQUIRE_PERSISTENT="${2:-false}"
  pki_seal_require_tools
}
st_check "tools: pki_seal_require_tools passes with the run directory beside the state root (the SHA3-256 known answer, tar, the layout)" \
  st_tools_at "${CONTROL_PLANE_RUN_DIR}"
mkdir -p "${CONTROL_PLANE_STATE_DIR}/run"
st_run st_tools_at "${CONTROL_PLANE_STATE_DIR}/run"
st_check_fatal "tools: pki_seal_require_tools refuses a run directory under the state root ('plane keys: CONTROL_PLANE_RUN_DIR ... is on the volume')" \
  "CONTROL_PLANE_RUN_DIR" "is on the volume"
if ln -s "${CONTROL_PLANE_STATE_DIR}/run" "${CONTROL_PLANE_HOME}/run-link" 2>/dev/null; then
  st_run st_tools_at "${CONTROL_PLANE_HOME}/run-link"
  st_check_fatal "tools: pki_seal_require_tools refuses a run directory that is a symlink into the state root (the path is resolved)" \
    "CONTROL_PLANE_RUN_DIR" "is on the volume"
else
  st_bad "tools: pki_seal_require_tools refuses a run directory that is a symlink into the state root (the path is resolved)" "the symlink could not be made"
fi
st_run st_tools_at "${CONTROL_PLANE_RUN_DIR}" true
st_check_fatal "tools: with CONTROL_PLANE_REQUIRE_PERSISTENT=true, pki_seal_require_tools refuses a run directory on the same filesystem as the state root" \
  "CONTROL_PLANE_RUN_DIR" "same filesystem"

# ------------------------------------------------------------------------------
st_say "the subkeys (pki_subkey)"
# ------------------------------------------------------------------------------
st_subkeys() {
  local ea ma ea2 eb
  ea="$(pki_subkey enc "${ST_KEY_A}")" || return 1
  ma="$(pki_subkey mac "${ST_KEY_A}")" || return 1
  ea2="$(pki_subkey enc "${ST_KEY_A}")" || return 1
  eb="$(pki_subkey enc "${ST_KEY_B}")" || return 1
  [[ "${ea}" =~ ^[0-9a-f]{64}$ ]] && [[ "${ma}" =~ ^[0-9a-f]{64}$ ]] || return 1
  [ "${ea}" = "${ea2}" ] && [ "${ea}" != "${ma}" ] && [ "${ea}" != "${eb}" ]
}
st_check "subkeys: pki_subkey gives 64 hex characters, the same for the same key and label, different for enc and mac and for another key" \
  st_subkeys

# ------------------------------------------------------------------------------
st_say "round trip"
# ------------------------------------------------------------------------------
ST_A1="${ST_SEALS}/a1.sealed"
st_check "round trip: pki_seal_write writes a sealed file from a directory of the PKI_PERSISTENT names" \
  pki_seal_write "${ST_KEY_A}" "${ST_SRC}" "${ST_A1}"
[ -s "${ST_A1}" ] || st_die "pki_seal_write wrote no file, and every later case needs one"
st_check "round trip: pki_sealed_verifies accepts the file under the key it was written with" \
  pki_sealed_verifies "${ST_KEY_A}" "${ST_A1}"
st_check_rc "round trip: pki_sealed_extract unpacks it (status 0)" 0 \
  pki_sealed_extract "${ST_KEY_A}" "${ST_A1}" "${ST_OUT_BASE}/out-roundtrip"
st_check "round trip: pki_digest of the unpacked directory equals pki_digest of the source" \
  st_same_keys "${ST_SRC}" "${ST_OUT_BASE}/out-roundtrip"
st_check "round trip: the unpacked directory has mode 700 and holds every PKI_PERSISTENT name as a regular file of mode 600, and nothing else" \
  st_unpacked_shape "${ST_OUT_BASE}/out-roundtrip"
# pki_digest is what the cases above and below compare with; show that it
# tells directories apart.
st_new_dir digest-changed; printf 'changed\n' >> "${ST_D}/apiserver.sans"
st_check_refused "round trip: pki_digest differs once one persistent file has changed (control of the comparison)" \
  st_same_keys "${ST_SRC}" "${ST_D}"
st_new_dir digest-missing; rm -f -- "${ST_D}/tokens.csv"
st_check_refused "round trip: pki_digest differs once one persistent file is missing (control of the comparison)" \
  st_same_keys "${ST_SRC}" "${ST_D}"
mkdir -p "${ST_OUT_BASE}/out-occupied" && : > "${ST_OUT_BASE}/out-occupied/keep"
st_occupied() {
  local rc=0
  pki_sealed_extract "${ST_KEY_A}" "${ST_A1}" "${ST_OUT_BASE}/out-occupied" || rc=$?
  [ "${rc}" -eq 1 ] && [ -f "${ST_OUT_BASE}/out-occupied/keep" ] && [ "$(ls -A "${ST_OUT_BASE}/out-occupied" | wc -l | tr -d ' ')" = 1 ]
}
st_check "round trip: pki_sealed_extract refuses a target directory that is not empty (status 1) and leaves it as it was" \
  st_occupied

# ------------------------------------------------------------------------------
st_say "the shape of the sealed file"
# ------------------------------------------------------------------------------
st_first_line() { local l=""; IFS= read -r l < "$1" || true; [ "${l}" = "${PKI_SEAL_VERSION}" ]; }
st_check "shape: the sealed file starts with the version line (${PKI_SEAL_VERSION})" st_first_line "${ST_A1}"
st_header() {
  local tag
  tag="$(pki_sealed_tag "$1")" || return 1
  [[ "${tag}" =~ ^[0-9a-f]{64}$ ]] || return 1
  [ "$(st_size "$1")" -gt "${PKI_SEAL_OFFSET}" ] || return 1
  [ "$(head -c $(( PKI_SEAL_OFFSET - 1 )) "$1" | wc -l | tr -d ' ')" = 2 ] || return 1
  [ "$(head -c $(( PKI_SEAL_OFFSET - 1 )) "$1")" = "${PKI_SEAL_VERSION}"$'\n'"${tag}" ]
}
st_check "shape: its second line is a tag of 64 lowercase hex characters (pki_sealed_tag), and the bytes before PKI_SEAL_OFFSET are exactly those two lines" \
  st_header "${ST_A1}"
st_mode600() { [ -f "$1" ] && [ ! -L "$1" ] && [ "$(stat -c %a "$1")" = 600 ]; }
st_check "shape: the sealed file is a regular file of mode 600" st_mode600 "${ST_A1}"
# st_marker_count FILE: how many lines of FILE hold the dummy marker or one of
# the file names (counts only, as verify does for PEM markers).
st_marker_count() {
  local n
  n="$(grep -a -c -e "${ST_MARK}" -e 'front-proxy-client.key' "$1" 2>/dev/null || true)"
  printf '%s' "${n:-unreadable}"
}
st_opaque() { [ "$(st_marker_count "$1")" = 0 ]; }
st_check "shape: the sealed file holds neither the dummy plaintext marker nor a file name (grep -a -c, the count only)" st_opaque "${ST_A1}"
st_plain_tar_seen() {
  tar -cf "${ST_TMP}/plain.tar" -C "${ST_SRC}" front-proxy-client.key || return 1
  [ "$(st_marker_count "${ST_TMP}/plain.tar")" -ge 1 ]
}
st_check "shape: the same count finds the marker in a plain tar of one dummy file (control of the count)" st_plain_tar_seen

# ------------------------------------------------------------------------------
st_say "an altered file does not verify"
# ------------------------------------------------------------------------------
ST_SIZE="$(st_size "${ST_A1}")"
ST_TAG="$(pki_sealed_tag "${ST_A1}")" || ST_TAG=""
[[ "${ST_TAG}" =~ ^[0-9a-f]{64}$ ]] || st_die "the sealed file carries no tag to alter"
[ "${ST_SIZE}" -gt $(( PKI_SEAL_OFFSET + 1000 )) ] || st_die "the sealed file is ${ST_SIZE} bytes, too short for the cases below"

st_tamper_case "altered: one byte changed in the middle of the ciphertext: does not verify" \
  "${ST_SEALS}/t-mid" st_flip_byte "${ST_A1}" "${ST_SEALS}/t-mid" $(( PKI_SEAL_OFFSET + 700 ))
st_tamper_case "altered: the first byte of the ciphertext changed: does not verify" \
  "${ST_SEALS}/t-first" st_flip_byte "${ST_A1}" "${ST_SEALS}/t-first" "${PKI_SEAL_OFFSET}"
st_tamper_case "altered: the last byte of the ciphertext changed: does not verify" \
  "${ST_SEALS}/t-last" st_flip_byte "${ST_A1}" "${ST_SEALS}/t-last" "${ST_SIZE}"
if [ "${ST_TAG:0:1}" = 0 ]; then ST_TAG_ALTERED="1${ST_TAG:1}"; else ST_TAG_ALTERED="0${ST_TAG:1}"; fi
st_tamper_case "altered: one hex digit changed in the tag line: does not verify" \
  "${ST_SEALS}/t-tag" st_reheader "${ST_A1}" "${ST_SEALS}/t-tag" "${PKI_SEAL_VERSION}" "${ST_TAG_ALTERED}"
st_check "altered: the file with the changed tag digit is still well formed (pki_sealed_tag reads its tag), so it is the tag comparison that refuses it" \
  pki_sealed_tag "${ST_SEALS}/t-tag"
# Same length as the real version line, so the ciphertext stays where
# PKI_SEAL_OFFSET expects it and only the version differs.
ST_VERSION_ALTERED="${PKI_SEAL_VERSION%?}X"
st_tamper_case "altered: the version line changed (${ST_VERSION_ALTERED}), tag and ciphertext untouched: does not verify" \
  "${ST_SEALS}/t-version" st_reheader "${ST_A1}" "${ST_SEALS}/t-version" "${ST_VERSION_ALTERED}" "${ST_TAG}"
st_check_refused "altered: pki_sealed_tag refuses the file with the changed version line (not a ${PKI_SEAL_VERSION} file)" \
  pki_sealed_tag "${ST_SEALS}/t-version"
st_tamper_case "altered: the last 100 bytes dropped: does not verify" \
  "${ST_SEALS}/t-short" st_keep "${ST_A1}" "${ST_SEALS}/t-short" $(( ST_SIZE - 100 ))
st_tamper_case "altered: only the two header lines left (no ciphertext): does not verify" \
  "${ST_SEALS}/t-header" st_keep "${ST_A1}" "${ST_SEALS}/t-header" $(( PKI_SEAL_OFFSET - 1 ))
st_tamper_case "altered: an empty file: does not verify" \
  "${ST_SEALS}/t-empty" st_empty "${ST_SEALS}/t-empty"
st_check_refused "altered: pki_sealed_tag refuses the empty file" pki_sealed_tag "${ST_SEALS}/t-empty"
st_tamper_case "altered: one byte appended: does not verify" \
  "${ST_SEALS}/t-long" st_extend "${ST_A1}" "${ST_SEALS}/t-long"
st_check "altered: the unaltered file still verifies after all of the above (control of the refusals)" \
  pki_sealed_verifies "${ST_KEY_A}" "${ST_A1}"

# ------------------------------------------------------------------------------
st_say "keys"
# ------------------------------------------------------------------------------
st_check_refused "keys: a different key does not verify the file (pki_sealed_verifies returns non-zero)" \
  pki_sealed_verifies "${ST_KEY_B}" "${ST_A1}"
st_wrong_key_extract() {
  local rc=0
  pki_sealed_extract "${ST_KEY_B}" "${ST_A1}" "${ST_OUT_BASE}/out-wrong-key" || rc=$?
  [ "${rc}" -eq 1 ] && st_gone "${ST_OUT_BASE}/out-wrong-key"
}
st_check "keys: handed to pki_sealed_extract without the tag check, a different key unpacks nothing (status 1, the target directory absent or empty)" \
  st_wrong_key_extract
# A rotation, as prepare_pki_store and seal_pki_store walk it: the file is
# under the previous key A while the current key is B; it is unpacked with A
# and written again under B.
st_rotation_before() { ! pki_sealed_verifies "${ST_KEY_B}" "${ST_A1}" && pki_sealed_verifies "${ST_KEY_A}" "${ST_A1}"; }
st_check "keys, previous key: a file sealed under key A does not verify under the current key B and verifies under A as the previous key" \
  st_rotation_before
ST_B1="${ST_SEALS}/b1.sealed"
st_rotation_write() {
  pki_sealed_extract "${ST_KEY_A}" "${ST_A1}" "${ST_OUT_BASE}/out-rotation" || return 1
  pki_seal_write "${ST_KEY_B}" "${ST_OUT_BASE}/out-rotation" "${ST_B1}" || return 1
  pki_sealed_verifies "${ST_KEY_B}" "${ST_B1}" && ! pki_sealed_verifies "${ST_KEY_A}" "${ST_B1}"
}
st_check "keys, previous key: unpacked with A and sealed again under B, the new file verifies under B and no longer under A" \
  st_rotation_write
st_rotation_after() {
  pki_sealed_extract "${ST_KEY_B}" "${ST_B1}" "${ST_OUT_BASE}/out-rotated" || return 1
  st_same_keys "${ST_SRC}" "${ST_OUT_BASE}/out-rotated"
}
st_check "keys, previous key: the file under B unpacks to the same persistent files as the source (pki_digest)" \
  st_rotation_after

# ------------------------------------------------------------------------------
st_say "a fresh salt for every seal"
# ------------------------------------------------------------------------------
ST_A2="${ST_SEALS}/a2.sealed"
st_check "salt: a second pki_seal_write of the same directory under the same key succeeds" \
  pki_seal_write "${ST_KEY_A}" "${ST_SRC}" "${ST_A2}"
st_salt_differs() {
  local c1 c2 t1 t2
  [ -s "${ST_A2}" ] || return 1
  c1="$(tail -c "+${PKI_SEAL_OFFSET}" "${ST_A1}" | sha256sum | cut -c1-64)" || return 1
  c2="$(tail -c "+${PKI_SEAL_OFFSET}" "${ST_A2}" | sha256sum | cut -c1-64)" || return 1
  t1="$(pki_sealed_tag "${ST_A1}")" || return 1
  t2="$(pki_sealed_tag "${ST_A2}")" || return 1
  [ "${c1}" != "${c2}" ] && [ "${t1}" != "${t2}" ] && [ "$(st_size "${ST_A1}")" = "$(st_size "${ST_A2}")" ]
}
st_check "salt: the two seals differ in ciphertext and in tag (sha256 of each ciphertext compared), at the same size" st_salt_differs
st_salt_both() {
  pki_sealed_verifies "${ST_KEY_A}" "${ST_A1}" && pki_sealed_verifies "${ST_KEY_A}" "${ST_A2}" || return 1
  pki_sealed_extract "${ST_KEY_A}" "${ST_A2}" "${ST_OUT_BASE}/out-salt" || return 1
  st_same_keys "${ST_SRC}" "${ST_OUT_BASE}/out-salt"
}
st_check "salt: both seals verify, and the second unpacks to the same persistent files as the source" st_salt_both

# ------------------------------------------------------------------------------
st_say "an archive holding an entry that does not belong"
# ------------------------------------------------------------------------------
# A stranger: sealed by "an image" whose list has one more name.
st_new_dir sealed-stranger; printf '%s stranger\n' "${ST_MARK}" > "${ST_D}/stranger.key"
st_rc st_seal_with_list "${PKI_PERSISTENT} stranger.key" "${ST_KEY_A}" "${ST_D}" "${ST_SEALS}/u-stranger"
st_unexpected_case "unexpected entry: an archive that verifies but holds a name outside PKI_PERSISTENT (stranger.key): pki_sealed_extract returns 2 and leaves the target directory absent or empty" \
  "${ST_SEALS}/u-stranger" "${ST_OUT_BASE}/out-stranger"
# A symlink under a persistent name: pki_seal_write takes it (its test follows
# the link) and tar stores the link itself.
st_new_dir sealed-symlink; rm -f -- "${ST_D}/tokens.csv"; ln -s ca.crt "${ST_D}/tokens.csv" || true
st_rc pki_seal_write "${ST_KEY_A}" "${ST_D}" "${ST_SEALS}/u-symlink"
st_unexpected_case "unexpected entry: an archive that verifies but holds a symlink under a PKI_PERSISTENT name (tokens.csv -> ca.crt): pki_sealed_extract returns 2 and leaves the target directory absent or empty" \
  "${ST_SEALS}/u-symlink" "${ST_OUT_BASE}/out-symlink"
# The same name twice.
st_rc st_seal_with_list "ca.crt ca.key ca.crt" "${ST_KEY_A}" "${ST_SRC}" "${ST_SEALS}/u-twice"
st_unexpected_case "unexpected entry: an archive that verifies but holds one PKI_PERSISTENT name twice (ca.crt): pki_sealed_extract returns 2 and leaves the target directory absent or empty" \
  "${ST_SEALS}/u-twice" "${ST_OUT_BASE}/out-twice"

# ------------------------------------------------------------------------------
st_say "pki_dir_only_persistent"
# ------------------------------------------------------------------------------
st_new_dir only-clean
st_check "directory: pki_dir_only_persistent accepts a directory of regular files with PKI_PERSISTENT names (control)" \
  pki_dir_only_persistent "${ST_D}"
st_new_dir only-symlink; rm -f -- "${ST_D}/tokens.csv"; ln -s ca.crt "${ST_D}/tokens.csv" || true
st_check_refused "directory: pki_dir_only_persistent rejects a symlink, also under a PKI_PERSISTENT name (tokens.csv -> ca.crt)" \
  pki_dir_only_persistent "${ST_D}"
st_new_dir only-dangling; rm -f -- "${ST_D}/tokens.csv"; ln -s no-such-file "${ST_D}/tokens.csv" || true
st_check_refused "directory: pki_dir_only_persistent rejects a symlink that points nowhere" \
  pki_dir_only_persistent "${ST_D}"
st_new_dir only-subdir; mkdir "${ST_D}/sub"
st_check_refused "directory: pki_dir_only_persistent rejects a subdirectory" \
  pki_dir_only_persistent "${ST_D}"
st_new_dir only-dirname; rm -f -- "${ST_D}/tokens.csv"; mkdir "${ST_D}/tokens.csv"
st_check_refused "directory: pki_dir_only_persistent rejects a directory under a PKI_PERSISTENT name (tokens.csv)" \
  pki_dir_only_persistent "${ST_D}"
st_new_dir only-stranger; : > "${ST_D}/stranger.key"
st_check_refused "directory: pki_dir_only_persistent rejects a name outside PKI_PERSISTENT (stranger.key)" \
  pki_dir_only_persistent "${ST_D}"
st_new_dir only-dotfile; : > "${ST_D}/.hidden"
st_check_refused "directory: pki_dir_only_persistent rejects a dot file (.hidden)" \
  pki_dir_only_persistent "${ST_D}"
st_new_dir only-perboot; : > "${ST_D}/ca.srl"
st_check_refused "directory: pki_dir_only_persistent rejects a PKI_PER_BOOT name (ca.srl): only what pki.sealed may hold" \
  pki_dir_only_persistent "${ST_D}"
st_new_dir only-hardlink; rm -f -- "${ST_D}/sa.pub"
if ln "${ST_D}/sa.key" "${ST_D}/sa.pub" 2>/dev/null; then
  st_check_refused "directory: pki_dir_only_persistent rejects a file with a second hard link (sa.pub linked to sa.key)" \
    pki_dir_only_persistent "${ST_D}"
else
  st_bad "directory: pki_dir_only_persistent rejects a file with a second hard link (sa.pub linked to sa.key)" "the hard link could not be made"
fi

# ------------------------------------------------------------------------------
st_say "the two lists (PKI_PERSISTENT, PKI_PER_BOOT) and pki_classify_or_fail"
# ------------------------------------------------------------------------------
st_lists_unique() {
  local dup
  # shellcheck disable=SC2086
  dup="$(printf '%s\n' ${PKI_PERSISTENT} ${PKI_PER_BOOT} | sort | uniq -d)" || return 1
  [ -z "${dup}" ]
}
st_check "lists: every name of PKI_PERSISTENT and PKI_PER_BOOT is unique across both lists" st_lists_unique
st_lists_named() {
  local n
  for n in ${PKI_PERSISTENT}; do
    pki_name_in "${PKI_PERSISTENT}" "${n}" && ! pki_name_in "${PKI_PER_BOOT}" "${n}" || return 1
  done
  for n in ${PKI_PER_BOOT}; do
    pki_name_in "${PKI_PER_BOOT}" "${n}" && ! pki_name_in "${PKI_PERSISTENT}" "${n}" || return 1
  done
}
st_check "lists: pki_name_in finds every name in its own list and in that one only (so each name is of [A-Za-z0-9._-])" st_lists_named
st_lists_refuse() {
  local n
  for n in "" "ca.crt ca.key" "../ca.crt" "ca.crt/" "sub/ca.crt" "ca" "encryption.key"; do
    ! pki_name_in "${PKI_PERSISTENT}" "${n}" && ! pki_name_in "${PKI_PER_BOOT}" "${n}" || return 1
  done
}
st_check "lists: pki_name_in finds none of: the empty name, two names in one, a name with a slash or '..', a part of a name, encryption.key" st_lists_refuse

ST_CLASS="${ST_TMP}/dirs/classify"
mkdir -p "${ST_CLASS}"
for st_f in ${PKI_PERSISTENT} ${PKI_PER_BOOT} x.tmp; do : > "${ST_CLASS}/${st_f}"; done
st_check "classify: pki_classify_or_fail passes a directory holding every PKI_PERSISTENT and PKI_PER_BOOT name and an x.tmp" \
  pki_classify_or_fail "${ST_CLASS}"
: > "${ST_CLASS}/stranger.key"
st_run pki_classify_or_fail "${ST_CLASS}"
st_check_fatal "classify: pki_classify_or_fail stops on a name in neither list ('plane keys: stranger.key in <dir> is neither in PKI_PERSISTENT nor PKI_PER_BOOT')" \
  "stranger.key in ${ST_CLASS}" "neither in PKI_PERSISTENT nor PKI_PER_BOOT"
rm -f -- "${ST_CLASS}/stranger.key"; : > "${ST_CLASS}/.hidden"
st_run pki_classify_or_fail "${ST_CLASS}"
st_check_fatal "classify: pki_classify_or_fail stops on a dot file in neither list (.hidden)" \
  ".hidden in ${ST_CLASS}" "neither in PKI_PERSISTENT nor PKI_PER_BOOT"
rm -f -- "${ST_CLASS}/.hidden"; : > "${ST_CLASS}/odd name"
st_run pki_classify_or_fail "${ST_CLASS}"
st_check_fatal "classify: pki_classify_or_fail stops on a name with a blank and logs it with '?' in its place (odd?name)" \
  "odd?name in ${ST_CLASS}" "neither in PKI_PERSISTENT nor PKI_PER_BOOT"
rm -f -- "${ST_CLASS}/odd name"
st_check "classify: with those three removed again pki_classify_or_fail passes (control of the refusals)" \
  pki_classify_or_fail "${ST_CLASS}"

# ------------------------------------------------------------------------------
st_say "pki_keys_differ and pki_refuse_missing_sealed"
# ------------------------------------------------------------------------------
st_run pki_keys_differ CONTROL_PLANE_PKI_KEY "${ST_KEY_A}" CONTROL_PLANE_ENCRYPTION_KEY "${ST_KEY_A}"
st_check_fatal "keys differ: pki_keys_differ stops when two settings hold the same value, naming both ('plane keys: CONTROL_PLANE_PKI_KEY and CONTROL_PLANE_ENCRYPTION_KEY hold the same value')" \
  "CONTROL_PLANE_PKI_KEY and CONTROL_PLANE_ENCRYPTION_KEY hold the same value"
case "${ST_OUT}" in
  *"${ST_KEY_A}"*) st_bad "keys differ: the refusal prints neither value" "the message holds the value it was given" ;;
  *) st_ok "keys differ: the refusal prints neither value" ;;
esac
st_check "keys differ: pki_keys_differ passes two different values" \
  pki_keys_differ CONTROL_PLANE_PKI_KEY "${ST_KEY_A}" CONTROL_PLANE_ENCRYPTION_KEY "${ST_KEY_B}"
st_keys_one_unset() {
  pki_keys_differ CONTROL_PLANE_PKI_KEY "${ST_KEY_A}" CONTROL_PLANE_ENCRYPTION_KEY "" \
    && pki_keys_differ CONTROL_PLANE_PKI_KEY "" CONTROL_PLANE_ENCRYPTION_KEY "${ST_KEY_A}" \
    && pki_keys_differ CONTROL_PLANE_PKI_KEY "" CONTROL_PLANE_ENCRYPTION_KEY ""
}
st_check "keys differ: pki_keys_differ passes when one of the two, or both, are unset (an unset one equals nothing)" st_keys_one_unset

# st_missing_sealed WRAPKEY UNWRAP RECORD: pki_refuse_missing_sealed on this
# run's state root, which holds no pki.sealed, as a boot with that wrap key
# (read through the dynamic scope, as from main), that CONTROL_PLANE_PKI_UNWRAP
# and that PKI_KEY record would call it. Through st_run or st_rc, so the
# settings stay in the subshell; the record is a file and is removed below.
st_missing_sealed() {
  local PKI_WRAP_KEY="$1"
  CONTROL_PLANE_PKI_UNWRAP="$2"
  rm -f -- "${PKI_KEY_STAMP}"
  [ -z "$3" ] || printf '%s' "$3" > "${PKI_KEY_STAMP}"
  pki_refuse_missing_sealed
}
st_run st_missing_sealed "${ST_KEY_A}" false 0123456789abcdef
st_check_fatal "missing pki.sealed: with a wrap key, a PKI_KEY record of a fingerprint and no pki.sealed, pki_refuse_missing_sealed stops ('plane keys: <record> records wrapped keys but <pki.sealed> is missing')" \
  "records wrapped keys but" "is missing" "The record names key 0123456789abcdef"
st_check "missing pki.sealed: pki_refuse_missing_sealed passes without a PKI_KEY record (a new plane, a first migration)" \
  st_missing_sealed "${ST_KEY_A}" false ""
st_check "missing pki.sealed: pki_refuse_missing_sealed passes without a wrap key (a boot on plain files)" \
  st_missing_sealed "" false 0123456789abcdef
st_check "missing pki.sealed: pki_refuse_missing_sealed passes with CONTROL_PLANE_PKI_UNWRAP=true (the way back)" \
  st_missing_sealed "${ST_KEY_A}" true 0123456789abcdef
rm -f -- "${PKI_KEY_STAMP}"

# ------------------------------------------------------------------------------
st_say "a traced shell"
# ------------------------------------------------------------------------------
# The value is a fixed placeholder, not a key: what is tested is that the
# supervisor returns before the first line that would expand the variable, so
# the trace (captured, never printed) must not hold it.
ST_PLACEHOLDER="selftest-placeholder-not-a-key"
st_traced_source() {
  export CONTROL_PLANE_PKI_KEY="${ST_PLACEHOLDER}"
  set -x
  # shellcheck source=cluster/images/control-plane/control-plane.sh
  source "${ST_SUPERVISOR}"
}
st_run st_traced_source
if [ "${ST_RC}" -eq 1 ]; then
  st_check_fatal "traced: sourcing the supervisor under set -x with CONTROL_PLANE_PKI_KEY set returns 1 ('plane keys: refusing to run traced')" \
    "refusing to run traced (set -x) with CONTROL_PLANE_PKI_KEY set"
else
  st_bad "traced: sourcing the supervisor under set -x with CONTROL_PLANE_PKI_KEY set returns 1 ('plane keys: refusing to run traced')" "status ${ST_RC}, wanted 1"
fi
case "${ST_OUT}" in
  *"${ST_PLACEHOLDER}"*) st_bad "traced: the trace up to the refusal does not hold the value of CONTROL_PLANE_PKI_KEY" "a traced line expanded the variable before the refusal" ;;
  *) st_ok "traced: the trace up to the refusal does not hold the value of CONTROL_PLANE_PKI_KEY" ;;
esac

st_finish

#!/usr/bin/env bash
# Behaviour lock for scripts/dev-gate-secret.sh.
#
# This is the shared resolver promoted from ffreis-markforge-infra's
# infra/scripts/dev-gate-secret.sh (which hardcoded "MARKFORGE" and two
# hostnames). The two hardcoded strings became DEV_GATE_SECRET_SUFFIX and
# DEV_GATE_HOSTS, set by the calling Makefile before invoking the script --
# this test locks that every consumer-visible behaviour survived the
# generalization unchanged, AND that the new required configuration fails
# loudly rather than silently defaulting (a silent default would reintroduce
# exactly the "looks configured but isn't" failure mode the script exists to
# prevent).
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$repo_root/scripts/dev-gate-secret.sh"
[ -x "$script" ] || { echo "FAIL: $script not found or not executable" >&2; exit 1; }

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

fails=0
check() {
  if ! "$@"; then
    fails=$((fails + 1))
  fi
}

log1="$(mktemp)"
log2="$(mktemp)"
log3="$(mktemp)"
log4="$(mktemp)"
log5="$(mktemp)"
log6="$(mktemp)"
log7="$(mktemp)"

# An empty file, so "no token anywhere" is asserted against a readable file
# rather than a missing one -- both reach the same failure, and the readable
# case is the one a real operator hits (file present, export line absent).
empty_env="$(mktemp)"

# A fixture store, standing in for ~/.config/ffreis/secret.env. The extra
# export is here on purpose: it proves the subshell sourcing captures only
# DEV_ACCESS_TOKEN_<SUFFIX> and does not drag the file's other secrets into
# the resolved environment.
fixture_env="$(mktemp)"
cat >"$fixture_env" <<'FIXTURE'
export SOME_OTHER_FLEET_SECRET=must-not-be-exported
export DEV_ACCESS_TOKEN_TESTPRODUCT=from-the-secret-env-file
FIXTURE

trap 'rm -f "$log1" "$log2" "$log3" "$log4" "$log5" "$log6" "$log7" "$empty_env" "$fixture_env"' EXIT

test_missing_suffix() {
  if env -u DEV_GATE_SECRET_SUFFIX DEV_GATE_HOSTS=x bash "$script" --check >"$log1" 2>&1; then
    fail "exited 0 with DEV_GATE_SECRET_SUFFIX unset -- a silent default would reintroduce the exact failure mode this script prevents"
  fi
  grep -q "DEV_GATE_SECRET_SUFFIX is not set" "$log1" \
    || fail "missing-suffix failure did not name DEV_GATE_SECRET_SUFFIX"
  echo "  ok    missing DEV_GATE_SECRET_SUFFIX fails loudly, before resolving anything"
}

test_missing_hosts() {
  if env -u DEV_GATE_HOSTS DEV_GATE_SECRET_SUFFIX=TESTPRODUCT bash "$script" --check >"$log2" 2>&1; then
    fail "exited 0 with DEV_GATE_HOSTS unset -- a silent default would reintroduce the exact failure mode this script prevents"
  fi
  grep -q "DEV_GATE_HOSTS is not set" "$log2" \
    || fail "missing-hosts failure did not name DEV_GATE_HOSTS"
  echo "  ok    missing DEV_GATE_HOSTS fails loudly, before resolving anything"
}

test_unset_secret_blocks() {
  if env -u TF_VAR_dev_access_secret -u CONFIRM_NO_DEV_GATE \
       DEV_GATE_SECRET_SUFFIX=TESTPRODUCT \
       DEV_GATE_HOSTS='BOTH\n  host-a.example.com  and  host-b.example.com' \
       SECRET_ENV_FILE="$empty_env" bash "$script" --check >"$log3" 2>&1; then
    fail "exited 0 with TF_VAR_dev_access_secret unset -- the guard is not blocking an ungated apply"
  fi
  grep -q "TF_VAR_dev_access_secret is not set" "$log3" \
    || fail "guard failed but without its expected warning message"
  # Multi-host DEV_GATE_HOSTS must render both names, each on its own line --
  # a warning naming only one host would let the other drift ungated unnoticed.
  grep -q "^Proceeding will DISABLE the dev-access cookie gate on BOTH$" "$log3" \
    || fail "multi-host warning did not render the BOTH line on its own"
  grep -q "host-a.example.com" "$log3" || fail "guard warning does not name host-a.example.com"
  grep -q "host-b.example.com" "$log3" || fail "guard warning does not name host-b.example.com"
  echo "  ok    unset secret blocks, warning names every host in a multi-host DEV_GATE_HOSTS"
}

test_single_host_message_reads_naturally() {
  if env -u TF_VAR_dev_access_secret -u CONFIRM_NO_DEV_GATE \
       DEV_GATE_SECRET_SUFFIX=TESTPRODUCT DEV_GATE_HOSTS='vanessa.ffreis.com' \
       SECRET_ENV_FILE="$empty_env" bash "$script" --check >"$log4" 2>&1; then
    fail "exited 0 with TF_VAR_dev_access_secret unset (single-host case)"
  fi
  grep -q "^Proceeding will DISABLE the dev-access cookie gate on vanessa.ffreis.com$" "$log4" \
    || fail "single-host warning did not read naturally (must not say BOTH for one host)"
  grep -qi "BOTH" "$log4" \
    && fail "single-host DEV_GATE_HOSTS must not be hardcoded/rendered as BOTH"
  echo "  ok    single-host DEV_GATE_HOSTS reads naturally, no hardcoded BOTH"
}

test_override_passes() {
  if ! env -u TF_VAR_dev_access_secret CONFIRM_NO_DEV_GATE=1 \
       DEV_GATE_SECRET_SUFFIX=TESTPRODUCT DEV_GATE_HOSTS=x \
       SECRET_ENV_FILE="$empty_env" bash "$script" --check >"$log5" 2>&1; then
    fail "exited nonzero with CONFIRM_NO_DEV_GATE=1 -- the intentional override is broken"
  fi
  echo "  ok    CONFIRM_NO_DEV_GATE=1 proceeds with the secret unset"
}

test_secret_set_passes() {
  if ! env -u CONFIRM_NO_DEV_GATE TF_VAR_dev_access_secret=test-secret \
       DEV_GATE_SECRET_SUFFIX=TESTPRODUCT DEV_GATE_HOSTS=x \
       SECRET_ENV_FILE="$empty_env" bash "$script" --check >"$log5" 2>&1; then
    fail "exited nonzero with TF_VAR_dev_access_secret set -- the guard blocks even a real secret"
  fi
  echo "  ok    an already-exported secret passes --check"
}

test_resolves_from_secret_env_file() {
  # Secret absent from the environment but present in SECRET_ENV_FILE -> must
  # pass, and must do so WITHOUT the operator knowing the value. This is the
  # whole point of the resolver; without this case the guard could silently
  # regress to "export it by hand" and every other case here would stay green.
  if ! env -u TF_VAR_dev_access_secret -u CONFIRM_NO_DEV_GATE \
       DEV_GATE_SECRET_SUFFIX=TESTPRODUCT DEV_GATE_HOSTS=x \
       SECRET_ENV_FILE="$fixture_env" bash "$script" --check >"$log6" 2>&1; then
    fail "guard failed with DEV_ACCESS_TOKEN_TESTPRODUCT present in SECRET_ENV_FILE -- the resolver is not reading the file"
  fi
  # A resolved secret must never be printed.
  grep -qF "from-the-secret-env-file" "$log6" \
    && fail "the resolved secret was printed to stdout/stderr -- it must never be echoed"
  echo "  ok    resolves DEV_ACCESS_TOKEN_<SUFFIX> from SECRET_ENV_FILE without printing it"
}

test_env_wins_and_subshell_contains() {
  # The environment must win over the file -- CI exports the real secret from
  # the repo secret, and a stale local store must never silently override it.
  if ! env -u CONFIRM_NO_DEV_GATE TF_VAR_dev_access_secret=from-the-environment \
       DEV_GATE_SECRET_SUFFIX=TESTPRODUCT DEV_GATE_HOSTS=x \
       SECRET_ENV_FILE="$fixture_env" \
       bash "$script" env >"$log7" 2>&1; then
    fail "the resolver refused to run with both sources available"
  fi
  grep -qx "TF_VAR_dev_access_secret=from-the-environment" "$log7" \
    || fail "SECRET_ENV_FILE overrode an already-exported TF_VAR_dev_access_secret -- the environment must win"
  # Proves subshell containment: the fixture's other secret must not reach the
  # exec'd child's environment.
  grep -q "SOME_OTHER_FLEET_SECRET" "$log7" \
    && fail "sourcing SECRET_ENV_FILE leaked unrelated secrets into the child environment"
  echo "  ok    an already-exported secret wins over SECRET_ENV_FILE, and sourcing leaks nothing else"
}

echo "dev-gate-secret.sh:"
check test_missing_suffix
check test_missing_hosts
check test_unset_secret_blocks
check test_single_host_message_reads_naturally
check test_override_passes
check test_secret_set_passes
check test_resolves_from_secret_env_file
check test_env_wins_and_subshell_contains

if [ "$fails" -ne 0 ]; then
  echo "FAIL: $fails case(s)" >&2
  exit 1
fi
echo "all cases pass"

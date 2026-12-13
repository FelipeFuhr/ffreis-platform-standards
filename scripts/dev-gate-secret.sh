#!/usr/bin/env bash
# Resolves a Terraform dev-access gate secret and runs a command with it
# injected, so nobody has to know the value to run a plan or an apply.
#
# WHY THIS EXISTS. `TF_VAR_dev_access_secret` is mandatory for sites that gate
# a dev domain behind a cookie, and it fails closed: an apply without it has
# silently DISABLED a site's dev-access gate before (forma.ffreis.com,
# 2026-09-03, unnoticed for a day) because the var simply defaults to "" and
# terraform compiles a CloudFront Function with the whole gate omitted. But
# "mandatory" used to mean "the operator exports it by hand", which made every
# plan start by looking the value up. A secret an operator has to recite is one
# they will eventually paste into a terminal, a scrollback, or a shell history
# file. Resolving it here removes the need to know it at all without weakening
# the guard: if resolution fails, this script fails exactly as a hand-rolled
# Makefile guard would.
#
# CONFIGURATION. The calling Makefile sets these as environment variables
# BEFORE invoking this script -- NOT as CLI flags, because this script's
# positional arguments are reserved entirely for `--check` or the command to
# `exec` (see USAGE below), so flag parsing that could collide with a wrapped
# command's own flags is deliberately absent.
#
#   DEV_GATE_SECRET_SUFFIX  (required) Identifies the product. The full
#                           variable name resolved from $SECRET_ENV_FILE is
#                           DEV_ACCESS_TOKEN_<DEV_GATE_SECRET_SUFFIX>, e.g.
#                           DEV_GATE_SECRET_SUFFIX=VANESSASOGARI resolves
#                           DEV_ACCESS_TOKEN_VANESSASOGARI.
#   DEV_GATE_HOSTS          (required) Human-readable description of the
#                           gated host(s), used only in the warning message
#                           printed when the secret cannot be resolved. Printed
#                           with `printf %b`, so a literal "\n" in the value
#                           becomes a real line break -- use that to name
#                           several hosts, e.g.
#                           "BOTH\n  host-a.example.com  and  host-b.example.com".
#                           A single host just reads naturally as-is, e.g.
#                           "vanessa.ffreis.com".
#   SECRET_ENV_FILE         (optional) The operator's local secret store.
#                           Default ~/.config/ffreis/secret.env, mode 600.
#   TF_VAR_dev_access_secret (optional) Already exported -- CI sets this from
#                           the repo secret, and that must keep winning.
#   CONFIRM_NO_DEV_GATE     (optional) Proceed with the secret unset,
#                           deliberately compiling with no gate at all. Same
#                           escape hatch, same spelling, across every site.
#
# DEV_GATE_SECRET_SUFFIX and DEV_GATE_HOSTS are both REQUIRED, and this script
# fails immediately -- before resolving anything else -- if either is unset. A
# silent default for either would reintroduce exactly the "looks configured
# but isn't" failure mode this script exists to prevent.
#
# WHERE IT LOOKS, in order:
#   1. `TF_VAR_dev_access_secret` already in the environment.
#   2. `DEV_ACCESS_TOKEN_<DEV_GATE_SECRET_SUFFIX>` in $SECRET_ENV_FILE.
#
# HOW IT AVOIDS LEAKING. The value is never echoed, never written to a file,
# and never passed as an argv element (which would expose it in `ps` output to
# every user on the box). It is sourced inside a `$( )` subshell so the other
# secrets in that file do not enter this script's environment, and it reaches
# the wrapped command only as an exported variable on `exec`. Deliberately NOT
# a `$(shell ...)` Make variable: `make -p` and `make --print-data-base` dump
# every variable, which would print it on demand.
#
# USAGE
#   dev-gate-secret.sh --check         # resolve-or-fail, run nothing
#   dev-gate-secret.sh <cmd> [args...] # resolve-or-fail, then exec <cmd>
set -euo pipefail

if [[ -z "${DEV_GATE_SECRET_SUFFIX:-}" ]]; then
  echo "dev-gate-secret.sh: DEV_GATE_SECRET_SUFFIX is not set." >&2
  echo "The calling Makefile must set it before invoking this script, e.g.:" >&2
  echo "  DEV_GATE_SECRET_SUFFIX=VANESSASOGARI" >&2
  echo "See this script's own header comment for the full contract." >&2
  exit 1
fi

if [[ -z "${DEV_GATE_HOSTS:-}" ]]; then
  echo "dev-gate-secret.sh: DEV_GATE_HOSTS is not set." >&2
  echo "The calling Makefile must set it before invoking this script, e.g.:" >&2
  echo "  DEV_GATE_HOSTS=\"vanessa.ffreis.com\"" >&2
  echo "See this script's own header comment for the full contract." >&2
  exit 1
fi

SECRET_ENV_FILE="${SECRET_ENV_FILE:-$HOME/.config/ffreis/secret.env}"
secret_var_name="DEV_ACCESS_TOKEN_${DEV_GATE_SECRET_SUFFIX}"

# 2. Fall back to the operator's local store. The `$( )` command substitution
# runs in a subshell, so sourcing leaks nothing into this shell except the one
# variable captured here.
if [[ -z "${TF_VAR_dev_access_secret:-}" ]] && [[ -r "$SECRET_ENV_FILE" ]]; then
  # Path is runtime-configurable by design (SECRET_ENV_FILE), so it cannot be
  # followed statically.
  # shellcheck disable=SC1090
  TF_VAR_dev_access_secret="$(
    . "$SECRET_ENV_FILE" >/dev/null 2>&1 || true
    printf '%s' "${!secret_var_name:-}"
  )"
fi

if [[ -z "${TF_VAR_dev_access_secret:-}" ]] && [[ -z "${CONFIRM_NO_DEV_GATE:-}" ]]; then
  echo ""
  echo "!!! TF_VAR_dev_access_secret is not set !!!"
  printf 'Proceeding will DISABLE the dev-access cookie gate on %b\n' "$DEV_GATE_HOSTS"
  echo "-- each site (and /dev-access itself) becomes fully public, no cookie required."
  echo ""
  echo "Tried, in order:"
  echo "  1. \$TF_VAR_dev_access_secret in the environment            -- unset"
  echo "  2. $secret_var_name in $SECRET_ENV_FILE"
  if [[ -r "$SECRET_ENV_FILE" ]]; then
    echo "     -- file is readable but has no such export line"
  else
    echo "     -- file is not readable"
  fi
  echo ""
  echo "Add the export line to that file (the value is the DEV_ACCESS_TOKEN"
  echo "secret on the product repos), point SECRET_ENV_FILE elsewhere, export"
  echo "TF_VAR_dev_access_secret yourself, or pass CONFIRM_NO_DEV_GATE=1 to"
  echo "proceed anyway (intentionally disabling the gate)."
  echo ""
  exit 1
fi

# Export only when resolved: under CONFIRM_NO_DEV_GATE the variable must stay
# genuinely unset, so terraform's own default ("") applies and any
# terraform-side precondition sees the same ungated state it would have.
if [[ -n "${TF_VAR_dev_access_secret:-}" ]]; then
  export TF_VAR_dev_access_secret
fi

if [[ "${1:---check}" == "--check" ]]; then
  exit 0
fi

exec "$@"

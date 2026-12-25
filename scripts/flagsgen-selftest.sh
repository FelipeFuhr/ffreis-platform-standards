#!/usr/bin/env bash
# Behaviour lock for flags/flagsgen.py.
#
# Three properties have to survive, and each one has already broken in this
# fleet in some form:
#
#   1. THE PROVENANCE CONTRACT. Both projections stamp `registry-sha256:` with
#      sha256 of the registry's RAW BYTES, and a consumer's drift gate
#      (ffreis-watermarker-detector-web/tools/check_flags.py,
#      ffreis-markforge-maker/markforge-web/tests/flag_projections_are_current.rs)
#      recomputes exactly that and compares. A generator with a provenance
#      contract and no test of it is how the stamps ended up being restamped by
#      hand in the first place. Asserted here against `sha256sum`, independently
#      of the generator's own hashing.
#
#   2. DETERMINISM. Same registry in, byte-identical artifacts out — on any
#      machine, forever. A timestamp, a hostname or an absolute checkout path
#      would make every regeneration a diff and reduce the stamp to decoration.
#
#   3. THE LANDMARKS THE CONSUMER GATES GREP FOR. `check_flags.py` does not
#      regenerate to compare (deliberately — a second generator in a check would
#      certify whatever it agreed with). It asserts textual properties of the
#      output instead: a `const REGISTRY = {...};` literal that parses as JSON, a
#      synchronous boot before any DOMContentLoaded listener, exactly one such
#      listener. Those regexes are reproduced below so a change HERE fails HERE
#      rather than silently in five consumer repos.
#
# Every negative case asserts the specific message too, so a fixture cannot pass
# for the wrong reason — a JSON typo failing instead of the rule under test.
#
# Fixtures are written to a temp dir rather than checked in, so an
# intentionally-invalid registry never sits in flags/ where `make validate-json`
# or a consumer would pick it up as real.

set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
flagsgen="$repo_root/flags/flagsgen.py"
resolver="$repo_root/flags/flags-resolver.js"
schema="$repo_root/flags/flag-registry.schema.json"
validator="$repo_root/scripts/validate-flag-registry.py"

for required in "$flagsgen" "$resolver" "$schema" "$validator"; do
  if [[ ! -f "$required" ]]; then
    echo "FAIL: $required not found" >&2
    exit 1
  fi
done

tmpdir=$(mktemp -d)
trap 'rm -rf "$tmpdir"' EXIT

pass=0
fail=0

ok() {
  printf '  ok    %s\n' "$1"
  pass=$((pass + 1))
}

bad() {
  printf '  FAIL  %s\n' "$1"
  shift
  for line in "$@"; do printf '        %s\n' "$line"; done
  fail=$((fail + 1))
}

# new_repo <name> — a scratch consumer repo holding a registry read from stdin.
# flagsgen is always run with this as cwd, exactly as both consumer Makefiles do.
new_repo() {
  local work="$tmpdir/$1"
  mkdir -p "$work/flags" "$work/src/assets/js"
  cat > "$work/flags/flags.json"
  cp "$schema" "$work/flags/flag-registry.schema.json"
  printf '%s' "$work"
}

# gen <repo> <subcommand...> — run flagsgen in <repo>, echo output, return its rc.
gen() {
  local work="$1"
  shift
  ( cd "$work" && python3 "$flagsgen" "$@" 2>&1 )
}

VALID_REGISTRY=$(cat <<'JSON'
{
  "version": 1,
  "project": "selftest-fixture",
  "flags": [
    {
      "name": "detector_backend",
      "kind": "adapter",
      "category": "api",
      "binding": "runtime",
      "effect": "route",
      "options": ["mock", "engine"],
      "default": "mock",
      "seam": "server.py",
      "env": "DETECTOR_BACKEND",
      "scope": "env",
      "cost_guard": true,
      "description": "Which backend answers a detection request."
    },
    {
      "name": "api_base",
      "kind": "value",
      "category": "infra",
      "binding": "runtime",
      "value_type": "url",
      "effect": "toggle",
      "default": "",
      "seam": "server.py",
      "env": "PREFIXED_API_BASE",
      "scope": "env",
      "description": "Base URL, declaring a prefixed variable name."
    },
    {
      "name": "videoseal_detector",
      "kind": "gate",
      "category": "feature",
      "binding": "runtime",
      "effect": "toggle",
      "default": false,
      "seam": "src/assets/js/flags.js (data-flag-gate)",
      "scope": "session",
      "description": "A gate with no declared env, so the name is uppercased."
    }
  ]
}
JSON
)

emit_both() {
  local work="$1"
  gen "$work" emit-env --registry flags/flags.json --out flags/flags.env > /dev/null
  gen "$work" emit-js --registry flags/flags.json --out src/assets/js/flags.js > /dev/null
}

# ── 1. the provenance contract ───────────────────────────────────────────────
echo "-- the provenance stamp is sha256 of the registry's RAW BYTES --"
work=$(printf '%s\n' "$VALID_REGISTRY" | new_repo provenance)
emit_both "$work"
want=$(sha256sum "$work/flags/flags.json" | cut -d' ' -f1)
for artifact in flags/flags.env src/assets/js/flags.js; do
  got=$(grep -oE 'registry-sha256: [0-9a-f]{64}' "$work/$artifact" | cut -d' ' -f2)
  if [[ "$got" == "$want" ]]; then
    ok "$artifact stamps sha256(flags.json) exactly"
  else
    bad "$artifact provenance stamp" "wanted: $want" "got:    $got"
  fi
done

echo "-- a whitespace-only registry edit restamps: the hash covers bytes, not canonical JSON --"
before=$(grep -oE 'registry-sha256: [0-9a-f]{64}' "$work/flags/flags.env")
printf '\n' >> "$work/flags/flags.json"
emit_both "$work"
after=$(grep -oE 'registry-sha256: [0-9a-f]{64}' "$work/flags/flags.env")
if [[ "$before" != "$after" ]]; then
  ok "reformatting the registry stales the projections"
else
  bad "whitespace edit did not change the stamp" "still $after"
fi

# ── 2. determinism ───────────────────────────────────────────────────────────
echo "-- the same registry produces byte-identical artifacts --"
first=$(printf '%s\n' "$VALID_REGISTRY" | new_repo determinism-a)
second=$(printf '%s\n' "$VALID_REGISTRY" | new_repo determinism-b)
emit_both "$first"
TZ="Pacific/Kiritimati" SOURCE_DATE_EPOCH=0 emit_both "$second"
for artifact in flags/flags.env src/assets/js/flags.js; do
  if cmp -s "$first/$artifact" "$second/$artifact"; then
    ok "$artifact is byte-identical across runs (and across timezones)"
  else
    bad "$artifact differs between two runs of the same registry" \
      "$(diff "$first/$artifact" "$second/$artifact" | head -5)"
  fi
done

echo "-- no timestamp or filesystem path leaks into an artifact --"
# Host-independence is already established above: `determinism-a` and
# `determinism-b` are two differently-named absolute directories whose output
# compared equal. What remains to assert is that nothing machine-specific
# reached the bytes at all. The hostname is deliberately NOT grepped for: on
# this machine it is `ffreis`, a substring of the generator's own name in the
# provenance header, so the check would fail on a correct artifact — exactly
# the kind of test that gets disabled instead of fixed.
leaked=0
for artifact in flags/flags.env src/assets/js/flags.js; do
  if grep -qF -- "$first" "$first/$artifact"; then
    bad "$artifact contains the absolute checkout path"
    leaked=1
  fi
  if grep -qF -- "$HOME" "$first/$artifact"; then
    bad "$artifact contains the developer's home directory"
    leaked=1
  fi
  if grep -qE '[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:' "$first/$artifact"; then
    bad "$artifact contains a timestamp"
    leaked=1
  fi
done
[[ "$leaked" -eq 0 ]] && ok "artifacts carry no machine- or time-dependent bytes"

echo "-- source-registry is repo-relative; an out-of-tree registry is refused --"
if grep -qF 'source-registry: flags/flags.json' "$first/flags/flags.env"; then
  ok "source-registry names the path as the Makefile passed it"
else
  bad "source-registry line" "$(grep -F 'source-registry' "$first/flags/flags.env")"
fi
rc=0
out=$(gen "$first" emit-env --registry "$second/flags/flags.json" \
  --out flags/other.env --schema "$schema") || rc=$?
if [[ "$rc" -ne 0 ]] && printf '%s' "$out" | grep -qF 'resolves outside the current directory'; then
  ok "an out-of-tree --registry is refused rather than stamped absolutely"
else
  bad "out-of-tree registry (rc=$rc)" "$out"
fi

# ── 3. the landmarks the consumer drift gates grep for ───────────────────────
echo "-- the generated flags.js satisfies check_flags.py's textual contract --"
landmark_rc=0
landmark_out=$(python3 - "$first/src/assets/js/flags.js" "$first/flags/flags.json" <<'PY'
import json
import re
import sys

toolbar = open(sys.argv[1], encoding="utf-8").read()
declared = json.load(open(sys.argv[2], encoding="utf-8"))

# Verbatim from ffreis-watermarker-detector-web/tools/check_flags.py.
SHA_RE = re.compile(r"registry-sha256:\s*([0-9a-f]{64})")
REGISTRY_LITERAL_RE = re.compile(r"^const REGISTRY = (\{.*?\n\});$", re.S | re.M)
DOM_READY_RE = re.compile(r"addEventListener\(\s*['\"]DOMContentLoaded['\"]")

problems = []
if not SHA_RE.search(toolbar):
    problems.append("no registry-sha256 provenance header")

literal = REGISTRY_LITERAL_RE.search(toolbar)
if not literal:
    problems.append("no inlined `const REGISTRY = {...};` literal")
else:
    shipped = json.loads(literal.group(1))
    identity = lambda f: (f["name"], json.dumps(f.get("default")), tuple(f.get("options", [])))
    if {identity(f) for f in shipped.get("flags", [])} != {
        identity(f) for f in declared.get("flags", [])
    }:
        problems.append("the inlined registry is not identical to the declared one")
    if "$schema" in shipped:
        problems.append("$schema leaked into the inlined registry")

resolve_at = toolbar.find("global.DevFlags = api;")
overrides_at = toolbar.find("ingestQueryOverrides(REGISTRY")
listeners = [m.start() for m in DOM_READY_RE.finditer(toolbar)]
if resolve_at < 0:
    problems.append("never publishes the resolved flags")
if overrides_at < 0:
    problems.append("never applies stored/query overrides")
if len(listeners) != 1:
    problems.append(f"{len(listeners)} DOMContentLoaded listeners; exactly one is allowed")
elif resolve_at > listeners[0] or overrides_at > listeners[0]:
    problems.append("flags resolve after a DOMContentLoaded listener is registered")

print("\n".join(problems))
sys.exit(1 if problems else 0)
PY
) || landmark_rc=$?
if [[ "$landmark_rc" -eq 0 ]]; then
  ok "literal parses as JSON, matches the registry, and boots synchronously"
else
  bad "generated flags.js breaks the consumer gate's contract" "$landmark_out"
fi

# ── 4. --check / check: a staled artifact fails a build ──────────────────────
echo "-- check regenerates in memory and never writes --"
work=$(printf '%s\n' "$VALID_REGISTRY" | new_repo drift)
emit_both "$work"
rc=0
out=$(gen "$work" check --registry flags/flags.json \
  --generated flags/flags.env --generated src/assets/js/flags.js) || rc=$?
if [[ "$rc" -eq 0 ]]; then
  ok "check passes on freshly generated projections"
else
  bad "check rejected its own output (rc=$rc)" "$out"
fi

env_before=$(sha256sum "$work/flags/flags.env" | cut -d' ' -f1)
printf '\n' >> "$work/flags/flags.json"
rc=0
out=$(gen "$work" check --registry flags/flags.json \
  --generated flags/flags.env --generated src/assets/js/flags.js) || rc=$?
env_after=$(sha256sum "$work/flags/flags.env" | cut -d' ' -f1)
if [[ "$rc" -ne 0 ]] && printf '%s' "$out" | grep -qF 'stale'; then
  ok "check rejects a staled projection"
else
  bad "check accepted a staled projection (rc=$rc)" "$out"
fi
if [[ "$env_before" == "$env_after" ]]; then
  ok "check wrote nothing while rejecting"
else
  bad "check modified the artifact it was only meant to inspect"
fi

rm "$work/flags/flags.env"
rc=0
out=$(gen "$work" check --registry flags/flags.json --generated flags/flags.env) || rc=$?
if [[ "$rc" -ne 0 ]] && printf '%s' "$out" | grep -qF 'missing generated projection'; then
  ok "check reports a missing projection"
else
  bad "check accepted a missing projection (rc=$rc)" "$out"
fi

echo "-- emit --check is the same verdict without writing --"
work=$(printf '%s\n' "$VALID_REGISTRY" | new_repo emitcheck)
rc=0
out=$(gen "$work" emit-env --registry flags/flags.json --out flags/flags.env --check) || rc=$?
if [[ "$rc" -ne 0 ]] && [[ ! -f "$work/flags/flags.env" ]]; then
  ok "emit-env --check exits non-zero and writes nothing when the artifact is absent"
else
  bad "emit-env --check wrote or passed (rc=$rc)" "$out"
fi

# ── 5. escaping, per target ──────────────────────────────────────────────────
echo "-- a hostile value breaks neither projection --"
hostile=$(cat <<'JSON'
{
  "version": 1,
  "project": "escaping-fixture",
  "flags": [
    {
      "name": "greeting",
      "kind": "value",
      "category": "content",
      "binding": "runtime",
      "value_type": "string",
      "effect": "toggle",
      "default": "a'b\"c\\d $HOME `id` ${x} </script><script>alert(1)</script>   ümlaut",
      "env": "GREETING",
      "description": "Every character class that could break a .env or a JS literal."
    }
  ]
}
JSON
)
work=$(printf '%s\n' "$hostile" | new_repo escaping)
emit_both "$work"

escaping_rc=0
escaping_out=$(python3 - "$work" <<'PY'
import json
import pathlib
import re
import subprocess
import sys

work = pathlib.Path(sys.argv[1])
declared = json.loads((work / "flags/flags.json").read_text(encoding="utf-8"))
want = declared["flags"][0]["default"]
problems = []

# .env — a POSIX shell must read back the byte-exact declared value.
got = subprocess.run(
    ["sh", "-c", f'. "{work}/flags/flags.env"; printf %s "$GREETING"'],
    capture_output=True, text=True, check=True,
).stdout
if got != want:
    problems.append(f".env round-trip differs:\n  want {want!r}\n  got  {got!r}")

toolbar = (work / "src/assets/js/flags.js").read_text(encoding="utf-8")
literal = re.search(r"^const REGISTRY = (\{.*?\n\});$", toolbar, re.S | re.M)
if not literal:
    problems.append("the hostile value broke the `const REGISTRY = {...};` literal")
else:
    shipped = json.loads(literal.group(1))["flags"][0]["default"]
    if shipped != want:
        problems.append(f"JS round-trip differs:\n  want {want!r}\n  got  {shipped!r}")

# `</` must not survive as two literal characters: inlined into a <script>
# block those bytes would end the element early.
if "</" in literal.group(1):
    problems.append("an unescaped `</` reached the JS literal")
if "<\\/script>" not in literal.group(1):
    problems.append("`</script>` was not escaped to `<\\/script>`")
# ensure_ascii keeps U+2028 (legal JSON, historically illegal in a JS string)
# out of the source text entirely.
if " " in toolbar:
    problems.append("a raw U+2028 reached the JS source")

print("\n".join(problems))
sys.exit(1 if problems else 0)
PY
) || escaping_rc=$?
if [[ "$escaping_rc" -eq 0 ]]; then
  ok "quote/backslash/\$/backtick/</script>/U+2028 round-trip through both projections"
else
  bad "escaping" "$escaping_out"
fi

if grep -qE "^GREETING='" "$work/flags/flags.env"; then
  ok "an unsafe .env value is single-quoted, not emitted bare"
else
  bad ".env quoting" "$(grep '^GREETING' "$work/flags/flags.env")"
fi

echo "-- a bool and a number render one fixed way, matching String(flag.default) --"
scalars=$(cat <<'JSON'
{
  "version": 1,
  "flags": [
    {"name": "gate_off", "kind": "gate", "category": "feature", "binding": "runtime",
     "effect": "toggle", "default": false, "env": "GATE_OFF"},
    {"name": "fee_rate", "kind": "value", "category": "feature", "binding": "compile",
     "effect": "constant", "value_type": "number", "default": 0.08, "env": "FEE_RATE"}
  ]
}
JSON
)
work=$(printf '%s\n' "$scalars" | new_repo scalars)
emit_both "$work"
if grep -qx 'GATE_OFF=false' "$work/flags/flags.env" \
  && grep -qx 'FEE_RATE=0.08' "$work/flags/flags.env"; then
  ok "false renders as 'false' (not Python's 'False') and 0.08 as '0.08'"
else
  bad "scalar rendering" "$(grep -E '^(GATE_OFF|FEE_RATE)=' "$work/flags/flags.env")"
fi

# ── 6. failing loudly, and never half-writing ────────────────────────────────
echo "-- an invalid registry is rejected, naming the flag and the rule --"

# reject <label> <needle> — registry on stdin; emit-env must fail saying <needle>,
# and must leave no artifact behind.
reject() {
  local label="$1" needle="$2" work rc=0 out
  work=$(new_repo "reject-${label// /-}")
  out=$(gen "$work" emit-env --registry flags/flags.json --out flags/flags.env) || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    bad "reject $label (accepted)"
  elif ! printf '%s' "$out" | grep -qF -- "$needle"; then
    bad "reject $label (rejected for the wrong reason)" "wanted: $needle" "got: $out"
  elif [[ -f "$work/flags/flags.env" ]]; then
    bad "reject $label (rejected but still wrote a partial artifact)"
  else
    ok "reject $label"
  fi
}

reject "unknown key" "unknown key \`colour\`" <<'JSON'
{"version": 1, "flags": [{"name": "a", "kind": "gate", "category": "feature",
 "binding": "runtime", "effect": "toggle", "default": false, "colour": "red"}]}
JSON

reject "missing required key" "missing required key \`default\`" <<'JSON'
{"version": 1, "flags": [{"name": "a", "kind": "gate", "category": "feature",
 "binding": "runtime", "effect": "toggle"}]}
JSON

reject "bad enum" 'category=' <<'JSON'
{"version": 1, "flags": [{"name": "a", "kind": "gate", "category": "vibes",
 "binding": "runtime", "effect": "toggle", "default": false}]}
JSON

reject "single-option route" 'requires at least 2 options' <<'JSON'
{"version": 1, "flags": [{"name": "a", "kind": "value", "category": "feature",
 "binding": "compile", "effect": "route", "value_type": "number",
 "options": ["0.08"], "default": "0.08"}]}
JSON

reject "gate that routes" 'kind=gate must have effect=toggle' <<'JSON'
{"version": 1, "flags": [{"name": "a", "kind": "gate", "category": "feature",
 "binding": "runtime", "effect": "route", "options": ["x", "y"], "default": "x"}]}
JSON

reject "duplicate name" 'duplicate name' <<'JSON'
{"version": 1, "flags": [
 {"name": "a", "kind": "gate", "category": "feature", "binding": "runtime",
  "effect": "toggle", "default": false},
 {"name": "a", "kind": "gate", "category": "feature", "binding": "runtime",
  "effect": "toggle", "default": true, "env": "OTHER"}]}
JSON

reject "colliding env vars" 'already projected by flag' <<'JSON'
{"version": 1, "flags": [
 {"name": "a", "kind": "gate", "category": "feature", "binding": "runtime",
  "effect": "toggle", "default": false, "env": "SHARED"},
 {"name": "b", "kind": "gate", "category": "feature", "binding": "runtime",
  "effect": "toggle", "default": true, "env": "SHARED"}]}
JSON

reject "lowercase env name" 'not a valid environment-variable name' <<'JSON'
{"version": 1, "flags": [{"name": "a", "kind": "gate", "category": "feature",
 "binding": "runtime", "effect": "toggle", "default": false, "env": "lower_case"}]}
JSON

reject "newline in a default" 'contains a newline' <<'JSON'
{"version": 1, "flags": [{"name": "a", "kind": "value", "category": "content",
 "binding": "runtime", "value_type": "string", "effect": "toggle",
 "default": "one\ntwo", "env": "A"}]}
JSON

echo "-- a missing input is exit 2, never a pass --"
work=$(printf '%s\n' "$VALID_REGISTRY" | new_repo missing-schema)
rm "$work/flags/flag-registry.schema.json"
rc=0
out=$(gen "$work" validate --registry flags/flags.json) || rc=$?
if [[ "$rc" -eq 2 ]] && printf '%s' "$out" | grep -qF 'schema not found'; then
  ok "a missing schema exits 2"
else
  bad "missing schema (rc=$rc, wanted 2)" "$out"
fi

# flagsgen without its sibling resolver template must refuse rather than emit a
# flags.js that resolves nothing. Staged as a half-checkout: flagsgen.py and the
# validator present, flags-resolver.js absent.
half="$tmpdir/half-checkout"
mkdir -p "$half/flags" "$half/scripts"
cp "$flagsgen" "$half/flags/flagsgen.py"
cp "$validator" "$half/scripts/validate-flag-registry.py"
cp "$repo_root/flags/quality-rules.md" "$half/flags/quality-rules.md"
work=$(printf '%s\n' "$VALID_REGISTRY" | new_repo half-consumer)
rc=0
out=$( cd "$work" && python3 "$half/flags/flagsgen.py" emit-js \
  --registry flags/flags.json --out src/assets/js/flags.js 2>&1 ) || rc=$?
if [[ "$rc" -eq 2 ]] && printf '%s' "$out" | grep -qF 'flags-resolver.js not found'; then
  ok "a missing resolver template exits 2 instead of emitting an inert flags.js"
else
  bad "missing resolver template (rc=$rc, wanted 2)" "$out"
fi
if [[ -f "$work/src/assets/js/flags.js" ]]; then
  bad "an inert flags.js was written anyway"
else
  ok "nothing was written when the template was missing"
fi

# ── summary ──────────────────────────────────────────────────────────────────
printf '\nflagsgen self-test: %d passed, %d failed\n' "$pass" "$fail"
[[ "$fail" -eq 0 ]] || exit 1

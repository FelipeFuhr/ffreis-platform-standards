#!/usr/bin/env python3
"""Project a flag registry into the artifacts its consumers actually read.

`flags/flags.json` is the ONE declaration of a project's deliberate variation
(see `.claude/rules/flag-registry-schema.md`). Everything downstream is a
GENERATED projection of it, never a hand-edited per-feature switch:

* `emit-env` -> `flags/flags.env`        — the declared defaults as env vars,
  the baseline Terraform / compose files / `.env` templates take.
* `emit-js`  -> `src/assets/js/flags.js` — the browser resolver plus the dev
  toolbar: the registry inlined, `flags/flags-resolver.js` appended verbatim.

Both artifacts carry a `registry-sha256:` provenance header holding ``sha256``
of the registry's **raw bytes**, which is what a consumer's drift gate compares
against. That contract is the reason this file exists: without a generator the
stamps were restamped by hand, and a hand-restamped provenance header
certifies nothing.

Determinism is a hard requirement, not a nicety. The same registry must
produce byte-identical artifacts on any machine, forever: no timestamp, no
hostname, no absolute path, stable key order (the registry's own), and one
fixed rendering per scalar type. A timestamp alone would make every
regeneration a diff and reduce the provenance stamp to decoration.

Usage:
    flagsgen.py validate  --registry R [--schema S]
    flagsgen.py emit-env  --registry R --out PATH [--schema S] [--check]
    flagsgen.py emit-js   --registry R --out PATH [--schema S] [--check]
    flagsgen.py check     --registry R --generated PATH [--generated PATH]...

`check` (and the equivalent `--check` on either emitter) regenerates in memory
and compares, writing nothing — so a staled artifact fails a build instead of
being restamped by hand.

Scope note: `validate` checks a registry STRUCTURALLY against the schema it is
given — required keys, unknown keys, enum membership, the conditional
requirements — plus this generator's own projection invariants (duplicate
names, colliding or malformed `env` names, unrenderable values). The deeper
semantic conformance rules — the `category: quality` gate/exception contract,
the `category: model` cost guard, placeholder exception reasons — live in
`scripts/validate-flag-registry.py` and reach a consumer through
`scripts/gate-registries.sh`. This file reuses that validator's structural
layer by import rather than reimplementing it: a second copy is how a
validator and the artifact it validates drift apart while both still pass.

Exit: 0 success · 1 the registry or an artifact is wrong · 2 usage, or a
missing/unreadable input (never a silent pass).
"""

from __future__ import annotations

import argparse
import hashlib
import importlib.util
import json
import os
import re
import sys
import tempfile
from pathlib import Path
from types import ModuleType
from typing import NoReturn

HERE = Path(__file__).resolve().parent
REPO_ROOT = HERE.parent

# Stamped into every artifact's provenance header. Bump it when a change here
# alters the BYTES emitted for an unchanged registry; consumers read the line
# to tell which generator wrote the file sitting in their tree.
GENERATOR_NAME = "ffreis-platform-standards/flags/flagsgen.py"
GENERATOR_VERSION = "1.0.1"

RESOLVER_TEMPLATE = HERE / "flags-resolver.js"
VALIDATOR_MODULE = REPO_ROOT / "scripts" / "validate-flag-registry.py"
DEFAULT_SCHEMA_NAME = "flag-registry.schema.json"

# The header, one line per field, label padded so the values line up. Shared by
# both projections; only the comment syntax around it differs.
HEADER_LABEL_WIDTH = 17
REGENERATE_HINT = "make flags     (drift gate: make flags-check)"
HAND_EDIT_WARNING = [
    "Add a flag by declaring it in the registry and re-running the",
    "generator. Editing this file by hand desynchronises it from the one",
    "declaration every other consumer reads.",
]
ENV_PREAMBLE = [
    "Every variable below is the flag's DECLARED DEFAULT — the cost- and",
    "safety-guarded value. Terraform, compose files and .env templates take",
    "these as their baseline; a deployment overrides one by naming it, never",
    "by editing this file.",
]
COST_GUARD_NOTE = "COST GUARD: moving off the default can bill real inference/storage."

# An env value made only of these needs no quoting in any consumer that reads a
# .env file — POSIX `sh`, docker compose, python-dotenv, Terraform templates.
# Anything else is single-quoted, the one form that suppresses `$` expansion,
# backslash escapes and word splitting in all of them at once.
ENV_BARE_SAFE_RE = re.compile(r"\A[A-Za-z0-9_@%+=:,./-]*\Z")
ENV_NAME_RE = re.compile(r"\A[A-Z][A-Z0-9_]*\Z")

# Schema pieces this generator reads out of whatever schema it is handed.
# Extraction failing must be loud: a silently-empty enum makes every value look
# valid. Checked against the schema actually passed, so an older vendored copy
# that predates `quality`/`exceptions` still works — those defs are demanded
# only when a registry actually uses them.
REQUIRED_ENUMS = ("kind", "category", "binding", "effect", "value_type", "scope")


class GenerationError(Exception):
    """A registry or artifact problem that must stop the run, with findings."""

    def __init__(self, findings: list[str]) -> None:
        super().__init__("; ".join(findings))
        self.findings = findings


def die(message: str) -> NoReturn:
    """Exit 2 — a missing or unusable input, distinct from a wrong registry (1).

    `raise SystemExit("text")` prints to stderr but exits **1**, which would
    make an unfetchable schema indistinguishable from a registry that failed
    validation. The fleet's gate scripts rely on that distinction: 1 means
    "this registry is wrong", 2 means "the gate could not run" — and a gate
    that cannot run must never be read as a pass.
    """
    print(message, file=sys.stderr)
    raise SystemExit(2)


# ── inputs ────────────────────────────────────────────────────────────────────
def load_json(path: Path) -> dict:
    with path.open(encoding="utf-8") as handle:
        return json.load(handle)


def load_validator() -> ModuleType:
    """Import scripts/validate-flag-registry.py as a module.

    Loaded by path because its filename is not a Python identifier. Reused
    rather than reimplemented: it already extracts every enum, required-key
    list and property name from the schema at runtime, so a schema change
    reaches this generator for free. Its absence is exit 2, never a pass — a
    generator emitting against an unvalidated registry would hand every
    consumer a plausible, wrong artifact.
    """
    if not VALIDATOR_MODULE.is_file():
        die(
            f"ERROR: {VALIDATOR_MODULE} not found — flagsgen validates through it and "
            "will not emit without it. Check out the whole ffreis-platform-standards "
            "repo rather than copying flagsgen.py alone."
        )
    spec = importlib.util.spec_from_file_location("ffreis_validate_flag_registry", VALIDATOR_MODULE)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def resolve_schema(registry_path: Path, explicit: Path | None) -> Path:
    """The schema to validate against: --schema, else the registry's neighbour."""
    candidate = explicit if explicit is not None else registry_path.parent / DEFAULT_SCHEMA_NAME
    if not candidate.is_file():
        die(
            f"ERROR: schema not found at {candidate}. Pass --schema, or vendor "
            f"{DEFAULT_SCHEMA_NAME} next to the registry."
        )
    return candidate


def registry_reference(registry_path: Path) -> str:
    """The `source-registry:` value: a repo-relative, POSIX, machine-independent path.

    An absolute path in a generated artifact makes the output depend on where
    the checkout happens to live, which breaks byte-for-byte determinism and
    leaks a developer's home directory into a public repo. Refused rather than
    rewritten, because the fix — run the generator from the repo root, as both
    consumer Makefiles do — belongs to the caller.
    """
    relative = Path(os.path.relpath(registry_path, Path.cwd())).as_posix()
    if relative.startswith("..") or Path(relative).is_absolute():
        die(
            f"ERROR: --registry {registry_path} resolves outside the current directory "
            f"({relative}). Run the generator from the consumer repo's root so the "
            "`source-registry:` provenance line stays machine-independent."
        )
    return relative


# ── validation ────────────────────────────────────────────────────────────────
def schema_gaps(facts, registry: dict) -> list[str]:
    """Report schema pieces this generator needs but could not extract."""
    gaps = []
    if not facts.flag_required:
        gaps.append("$defs.flag.required")
    if not facts.flag_properties:
        gaps.append("$defs.flag.properties")
    if not facts.top_properties:
        gaps.append("properties")
    gaps += [f"$defs.flag.properties.{f}.enum" for f in REQUIRED_ENUMS if not facts.enums.get(f)]

    flags = registry.get("flags") or []
    used = {key for flag in flags if isinstance(flag, dict) for key in flag}
    if "output_target" in used and not facts.output_targets:
        gaps.append("$defs.outputTarget.enum (a flag declares output_target)")
    if "exceptions" in used and not facts.exception_required:
        gaps.append("$defs.exception.required (a flag declares exceptions)")
    return gaps


def value_findings(flag: dict, label: str) -> list[str]:
    """A default this generator cannot render into both projections."""
    value = flag.get("default")
    if isinstance(value, str) and ("\n" in value or "\r" in value):
        return [
            f"{label}: default contains a newline. No .env encoding is parsed identically "
            "by sh, compose and python-dotenv, so this is refused rather than written as "
            "a file that means different things to different readers."
        ]
    if value is not None and not isinstance(value, (str, int, float, bool)):
        return [f"{label}: default {value!r} is not a string, number or boolean"]
    return []


def projection_findings(flags: list) -> list[str]:
    """This generator's own invariants — what the projections need to be sound.

    None of these are expressible in the schema, and each is a way a plausible
    registry produces a quietly wrong artifact rather than an error: a
    duplicate name shadows a flag in the inlined registry, two flags sharing an
    `env` collapse to one line in the `.env` with the later one winning, and a
    value carrying a newline cannot be written to a `.env` at all in a form
    every consumer parses the same way.
    """
    findings: list[str] = []
    seen_names: dict[str, int] = {}
    seen_envs: dict[str, str] = {}

    for index, flag in enumerate(flags):
        if not isinstance(flag, dict):
            findings.append(f"flags[{index}] must be an object")
            continue
        name = flag.get("name")
        label = f"flag `{name}`" if isinstance(name, str) else f"flags[{index}]"

        if isinstance(name, str):
            if name in seen_names:
                findings.append(f"{label}: duplicate name (also at flags[{seen_names[name]}])")
            else:
                seen_names[name] = index

        declared_env = flag.get("env")
        if declared_env is not None and not (
            isinstance(declared_env, str) and ENV_NAME_RE.match(declared_env)
        ):
            findings.append(
                f"{label}: env {declared_env!r} is not a valid environment-variable name "
                f"(must match {ENV_NAME_RE.pattern})"
            )
            continue
        if not isinstance(name, str):
            continue

        env_name = env_var_name(flag)
        if seen_envs.get(env_name, name) != name:
            findings.append(
                f"{label}: env {env_name} is already projected by flag "
                f"`{seen_envs[env_name]}` — two flags cannot share one variable, the "
                "later one would silently win in flags.env"
            )
        else:
            seen_envs[env_name] = name

        findings += value_findings(flag, label)
    return findings


def validate_registry(registry: dict, schema_path: Path, validator: ModuleType) -> None:
    """Structural validation plus this generator's projection invariants.

    Raises GenerationError carrying every finding, so one run reports the whole
    registry rather than making the caller fix one flag per run.
    """
    facts = validator.SchemaFacts(load_json(schema_path))
    gaps = schema_gaps(facts, registry)
    if gaps:
        die(
            f"ERROR: could not extract from {schema_path}: "
            + ", ".join(gaps)
            + "\n       The schema was probably restructured — fix it, or pass the "
            "schema this registry was written against."
        )

    findings = validator.check_top_level(registry, facts)
    flags = registry.get("flags")
    if not isinstance(flags, list):
        raise GenerationError(findings or ["`flags` must be an array"])

    for index, flag in enumerate(flags):
        if not isinstance(flag, dict):
            continue
        name = flag.get("name")
        label = f"flag `{name}`" if isinstance(name, str) else f"flags[{index}]"
        findings += validator.check_shape(flag, label, facts)
        findings += validator.check_conditionals(flag, label)
        findings += validator.check_exceptions(flag, label, facts)

    findings += projection_findings(flags)
    if findings:
        raise GenerationError(findings)


# ── rendering ─────────────────────────────────────────────────────────────────
def env_var_name(flag: dict) -> str:
    """The variable a flag is read from: declared `env`, else the name uppercased."""
    declared = flag.get("env")
    return declared if isinstance(declared, str) and declared else str(flag["name"]).upper()


def scalar(value) -> str:
    """One fixed rendering per type, matching the resolver's `String(flag.default)`.

    `bool` is tested before `int` on purpose: in Python `True` IS an `int`, so
    the obvious ordering renders a boolean flag as `True` and breaks every
    consumer comparing against `'true'`.
    """
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, (int, float)):
        return json.dumps(value)  # shortest round-trip repr, stable across runs
    return str(value)


def env_value(flag: dict) -> str:
    """A `.env` right-hand side that cannot break the file or expand in a shell."""
    rendered = scalar(flag.get("default", ""))
    if ENV_BARE_SAFE_RE.match(rendered):
        return rendered
    # POSIX single quotes: no escape sequence of any kind is honoured inside
    # them, so `$(…)`, a backtick, `\` and `"` are all inert. A literal `'`
    # ends the quoted run, so it is spliced back in as `'\''`.
    return "'" + rendered.replace("'", "'\\''") + "'"


def header_lines(registry: dict, source: str, digest: str, subtitle: str) -> list[str]:
    """The shared provenance header, as bare lines (no comment syntax yet)."""
    fields = [
        ("generator", f"{GENERATOR_NAME} v{GENERATOR_VERSION}"),
        ("source-registry", source),
    ]
    project_name = registry.get("project")
    if isinstance(project_name, str) and project_name:
        # Omitted entirely rather than stubbed when the registry declares no
        # project: a placeholder value would read as a real one.
        fields.append(("project", project_name))
    fields += [("registry-sha256", digest), ("regenerate", REGENERATE_HINT)]

    lines = [f"GENERATED FILE — DO NOT EDIT BY HAND ({subtitle})."]
    lines += [f"{label + ':':<{HEADER_LABEL_WIDTH}}{value}" for label, value in fields]
    lines.append("")
    lines += HAND_EDIT_WARNING
    return lines


def comment_block(lines: list[str], prefix: str) -> list[str]:
    """Prefix each line, leaving a blank line as the bare marker (no trailing space)."""
    return [f"{prefix} {line}" if line else prefix for line in lines]


def render_env(registry: dict, source: str, digest: str) -> str:
    lines = comment_block(
        header_lines(registry, source, digest, "build/deploy config") + [""] + ENV_PREAMBLE,
        "#",
    )
    for flag in registry.get("flags", []):
        lines.append("")
        lines.append(f"# {flag['kind']}/{flag['category']} · {flag['binding']} · {flag['effect']}")
        options = flag.get("options")
        if options:
            lines.append("# options (least-real -> most-real): " + ", ".join(options))
        if flag.get("cost_guard"):
            lines.append(f"# {COST_GUARD_NOTE}")
        seam = flag.get("seam")
        if seam:
            lines.append(f"# seam: {seam}")
        lines.append(f"{env_var_name(flag)}={env_value(flag)}")
    return "\n".join(lines) + "\n"


def render_js(registry: dict, source: str, digest: str) -> str:
    r"""Header + the registry as a JSON literal + the resolver runtime, verbatim.

    The registry is emitted by `json.dumps`, never by string concatenation:
    quotes, backslashes, newlines and `$` inside a description are the
    serializer's problem, and it is the only thing here allowed to decide how a
    value becomes source text. `ensure_ascii` additionally escapes every
    non-ASCII codepoint, which incidentally neutralises U+2028/U+2029 — legal
    in JSON, historically illegal inside a JS string literal.

    `</` is then escaped to `<\/`. In an external `.js` file it is inert, but
    the same bytes inlined into a `<script>` block would end the element early
    on a `</script>` inside a description. `\/` is a valid JSON escape for `/`,
    so the literal still parses identically — including for the consumer drift
    gate that `json.loads` it back out.
    """
    if not RESOLVER_TEMPLATE.is_file():
        die(
            f"ERROR: {RESOLVER_TEMPLATE} not found — it is the browser resolver this "
            "projection appends verbatim, and emitting without it would produce a "
            "flags.js that resolves nothing. Check out the whole "
            "ffreis-platform-standards repo rather than copying flagsgen.py alone."
        )

    inlined = {key: value for key, value in registry.items() if key != "$schema"}
    literal = json.dumps(inlined, indent=2, ensure_ascii=True).replace("</", "<\\/")

    header = comment_block(
        header_lines(registry, source, digest, "browser resolver + dev toolbar"), " *"
    )
    return (
        "/*\n"
        + "\n".join(header)
        + "\n */\n"
        + f"const REGISTRY = {literal};\n"
        + RESOLVER_TEMPLATE.read_text(encoding="utf-8")
    )


RENDERERS = {"env": render_env, "js": render_js}


def renderer_for(path: Path):
    suffix = path.suffix.lstrip(".")
    if suffix not in RENDERERS:
        die(
            f"ERROR: cannot tell what to generate for {path} — expected a .env or .js "
            f"artifact, got {path.suffix or 'no suffix'!r}."
        )
    return RENDERERS[suffix]


def project(registry_path: Path, schema_path: Path, validator: ModuleType) -> tuple[dict, str, str]:
    """Load, validate, and compute the provenance inputs both artifacts share."""
    try:
        raw = registry_path.read_bytes()
        registry = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as error:
        die(f"ERROR: {registry_path} is not readable JSON: {error}")
    if not isinstance(registry, dict):
        die(f"ERROR: {registry_path} must contain a JSON object")

    validate_registry(registry, schema_path, validator)
    # Hashed as RAW BYTES, not canonicalised JSON: that is what a consumer's
    # drift gate computes, so reformatting the registry must stale the
    # artifacts. Canonicalising here would make `make flags` a no-op after a
    # whitespace-only registry edit while the gate went on calling them stale.
    return registry, registry_reference(registry_path), hashlib.sha256(raw).hexdigest()


def write_atomically(path: Path, content: str) -> None:
    """Write via a temp file in the same directory, then replace.

    Never a partially-generated artifact: a crash mid-write leaves the previous
    file intact rather than a truncated one whose provenance stamp still looks
    plausible.
    """
    path.parent.mkdir(parents=True, exist_ok=True)
    handle = tempfile.NamedTemporaryFile(
        mode="w", encoding="utf-8", dir=path.parent, prefix=f".{path.name}.", delete=False
    )
    try:
        with handle:
            handle.write(content)
        os.replace(handle.name, path)
    except BaseException:
        Path(handle.name).unlink(missing_ok=True)
        raise


def compare(path: Path, expected: str) -> str | None:
    """Return a finding if the on-disk artifact is not what we would generate."""
    if not path.exists():
        return f"{path}: missing generated projection — run `make flags`"
    actual = path.read_text(encoding="utf-8")
    if actual == expected:
        return None
    actual_lines, expected_lines = actual.splitlines(), expected.splitlines()
    diverged = next(
        (
            index
            for index, (a, b) in enumerate(zip(actual_lines, expected_lines), start=1)
            if a != b
        ),
        min(len(actual_lines), len(expected_lines)) + 1,
    )
    return (
        f"{path}: stale — does not match the registry (first difference at line "
        f"{diverged}; {len(actual_lines)} lines on disk, {len(expected_lines)} generated); "
        "run `make flags`"
    )


# ── subcommands ───────────────────────────────────────────────────────────────
def cmd_validate(args: argparse.Namespace, validator: ModuleType) -> int:
    registry_path = Path(args.registry)
    schema_path = resolve_schema(registry_path, args.schema)
    registry = load_json(registry_path)
    validate_registry(registry, schema_path, validator)
    count = len(registry.get("flags", []))
    print(f"  OK   {registry_path} ({count} flag{'s' if count != 1 else ''}) against {schema_path}")
    return 0


def cmd_emit(args: argparse.Namespace, validator: ModuleType) -> int:
    out_path = Path(args.out)
    registry_path = Path(args.registry)
    registry, source, digest = project(
        registry_path, resolve_schema(registry_path, args.schema), validator
    )
    content = RENDERERS[args.fmt](registry, source, digest)

    if args.check:
        finding = compare(out_path, content)
        if finding:
            print(finding, file=sys.stderr)
            return 1
        print(f"  OK   {out_path} is current (registry-sha256 {digest[:12]}…)")
        return 0

    write_atomically(out_path, content)
    print(f"  wrote {out_path} ({len(registry.get('flags', []))} flags, sha {digest[:12]}…)")
    return 0


def cmd_check(args: argparse.Namespace, validator: ModuleType) -> int:
    registry_path = Path(args.registry)
    registry, source, digest = project(
        registry_path, resolve_schema(registry_path, args.schema), validator
    )
    findings = []
    for name in args.generated:
        path = Path(name)
        finding = compare(path, renderer_for(path)(registry, source, digest))
        if finding:
            findings.append(finding)
        else:
            print(f"  OK   {path}")
    if findings:
        for finding in findings:
            print(finding, file=sys.stderr)
        return 1
    print(
        f"All {len(args.generated)} projection(s) current for {registry_path} "
        f"(registry-sha256 {digest})."
    )
    return 0


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        prog="flagsgen.py",
        description=__doc__.splitlines()[0],
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    subparsers = parser.add_subparsers(dest="command", required=True)

    def with_registry(sub: argparse.ArgumentParser) -> argparse.ArgumentParser:
        sub.add_argument("--registry", required=True, metavar="PATH")
        sub.add_argument(
            "--schema",
            type=Path,
            metavar="PATH",
            help=f"defaults to {DEFAULT_SCHEMA_NAME} next to the registry",
        )
        return sub

    with_registry(subparsers.add_parser("validate", help="structural check of a registry"))

    for fmt, artifact in (("env", "flags/flags.env"), ("js", "src/assets/js/flags.js")):
        sub = with_registry(subparsers.add_parser(f"emit-{fmt}", help=f"generate {artifact}"))
        sub.add_argument("--out", required=True, metavar="PATH")
        sub.add_argument(
            "--check",
            action="store_true",
            help="regenerate in memory and exit 1 if --out differs; write nothing",
        )
        sub.set_defaults(fmt=fmt)

    sub = with_registry(subparsers.add_parser("check", help="assert every projection is current"))
    sub.add_argument(
        "--generated",
        action="append",
        required=True,
        metavar="PATH",
        help="repeatable; the format is taken from the .env/.js suffix",
    )

    return parser.parse_args(argv)


def main(argv: list[str]) -> int:
    args = parse_args(argv)
    handlers = {
        "validate": cmd_validate,
        "emit-env": cmd_emit,
        "emit-js": cmd_emit,
        "check": cmd_check,
    }
    validator = load_validator()
    try:
        return handlers[args.command](args, validator)
    except GenerationError as error:
        print(f"  FAIL {args.registry}", file=sys.stderr)
        for finding in error.findings:
            print(f"         {finding}", file=sys.stderr)
        print(f"\n{len(error.findings)} finding(s); nothing was generated.", file=sys.stderr)
        return 1
    except OSError as error:
        print(f"ERROR: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

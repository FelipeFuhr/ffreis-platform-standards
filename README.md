# ffreis-platform-standards

<!-- ffreis-badges:start -->
[![CI](https://img.shields.io/endpoint?url=https://raw.githubusercontent.com/FelipeFuhr/ffreis-badges/main/badges/ffreis-platform-standards/ci.json)](https://github.com/FelipeFuhr/ffreis-platform-standards/actions) [![Latest version](https://img.shields.io/endpoint?url=https://raw.githubusercontent.com/FelipeFuhr/ffreis-badges/main/badges/ffreis-platform-standards/version.json)](https://github.com/FelipeFuhr/ffreis-platform-standards/releases) [![License](https://img.shields.io/endpoint?url=https://raw.githubusercontent.com/FelipeFuhr/ffreis-badges/main/badges/ffreis-platform-standards/license.json)](https://github.com/FelipeFuhr/ffreis-platform-standards/blob/main/LICENSE)
<!-- ffreis-badges:end -->

Single source of truth for the shared development standards consumed across the
ffreis repo fleet: Renovate presets, lefthook hook configurations, a reference
golangci-lint config, and the local-CI / repo-parity tooling. Repos do not
copy-paste these configs — they consume them by **pinned reference** (lefthook
`remotes:`, Renovate `extends`), so a change here propagates fleet-wide once
released and re-pulled. The repo is self-referential: it runs its own
`lefthook/base.yml` + `lefthook/actionlint.yml` as a remote and pins its action
SHAs via its own `renovate.json`.

## What it provides

- **Renovate presets** (`renovate/`) — a base preset plus per-ecosystem presets.
  Consumers `extends` them by GitHub shorthand; per-ecosystem presets themselves
  extend `renovate/default`.
  - `default.json` — base: weekly schedule (`before 6am on Monday`),
    `prConcurrentLimit: 5`, `prHourlyLimit: 2`, `github-actions` minor/patch/digest
    automerge, major updates labeled and not auto-merged, plus custom managers that
    track `ffreis-platform-standards` and `ffreis-platform-ci-local` SHA/version pins
    in `Makefile`/`lefthook.yml`.
  - `go.json`, `python.json`, `python-pip.json`, `rust.json`, `terraform.json`,
    `github-actions.json` — enable the relevant managers (gomod / uv / pip /
    cargo / terraform) plus `dockerfile` + `github-actions`, with per-manager
    grouping.
- **Lefthook configs** (`lefthook/`) — shared git-hook definitions consumed via a
  `remotes:` block. All hook logic is inlined in the YAML (no per-repo
  `scripts/hooks/*.sh` needed). Three tiers:
  - `base.yml` — `pre-commit` hygiene (merge markers, large/binary files),
    staged secret-scan, AGENTS.md drift hint, staged actionlint + hadolint +
    ci-local-drift; `commit-msg` conventional-commits check; and the heavy
    `complex` / `release` named groups (whole-tree secret + OSV scans).
  - `go.yml`, `python.yml`, `rust.yml`, `terraform.yml` — language fmt-check /
    lint on `pre-commit`, plus `complex` (test/coverage/lint) and `release`
    (build / mutation / fuzz / plan / sec) commands. Every heavy command
    delegates to a Makefile target and **skips gracefully** when absent
    (`make -n` probe), so repos adopt the tiers incrementally.
  - `actionlint.yml` — optional actionlint hook for repos with significant
    workflow files.
  - `bootstrap_lefthook.sh` — per-repo bootstrap that downloads a pinned
    lefthook binary into `.bin/` (must stay per-repo; it runs before lefthook
    is installed, so it cannot be a remote).
- **golangci config** (`golangci/standard.yml`) — reference golangci-lint **v2**
  config. Go repos copy it to `.golangci.yml`; the only per-repo knob is
  `goimports.local-prefixes`.
- **Local-CI tooling** (`scripts/`) — an [`act`](https://github.com/nektos/act)
  wrapper for running GitHub Actions workflows locally when Actions minutes are
  exhausted (a fallback, not a routine check):
  - `install_act.sh` — downloads a fleet-pinned `act` binary into `.bin/`
    (`ACT_VERSION` default `0.2.88`).
  - `run-ci-local.sh` — self-contained act wrapper with auto-detected local
    credentials (AWS env/profile, `gh auth token`, `~/.config/ffreis/ci-local.env`).
  - `ci-local-findings.py`, `ci-local.env.example` — findings classifier and a
    credentials template (copy to `~/.config/ffreis/ci-local.env`, never commit).
- **Repo-parity checker** (`scripts/check-repo-parity.sh`) — audits a repo against
  its Copier template (resolved from `.copier-answers.yaml` `_src_path`, or
  `--template <name>`), reporting `MISSING:` paths present in the template but
  absent in the repo. Exit `0` at parity, `2` if any file is missing, `3` bad
  invocation, `4` no `.copier-answers.yaml` and no `--template`.
- **Dev-gate secret resolver** (`scripts/dev-gate-secret.sh`) — resolves a
  Terraform dev-access-cookie-gate secret (`TF_VAR_dev_access_secret`) from the
  environment, falling back to the operator's local `~/.config/ffreis/secret.env`
  store, so a `plan`/`apply` never requires the value typed or exported by hand
  — and fails loudly, not silently, if it cannot be resolved. Promoted from
  `ffreis-markforge-infra`, which hit a real incident from the hand-rolled
  version of this guard going silent. Consuming Makefiles set
  `DEV_GATE_SECRET_SUFFIX` and `DEV_GATE_HOSTS` before invoking it — see
  "Dev-gate secret resolver" below.

## How to consume

### Lefthook (per-repo `lefthook.yml`, Go example)

```yaml
remotes:
  - git_url: https://github.com/FelipeFuhr/ffreis-platform-standards
    ref: v1.0.0  # pin to a release tag; Renovate tracks updates
    configs:
      - lefthook/base.yml
      - lefthook/go.yml
```

That is the whole file. The remote brings the simple `pre-commit`/`commit-msg`
hooks plus the heavy `complex`/`release` groups. Do not add a per-repo
`pre-push: test` block — the heavy suite runs via
`lefthook run complex --all-files` at the draft→ready gate, not on every push.
`ref: main` always tracks latest; pin to a tag (`ref: v1.0.0`) for stability.

#### If you really do want a push-time gate

Add `lefthook/rust-prepush.yml` to `configs:` rather than hand-rolling a
`pre-push` block. A hand-rolled one has no `glob`, so it runs the full suite on
*every* push — a cold workspace build (15-25 min, several GB of RAM on an
aws-sdk dependency tree) paid in full by a push that touches only workflow YAML
and therefore cannot change the result. The shared config runs `make ci` only
for pushes carrying files `make ci` actually reads.

When adopting it, **delete the local `pre-push:` block**: a local command
replaces a remote one of the same name wholesale and the remote `glob` does not
survive the merge, so a leftover local `ci` silently reinstates the unscoped
build. `lefthook dump` shows what actually resolved.

Force the gate on a push its globs would skip with
`lefthook run pre-push --all-files`.

Run the `complex` / `release` groups explicitly:

```bash
lefthook run complex --all-files    # heavy suite (test/coverage/vuln) — at draft->ready
lefthook run release --all-files    # version-significant (build/mutation/fuzz) — minor/major bumps
```

### Required-target audit

Before bumping a fleet repository's standards pin, run the non-mutating audit
against its checkout. It derives the contract from this standards checkout's
selected `complex`/`release` language configs and checks Makefile declarations
only—it never starts a build, test, or mutation run.

```bash
bash scripts/audit-required-make-targets.sh /path/to/repo-a /path/to/repo-b
```

This makes the intentional no-graceful-skip contract visible early, including
Rust `build-release`/`mutation`, Python `mutation`, and integration coverage
gates.

### Renovate (per-repo `renovate.json`)

```json
{
  "$schema": "https://docs.renovatebot.com/renovate-schema.json",
  "extends": ["github>FelipeFuhr/ffreis-platform-standards:renovate/go"]
}
```

Pin to a released version for stability, and override limits where needed:

```json
{
  "$schema": "https://docs.renovatebot.com/renovate-schema.json",
  "extends": ["github>FelipeFuhr/ffreis-platform-standards:renovate/go#v1.0.0"],
  "prConcurrentLimit": 3,
  "prHourlyLimit": 1
}
```

Available presets: `renovate/default`, `renovate/go`, `renovate/python`,
`renovate/python-pip`, `renovate/rust`, `renovate/terraform`,
`renovate/github-actions`.

### golangci (per Go repo)

Copy `golangci/standard.yml` to `.golangci.yml`; adjust
`goimports.local-prefixes` if the repo's import prefix differs from the default.

### Parity check

```bash
bash scripts/check-repo-parity.sh <repo-dir>            # autodetect template
bash scripts/check-repo-parity.sh --template go-cli <repo-dir>
```

### Dev-gate secret resolver

Download it by pinned SHA (same pattern as `scripts/install_act.sh`) and wrap
the `plan`/`apply` targets' terraform invocation through it:

```makefile
PLATFORM_STANDARDS_SHA ?= <commit-sha>  # vX.Y.Z
PLATFORM_STANDARDS_RAW ?= https://raw.githubusercontent.com/FelipeFuhr/ffreis-platform-standards

DEV_GATE := SECRET_ENV_FILE="$(SECRET_ENV_FILE)" \
            DEV_GATE_SECRET_SUFFIX=ACMESITE \
            DEV_GATE_HOSTS="vanessa.ffreis.com" \
            scripts/dev-gate-secret.sh

hook-scripts: ## also fetch the dev-gate secret resolver
	@curl -fsSL "$(PLATFORM_STANDARDS_RAW)/$(PLATFORM_STANDARDS_SHA)/scripts/dev-gate-secret.sh" \
		-o scripts/dev-gate-secret.sh && chmod +x scripts/dev-gate-secret.sh

_check_dev_access_secret:
	@$(DEV_GATE) --check

plan: _check_dev_access_secret
	@$(DEV_GATE) terraform plan ...
```

`DEV_GATE_SECRET_SUFFIX` (builds `DEV_ACCESS_TOKEN_<SUFFIX>`, the variable name
in the operator's `~/.config/ffreis/secret.env`) and `DEV_GATE_HOSTS` (the
gated host(s), named in the warning if the secret cannot be resolved) are both
**required** — the script fails immediately, before resolving anything, if
either is unset. `DEV_GATE_HOSTS` is printed with `printf %b`, so a literal
`\n` in its value becomes a real line break for naming several hosts (e.g.
`"BOTH\n  host-a.example.com  and  host-b.example.com"`); a single host just
reads naturally as-is. See the script's own header comment for the full
contract (fallback order, `CONFIRM_NO_DEV_GATE`, and why the secret is never
echoed, written to a file, or passed as an argv element).

## Layout

```
renovate/                 Renovate presets (default + per-ecosystem)
  default.json            base preset, extended by the rest
  go.json python.json python-pip.json rust.json terraform.json github-actions.json
lefthook/                 shared lefthook configs (consumed via remotes:)
  base.yml                hygiene + secret-scan + commit-msg + complex/release tiers (all repos)
  go.yml python.yml rust.yml terraform.yml   per-language fmt/lint + complex/release
  actionlint.yml          optional actionlint hook
  bootstrap_lefthook.sh   per-repo lefthook-binary bootstrap (not a remote)
  scripts/                inlined hook helper scripts
golangci/standard.yml     reference golangci-lint v2 config (copy to .golangci.yml)
scripts/
  check-repo-parity.sh    audit a repo against its Copier template
  install_act.sh          download pinned act binary into .bin/
  run-ci-local.sh         local GitHub Actions runner (act wrapper)
  ci-local-findings.py    classify local-CI findings
  ci-local.env.example    credential template for ~/.config/ffreis/ci-local.env
  bootstrap_lefthook.sh
  dev-gate-secret.sh      resolve + inject a terraform dev-access gate secret (see "Dev-gate secret resolver")
lefthook.yml renovate.json   self-referential configs for this repo
Makefile                  validate-json / validate-yaml / lint / hooks / setup
AGENTS.md CHANGELOG.md LICENSE
.github/workflows/        ci.yml, release-please.yml, devops-*.yml
```

The Makefile exposes `make fmt-check` (lint + validate-json + validate-yaml),
`make shellcheck`, `make hooks` (bootstrap + install lefthook), and `make setup`.
CI (`ci.yml`) validates Renovate JSON, lefthook/golangci YAML, shell scripts
(shellcheck), and workflows (actionlint + CodeQL); release-please cuts versioned
tags when `vars.RELEASE_PLEASE_ENABLED == 'true'`.

## License

MIT — see [`LICENSE`](LICENSE). Copyright (c) 2026 Felipe Fuhr.

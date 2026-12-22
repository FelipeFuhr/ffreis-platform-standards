.DEFAULT_GOAL := help
SHELL         := /usr/bin/env bash

# Multi-line Python validators are kept in exported variables so each recipe
# stays a single `python3 -c "$$VAR"` invocation. A bare multi-line
# `python3 -c "..."` recipe is split per-line by Make and fails with
# `unexpected EOF`; this idiom avoids .ONESHELL (which would mis-handle the
# @-prefixed, multi-line `setup` recipe).
define VALIDATE_JSON_PY
import json, glob, sys
files = sorted(['renovate.json'] + glob.glob('renovate/*.json') + glob.glob('flags/*.json') + glob.glob('metrics/*.json'))
failed = []
for f in files:
    try:
        json.load(open(f))
        print(f'  OK  {f}')
    except json.JSONDecodeError as e:
        print(f'  FAIL {f}: {e}')
        failed.append(f)
if failed:
    sys.exit(1)
print(f'All {len(files)} JSON configs valid.')
endef
export VALIDATE_JSON_PY

define VALIDATE_YAML_PY
import yaml, glob, sys
files = sorted(['lefthook.yml'] + glob.glob('lefthook/*.yml') + glob.glob('golangci/*.yml'))
failed = []
for f in files:
    try:
        yaml.safe_load(open(f))
        print(f'  OK  {f}')
    except yaml.YAMLError as e:
        print(f'  FAIL {f}: {e}')
        failed.append(f)
if failed:
    sys.exit(1)
print(f'All {len(files)} YAML configs valid.')
endef
export VALIDATE_YAML_PY

.PHONY: help test lint validate-json validate-yaml validate-flags validate-metrics \
        metric-coverage test-hooks \
        shellcheck fmt-check make-comments lint-instructions secrets-scan-staged \
        lefthook-bootstrap lefthook-install hooks setup

help: ## Show available targets
	@awk 'BEGIN {FS = ":.*##"} /^[a-zA-Z_-]+:.*##/ {printf "\033[36m%-22s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

lint: ## Lint workflow YAML with actionlint
	@command -v actionlint >/dev/null 2>&1 || { \
		echo "ERROR: actionlint not found. Install from https://github.com/rhysd/actionlint"; exit 1; }
	actionlint

validate-json: ## Validate renovate.json, renovate/*.json presets, and flags/*.json
	@python3 -c "$$VALIDATE_JSON_PY"

validate-yaml: ## Validate lefthook.yml and all lefthook/*.yml and golangci/*.yml files
	@python3 -c "$$VALIDATE_YAML_PY"

validate-flags: ## Validate a flags/flags.json against the canonical schema + quality vocabulary
	@if [ -f flags/flags.json ]; then \
	  python3 scripts/validate-flag-registry.py flags/flags.json; \
	else \
	  echo "  --   no flags/flags.json here — this repo DEFINES the registry schema rather"; \
	  echo "       than owning a registry. The validator's own behaviour lock runs in 'make test'."; \
	fi

metric-coverage: ## Report what a metric registry proves vs only claims (REGISTRY=... SCENARIOS=...)
	@if [ -z "$(REGISTRY)" ]; then \
	  echo "  usage: make metric-coverage REGISTRY=path/to/metrics.json [SCENARIOS=path/to/scenarios]"; \
	  echo "         this repo DEFINES the standard and owns no registry; point it at a consumer."; \
	else \
	  python3 scripts/metric-coverage-report.py "$(REGISTRY)" \
	    $(if $(SCENARIOS),--scenarios "$(SCENARIOS)",); \
	fi

validate-metrics: ## Validate a metrics/metrics.json against the canonical metric schema
	@if [ -f metrics/metrics.json ]; then \
	  python3 scripts/validate-metric-registry.py metrics/metrics.json; \
	else \
	  echo "  --   no metrics/metrics.json here — this repo DEFINES the registry schema rather"; \
	  echo "       than owning a registry. The validator's own behaviour lock runs in 'make test'."; \
	fi

test-hooks: ## Test the commit-msg conventional-commits pattern shipped in lefthook/base.yml
	@bash scripts/test-commit-msg-pattern.sh

make-comments: ## Audit THIS repo for make assignments whose inline # comment leaves trailing whitespace in the value
	@bash scripts/audit-make-inline-comments.sh

fmt-check: lint validate-json validate-yaml validate-flags validate-metrics test-hooks make-comments ## Run all local validation checks

lint-instructions: ## Verify the AGENTS.md rules/reference split hasn't silently dropped a rule
	@bash scripts/check-instructions.sh

test: ## Run the repo's behaviour locks (hermetic; stubs cargo)
	@bash scripts/mutation-diff-selftest.sh
	@bash scripts/binary-files-hook-selftest.sh
	@bash scripts/validate-flag-registry-selftest.sh
	@bash scripts/flagsgen-selftest.sh
	@bash scripts/validate-metric-registry-selftest.sh
	@bash scripts/metric-coverage-report-selftest.sh
	@bash scripts/gate-registries-selftest.sh
	@bash scripts/audit-make-inline-comments-selftest.sh
	@bash scripts/dev-gate-secret-selftest.sh

shellcheck: ## Lint shell scripts
	@if command -v shellcheck >/dev/null 2>&1; then \
	  find scripts/ -name '*.sh' -print0 | xargs -0 shellcheck -x; \
	else \
	  echo "shellcheck not found; skipping"; \
	fi

secrets-scan-staged: ## Scan staged files for secrets
	@command -v gitleaks >/dev/null 2>&1 || { \
		echo "ERROR: gitleaks not found. Install from https://github.com/gitleaks/gitleaks#installing"; exit 1; }
	gitleaks protect --staged --redact

lefthook-bootstrap: ## Download lefthook binary to .bin/
	bash ./scripts/bootstrap_lefthook.sh

lefthook-install: ## Install git hooks via lefthook
	.bin/lefthook install

hooks: lefthook-bootstrap lefthook-install ## Bootstrap and install all git hooks

setup: hooks ## Install hooks and verify required tools
	@command -v actionlint >/dev/null 2>&1 || { \
		echo ""; echo "ACTION REQUIRED: actionlint is not installed."; \
		echo "Install from https://github.com/rhysd/actionlint then re-run 'make setup'."; \
		echo ""; exit 1; }
	@command -v gitleaks >/dev/null 2>&1 || { \
		echo ""; echo "ACTION REQUIRED: gitleaks is not installed."; \
		echo "Install from https://github.com/gitleaks/gitleaks#installing then re-run 'make setup'."; \
		echo ""; exit 1; }
	@echo "Dev environment ready."

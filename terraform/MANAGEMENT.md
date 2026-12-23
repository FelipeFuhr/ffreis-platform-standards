# Terraform management contract

The fleet's answer to "who is allowed to move live infrastructure, and how".
Every repo holding a Terraform root stack is bound by this file. It is injected
into each workspace's generated `AGENTS.md` through the `ci:terraform`
capability, so a workspace cannot own a stack without seeing these boundaries.

## The tool

**Atlantis is retired.** Decided 2026-09-23 (`ffreis-project-templates` PR #109,
cut as v1.1.2) after confirming the server was never deployed —
`platform/ffreis-platform-atlantis` has had its only module commented out since
it was written, and no `atlantis plan`/`atlantis apply` comment exists anywhere
in the org's history. Every `atlantis.yaml` in the fleet was dead configuration
and has been deleted. Do not reintroduce one; a scaffolded `atlantis.yaml` is
how eight repos came to assert "**Atlantis** manages production applies on PR
merge" in their `AGENTS.md` for over a year while nothing applied anything.

What replaced it is two layers, and they are not interchangeable:

| Layer | What it is | Scope |
| --- | --- | --- |
| **Per-repo PR automation** | `devops/ffreis-workflows-terraform` reusable workflows (`tf-plan`, `tf-apply`, `tf-drift`, `tf-lint`, `tf-security`, `tf-cost`) wired into each repo as `terraform-plan.yml`, `terraform-apply-on-comment.yml`, `drift-detect-*.yml`, `check-resource-renames.yml` | one repo, one PR — **this is the Atlantis replacement** |
| **Fleet batch operator** | `platform/ffreis-platform-runner` (`plan-all`, `apply-all`, `validate`, `sync-template`) driven by `configs/repos.yaml` | many repos at once, from a workstation or container |

The runner does **not** replace the per-repo automation and must never be the
only path a stack has: it has no PR, no review gate and no audit trail. Use it
to answer "what would change across the whole fleet right now", and to find
stacks whose state has drifted from `main`.

## Credentials: who may apply what

The account is owned by `ws-platform`. Projects do **not** share its key.

| Principal | Role | May touch |
| --- | --- | --- |
| Platform (human/bootstrap) | `platform-admin` | the whole account — org, bootstrap, OIDC, shared-infra |
| A project's CI or operator | `<project>-deployer` (IAM path `/platform/`) | only that project's state prefix, and only resources in its own cost centres |

`platform/ffreis-platform-github-oidc` mints the deployer roles. Each one is:

- **Trusted** only for `repo:<owner>/<repo>:environment:<env>` (plus `pull_request` for
  plan) through the GitHub Actions OIDC provider — so another repo's workflow cannot
  assume it.
- **State-isolated by ARN**: its inline policy permits `s3:GetObject/PutObject/
  DeleteObject` on `<state-bucket>/<project>/*` only, `s3:ListBucket` under that prefix
  only, and DynamoDB lock items whose `LockID` matches that prefix. This is the hard
  boundary — petlook cannot read flemming's state, so it cannot even *plan* flemming's
  stack, let alone apply it.
- **Resource-bounded** by a per-project permissions boundary
  (`<project>-deployer-boundary`) that denies any action on a resource tagged with a
  different `CostCenter`, and any create that requests one.

Because that boundary is an IAM string comparison on a tag, `CostCenter` is an
authorization input and not merely a billing label: two stacks passing the same
`cost_center` can each act on the other's resources. That is sometimes the
correct arrangement — shared multi-tenant infrastructure genuinely shares a cost
centre — so it is a reviewed decision rather than a defect. The rules governing
what a cost centre may name, and the anti-values rejected outright, are in
[`TAGGING.md`](TAGGING.md).

### What the boundary does not cover

Both of the boundary's Deny statements are guarded by `Null ... = "false"`, i.e. they
only bite when the `CostCenter` tag is actually present. Without that guard a create
call — which has no resource tag yet — would be denied outright and the role could
create nothing. The cost is that an **untagged** resource is not protected by the
boundary. Two things close that gap:

1. The state isolation above, which is tag-independent and ARN-exact.
2. `default_tags` on the provider, which the `terraform-infra` template now emits, so
   every resource a conforming stack creates carries `CostCenter` at create time.

A stack that sets no `cost_center` gets **no boundary at all** rather than a vacuous
one, and `fleet-tf-management.py --check` fails on that state so it stays visible
([`TAGGING.md`](TAGGING.md) R4).

## The CLI: `tfctl`

One binary (`platform/ffreis-platform-cli`, `make build` → `bin/tfctl`), one descriptor
per project (`.tfproject.yaml`, generated). `tfctl` resolves the project from the
directory it runs in and assumes **only** that project's role.

```bash
cd platform/petlook-infra
tfctl whoami            # petlook · infra · managed · petlook-deployer
tfctl plan  --env prod
tfctl apply --env prod
```

There is deliberately no `--role` flag, no `TFCTL_ROLE` variable and no project override:
acting as another project requires standing in that project's repo. `destroy` is
deliberately absent — `terraform destroy` and `make destroy` are denied fleet-wide.

### The rescue path: `--as-platform`

The boundary has one hole it cannot close by itself. **Each project's deployer roles are
declared in that project's own stack**, so when a role's trust policy is wrong, the role
that would fix it is the role that cannot be assumed. The project is locked out of its
own repair.

`ffreis-platform-dashboard-infra` is in that state as of 2026-12-22: `origin/main`
declares `repo:ffreis-org/ffreis-platform-dashboard-infra:*` while the live
`ffreis-dashboard-prod-terraform-{plan,apply}` roles still trust `repo:FelipeFuhr/...`.
Its own CI can assume neither role, and the pending apply that carries the fix can only
be run by the account owner.

Platform holds that key, and `--as-platform` is how it spends it:

```bash
cd platform/ffreis-platform-dashboard-infra
AWS_PROFILE=ffreis-platform tfctl plan  --env prod --as-platform
AWS_PROFILE=ffreis-platform tfctl apply --env prod --as-platform
```

No project role is assumed; the ambient profile credentials are used directly and every
invocation prints to stderr which project it touched, which role it skipped, and who it
ran as. `--account-id` is not required — no project role ARN is built on this path.

It is **refused** where it would not be a rescue:

- **in CI** — the job holds this project's OIDC role and nothing else, so there is no
  account key to spend and nothing to rescue from inside the locked-out repo;
- **from a `*-terraform-plan` / `*-terraform-apply` caller** — that is an ordinary scoped
  session, and printing the platform banner over it would teach operators the banner
  means nothing.

Use it to repair a project that cannot operate its own stack, and then stop. A project
that *can* assume its own role must go through it — which is what every other `tfctl`
invocation does.

**Why one binary rather than one per repo.** The fleet tried per-repo CLIs and 8 of 12
infra repos ended up shipping a byte-identical 121-LOC cobra scaffold whose
`plan`/`apply`/`nuke` were `fmt.Printf` no-ops that exited 0 — `make go-apply` compiled,
printed a line, applied nothing, and two repos' `AGENTS.md` told agents to use it
*instead of* terraform. The 2026-09-23 response was to delete the CLI from the template
(templates #86/#109), which removed the ceremony and the capability together. One real
binary plus N descriptors keeps the capability and cannot rot into N stubs.

Before `tfctl`, `ffreis-platform-cli`'s only auth path was `auth.AssumeAdminRole`, which
assumes `platform-admin` — so every project CLI built on the toolkit held the account's
own key. `auth.AssumeProjectRole` is the scoped counterpart; `AssumeAdminRole` remains
correct for platform's own stacks and wrong for everything else.

## Onboarding a project

A new infra repo is not onboarded until its deployer role is minted. See `/onboard`
Step 6b. In short: scaffold (emits `.tfproject.yaml` + `default_tags`) →
`fleet-tf-management.py --sync-oidc` → platform plans and applies
`ffreis-platform-github-oidc` → `tfctl whoami` in the new repo names the new role →
`fleet-tf-management.py --check` is quiet.

## Tiers

A repo's tier is **derived from the workflow files on disk**, never declared by
hand — `quality-kit/scripts/fleet-tf-management.py` computes it and writes it
into each repo's `AGENTS.md` as a generated block. A tier therefore cannot be
aspirational.

### `managed` — plan on PR, apply by comment, drift watched

Requires all of: `terraform-plan.yml`, `terraform-apply-on-comment.yml`,
a `drift-detect-*.yml` cron, and an AWS OIDC deploy role the apply workflow can
actually assume.

Boundary: **a merged PR does not apply.** A CODEOWNER comments `/apply <env>`
and the workflow applies against the PR's head SHA.

Note on enforcement: `.claude/settings.json` has **no** deny rule for
`terraform apply` or `make apply` — 0 deny rules at workspace level, 21 at user
level covering `destroy`, prod S3/Lambda/DynamoDB deletion, deployer dispatches and
force-pushes. So the PR-comment path is convention, not a mechanical block. What IS
mechanical is the credential scoping above: a local apply still runs as that
project's deployer role and still cannot reach another project's state.

### `ci-plan-only` — plan runs, nothing applies

A `terraform-plan`/`terraform-apply` workflow exists but there is no
comment-apply and no drift-detect. Most of the fleet sits here.

Boundary: **assume an un-applied backlog.** A merged Terraform change in one of
these repos has not reached AWS. Before believing it is in effect, run
`make plan ENV=<env>` and read it — an empty plan is the only proof. A comment
claiming behaviour is "live" is a claim about intent. (This is not theoretical:
`ffreis-forma-infra` carried a merged, reviewed, correct language-routing fix
whose own first line read "lang routing is now live"; it was not, and one
`make apply ENV=dev` produced `0 added, 15 changed, 0 destroyed`.)

A long-unapplied stack also bundles unrelated code deploys into any apply —
`s3_object_version = data.aws_s3_object.<x>_zip.version_id` is read at plan
time, so an apply picks up whatever the lambdas repo last published. Plan before
assuming your change is the only change.

### `unmanaged` — local apply only

No Terraform CI at all. Everything above applies, with no plan on the PR either.

## Promotion: `ci-plan-only` → `managed`

In this order. Do not skip step 1.

1. **Create the AWS OIDC deploy role** scoped to
   `repo:<owner>/<repo>:environment:<env>`. Enabling an apply workflow before
   the role exists produces a workflow that cannot assume anything — a
   fake-green path, worse than no workflow.
2. Add `terraform-apply-on-comment.yml` (pinned to a `ffreis-workflows-terraform`
   SHA, not `@main`), gated on the commenter being a CODEOWNER.
3. Add `drift-detect-<env>.yml` as a daily cron that opens a `drift-detect`
   labelled issue on a non-empty plan.
4. Add `check-resource-renames.yml` — a PR-time grep that warns when a resource
   block is removed with no matching `moved {}`. This catches the
   destroy-then-recreate mistake behind most drift incidents.
5. Add `apply_heartbeat.tf` recording the applied git SHA as an output, and a
   `make check-staleness` target that fails a plan when state is more than
   `STALENESS_THRESHOLD` (default 5) commits behind.
6. Set `prevent_destroy = true` on every bucket, table and queue holding live
   data.
7. CODEOWNERS must require review on `infra/`, `envs/`, `Makefile`, `.github/`.
8. Re-run `fleet-tf-management.py --sync-agents --sync-runner`; the tier flips
   on its own once the files are there.

Known gaps in step 5 as written today: `check-staleness` attests that an apply
was *attempted*, never that it finished, and it compares against local `HEAD`
with no `origin/main` awareness. Treat a passing staleness gate accordingly.

## Boundaries by workspace

`ws-platform` owns the contract, the shared workflows' wiring, and every stack
under `platform/` that is not a product edge. A product workspace owns its own
`*-infra` stack and may change it freely **within** this contract — it may not
invent a different apply path, re-add `atlantis.yaml`, or enable an apply
workflow without the OIDC role from step 1. Changes to the contract itself, to
`devops/ffreis-workflows-terraform`, or to the runner's fleet config are
upstream-first through `ws-platform`.

## Stack layout

The descriptor is authoritative. `.tfproject.yaml` names where a repo's root
module lives, every tool reads it from there, and **no tool may hardcode a
directory name**. `tfctl` already works this way — it reads the root from the
descriptor and refuses one that does not exist on disk
(`pkg/project/project.go`). The directory name is a label, not a contract.

### The one invariant: `envs/` is the root module's sibling

```
<root>/                     # the Terraform root module
<root>/../envs/<env>/backend.hcl
<root>/../envs/<env>/terraform.tfvars
```

This is already what every Makefile and CI caller in the fleet passes as
`-backend-config=../envs/<env>/backend.hcl` — the `../` is relative to the root
module. Measured across all 30 stacks on 2026-12-23: it holds **30/30**.

Do not read `envs/` as a repo-top fixture. For the 29 depth-1 stacks the root's
sibling *is* the repo top, so the two coincide and a wrong rule passes
everywhere but one repo — which is exactly how the fleet inventory shipped with
the repo-top assumption and reported `ffreis-platform-org` as having no state
location at all (quality-kit #170). `_read_backends` is the authority for the
state prefix a deployer role may read and lock, so a stack whose backends come
back empty cannot have its role scoped.

### Depth is free

A root may sit at any depth. `ffreis-platform-org` is rooted at
`terraform/stack` because it is a polyglot Go + Terraform repo and the Terraform
has to stay clear of the Go module layout (`cmd/`, `internal/`, `go.mod`,
`lambda/`); its envs are therefore at `terraform/envs`. That is correct, not
drift. Any rule that forbids it is a rule against polyglot repos.

### The name, for new repos only

**`infra/`.** The copier template `ffreis-project-templates` emits it
(renamed from `stack/` in its #109, which also retired Atlantis), and petlook —
the fleet's only proven-green `managed` stack — uses it.

As measured at `origin/main` on 2026-12-23: 15 `infra/`, 14 `stack/`, 1
`terraform/stack`. Note that **`ffreis-platform-project-template` is a different
repo from `ffreis-project-templates`**, still uses `stack/`, and is not the
active scaffolder — do not read a convention off it.

**Never rename an existing root directory for consistency.** The name is inert;
a rename costs every open branch in that repo a conflict and buys nothing. The
14 `stack/` repos stay `stack/` forever unless they are already being
restructured for another reason.

### Multiple roots

`.tfproject.yaml` accepts a list, so one repo may hold several independently
applied roots:

```yaml
roots:
  - dir: infra            # required, relative to the repo root
    envs_dir: envs        # optional; defaults to the SIBLING of dir
    name: main            # optional; defaults to dir. Selects the root on the CLI.
```

`stack: infra` is the single-root sugar and is exactly equivalent to
`roots: [{dir: infra}]`. All 30 descriptors use it today and it stays supported;
declaring both keys is an error. A tool that needs one root from a multi-root
repo must select it by name — none may silently pick the first.

Roles and cost centres stay **project-level**, not per-root: a deployer role is
scoped to `<state-bucket>/<project>/*`, which already covers every root in that
project.

`backend.local.hcl` and `fetched.auto.tfvars.json` are gitignored and generated
by `platform-bootstrap fetch` at plan/apply time. They are written relative to
the root module, so running `make fetch` from the wrong directory leaves a stray
`envs/<env>/fetched.auto.tfvars.json` beside the repo root —
`ffreis-platform-org` has one. It is gitignored and harmless; delete it.

## Go CLI wrappers

8 of 12 infra repos ship an identical 121-LOC cobra scaffold whose `plan`/
`apply`/`nuke` are `fmt.Printf` no-ops that exit 0. Only `ffreis-flemming-infra`,
`platform/ffreis-platform-org` and `platform/ffreis-platform-shared-infra` have
CLIs that shell out to Terraform. Before recommending any `make go-*` target,
grep the repo's `cmd/` and `internal/` for `exec.Command|tfexec\.` — zero hits
means raw `terraform -chdir=<dir>` or the plain `make plan`/`make apply` targets
are the only real path. Never report a `go-apply` exit-0 as a successful apply.
New infra repos get no Go CLI wrapper (`ffreis-project-templates` #86).

## Enforcement

`quality-kit/scripts/fleet-tf-management.py --check` fails on: a surviving
`atlantis.yaml`; a `tf_working_dir` that does not exist on disk; a stack with no
`envs/`; an apply workflow with no plan workflow; a stale or missing
`tf-management` block in a repo's `AGENTS.md`; a `configs/repos.yaml` that
has drifted from disk; and the tagging invariants in [`TAGGING.md`](TAGGING.md)
— an anti-value such as `engineering`, or no `cost_center` at all. It additionally
*warns*, without failing, on a cost centre shared by two stacks and on a
`project`/`cost_center` mismatch. `ws audit` runs the same check under
`terraform-management`, so a new stack that skips registration is a FAIL at the
next session start rather than a discovery months later.

# Terraform tagging standard

The fleet's answer to "what must every AWS resource carry, and which of those
tags is load-bearing". Companion to [`MANAGEMENT.md`](MANAGEMENT.md), which says
who may move infrastructure; this file says how that infrastructure must be
labelled so the boundary in `MANAGEMENT.md` can tell one project's resources
from another's.

Every repo holding a Terraform root stack is bound by this file.

## The implementation already exists

`modules/tagging` in `platform/ffreis-platform-terraform-modules` is the single
source of truth for tag *keys* and *shape*. Call it once per root module, pass
its `tags` output to the provider's `default_tags`, and forward
`module.tags.tags` to every nested module:

```hcl
module "tags" {
  source = "git::https://github.com/FelipeFuhr/ffreis-platform-terraform-modules.git//modules/tagging?ref=v2.17.1"

  project           = var.project_name   # see R3
  environment       = var.environment    # dev | prod (validated by the module)
  stack             = "petlook"
  layer             = "petlook-infra"
  terraform_repo    = "petlook-infra"
  terraform_root    = "infra"
  terraform_version = "1.9.8"
  cost_center       = "petlook"          # see R1, R2 — the load-bearing one
  domain            = "petlook.app"
  lifecycle_state   = var.environment == "prod" ? "production" : "development"
  fixed_cost_tier   = "low"
}

provider "aws" {
  default_tags { tags = module.tags.tags }
}
```

The module's inputs are its own documentation — `project`, `environment`,
`stack`, `layer`, `terraform_repo`, `terraform_root`, `terraform_version`,
`cost_center`, `owner`, `managed_by`, `repository`, `compliance_framework`,
`data_classification`, `backup_policy`, `lifecycle_state`, `fixed_cost_tier`,
`domain`, `additional_tags` — and `environment`, `data_classification`,
`lifecycle_state`, `fixed_cost_tier` and `domain` each carry a `validation`
block, so the module rejects a bad value at plan time without this document's
help.

**This file exists for the rules the module cannot check**, because they are
properties of the *fleet* rather than of one call: no module can see what the
other 29 stacks passed. Those are the rules below, enforced by
`quality-kit/scripts/fleet-tf-management.py --check`.

## Why `cost_center` is the load-bearing tag

Per-product budget visibility is the reason the tag was introduced. It is no
longer the only reason it is mandatory. `cost_center` became an **authorization
input** the day the deployer boundary was written against it:

> **Resource-bounded** by a per-project permissions boundary
> (`<project>-deployer-boundary`) that denies any action on a resource tagged
> with a different `CostCenter`, and any create that requests one.
> — [`MANAGEMENT.md`](MANAGEMENT.md), "Credentials: who may apply what"

`CostCenter` was chosen over `Project` for that boundary deliberately: it is the
one tag the tagging module makes mandatory (no default), and therefore the one
every real stack already sets, so a boundary written against it binds to
resources that exist today.

The boundary is an IAM string comparison on that tag, so its reach follows the
tag mechanically:

- Project A's deployer may act on resources tagged `CostCenter=A`.
- Project B's deployer may act on resources tagged `CostCenter=B`.
- If A and B both pass `cost_center = "X"`, **both roles may act on both
  stacks' resources.** State isolation still prevents either from *planning* the
  other's stack, but nothing prevents a resource-level call.

That last bullet is a real consequence and the reason a shared value must always
be a deliberate, stated choice. It is **not**, on its own, a defect — see R1.

## R1 — `cost_center` names who the spend is attributable to (INVARIANT, warned not failed)

**For a single-product stack, that is the product. For shared multi-tenant
infrastructure, it is the shared centre.** Both are correct uses of the tag.

A shared value is what a shared cost centre is *for*. `ffreis-media-infra` says
so in the code, directly above its tagging module:

> `cost_center` is `"platform"`, not a product name: this service is
> deliberately multi-tenant (courses is only its first tenant), so charging it
> to any single product would misattribute spend the moment a second tenant
> appears. This follows `ffreis-platform-shared-infra`, which uses `"platform"`
> for the same reason.

Charging a multi-tenant service to its first tenant would make the cost data
*worse*. So there is no uniqueness rule here, and a gate that enforced one would
fail stacks that are all correct — and invite a "fix" that damages both the
billing data and, by splitting a shared boundary, nothing of security value.

**The defect this rule describes is a product stack silently adopting a shared
centre with no stated reason** — not two stacks sharing a value.

That distinction cannot be derived from the value alone. Whether `platform` is
right for a given stack depends on whether that stack is shared infrastructure,
which only the stack can say. So the gate **does not fail** on a shared value.
It emits a WARNING naming every participant in the sharing set and whether each
one states a reason, and a human decides. An unexplained adoption is a lead, not
a verdict.

### The current `platform` sharing set

| Stack | Standing |
| --- | --- |
| `platform/ffreis-platform-shared-infra` | **sanctioned owner** of the value — platform's pooled, non-attributable spend |
| `platform/ffreis-media-infra` | **rationale stated in code** (quoted above) — deliberately multi-tenant |
| `platform/ffreis-ci-runners-infra` | fleet-wide CI capacity with no per-product attribution available — `layer = "platform-ci-runners"` says so, but **no comment states the cost-centre reason** |
| `platform/ffreis-platform-org` | the org/bootstrap stack, `layer = "bootstrap"` — **no comment states the reason** |

For the latter two the remedy is a comment, not a value change. Adding the
rationale is what converts a warning into a recorded decision; changing the
value would misattribute genuinely shared spend.

## R2 — No anti-values (INVARIANT, fails)

A `cost_center` must name something **billable** — a product, or a shared pool
of infrastructure. It must never name an organisation, a team or a department,
and must never be a placeholder. These fail:

| Anti-value | Why |
| --- | --- |
| `engineering` | the tagging module's own documented anti-example, verbatim: *"Do NOT use a single shared value (e.g. 'engineering') — it defeats the point of per-product budget visibility."* It attributes spend to a team rather than to anything billable |
| `shared` | names the sharing, not the owner. `platform` is the fleet's real shared centre and is a legitimate value (R1); `shared` identifies nothing |
| `infra`, `infrastructure`, `devops`, `ops`, `sre`, `team`, `general`, `default`, `misc`, `common`, `unassigned`, `tbd`, `todo` | team names and placeholders — a cost centre that answers "whose spend is this?" with "someone's" |

Note what is **not** on this list: `platform`. An earlier draft of this standard
rejected `platform` for any stack other than shared-infra's own. That rule was
wrong and is withdrawn — see R1.

These are anti-values **in every declaration surface**, not only in the value the
tagging module receives. `platform/ffreis-flemming-infra` is why, and it is also
a caution about how to report it:

- `infra/main.tf` passes the hardcoded `cost_center = "flemming"` to the tagging
  module, so flemming's **live tag and boundary are sound**;
- `envs/prod/terraform.tfvars` sets `cost_center = "engineering"`, and
  `infra/variables.tf` defaults `var.cost_center` to the same;
- `var.cost_center` is never consumed, so today the `engineering` is dead config.

Dead config is exactly how an anti-value arrives: the variable is declared,
validated, documented in `infra/README.md`, and one obvious refactor — wiring it
up the way every other stack passes `project` — away from being live. So the
gate reports an anti-value found anywhere in the stack's `*.tf` or its
`envs/*/*.tfvars`, names the file, and says whether the value is applied or only
declared. Reporting "flemming uses engineering" flatly would be false.

**Where flemming's came from:** `ffreis-platform-project-template`'s
`stack/variables.tf` declares `variable "cost_center"` with
`default = "engineering"`, and flemming's `infra/variables.tf` is that block
verbatim — same description, same default, same `validation`. The anti-value was
not chosen by any stack; it was *inherited from the scaffold*, which is the
clearest possible argument for R4 and R2 covering the template even though it is
not deployable. Fixing the template is what stops the next stack being born with
it.

## R3 — `project == cost_center == stack == the bare product slug` (DEFAULT, warned not failed)

The expected shape for a **single-product** stack. A divergence is a WARNING.
Nothing breaks when it is violated — no boundary widens, no role gains reach.
It is a readability and grepability property: when the three agree, a
`CostCenter` value in a Cost Explorer report, a tag on a live resource, a state
prefix and a repo name are all the same string, and nobody maintains a
translation table.

Eighteen of the fleet's thirty root stacks conform exactly today: `editify`,
`flowgraph`, `forma`, `paysim`, `urbs`, `markforge`, `casaboa`, `arcade`,
`cadence`, `flemming`, `foundry`, `gitgate`, `koe`, `ml`, `ondemoro`,
`uxstoryteller`, `knowalchemy`, `petlook`. (`ffreis-website-infra` conforms with
`ffreis-website` as the slug for all three.)

The bare product slug means exactly that: `petlook`, not `ffreis-petlook`, not
`petlook-infra`. Repo names carry the `ffreis-`/`-infra` affixes; tags do not.

R3 does not apply to a stack whose `cost_center` is a shared centre — there the
whole point is that `project` and `cost_center` name different things.

### The sanctioned exception: `ffreis-platform-shared-infra`

`platform/ffreis-platform-shared-infra` sets `project_name =
"platform-shared-infra"` against `cost_center = "platform"`, and **this is
correct, not debt.** The two strings name two different things and both are
accurate:

- the *project* genuinely is shared-infra — one stack among several that
  platform owns, distinct from `platform-org` or `platform-github-oidc`;
- the *cost centre* genuinely is platform's shared spend — pooled
  infrastructure not attributable to any one product.

Renaming `project_name` here would additionally rename live IAM roles, so the
mismatch is deliberately retained. Recording it as sanctioned is the point of
this section: an undocumented exception reads as unpaid debt and gets
"corrected" by the next person who notices it.

### Open R3 warnings

| Stack | `project` | `cost_center` | Note |
| --- | --- | --- | --- |
| `platform/ffreis-platform-dashboard-infra` | `ffreis-dashboard` | `dashboard` | the `ffreis-` affix R3 excludes |
| `platform/ffreis-seo-infra` | `ffreis-seo` | `seo` | fix open in that repo's PR #6, **unmerged** — the gate reads `origin/main`, so a pending PR does not clear a finding |

## R4 — `cost_center` must be set (INVARIANT, fails)

A stack that passes no `cost_center` gets **no boundary at all** rather than a
vacuous one — `MANAGEMENT.md`'s "What the boundary does not cover" explains why
both Deny statements are guarded by `Null ... = "false"`. Such a stack cannot be
attributed and cannot be boundary-scoped, so minting a deployer role for it
hands out an unbounded role.

Four stacks declare none at `origin/main`:

| Stack | Note |
| --- | --- |
| `platform/ffreis-platform-github-oidc` | the role-minting layer itself, and a prerequisite for its own role |
| `platform/heavy-heater-infra` | ownership unresolved — belongs to no plan |
| `platform/ffreis-platform-project-template` | **the scaffold.** Not deployable, but every stack generated from it starts unattributable, so the omission propagates. It also carries R2's `engineering` default |
| `platform/ffreis-platform-atlantis` | the retired Atlantis stack — **not reported by the gate.** Its only module has been commented out since it was written, it owns no resources to attribute and mints no role, so the finding could never be cleared and would be permanent noise |

`ffreis-home-infra` is sometimes listed with these. It should not be: it holds
no Terraform at all (Ansible, `cloud-init` and a `Vagrantfile`; zero `*.tf`,
`*.tfvars` or `*.hcl` at `origin/main`), so it is not a root stack, has no
deployer role and no boundary to scope. It cannot be a finding of this standard.

## R5 — A value with a rationale comment is a decision, not drift

**Anything sweeping the fleet for tag divergence must read the comment around a
value before reporting it, and a reviewer must not strip a rationale when
changing a value.**

This rule is here because converting an explanation into a finding is the single
most common failure mode of work on these tags. Four separate readers did it on
three different files in one evening — twice by the session coordinating this
standard, once by an external auditor, once by a briefed subagent. In each case
the code said why it was the way it was, and the reader reported it as drift
anyway. The near-miss worth recording: a uniqueness rule for `cost_center` was
drafted, briefed and almost implemented, which would have failed three correct
stacks and "fixed" `ffreis-media-infra` into misattributing multi-tenant spend.

Two obligations follow, and they pull in opposite directions by design:

1. **When extracting a value, strip comments first.** A commented-out
   `cost_center = "x"` is documentation; read as configuration it puts a value
   into a generated descriptor, and hence a deployer boundary, that no resource
   carries. `ffreis-platform-shared-infra/stack/go-build-cache.tf` is the
   standing example: its header lists three *unapplied* remediation options —
   one a prefix wildcard — above a live 34-entry enumeration. Read as policy,
   that comment excuses the whole file.
2. **When judging a value, read the comment.** The same comment that must never
   be mistaken for configuration is often the only place the decision is
   recorded. Stripping it from the judgement is how `ffreis-media-infra` becomes
   a finding.

So: comments are not policy, and comments are not noise. A sweeper extracts from
the stripped body and judges against the unstripped one.

For an author, the practical form of this rule is: **if your value is not the
obvious one, say why in a comment next to it, naming `cost_center`.** That is
what the gate looks for, and it is what turns a recurring warning into a
recorded decision. `ffreis-media-infra` has it; `ffreis-ci-runners-infra` and
`ffreis-platform-org` do not, which is the only reason they still warn.

## Enforcement

`quality-kit/scripts/fleet-tf-management.py --check` **fails** on R2 and R4, and
**warns** on R1 and R3. `ws audit` runs the same check under
`terraform-management`, so a new stack that sets no cost centre is a FAIL at the
next session start rather than a discovery months later.

Four properties of how the check reads the fleet are load-bearing, and a
re-implementation that drops any of them reports the opposite of the truth:

1. **It reads `origin/main` through `git show`, never the working tree.** Every
   checkout in this fleet is routinely on a feature branch or behind, and a
   filesystem walk also double-counts: `ffreis-markforge-infra` greps as 18 hits
   for 2 real locations because `.claude/worktrees/agent-*/` duplicates every
   file. A gate that reads `origin/main` is immune to both.
2. **It strips whole-line `#` and `//` comments before matching a value, and
   reads them again when judging one** — R5, in both directions.
3. **It reads both `*.tf` and `envs/*/*.tfvars`, with alignment whitespace
   tolerated.** `cost_center` appears inline in `*.tf` for every stack that
   currently applies one (`ffreis-seo-infra/stack/main.tf` hardcodes
   `cost_center = "seo"`), and in tfvars for the dead-config cases R2 describes
   (`cost_center          = "engineering"`). A reader handling one surface
   misses flemming entirely.
4. **R1 is evaluated across the whole fleet at once, never one repo at a time.**
   A collision is invisible to a per-repo check by construction. The gate
   collects every stack's value first, then reports each sharing set naming
   *all* its participants — otherwise it blames whichever stack it happened to
   read second, and cannot tell the sanctioned owner from an adopter.

The gate reports what a stack **applies** (the literal reaching the tagging
module, with `var.x` resolved per environment) separately from what it
**declares** (every surface a human reads). R1, R3 and R4 judge the applied
value, because that is what the boundary compares. R2 judges the whole
declaration surface, because an anti-value in a variable default is one refactor
from being applied.

## Remediating a cost centre

Changing a live stack's `cost_center` re-tags every resource it owns and
re-scopes its boundary. Do them **one stack at a time**, never two in parallel —
two at once makes a failure ambiguous — and in each PR state the boundary
consequence, not just the string change.

Before changing any value, establish which rule is in play. R2 and R4 are
failures and the value is wrong. **R1 and R3 are warnings, and the usual remedy
for an R1 warning is a comment, not a new value.** Read the plan before the
first one.

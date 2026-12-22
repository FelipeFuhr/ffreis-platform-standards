**The account belongs to `ws-platform`. Your workspace does not share its key.**

| Principal | Role | Reach |
| --- | --- | --- |
| Platform | `platform-admin` | whole account — org, bootstrap, OIDC, shared-infra |
| Your project | `<project>-deployer` (IAM path `/platform/`) | that project's state prefix and its own cost centres, nothing else |

Each project's role is minted by `platform/ffreis-platform-github-oidc`, trusted only
for `repo:<owner>/<repo>:environment:<env>`, and **state-isolated by ARN**: it may read
and lock only `<state-bucket>/<project>/*`. petlook cannot read flemming's state, so it
cannot even *plan* flemming's stack. A per-project permissions boundary additionally
denies any action on a resource tagged with a different `CostCenter`.

## Operating your stack

One binary, `tfctl` (`platform/ffreis-platform-cli`, `make build` → `bin/tfctl`). It
reads `.tfproject.yaml` from the directory you run it in and assumes **only** that
project's role. No `--role` flag exists — to act as another project you must stand in
that project's repo.

```bash
cd <your-infra-repo>
tfctl whoami            # ALWAYS first: names the project, tier and role governing here
tfctl plan  --env dev
tfctl apply --env dev
```

`/tf` is the skill wrapper. `destroy` is deliberately absent; `terraform destroy` and
`make destroy` are denied fleet-wide.

## When you cannot operate your own stack

Your deployer roles are declared in **your own** stack. So if a role's trust policy is
wrong, the role that would fix it is the role you cannot assume — you are locked out of
your own repair, and no amount of correct code in your repo changes that.

Do not work around it with raw `terraform` and a borrowed profile. Say so, and ask
`ws-platform`: platform holds the account key and `tfctl --as-platform` is the sanctioned
rescue. Platform runs it from **your** repo, so the blast radius is still your stack:

```bash
cd <your-infra-repo>
tfctl whoami --verify            # first: shows which of your roles are absent or untrusted
```

`--verify` reports four distinct outcomes per role — assumable, exists-but-not-assumable,
absent, or unreadable — because `AccessDenied` alone cannot tell an absent role from an
untrusted one. If it says your roles are absent or untrusted, that is the signal to
escalate rather than to retry with different credentials.

## What you own, and what is upstream

You own your `*-infra` stack and may change it freely *within* this contract. You may
**not**: invent a different apply path, re-add `atlantis.yaml` (retired 2026-09-23, no
server ever existed), hand-edit a generated `.tfproject.yaml`, enable an apply workflow
before its deploy role exists, or widen `cost_center` to a shared value — that last one
would let your role mutate every other stack billing to the same centre.

Upstream-first through `ws-platform`: this contract, `devops/ffreis-workflows-terraform`,
the role registry in `ffreis-platform-github-oidc`, and `ffreis-platform-cli`.

## Before you trust anything

Each repo's `AGENTS.md` carries a generated `tf-management` block naming its **tier**,
derived from the workflow files on disk so it cannot be aspirational:

- `managed` — plan on the PR, apply via a CODEOWNER's `/apply <env>` comment, drift cron.
- `ci-plan-only` — **a merged PR applies nothing.** Most of the fleet. Prove a change is
  live with `tfctl plan`; an empty plan is the only proof.
- `unmanaged` — no Terraform CI at all; local apply only.

Full contract, tier definitions and the promotion checklist:
`platform/ffreis-platform-standards/terraform/MANAGEMENT.md`.
Inventory, tiers and the drift gate: `quality-kit/scripts/fleet-tf-management.py --check`.

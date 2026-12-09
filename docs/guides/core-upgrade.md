# Guide: Upgrading an Instance's Core (`biffo core`)

`biffo core` pulls improvements from the Biffo template into a repo you already scaffolded — the FastAPI Core API, the shared Terraform modules, the CI workflows, the CLI — **without a teardown and without hand-copying files**. It three-way-merges the template-owned files, preserving your local edits where they don't collide, and proposes the result as a **pull request** that your instance's own CI deploys on merge.

For the design rationale (why a PR-based sync rather than a package or a submodule), see [ADR-0006](../ADR/0006-core-upgrade-and-template-sync.md).

## The three commands

| Command                        | What it does                                                              |
| ------------------------------ | ------------------------------------------------------------------------- |
| `biffo core status`            | Reports your instance's core version vs the latest, read-only             |
| `biffo core diff`              | Lists the template-owned files an upgrade would change, read-only         |
| `biffo core upgrade [--apply]` | Three-way-merges those files; with `--apply`, opens a PR on your instance |

`status` and `diff` never write anything. `upgrade` without `--apply` is a dry run (it prints the plan); only `--apply` creates a branch and a PR — and even then it never pushes to a protected branch or touches infrastructure.

A release that changes no file your instance carries (a CLI-only release, say) is still an upgrade: `--apply` advances the version in `biffo.core.json`, because `scripts/biffo.sh` runs the CLI at that version.

## Core versioning

Two things track versions, and they mean different things:

| Where             | Meaning                                                                 | Who owns it                                                         |
| ----------------- | ----------------------------------------------------------------------- | ------------------------------------------------------------------- |
| `core-v*` tags    | the version the **template emits** — the highest tag is its current one | the template; **never pushed into an instance's tag namespace**     |
| `biffo.core.json` | the version your instance **received** (scaffolded from / upgraded to)  | your instance; also the marker that says "this repo is an instance" |

No file names the template's version: it is derived on merge from the highest `core-v*` tag and the type of the change being released. Your instance's version is whatever `biffo.core.json` records, which is what `status`, `diff` and `upgrade` read. An instance scaffolded before that record existed may still carry an inherited `core.version` file, which is used only as a fallback — **`biffo core upgrade` deliberately leaves that file alone** (it is not listed as template-owned in `core-manifest.json`), so if your project has repurposed it for its own release lineage, an upgrade will not touch or regress it.

For the same reason, the `Core Version Tag` workflow (which tags `core-v<version>` on the template) skips itself in an instance, detected by the presence of `biffo.core.json` — it will not push template version tags into your tag namespace.

An upgrade bumps `biffo.core.json` in the same PR. Instances scaffolded before versioning existed won't have `biffo.core.json` yet — the first `upgrade` creates it (see the note at the end).

## What gets touched (and what never does)

Ownership is declared in the template's `core-manifest.json`. Only **template-owned** paths are ever changed:

- **Template-owned:** `services/api/`, `services/_template/`, `modules/`, `packages/`, `cli/`, `.github/`, `scripts/`, `docs/guides/` (these guides), and root tooling configs.
- **Left alone (user-owned):** your plugins under `services/<name>/` (first-party plugins under `services/_plugins/` _are_ carried — see ADR-0003), `infra/environments/`, `apps/`, `db/`, `docs/ADR/` (your own decision record), `services/api/migrations/versions/` (your Alembic chain), and your config files.

On any ambiguity, user-owned wins — the upgrade is fail-closed and never touches a path it isn't sure the template owns.

**The first upgrade after `docs/guides/` became template-owned:** a guide you never edited (identical to the template's copy at your current core version) is updated to the target version as `take-theirs`. A guide that differs from both that copy and the target version, or that has no copy at your current version and differs from the target, is reported as an `add-conflict`. `--apply` then needs `--allow-conflicts`, and the PR carries the target version of that file (no conflict markers). Check the diff for any local text you want to keep, and move it outside `docs/guides/`.

### The boundary is guarded at commit time, not just at upgrade time

Declaring the boundary does not stop you crossing it. The drift that makes upgrades painful arrives as ordinary commits editing a template-owned path in your instance — each harmless on the day, each a merge conflict months later. One instance took 98 such commits over six months; the upgrade that finally closed the gap was 316 changes with 41 conflict hunks, one of which would have run `CREATE TABLE` against a live database.

So the same ownership rule runs as a guard:

- **`.husky/commit-msg`** — refuses the commit, naming the paths.
- **CI, on every PR** — the same check, which `--no-verify` cannot skip.

It is inert in `biffo-template` itself, where changing these paths is the entire point.

Five ways past, in order of preference:

1. **Put the change in a user-owned path.** Usually the right answer.
2. **Make it upstream** in `biffo-template` and take it with `biffo core upgrade`. The answer whenever the change is genuinely core.
3. **A `Core-Convergence:` trailer**, when the change REMOVES divergence — reverting a template-owned file to the template's own content, or deleting one the template no longer ships:

   ```
   Core-Convergence: <what this reverts toward the template>
   ```

   The guard cannot see file content (it runs in a commit hook with no template checkout), so it cannot tell a revert-toward-template from any other edit. This trailer says so explicitly, and is kept **distinct from `Core-Divergence:`** so a convergence never reads as drift to chase later — it is drift being removed, not added.

4. **A `Core-Divergence:` trailer** in the commit message, when the instance genuinely must differ:

   ```
   Core-Divergence: <why this instance must differ from the template>
   ```

   The commit is allowed and the exception lands in history rather than being argued about later. Raise an upstream issue alongside it.

5. **A warn-only prefix in `biffo.divergence.json`**, for a boundary you knowingly sit astride while an upstream fix is pending:

   ```json
   {
     "warnOnly": [
       {
         "prefix": "apps/portal/",
         "reason": "product UI predates the boundary widening in core 0.41.18",
         "upstream": "keiranholloway/biffo-template#360"
       }
     ]
   }
   ```

   Such paths warn instead of blocking. `upstream` is required: an entry with no issue to close it is permanent drift wearing a temporary label. Keep the list short — every entry is a standing admission that something will conflict at your next upgrade.

A core-upgrade branch (`biffo/core-upgrade-*`) is exempt entirely, since that is precisely when these paths are meant to move.

### Core migrations are appended, never merged

`services/api/migrations/versions/` is user-owned, so the three-way merge never rewrites a migration you have already applied. But a core feature that adds tables needs its migration to reach you, or it arrives as models and routers with no schema and 500s on deploy. So the upgrade runs a separate, strictly **additive** carry for that directory:

- A migration you already have is **skipped** — applied history is immutable. See _How a carried migration is recognised_ below; it is not just the filename.
- A new core migration is **appended**: its `down_revision` is rewritten to your chain's current head, so it extends your chain rather than forking a second one.
- If the template's revision id is already used in your repo (the classic `0003` collision), the carried migration gets a deterministic `core_<hash>` id instead. Your migration keeps its id.
- The resulting chain is validated — every parent resolves, one base, exactly one head — **before** the PR is opened. If your chain is already broken or branched, the upgrade aborts with the reason and writes nothing.

All of this happens once, at CLI time, and lands as a reviewable file in the PR. Nothing is generated or re-chained at deploy time (see ADR-0003's Implementation Note for the incident that rule exists to prevent). Re-running an upgrade is idempotent.

Review the carried DDL like any other migration before merging: merging runs it against your database on the next deploy.

#### How a carried migration is recognised

Getting this wrong is expensive in one specific direction. If the upgrade fails to recognise a migration you already have, it carries it again — and `op.create_table(...)` runs against a database that already has those tables. Since `db-init` runs `alembic upgrade head` on every deploy, that surfaces as a **failed deploy**, not a caught mistake.

Recognition used to be by filename alone, which is defeated by the very thing an upgrade pushes you into doing: when a carried migration's revision id collides with one of yours it gets re-issued, and the natural tidy-up is to rename the file to match its new id. Same migration, already applied, no longer recognised.

So each carried migration is stamped with its origin:

```python
# biffo:carried-from: 0003_create_orchestration_tables.py
revision: str = "core_f85dc07e"
```

That line is the identity. **Keep it** — rename and renumber the file freely, but do not delete the marker, and do not copy it onto a migration it did not come from.

Migrations carried before this existed have no marker, so they are recognised by their DDL instead (compared with the chaining metadata stripped out, since that is what a carry legitimately rewrites). That covers the renamed-but-unmodified case, which is the common one.

If a file looks like a carried migration — same description — but its contents differ and it has no marker, the upgrade **stops** rather than guessing. Skipping would leave you with core models and no schema; carrying would run DDL against a live database. Neither is inferable, so it tells you both filenames and asks you to either add the marker (if it is that migration) or rename it (if it is not).

Anything the upgrade recognises by something other than its filename is printed as `already carried`, so you can see when your instance is in this shape.

#### Declining a core migration

Sometimes an instance decides a core migration does not apply to it — it assumes a table the instance dropped, say. Removing it from your chain is not enough on its own: a migration you deliberately did **not** carry is indistinguishable from one you have simply not reached yet, so the next upgrade re-proposes it and re-points your chain *through* it. That plan reports `0 conflicts` and produces a chain that dies on `alembic upgrade head` — after CI has gone green on everything else.

Record the decision in `biffo.core.json` instead:

```json
{
  "version": "0.148.2",
  "declinedMigrations": [
    {
      "file": "0010_add_organizations_and_user_profile_fields.py",
      "reason": "assumes a public.users mirror row; this instance dropped that table in 0006",
      "upstream": "acme/biffo-template#670"
    }
  ]
}
```

- `file` is the **template's** filename — you have no copy of your own to match against, which is the point.
- `reason` is required, on the same principle `biffo.divergence.json` applies to declared drift: a decline nobody can review later is drift wearing a temporary label.
- `upstream` is optional. Unlike declared divergence, a decline is often temporary — when the migration is fixed upstream, delete the entry and let the next upgrade carry it.

Each decline is printed as `declined` in the plan, with its reason, on every run — a decline that applied invisibly would be indistinguishable from a tool that forgot the migration existed. The chain closes over the gap, so later migrations chain onto your real head rather than a revision you never took.

A decline naming a migration the target template does not ship is reported as `stale decline`. That is either a typo — declining nothing at all — or a decline that has outlived its cause and should be deleted.

#### When the template edits a migration you already have

An applied migration cannot be re-run, so the carry never rewrites one you already have. The consequence is that a **fix to a migration's body does not reach you** — your copy keeps the old behaviour while fresh environments get the new one.

On its own that is a convergence gap, not a break. It becomes a break when a **test asserting the new body** arrives in the same PR, because tests are ordinary template-owned files that merge normally. The result is green upstream and red in your instance, on a file you never wrote.

The upgrade now relates the two facts it already had. Any already-carried migration whose body the template has since changed is printed as `body drift`:

```
  body drift      0010_add_organizations_and_user_profile_fields.py
                  The template has changed this migration since you carried it.
                  An applied migration cannot be re-run, so the carry left yours
                  alone and this change will NOT reach you.
```

Re-chaining alone is not drift — the comparison ignores `revision` / `down_revision`, so a copy that was renumbered onto your own head but has the same DDL stays silent.

If an arriving test names that migration, the plan says so before you open the PR:

```
  This upgrade will not go green. 1 arriving test(s) assert a migration body you will not receive:
    services/api/tests/test_migration_0010_optional_users.py → asserts 0010_add_organizations_and_user_profile_fields.py
```

Three ways out, in rough order of preference:

1. **Ask upstream to ship the change as a follow-on migration.** The only option that actually converges an already-applied chain, at the cost of a revision.
2. **Port the body change into your copy by hand**, keeping its `# biffo:carried-from:` marker. Safe only when re-stating the DDL is a no-op against your already-migrated database — and it is a hand-edit of a template-owned file, which is the divergence the ownership boundary exists to prevent.
3. **Drop the arriving test from the PR** and raise it upstream, if the property it asserts genuinely cannot hold in your instance.

##### Which of the three actually applies (#751)

Options 1 and 2 above are not really alternatives for the same defect — each is useless for the other's class of change, so picking wrong is worse than picking slowly:

| Class | State of your already-applied database | The only thing that fixes it |
| --- | --- | --- |
| **Replay-safe** — a guard, an idempotency check, a comment (#670's `_has_core_users_table()`) | already correct | option 2, the body edit |
| **Outcome-changing** — a wrong column type, a missing index/constraint/default | actually wrong | option 1, a follow-on migration |

A body edit cannot fix an outcome-changing case (restating unchanged-in-effect DDL against a database that already has the wrong schema changes nothing), and a follow-on migration cannot fix a replay-safe one that a fresh environment cannot even reach (#670's fix had to be *in* `0010`'s body, because a fresh environment dies inside it before any follow-on runs).

Upstream can now record which class a specific edit belongs to, directly on the migration, so you don't have to work it out cold:

```python
# biffo:body-change: replay-safe — guards a table Core doesn't always own
```

When present, the plan attaches it to the `body drift` entry (`MigrationCarryPlan.divergedBodies[].declared`, `cli/src/lib/core-migrations.ts`) and `printMigrationBodyDrift` (`cli/src/commands/core-upgrade.ts`) renders it: the classification and reason, and whichever of options 1/2 above the declaration rules out, struck through.

**The carry does not act on the declaration — that half is still reporting, and deliberately so.** Every already-carried file is left exactly alone, declared or not — a `replay-safe` declaration does not get auto-applied, and an `outcome-changing` one is not blocked any differently than plain undeclared drift is today. Acting on it is issue #751's decision, reasoned from a single real example (#670); #751 says explicitly that it wants two or three more real body changes to test the two-class model against before the carry starts *acting* on the declaration, rather than risking a wrong one silently telling an operator their database converged when it didn't. Until then, an undeclared `body drift` means exactly what it always has: judge it yourself, using the table above.

**Writing the marker is enforced, though.** A CI check in this repo — `biffo check migration-body-change`, wired into "Release Guards" — refuses a PR that changes an already-released migration's *hashed* body (the same normalisation `migrationBodyHash` above uses: no docstrings, no whole-line comments, no `revision`/`down_revision`) with no `# biffo:body-change:` marker at all. It does not judge whether the classification is *right* — a `replay-safe` label on an outcome-changing edit still passes, because the correctness of the label is exactly what #751 says needs more real examples before it can be enforced. It only makes the marker's *absence* loud, at the one point a template author can still cheaply add it. `9715636d` (#931) — a docstring-only addendum to migration `0010` — is the guard's own worked example of what must stay silent: no DDL changed, so `migrationBodyHash` reports no difference and the check never asks for a marker.

## Destroying stateful infrastructure

`terraform apply` runs with `-auto-approve`, so nothing pauses for a human. A guard in the **Plan** job (before Apply, so refusing costs nothing) fails the deploy if the plan would destroy a database, a Cognito user pool, an S3 bucket or another resource whose data no re-apply can recreate.

**A replacement counts.** Terraform encodes it as delete-then-create, and it destroys the original just as surely. That is the case that actually happens: on `aws_db_instance`, `identifier`, `db_name` and `username` all force replacement and all derive from `project_name`, so renaming the project plans a database destroy from an edit that looks like a rename.

If the destruction is intended, say so in the commit message:

```
Infra-Destroy: replacing the user pool for the 0.50.0 identity change; users re-invited
```

Take a backup first if the data matters. The destroyed resources are listed in the job summary either way, so an authorised destroy is still visible afterwards rather than buried in a log.

The guard is deliberately narrow — it ignores Lambdas, roles, security groups and everything else Terraform rebuilds from this repo. A guard that fired on every deploy would have its trailer added by reflex, and would then be protecting nothing.

### A different Terraform label is not a different resource (#892)

The inverse mistake to the one above, and it has cost this estate a forked module: assuming that **adopting the template's resource label would replace a live resource**.

It does not. A Terraform *label* — the `app_credentials` in `resource "aws_secretsmanager_secret" "app_credentials"` — is a **state address**, not an AWS property. If the resource's actual attributes are unchanged, renaming the label is a state move, not a replacement: same ARN, same name, same contents, no downtime.

So when an instance's label has diverged from the template's and the resource itself is identical, the fix is a `moved` block (Terraform ≥ 1.1) or `terraform state mv` — **not** keeping the divergence, and certainly not forking the module to preserve it:

```hcl
moved {
  from = aws_secretsmanager_secret.db_app_credentials
  to   = aws_secretsmanager_secret.app_credentials
}
```

**Confirm it with `terraform plan` before applying.** The plan must show a move and no replacement. That check is the whole safeguard here, and it has not been run against a live credential — so treat the mechanism as documented rather than as proven on this estate, and read the plan rather than trusting this paragraph.

Two comments in an instance encoded the belief that this would "destroy and recreate the live credential", one of them as a test assertion. If you find yourself preserving a divergence to protect a resource, check whether the resource's own attributes actually differ first.

### Per-environment values are variables, not forks

Related, same root cause. Before diverging a template-owned module to get a per-environment value, check whether the knob already exists.

`app_db_user` in `modules/cloud/aws/database/variables.tf` is the **intended** per-environment knob for the Core API's least-privilege Postgres role, and has been since 0.127.0. Set it at the **user-owned** call site:

```hcl
module "database" {
  # ...
  app_db_user = "biffo_app_${local.environment}"
}
```

An instance forked the module to add a `local.app_db_user` computing exactly that, and repointed `outputs.tf` at the local — three divergence declarations for something one call-site argument does. The variable validates the identifier shape, and `biffo:db-init` fails loudly if it disagrees with `BIFFO_APP_ROLE_NAME` on the Lambda, so the supported path is also the safer one.

## Breaking changes by version

### 0.298.43 — the CDN module's `error_status_restore_lambda_arn` input is renamed

`modules/cloud/aws/cdn/variables.tf`'s Terraform input renames from
`error_status_restore_lambda_arn` to `error_status_demote_lambda_arn` (#1583),
to match what it actually holds: the demote Lambda@Edge's qualified ARN. Only
demote is a Lambda@Edge with an ARN worth passing — restore is a CloudFront
Function created in-region with no ARN of its own — so the old name described
the wrong half of the #1529 demote/restore pair. Pure rename, no behavioural
change; the one variable still gates both associations (#1576).

**This upgrade alone does not carry the fix into a running instance.**
`infra/environments/{dev,staging,prod}/main.tf` is entirely user-owned per
`core-manifest.json`, and `biffo core upgrade` never touches it — only the
module itself (`modules/cloud/aws/cdn/`) is template-owned and rides the
upgrade. So after taking this upgrade, your own environment files still call
the module with the old argument name, and the next `terraform validate` or
`plan` in any environment fails closed:

```
Error: Unsupported argument

An argument named "error_status_restore_lambda_arn" is not expected here.
```

No compatibility alias ships for the **Terraform module's input-variable
name** itself (#1802) — Terraform has no `moved`-equivalent for a renamed
module input — so this half is a genuine hard break, not a deprecation
window. The manual edit below is required before `terraform plan` succeeds
again, in every one of `infra/environments/dev/`, `infra/environments/staging/`
and `infra/environments/prod/` you actually run:

1. In that environment's `main.tf`, rename the argument passed to the `cdn`
   module call from `error_status_restore_lambda_arn = ...` to
   `error_status_demote_lambda_arn = var.error_status_demote_lambda_arn`.
2. In that environment's own `variables.tf`, rename the
   `variable "error_status_restore_lambda_arn"` declaration itself to
   `error_status_demote_lambda_arn` — same type, default and validation, only
   the name changes.
3. Re-run `terraform plan`. A clean plan with no diff on the CDN module's
   Lambda@Edge association confirms the rename is cosmetic: it is the same
   ARN under a new argument name, not a new resource.

#### A second seam, more dangerous than the hard break above: run `deploy-global` before your next real `deploy-infra`

The hard break above is *loud* — `terraform plan` errors and blocks every
change until you make the manual edit. The GitHub Actions **repo variable**
that actually carries the ARN into `TF_VAR_error_status_demote_lambda_arn` is
a separate rename bundled into the same commit, and getting its sequencing
wrong fails *silently* instead — this is the regression the rename PR
introduced on top of the break it already knew about, found in gating the PR
itself, not something you can reproduce from the paragraphs above.

`deploy-infra.yml`, `deploy-infra-plan.yml` and `destroy-infra.yml` now read
`vars.ERROR_STATUS_DEMOTE_LAMBDA_ARN`, falling back to the pre-rename
`vars.ERROR_STATUS_RESTORE_LAMBDA_ARN` if the new one is unset. The new-named
repo variable is only ever *published* by `deploy-global.yml`'s "Export
outputs" step, against the `infra/global` stack. If your instance already had
`ERROR_STATUS_RESTORE_LAMBDA_ARN` set — i.e. you had already taken #1529/
#1574's fix before this rename reached you — and `deploy-infra` or
`destroy-infra` runs before `deploy-global` has run at least once under this
upgrade, the CDN module's `count = var.error_status_demote_lambda_arn == "" ?
0 : 1` resolves to `0` for **both** the Lambda@Edge and the CloudFront
Function associations. Terraform succeeds, exit 0, no warning: the
associations are simply not (re)created, or are torn down if they already
existed in state.

The fallback above closes exactly that gap — as long as the pre-rename
variable is still present, the value resolves correctly regardless of run
order — but it buys time, it does not remove the requirement:

1. **Run `deploy-global` at least once after taking this upgrade, before you
   next run `deploy-infra` or `destroy-infra` for real.** That is what
   actually publishes `ERROR_STATUS_DEMOTE_LAMBDA_ARN` under the new name;
   nothing else does, and nothing runs it for you automatically.
2. Once `ERROR_STATUS_DEMOTE_LAMBDA_ARN` shows up in `gh variable list`, the
   now-redundant `ERROR_STATUS_RESTORE_LAMBDA_ARN` may be deleted — the
   fallback exists only for the gap between taking this upgrade and your next
   `deploy-global` run.
3. If your instance never had `ERROR_STATUS_RESTORE_LAMBDA_ARN` set (you had
   not yet taken #1529/#1574's fix), there is nothing to fall back to and
   nothing changes for you: the variable is simply unset, exactly as before,
   and the associations stay off until you run `deploy-global`.

### 0.298.0 — dispatching Deploy Infrastructure requires `action=apply`

`.github/workflows/deploy-infra.yml`'s `workflow_dispatch` used to take
`action: plan | apply`, **defaulting to `plan`**. Dispatching it with only an
environment therefore ran a plan and applied nothing — and because the apply
jobs were `skipped` rather than `failed`, the run still concluded `success`. A
green "Deploy Infrastructure" that had deployed nothing was indistinguishable
from one that had (#1582).

Two things change:

1. **`action` is now required, has no default, and its only allowed value is
   `apply`.** GitHub rejects the dispatch at the API — before any run exists —
   if it is missing or set to anything else.
2. **A new `Deploy Infrastructure Plan` workflow
   (`.github/workflows/deploy-infra-plan.yml`) carries the preview path.** It
   has no apply job at all, so its own `success` can only mean "planned".

**What breaks, and what it looks like.** Anything that dispatched
`deploy-infra.yml` without `action`, or with `action=plan`, now fails loudly
instead of running:

```
$ gh workflow run deploy-infra.yml --ref dev -f environment=dev
HTTP 422: Required input 'action' not provided

$ gh workflow run deploy-infra.yml --ref dev -f environment=dev -f action=plan
HTTP 422: Provided value 'plan' for input 'action' not in the list of allowed values
```

Failing is the point. The alternative considered — dropping the input entirely
so any dispatch applies — would have converted exactly those two commands into
a real `terraform apply` against the named environment, with no confirmation
and no reviewer approval unless you have configured one on the GitHub
Environment. "Meant to preview, actually applied" is a one-way door, so the
input fails closed instead (#1701).

**What you must do**, per shape of caller:

| You currently run | Now run |
| --- | --- |
| `gh workflow run deploy-infra.yml -f environment=X` (expecting a plan) | `gh workflow run deploy-infra-plan.yml -f environment=X` |
| `... -f action=plan` | `gh workflow run deploy-infra-plan.yml -f environment=X` |
| `... -f action=apply` | unchanged — still correct |
| `biffo deploy <env>` | unchanged — the CLI was updated with the workflow |

Check your own runbooks, scripts, bookmarked dispatch URLs and any external
automation. A saved "Run workflow" form in the GitHub UI is not affected: the
new input is a single-option dropdown, so the UI cannot submit anything else.

Nothing about a **push**-triggered deploy changes. Pushes to `dev`/`staging`/
`main` touching `infra/**`, `modules/**` or `services/_plugins/*/terraform/**`
applied before and apply now.

### 0.54.0 — first-party plugin Terraform is referenced in place

`orchestrator` and `agent-runtime` are **first-party** plugins: their Terraform lives in the template-owned `services/_plugins/<name>/terraform/` and rides `biffo core upgrade` like any other core file.

Until now it was also _copied_ to `modules/plugins/<name>/` at install time, and that copy is what Terraform read. The copy was never re-synced, so **an upgrade updated the source and left the deployed module frozen at install time** — silently. Measured in a live instance right after a clean upgrade: `agent-runtime` 53 lines adrift, `orchestrator` 15.

New instances need nothing: `biffo plugin install` now sources first-party plugins from their real path.

**An existing instance must change one line per environment**, because module sources live in user-owned `infra/`, which an upgrade cannot touch:

```hcl
module "plugin_agent_runtime" {
-  source   = "../../../modules/plugins/agent-runtime"
+  source   = "../../../services/_plugins/agent-runtime/terraform"
```

Then delete the dead copy:

```bash
git rm -r modules/plugins/agent-runtime modules/plugins/orchestrator
```

`biffo core upgrade` warns when it finds a first-party plugin that still has a copy, so you do not have to remember.

Order does not matter and nothing breaks mid-migration: each directory's internal module reference matches its own location, so the old copy keeps working until you stop pointing at it.

Third-party plugins are unaffected — for them the copy _is_ the delivery mechanism, since their source comes from a registry repo rather than this tree.

Most of an upgrade is additive. A few changes **destroy data or require manual
work**, and Terraform will apply them without ceremony — a Cognito pool
replacement reads as an ordinary `-/+ resource` line in a plan nobody scrolls
through.

**`biffo core upgrade` reads this list for you.** It prints every entry the
upgrade crosses before the plan, puts them at the top of the PR body, and
refuses `--apply` until you pass `--acknowledge-breaking`. You no longer have to
remember the list exists — but you do have to read what it says, because the
manual steps below are not something the CLI can do for you.

Entries are matched as `from < version <= to`: an instance already **on** a
breaking version is not warned again, one moving **to** it is.

### 0.50.0 — the email address becomes the sign-in identity

`modules/cloud/aws/auth` moves from `alias_attributes = ["email"]` to
`username_attributes = ["email"]`.

**This REPLACES the Cognito user pool and deletes every user in it.** Cognito
cannot migrate users between pools with their passwords intact, and the two
settings are mutually exclusive and immutable, so there is no in-place path.

What you must do:

1. **Re-invite every user** after the upgrade deploys. They keep their email
   address; they get a new temporary password.
2. **Expect orphaned rows** in anything keyed on `cognito_sub` (ADR-0012). Each
   re-invited user gets a new `sub`. Reconcile or clear those tables.
3. **Tell your users first.** Their existing password stops working the moment
   the deploy lands.
4. **Redeploy every dependent sibling.** A sibling's API validates core-issued
   tokens against the core pool's _issuer_, baked into its API Gateway JWT
   authorizer and its Lambda at deploy time (ADR-0007). A replaced pool has a new
   issuer, so each sibling 401s otherwise-valid tokens until it redeploys. This
   staleness is deliberate, not a gap to close with runtime discovery: a trusted
   issuer is a security declaration and belongs in static, version-controlled
   config, not in a document an authorizer fetches at request time. Its frontend
   already self-heals (it resolves the core's _non-secret_ client config at
   runtime, #403); its backend does not, because redeploying infrastructure is
   the correct response to a changed dependency. So after the core deploy lands,
   run `biffo deploy <environment>` on the core (it pushes the new pool id to
   each registered sibling; a push-triggered deploy does not), then trigger each
   sibling's Deploy workflow. Then run `biffo sibling
   check-identity` from the core: it compares every sibling's baked pool id (and
   the published identity document) against the live pool and fails loudly on any
   still pointing at the old one (#400), so you can confirm they have all caught
   up rather than discovering a stale sibling as a 401 days later.

This is the general shape of **any** pool replacement, not just this upgrade —
Cognito forces a replace on any change to an immutable attribute
(`username_attributes`, `alias_attributes`, `schema`). It is a rare, deliberate,
destructive event (you are re-inviting every user regardless), so the runbook
above — redeploy dependents, then verify with the detection net — is the
intended path, not automation papering over a routine occurrence.

Why it is worth the cost: the pool previously had a username _and_ an email
that had to agree, and that split leaked through the whole product — the sign-in
field asked for "Username or email", the invite email had to explain "this is
your username, not your email address", and the admin create-user API defaulted
the username to the email, which an email-alias pool rejects outright. It also
made one person able to become two accounts: a federated sign-in (Google)
carrying an already-registered address creates a second profile with its own
`sub` and moves the email alias to it, silently leaving the original user unable
to sign in with their own address. With the address as the username it is unique
pool-wide, so that collision surfaces instead of corrupting an identity.

## 1. Check where you stand

```bash
biffo core status
```

```
  current (this instance):  0.1.0
  latest  (this CLI):       0.2.0
ℹ Upgrade available: 0.1.0 → 0.2.0.
```

## 2. Preview the change

`diff`/`upgrade` compare against a **template checkout**. Point `--to-template` at a `biffo-template` checkout at the version you want (default: the version the CLI ships with):

```bash
git clone https://github.com/keiranholloway/biffo-template /tmp/biffo-template   # the target version
biffo core diff --to-template /tmp/biffo-template
```

```
  modified (1)
    services/api/src/api/main.py
  added (3)
    services/api/src/api/permissions.py
    ...
  4 template-owned file(s) would change (1 modified, 3 added, 0 removed); 118 unchanged.
```

### Machine-readable output

Anything that consumes the *set* of diverged paths — divergence-declaration tooling, a governance check, an agent — should pass `--json` rather than parse the report above:

```bash
biffo core diff --json | jq -r '.modified[]'
```

```json
{
  "schemaVersion": 1,
  "instanceCore": "0.140.1",
  "templateCore": "0.148.2",
  "modified": ["services/api/src/api/main.py"],
  "added": ["services/api/src/api/permissions.py"],
  "removed": [],
  "instanceOnly": ["services/api/src/api/identity/acme.py"],
  "unchanged": 118
}
```

Parsing the prose instead fails **quietly and low**: a parse that drops a line reports *fewer* divergences than exist and looks authoritative doing it. That is not hypothetical — revalidating an instance's `biffo.divergence.json`, an extraction reported 4 undeclared files when the answer was 5, caught only because the section header happened to carry its own count.

With `--json`, stdout carries the document and nothing else (errors go to stderr with a non-zero exit), so a failed run yields empty stdout rather than a truncated document. Note that `instanceOnly` is **not** `removed`: an upgrade deletes a path only when the template shipped it and later dropped it, so files your instance authored inside a template-owned tree are never at risk.

## 3. Open the upgrade PR

`upgrade` three-way-merges base → yours → target so your local core edits survive. It **auto-resolves** both trees from the `core-v<version>` git tags — the base from your instance's current version, the target from the CLI's latest (or `--to <version>`) — so you don't supply any template checkouts:

```bash
biffo core upgrade --apply --base dev
```

Override the auto-resolution only when you need to (e.g. a pre-tag instance, or testing against a local template): `--template-repo <path>` picks which clone's tags to use, and `--from-template` / `--to-template` bypass the tags with explicit checkouts.

What `--apply` does, in order: creates a branch `biffo/core-upgrade-<from>-to-<to>`, writes the merged files (and bumps `biffo.core.json`), commits, pushes, and opens a PR against `--base` (default: your current branch). It never pushes to a protected branch directly.

It then puts your checkout back on the branch it was on, whether the run succeeded or failed (#984). The upgrade branch is built in your working tree, so HEAD does move while it runs — it just does not stay moved. If the switch back cannot be made, it says so and names the branch to return to rather than leaving you to discover it: a checkout parked on an upgrade branch is what [AGENTS.md §2](../../AGENTS.md) forbids, and it silently redirects anything else reading that repo.

Useful flags:

- `--apply` — actually do it (without this, it's a dry-run preview).
- `--to <version>` — target a specific core version (default: the CLI's latest). Resolved from its `core-v<version>` tag.
- `--template-repo <path>` — the biffo-template clone whose tags supply the trees (default: the template the CLI ships with). `--template` is accepted as an alias, matching `core diff`'s flag of the same name (#1138).
- `--allow-conflicts` — open the PR even if some files conflict (see below). Without it, a conflicting plan aborts and just prints the report.
- `--base <branch>` — the branch the PR targets (e.g. `dev`, which triggers your deploy).
- `--remote <name>` — the git remote to push to / open the PR on (default `origin`).
- `--cwd <path>` — the instance repo (default: current directory). Your working tree must be clean.

## Conflicts

If a core file changed on **both** sides (upstream and your instance), the three-way merge can't auto-resolve it. With `--allow-conflicts` the file is committed **with standard `<<<<<<< / >>>>>>>` markers** and listed prominently in the PR body — you resolve them in the PR like any other merge conflict, then your CI runs. The tool never silently picks a side for core code.

## Merging

The PR is an ordinary change on your instance repo. Review it, resolve any conflicts, let your CI go green, and merge. Merging to your deploy branch (e.g. `dev`) runs your existing pipeline — the Lambda/portal reship and `biffo:db-init` runs. Nothing deploys until you merge; there is no teardown.

## Note: the first upgrade of a pre-versioning instance

If your instance predates `biffo.core.json`, there's no recorded version to use as the merge base. Pick the `biffo-template` commit that best matches your instance's core (e.g. just before the feature you're pulling in) and pass it as `--from-template`; the upgrade bumps you to a real version so every subsequent upgrade has a precise base. Review that first PR's diff carefully — the base is a best guess until versioning is established.

Two things the merge walker deliberately ignores so an upgrade stays sane: `.terraform/` provider caches, and `services/api/migrations/versions/` (your migrations are per-instance and must never be merged — new core migrations reach you through the additive carry described above instead).

# Ramure.jl

[![CI](https://github.com/Mirage-Interactive-Fr/Ramure.jl/actions/workflows/CI.yml/badge.svg)](https://github.com/Mirage-Interactive-Fr/Ramure.jl/actions/workflows/CI.yml)

**Ramure 0.3.1** coordinates work across Julia repositories. Each repository
keeps its own branches, commits, tags and version. Adopt it midway through
a project or return to ordinary Git at any time.

**Visual guides** · [Daily commands](docs/daily-work.svg) · [Branches and hotfixes](docs/branches-and-hotfixes.svg) · [Coordinated releases](docs/coordinated-releases.svg) · [Ramure × Prismatique](docs/code-and-configuration.svg)

<details>
<summary>Daily commands</summary>

![Daily commands](docs/daily-work.svg)

</details>

<details>
<summary>Branches and hotfixes</summary>

![Branches and hotfixes](docs/branches-and-hotfixes.svg)

</details>

<details>
<summary>Coordinated releases</summary>

![Coordinated releases](docs/coordinated-releases.svg)

</details>

<details>
<summary>Ramure × Prismatique</summary>

![Ramure × Prismatique](docs/code-and-configuration.svg)

</details>

[Quick start](#quick-start) · [Upgrading](#upgrading-from-0211-to-030) ·
[Multiple repositories](#multiple-repositories) ·
[Offline work](#daily-work-and-offline-operation) · [Releases](#versions-and-releases) ·
[Maintenance](#maintenance-lines-hotfixes-and-patches) · [CI](#ci-gates) ·
[Registration](#registration) · [Recovery](#error-recovery-and-audit) ·
[Tests](#tests) · [Reference](#reference)

## Upgrading from 0.2.11 to 0.3.0

**0.3.0 introduced breaking changes.** Your repository history stays intact.

| What changed | How to migrate |
| --- | --- |
| The plain status report changed. | Parse `ramure status --json` and check `summary.schema == 1` instead of scraping the text. |
| The new publish workflow delivers to configured origins by default. | Choose `ramure publish NAME --local` to defer delivery or `--dry-run` to inspect. The legacy `publish NAME --test` remains local. |
| Reviewed commands ask for confirmation at a terminal. | In scripts, preview with `--dry-run --json` and pass the approved `summary.pin` to the same command with `--expect PIN`. Replan after any change. |
| Julia treats 0.3 as a new compatibility series. | Change the Ramure bound under `[compat]` to `"0.3"`, or `"0.3.1"` if you require the new commands. |

[Legacy v0.2 command forms](#legacy-v02-command-forms) remain available.
Finish pending operations with their original version before upgrading.

### Fixed and added in 0.3.1

* Reviewed repository-local intents now cover staging and unstaging, branch and
  worktree inspection, clean branch switches, remote configuration, work-branch
  delivery, fresh initialization, cloning, local-only uninitialization and
  repository-local author identity. The CLI exposes the same operations through
  Ramure verbs; Git remains an internal backend.
* The intent forms of `hotfix`, `fix`, `bugfix` and `work` select the resulting
  work branch automatically after approval. Maintenance lines still do not
  switch the checkout implicitly.
* General registration verification now checks Registrator evidence against the
  exact General pull-request snapshot, including the PR head revision and the
  package name, UUID, version, commit and tree. Evidence from a moving branch or
  a different tree is rejected instead of being treated as proof of the
  approved release. Fresh status is still required before any retry.
* Standalone operation includes an embedded Git fallback, so a fresh directory
  can be initialized and committed without a system Git installation or a
  global author. `ramure identity [NAME EMAIL]` sets only the repository-local
  author. Remote and index operations never use force.
* `intent_plan` gains `arguments` and the repository-local actions described
  below. The `intent_summary` and `execute_intent!` signatures, the public
  summary projection, and all other existing API signatures remain unchanged.

## Quick start

Requires Julia 1.13+. Git is an internal implementation detail: Ramure can use
an optional compatible system Git 2.38 or newer, and otherwise uses its embedded
fallback. You do not need to install or invoke Git yourself. Install the CLI
from General in the Julia REPL's package mode, and put `~/.julia/bin` on `PATH`
if necessary:

```text
pkg> app add Ramure
```

The library is a separate installation for Julia scripts:
`import Pkg; Pkg.add("Ramure")`. Installing the CLI does not add a dependency
to your project. Check the installation with `ramure --version` and
`ramure --help`.

Open an existing Julia repository and preview its legacy activation, or inspect
its local state:

```sh
ramure init --dry-run
ramure status --offline
```

For a fresh directory that is not yet a repository, `ramure init` is instead a
reviewed intent with no arguments. Preview it, then apply the printed pin; use
`ramure clone URL DEST` to create a repository from a URL. In an existing
repository, `ramure init` retains the legacy local/shared activation behavior.
`ramure uninit` removes only the local Ramure schema registration; it does not
remove history, branches, remotes or project files.

With no Project.toml, fresh initialization starts a local `dev` branch and
activates Ramure in this clone. Create your first file before staging it.

A fresh local workflow needs no repository-client commands:

```sh
ramure init --dry-run
ramure init --expect PIN
ramure identity "Example Author" "author@example.org" --dry-run
ramure identity "Example Author" "author@example.org" --expect PIN
# After creating the initial project files:
ramure add . --dry-run
ramure add . --expect PIN
ramure commit -m "Initial revision" --dry-run
ramure commit -m "Initial revision" --expect PIN
ramure branch
ramure worktree
```

Each preview prints the pin required by its own apply command. To start from a
remote instead, use `ramure clone URL DEST` and then run the other commands from
`DEST`. Remote configuration is reviewed with `ramure remote`; an enabled work
branch is delivered with `ramure push --branch BRANCH`.

| Goal | Command | Result |
| --- | --- | --- |
| Keep activation in this clone | `ramure init --local` | Sets `ramure.schema=1` in the clone's local Git configuration |
| Share settings with contributors | `ramure init --shared` | Adds a `[ramure]` table to the root `Project.toml` for review and a reviewed Ramure commit |
| Prefer shared settings when safe | `ramure init` | Falls back to local registration when shared initialization is unsafe |

Legacy initialization in an existing repository does not stage files, change
branches, install dependencies or require a remote or an existing commit. Fresh
`ramure init` bootstraps only the reviewed local repository and Ramure metadata;
it does not stage files, install dependencies or require a remote or an existing
commit. Existing branches, commits and tags remain ordinary Git objects; no
history conversion is required. To apply only the reviewed legacy
initialization, repeat the same mode flags with `ramure init --expect PIN`,
using the digest printed after `Review`.

### Multiple repositories

Create or edit `Project.toml` in the workspace directory. Paths are relative to
that file; use the exact credential-free origin URLs reported by `ramure remote`
in the clones.

```toml
[ramure.repositories.Physics]
path = "./Physics"
origin = "https://example.org/studio/Physics.jl.git"

[ramure.repositories.Game]
path = "./Game"
origin = "https://example.org/studio/Game.jl.git"

[ramure.features.navigation]
members = ["Game", "Physics"]

[ramure.features.navigation.depends_on]
Game = ["Physics"]
```

Run grouped commands from this workspace directory, or select it with
`--root PATH` or `RAMURE_WORKSPACE`. Repository-local actions such as `add`,
`switch`, `remote` and `identity` instead take `--root` set to the member
repository. Only listed members participate. `depends_on` controls ordering, not
membership, and Julia's package manager still controls dependency resolution.

### A reviewed first feature

The following is the reviewed intent workflow introduced in 0.3.0 and extended
in 0.3.1. `PIN` below means the exact digest printed by the preceding preview;
keep the root, name, arguments, choices and flags unchanged when applying it.
Each write preview has its own pin. A non-interactive write command without
`--expect` only prints a preview. On a TTY, approval is explicit. `--dry-run`
and `--expect` are alternatives, not a pair.

```sh
# Select or create feature/navigation using local refs only.
ramure checkout --name navigation --offline --dry-run
ramure checkout --name navigation --offline --expect PIN

# Prepare versions while the feature worktrees are clean.
ramure prepare navigation --offline --set Physics=patch --set Game=2.0.0 --dry-run
ramure prepare navigation --offline --set Physics=patch --set Game=2.0.0 --expect PIN

# Edit code and review the grouped Project.toml and code diffs.
ramure diff --offline
# Repeat the add preview/apply for each member, replacing MEMBER with its
# repository path and using the pin printed by that member's preview.
ramure add . --root MEMBER --dry-run
ramure add . --root MEMBER --expect PIN
ramure commit --name navigation -m "Prepare navigation" --dry-run
ramure commit --name navigation -m "Prepare navigation" --expect PIN

# Validate and integrate the exact feature tips into local dev branches.
ramure integrate navigation --offline --dry-run
ramure integrate navigation --offline --expect PIN

# Review the integrated release matrix; this does not edit versions or refs.
ramure release navigation --dry-run
```

`prepare` changes only reviewed `Project.toml` bytes. It does not stage or
commit them, and it refuses dirty worktrees. `commit` commits only the exact
staged content, skips members with an empty index, and refuses unresolved
conflicts or files with both staged and unstaged edits. Commits created through
Ramure remain ordinary repository commits. Candidate validation runs trusted
project code; the CLI's default validator tests the exact candidate commits and
may use Julia's package manager. Run `ramure add` from each participating
repository root, with paths relative to that root; `ramure unstage` uses the
same path rules and never discards worktree edits.

When the integrated versions are ready, preview local publication and then
delivery as separate decisions. Local publication expects the reviewed
integration base to be present on `origin`. After an offline integration,
reconnect and review/send that line first, or use the non-local publish plan's
pending-integration step. If you remain offline, stop at the `release` preview.

```sh
ramure publish navigation --local --dry-run
ramure publish navigation --local --expect PIN

# Later, after reviewing the remote destinations and registration policy:
ramure publish navigation --dry-run
ramure publish navigation --expect PIN
```

`--local` stops after local publication and does not push or submit
registrations. It is not a promise that every check is offline: ordinary
release publication still revalidates its configured origin and any configured
CI, and candidate tests can resolve dependencies. Use the explicit offline
operations below for local-only checkout, integration and version preparation.
Non-local `publish` can send pending integration commits, publish locally, send
publication refs and submit configured registrations in dependency order. CI or
registration can leave the result `pending`; resume with a fresh reviewed plan,
or use `--wait` on a regular publish. `ramure push NAME` is the branch-delivery
alternative after a completed local integration or publication; it does not
submit registrations. Use non-local `publish` or `resume` when registration
must also be reconciled. For an individual enabled work branch, use
`ramure push --branch BRANCH`; it sends only that fast-forward branch to
`origin`, without tags or force, and does not submit registrations.

### Reviewed intent API

CLI and graphical clients use the same projection and approval contract.
The signatures are:

```text
intent_plan(action::Symbol; root=pwd(), arguments=String[],
    name="", message="", family="", targets=String[], offline=false,
    local_only=false, choices=Dict{String,String}(), tag_mode=:auto)
intent_summary(plan)
execute_intent!(review; expected, validate=test_candidates)
```

`arguments` contains only the arguments for the selected action; it does not
repeat the action name. The repository-local actions added in 0.3.1 are:

| Action | `arguments` | Reviewed effect |
| --- | --- | --- |
| `:add` | Local repository-relative paths, for example `["."]` or `["src", "Project.toml"]` | Stage only the reviewed literal paths. Paths cannot escape the repository; no force is used. |
| `:unstage` | Local repository-relative paths, for example `["."]` | Unstage only the reviewed paths without resetting worktree files. |
| `:branch` | `[]` | List local branches, tips, upstream labels and occupying worktrees. |
| `:worktree` | `[]` | List registered worktrees and their local state. |
| `:switch` | `[branch]` | Switch a clean checkout to an existing local branch without overwriting local work. |
| `:remote` | `[]` to list, or `["add", name, url]`, `["set-url", name, url]`, `["remove", name]` | Inspect or change reviewed remote configuration. Listing and public rows redact credentials, queries and fragments. |
| `:push_branch` | `[branch]` | Send one enabled work branch to `origin` by fast-forward only, without tags or force. Protected integration and publication lines are refused. |
| `:init` | `[]` | Initialize a fresh, non-repository directory. Existing repositories retain the legacy `init` behavior. |
| `:clone` | `[url, destination]` | Clone the reviewed URL into the requested destination. |
| `:uninit` | `[]` | Remove only the local Ramure schema registration; project files and repository history are left alone. |
| `:identity` | `[]` to inspect, or `[NAME, EMAIL]` | Inspect or set the repository-local author used for future commits. |

For example, staging the whole current repository is a reviewed Ramure action,
not a shell command:

```julia
using Ramure
review = intent_plan(:add; root="/work/Physics", arguments=["."])
summary = intent_summary(review)
execute_intent!(review; expected=review.pin)
```

All other intent action signatures and the existing API, including
`execute_intent!` and `intent_summary`, are unchanged; the automatic work-branch
selection described above is the intentional 0.3.1 behavior change.
`intent_summary` exposes only `schema`,
`action`, `name`, `root`, `pin`, `rows`, `steps` and `external`; credentials and
implementation payloads are not part of that public projection.
`execute_intent!` rebuilds the request, requires the approved pin to match and
uses `test_candidates` as its default validator. Callers can supply a different
validator for the exact candidate rows. Read-only plans return without creating
a ledger entry; write plans record their result or interruption in the intent
ledger.

The CLI verbs match the action names, with these spellings and distinctions:

| CLI | Action |
| --- | --- |
| `ramure add PATH...`, `ramure unstage PATH...` | `:add`, `:unstage` |
| `ramure branch`, `ramure worktree` | `:branch`, `:worktree` |
| `ramure switch BRANCH` | `:switch` |
| `ramure remote`, `ramure remote add NAME URL`, `ramure remote set-url NAME URL`, `ramure remote remove NAME` | `:remote` |
| `ramure push --branch BRANCH` | `:push_branch` |
| `ramure init` | `:init` only for a fresh non-repository; existing repositories use legacy initialization |
| `ramure clone URL DEST` | `:clone` |
| `ramure uninit` | `:uninit` |
| `ramure identity [NAME EMAIL]` | `:identity` |

Write forms accept the usual reviewed `--dry-run` / `--expect PIN` approval
flow and `--root PATH` where applicable. There is no force variant. The intent
forms of `hotfix`, `fix`, `bugfix` and `work` automatically select their work
branch after approval; use `ramure switch BRANCH` for an explicit switch to an
existing local branch.

The backend selects a system Git 2.38 or newer for merge-tree support. Otherwise
it runs a private copy. `Ramure.git_cmd()` returns a fresh command with the
required environment for that child process only.

## Daily work and offline operation

The intent read commands use local Git data and never fetch implicitly:

| Command | What it reports or does |
| --- | --- |
| `ramure status [NAME] [--offline] [--json]` | Branch, HEAD, dirty state, staged paths, origin label and ahead/behind counts for the selected repository or feature |
| `ramure diff [NAME] [--offline] [--json]` | Separate staged and unstaged diffs without changing the index or worktree |
| `ramure history [NAME] [--offline] [--json]` | Up to 25 local log entries per selected repository |
| `ramure commit [-m MESSAGE] [--dry-run \| --expect PIN]` | Review and commit only staged paths in the selected group |
| `ramure pull [NAME] [--dry-run \| --expect PIN]` | Review or apply clean fast-forwards to cached upstreams only |

Ahead/behind counts compare HEAD with cached
`refs/remotes/origin/<branch>` refs. They are not fresh remote information.
Run `ramure fetch` in each clone when you intentionally want to refresh remote
refs; fetching does not update the working tree. `pull` refuses dirty,
diverged or otherwise unsafe checkouts and never stashes changes. `--offline`
is rejected for `push` (including `push --branch`) and `pull`; remote delivery
requires a conscious online operation.

The corresponding Julia API is:

```julia
using Ramure

names = intent_names("/work")                 # local configuration only
rows = workspace_status("/work", "navigation") # path, branch, dirty, ahead,
                                               # behind, origin, staged, head
plan = offline_plan("/work", "navigation", :checkout)
offline_apply!(plan)
integration = offline_plan("/work", "navigation", :integrate)
offline_apply!(integration; validate=qualify_candidates)
```

Lower-level daily clients use
`Ramure.local_members(root, name=nothing)`,
`Ramure.commit_plan(root, name, message)` and `Ramure.commit_group!(plan)`.
The commit plan is read-only and binds the exact staged entries; the apply
function rechecks that snapshot and records receipts.

`offline_plan(root, name, mode)` accepts only `:checkout` and `:integrate` and
returns `(root, name, mode, members, rows, pin)`. Planning is read-only and uses
local branches, not origins or tracking-ref refreshes. With no feature or
repository tables, the root denotes one project. Offline membership accepts
omitted origin settings; the ordered feature members and dependency order are
otherwise the same as online membership.

* `:checkout` selects or creates `feature/NAME`. If the integration branch is
  absent, it may record permission to seed it from the publication branch
  (normally `main`); it never replaces an appearing ref.
* `:integrate` requires an existing integration branch and an existing feature
  branch descending from its base. A new integration requires a validator that
  receives rows containing `root`, `base`, `tip` and `candidate` and returns
  `true`.
* `offline_apply!(plan; validate=nothing)` rechecks membership, clean
  worktrees, occupied branches, expected old refs and candidate parents under
  the ordinary group locks. Apart from its Git-metadata journal and newly
  created Git objects, it changes only local refs and checkouts, never resets
  user files or tracking refs.
  Repeating the same plan resumes its journal; a journaled recovery does not
  rerun candidate validation.

Offline operation is not a sandbox. Validators, hooks and tests can execute
arbitrary code and can download packages. General `publish` is not an offline
publisher: non-local `publish --offline` is rejected, and `--offline --local`
does not suppress the ordinary origin or CI revalidation. Use `release` for an
offline release preview. Maintenance patch publication has a separate
`local_only=true` mode described below.

## Versions and releases

Set `kind = "application"` under a project's `[ramure]` table for a standalone
product; libraries default to `kind = "package"`. Each repository normally has
one deliverable at its root. Applications and packages can ship together while
retaining independent versions.

Version choices accepted by `prepare` and the Julia preparation API are
`prepared`, `none`, `major`, `minor`, `patch`, `feature`, `fix`, `breaking`, or
an exact stable `MAJOR.MINOR.PATCH`. The default `prepared` preserves the newer
of the current feature HEAD and the integration-branch version. Explicit
increments start from that same lower bound. For packages before 1.0, `feature`
is a patch increment and `breaking` a minor increment; at 1.0 and later they
are minor and major respectively. `fix` is a patch increment. Applications can
request independent major versions.

The release phases have different authority:

1. **`prepare` edits worktrees.**
   `prepare_versions(name; root=pwd(), choices=Dict())` plans exact, targeted
   `Project.toml` edits that preserve unrelated bytes, including necessary
   internal dependency compatibility additions or widening. `apply_versions!(plan)`
   rechecks HEADs, branches, integration refs, file modes and hashes. It writes
   no index, ref or remote and does not commit. Review the result, stage it with
   `ramure add`, and commit it with `ramure commit` separately.
2. **`integrate` advances local integration refs.** Online integration checks
   origins; offline integration uses the local-ref protocol above. The
   integration branch must not be occupied by another worktree; publication
   additionally requires both release lines to be free.
3. **`release` is a read-only matrix.**
   `release_matrix(name; root=get(ENV, "RAMURE_WORKSPACE", pwd()), choices=Dict())`
   compares the publication and integrated commits, their prepared versions,
   local tags, package identities and dependency compatibility. The CLI's
   `release NAME --set PACKAGE=CHANGE` choices are a preview only; they are not
   saved. A publish plan requires the versions already prepared and integrated
   on the development line.
4. **`publish` creates and delivers releases.** The local API creates immutable
   release commits with the integrated tree and advances local publication and
   integration branches together. The non-local intent pipeline then sends
   reviewed refs and handles configured registration. Registry availability is
   checked separately; a version proposal does not infer API compatibility or
   prove that a registry already contains the release.

An eligible new package with no previous version tags or release history may
retain its initial declared version. Otherwise a proposal must increase the
current version and exceed applicable local `v` tags. Use a full clone with tags.
The matrix reads local tags; publication rechecks origin tags, and registration
verifies registry contents separately.

The new CLI defaults to `--tag-mode auto`, which reads the committed
registration policy and project kind:

| Tag mode | Meaning |
| --- | --- |
| `auto` | `general` registration uses registry tagging; `local` registration uses publish tagging; without a policy, applications use local tags and packages use registry tagging |
| `registry` | Leave version tags to the registry workflow, normally TagBot for General |
| `product` | Create local tags for applications, but leave package tags to the registry workflow |
| `local` | Create the root version tag and declared workspace-member tags locally |

`--product-tags` is an alias for `product`, `--all-tags` for `local`, and
`--registry-tags` for `registry`. The Julia `publish!` API defaults to
`tag_mode=:registry`; pass `:configured` to request the CLI's automatic policy,
or `:product`/`:local` explicitly. A configured registration rejects a
conflicting tag mode. General registration requires registry mode and TagBot
ownership; local registration requires the exact publish-created tag.

For workspace packages with separately registered members, declare the member
path and a unique prefix ending in `-v`:

```toml
[workspace]
projects = ["runtime"]

[ramure.member_tags]
runtime = "runtime-v"
```

The directory must be in `[workspace].projects`. Changed members need a version
increase; unchanged members receive no tag. These extra tags share the root
repository's local transaction. They are included in `local` mode, or in `auto`
mode when that member resolves to local tagging, and omitted in `registry` and
`product` modes.

Useful Julia entry points are `next_version(v, change; kind=:package)`,
`plan_release(requests)` for the older independent-path planner,
`prepare_versions`, `apply_versions!`, `release_matrix`, `release_check`,
`release_pin`, `publish!`, `pending_publication` and `resume_publication!`.
The local publication signature is:

```text
publish!(name; validate, root=get(ENV, "RAMURE_WORKSPACE", pwd()),
    tag_mode=:registry, expected=nothing)
```

It performs local publication only; it does not modify a remote, but its origin
and CI checks still apply.

## Maintenance lines, hotfixes and patches

Maintenance and hotfix lines are native Git branches with Ramure target
metadata in the common Git directory. Enable the roles you use in each
project's existing `[ramure]` table:

```toml
maintenance_suffix = "dev"
work_prefixes = ["feature/", "fix/", "bugfix/", "hotfix/", "work/"]
```

`feature/` is required. Coordinated multi-repository features continue to use
`feature/`; the other prefixes are optional individual-repository lines.

| Reviewed command | Branch | Base or target |
| --- | --- | --- |
| `ramure maintenance 1.2` | `v1.2/dev` | Functional tag `v1.2.0` or `v1.2` |
| `ramure hotfix overflow 1.2` | `hotfix/overflow` | Existing `v1.2/dev` maintenance line |
| `ramure fix overflow` | `fix/overflow` | Integration branch, normally `dev` |
| `ramure bugfix overflow` | `bugfix/overflow` | Integration branch |
| `ramure work overflow` | `work/overflow` | Integration branch |

Families accept an optional leading `v`. A custom `maintenance_suffix` changes
the maintenance branch suffix. Preview every write with `--dry-run`, then apply
the printed pin with `--expect PIN`. These commands create or verify a local
branch and record its target; they do not move an existing branch, rewrite
history or contact a remote. The reviewed intent forms of `hotfix`, `fix`,
`bugfix` and `work` select the resulting work branch automatically; maintenance
lines do not. Use `ramure switch` for an explicit switch to an existing local
branch:

```sh
ramure maintenance 1.2 --dry-run
ramure maintenance 1.2 --expect PIN
ramure switch v1.2/dev --dry-run
ramure switch v1.2/dev --expect PIN

ramure hotfix overflow 1.2 --dry-run
ramure hotfix overflow 1.2 --expect PIN
# The approved hotfix intent selects hotfix/overflow automatically.
# Edit, review, stage and commit the correction with Ramure.
ramure add . --dry-run
ramure add . --expect PIN
ramure commit -m "Correct overflow" --dry-run
ramure commit -m "Correct overflow" --expect PIN
```

Planning refuses dirty or busy checkouts, occupied branches, namespace
collisions, remote-only names and divergence. When `v1.2` and `v1.2.0` both
exist, they must alias the same commit. A maintenance line must contain the
latest patch tag in its family, and a new line may not skip released patches.
A hotfix requires the `hotfix/` prefix and an existing maintenance line that
contains the latest patch.

From a single-repository line checkout, `ramure integrate hotfix/overflow` (or
the logical name `overflow`) reviews integration into the recorded target.
The explicit Julia API is:

```julia
review = Ramure.integrate_line_plan("/work/Physics", "hotfix/overflow")
Ramure.integrate_line!(review; validate=qualify_candidates)
```

`Ramure.integrate_line_plan` and `Ramure.integrate_line!` are module-qualified
because they are not exported. Integration builds and validates a candidate
merge, then moves only the target ref with a compare-and-swap transaction. The
line branch is not moved. Maintenance branches target functional tags and are
published as patches rather than integrated into those tags.

### Publish a maintenance patch

After integrating the code correction, run `ramure propagate overflow dev 1.3`
if both targets need the fix. Run `ramure switch v1.2/dev` before editing the
version. The first patch can create the remote maintenance line when its
functional tag is present and the line was never tracked locally.

Edit the next patch version in the maintenance branch's `Project.toml`, then
stage and commit it with `ramure add` and `ramure commit` before planning. For
family `1.2`, the branch tip is the candidate, the functional
baseline is `v1.2.0` or `v1.2`, and the declared version must be exactly the
next patch after the latest previous family tag. Package name and UUID must
remain stable.

```sh
# Create only the reviewed local lightweight tag; defer CI and remote delivery.
ramure publish --family 1.2 --local --dry-run
ramure publish --family 1.2 --local --expect PIN

# Later, review and deliver the maintenance branch and tag together.
ramure publish --family 1.2 --dry-run
ramure publish --family 1.2 --expect PIN
```

`patch_plan(root, family; local_only=false)` accepts `1.2`, `v1.2`, the
maintenance branch name, or the previous patch tag when those aliases identify
the same previous patch. `publish_patch!(plan; validate)` validates the exact
candidate, creates a lightweight `vX.Y.Z` tag and, unless `local_only` is true,
atomically pushes the maintenance branch and tag. It never updates `dev` or
`main` and never submits a registry registration. Local-only planning does not
query remote refs; it still requires and reads the configured origin URL, and
candidate validation can run package code. A completed local-only plan can be
replanned without `--local` to deliver the already-created tag later.

If CI is configured for a remote patch, Ramure sends the candidate branch first
when necessary and withholds the tag until the exact candidate is green. Retry
the same plan while CI is pending. Already-created local tags and atomically
delivered remote branch/tag pairs are recognized rather than overwritten.

### Propagate a corrected tree without merging hotfix ancestry

After the hotfix has been explicitly integrated into its maintenance line,
review propagation to `dev` or another minor family:

```sh
ramure propagate overflow dev 1.3 --dry-run
ramure propagate overflow dev 1.3 --expect PIN
```

Targets are exactly `dev` or `MAJOR.MINOR`; for example, target `1.3` maps to
`v1.3/dev`. `propagation_plan(root, fix, targets)` finds the unique explicit
integration and its Ramure provenance trailers. `propagate!(plan; validate)`
creates one-parent commits containing the exact net tree delta, then updates target
refs atomically per repository after validation. It does not merge the hotfix
into the target's ancestry, checkout files, contact a remote or force refs.
Ambiguous sources, duplicate provenance, advanced hotfixes and unexpected
already-applied changes block the plan.

The line API consists of `line_plan`, `apply_line!`, `work_target`,
`propagation_plan`, `propagate!`, `patch_plan` and `publish_patch!`, plus the
module-qualified line-integration functions above. Its existing lower-level
`apply_line!` behavior is unchanged; automatic work-branch selection is a
property of the reviewed intent executor, not a new default for direct line-API
callers.

## CI gates

CI policy belongs to each package or application and is read from the exact
candidate commit, not from uncommitted files. GitHub and GitLab are supported:

```toml
# GitHub: workflow and at least one required job are mandatory.
[ramure.ci]
provider = "github"
workflow = "CI.yml"
required_jobs = ["Linux", "Windows", "macOS"]
optional_jobs = ["Documentation"]
```

```toml
# GitLab: exact push pipelines are matched by SHA and ref.
[ramure.ci]
provider = "gitlab"
required_jobs = ["test"]
optional_jobs = ["pages"]
# workflow = ".gitlab-ci.yml" # optional; it does not change endpoint matching
```

Required job names must be distinct and disjoint from `optional_jobs`. For
GitHub, the workflow filename and a nonempty `required_jobs` list are required.
For GitLab, the pipeline's success is sufficient when no required jobs are
listed; a workflow filename is optional. Optional jobs are reported but never
block publication. Self-hosted GitLab hosts, ports and subgroups are supported;
origins containing passwords or tokens are rejected.

Only push-triggered runs or pipelines at the exact branch tip SHA count.
Missing, ambiguous, skipped or unsuccessful required jobs block publication.
The policy adds no forge requests to local inspection or offline planning.
Actual publication, pending publication pushes and remote maintenance patches
recheck the policy at the points described above. Non-local delivery checks CI
after sending pending integration refs and before advancing release refs; a
pending run returns `pending` for a fresh `resume` or `--wait`, rather than
publishing an unqualified tree. `ramure check --ci` is a separate local
project/manifest consistency check, not a forge CI report.

Use the Julia API to inspect and explicitly retry CI:

```julia
using Ramure
report = ci_report("/work/Physics"; branch="dev")
# report === nothing means that the tip declares no CI policy.
if report !== nothing
    refreshed = retry_ci!(report, "JOB_ID_OR_UNIQUE_JOB_NAME")
end
```

`ci_report(root; branch=nothing, query=nothing)` defaults to the checked-out
branch and returns job classifications `:success`, `:pending`, `:transient`,
`:skipped` or `:failed`, with required/optional flags. `retry_ci!(report, job)`
accepts a unique job name or ID, retries only `:transient` runner-side failures,
rechecks the run and job identity, and returns a refreshed report. Nothing is
retried implicitly. The default transports use authenticated `gh` or `glab`
CLI installations; `query` can inject a transport for offline tests.

## Registration

Registration is a separate phase after publication; creating a tag does not
prove registration. Configure it in the committed project file:

```toml
[ramure.registration]
version = 1
provider = "general"
# General fixes registry = "General" and tag_owner = "tagbot".
```

General requires a credential-free `github.com` origin. The built-in adapter
uses `gh` to verify the package commit and tree, tag target, General identity,
version tree and matching requests. For Registrator evidence, 0.3.1 reads the
General package metadata at the exact pull-request head revision and checks the
approved package name, UUID, version, commit and tree against that immutable
snapshot. A moving branch, an unavailable linked PR, or different PR files do
not verify the release and block the affected registration decision. The
built-in submit adapter creates a `@JuliaRegistrator register` commit comment
and never creates a tag; the submission wrapper avoids repeating an existing
matching request or comment. TagBot is responsible for the General version tag.
The built-in General adapter is for a root package; a package subdirectory needs
a caller-supplied adapter.

A local registry uses an explicit name and publish-owned tags:

```toml
[ramure.registration]
version = 1
provider = "local"
registry = "TeamRegistry"
tag_owner = "publish"
```

Local registration requires a caller adapter with `observe(plan, origin)` and
`submit(plan, origin)` functions. LocalRegistry.jl is not imported or installed
by Ramure. The exact publish-group tag must exist before local registration.

The registration API is:

* `registration_plan(root=pwd(), commit="HEAD")` reads the committed
  `Project.toml`, not the working tree, and returns `nothing` when registration
  is absent or disabled. Its pin binds package name, UUID, version, commit,
  tree, registry, tag owner, an origin digest and a redacted origin label.
* `registration_status(plan; adapter=nothing, query=github_registration_query)`
  observes remote evidence without submitting or writing an intent journal.
  States are `:absent`, `:pending`, `:registered`, `:conflict` and `:uncertain`.
* `Ramure.submit_registration!(plan; adapter=nothing,
  query=github_registration_query, expected=nothing, retry=false)` is
  module-qualified. It submits only an absent, ready plan after a completed
  publish group with the required tag mode. Existing matching requests and
  exact registry entries are not resubmitted.

The non-local intent `publish` performs configured registration after sending
refs, in dependency order. CI or registration can return a pending result.
`ramure publish NAME --wait --expect PIN` follows fresh resume plans while the
publication targets remain unchanged; changed targets require explicit
approval. The same fresh-review rule applies to `ramure resume --name NAME`. Registration intent records live under the Git common directory as
`ramure-registration-<digest>.toml`. Origin credentials and origin URL queries
and fragments are redacted from public plans and records; registry evidence
URLs are validated separately.

After an uncertain or interrupted submission, inspect a fresh
`registration_status` first. Ramure refuses blind resubmission. Pass
`retry=true` to `Ramure.submit_registration!` only when that fresh status is
`:absent` and ready; pending, conflict, uncertain or already registered states
require reconciliation rather than another comment or request.

## Error recovery and audit

Git has no transaction spanning repositories. Ramure uses review pins,
compare-and-swap ref updates, per-repository atomic pushes and durable journals;
it does not roll back a partially applied group, force refs, stash changes or
rewrite history. Locks coordinate cooperating Ramure processes, not every Git
client.

If an operation stops:

1. Stop overlapping writers. Inspect `ramure status --offline`,
   `ramure branch`, `ramure worktree`, `ramure remote` and
   `ramure history --offline` for each affected repository. Preserve journals
   and receipts until their state is understood.
2. Resolve dirty files, conflicts, occupied branches, changed heads or unexpected
   remote refs explicitly. A changed plan needs a new preview and approval; do
   not reuse an old pin to authorize different content.
3. Retry the **same operation and mode** with its reviewed pin. Already applied
   rows are recognized only when their exact expected final state is still
   present. Otherwise Ramure stops for manual recovery.
4. Inspect locks and their owners before removing a stale `ramure.lock`,
   `ramure-ledger.lock` or registration lock. Do not delete a live lock or a
   pending journal as a shortcut.

The recovery artifacts have distinct roles:

| Artifact | Purpose and retry rule |
| --- | --- |
| `ramure-operation.toml` in the common Git directory | Legacy group, offline, patch and publication journal. Participant markers `ramure-participant.toml` point other members to the group journal; keep them until completion |
| `ramure-commit.toml` | Receipt for a reviewed staged commit. Retrying the same plan skips a recorded commit and can reconcile a commit that landed before a hook or process reported failure; inspect HEAD before retrying |
| `ramure-ledger/<id>.toml` | New intent audit record replicated to every member's common Git directory. `ledger_list(root; pending_only=false)` lists records newest first; a hard interruption can leave `:pending`, while a caught failure is recorded as failed. Delivery records may carry release review context used by `resume` |
| `ramure-registration-<digest>.toml` | Durable registration state and attempt count. Observe fresh remote evidence before any retry |

For new intent operations, preview the same root, name, arguments, choices and
flags, then apply the pin printed for that recovered plan; an unchanged plan
keeps its original pin. `execute_intent!(review; expected, validate=test_candidates)`
rebuilds the plan and rejects a changed pin. The ledger is an audit and
coordination record, not an automatic rollback mechanism. Delivery resume can
use its recorded release context when the operation journal is absent or already
complete. `Ramure.ledger_begin!`, `Ramure.ledger_record!` and
`Ramure.ledger_resume(root, id)` are module-qualified client APIs beyond the
exported `ledger_list`; resuming refs still requires the appropriate reviewed
operation.

For **offline checkout or integration**, repeat the same offline command, use
`ramure resume --name NAME --offline --dry-run` followed by its printed
`--expect PIN`, or call `offline_plan` followed by `offline_apply!` with the
same plan. The intent resume path recognizes `offline-checkout` and
`offline-integrate` journals; the legacy `resume!` path does not. A matching
incomplete journal is restored and all participants are preflighted before the
first mutation.

For **legacy local integration or publication**, inspect `operation_status(root)`
and, for publication, `pending_publication(name; root)`. Use `resume!` or
`resume_publication!` with the original legacy review where required, or the
exact legacy CLI forms listed below. For a new intent delivery, use
`ramure resume --name NAME --dry-run` followed by the printed `--expect PIN`;
`--local` stops before remote delivery. Do not mix legacy and intent pins.

For **remote pushes and maintenance patches**, inspect both sides after a
network failure and retry the same reviewed plan. Pushes are atomic only within
one repository; completed repositories can be skipped and unexpected refs block
the retry. Incomplete patch retries must retain the original local-only/remote
mode and review identity; delivering a completed local-only patch later is a
new, explicitly reviewed remote plan. For **registration**, follow the
fresh-status rule in the previous section rather than repeating a submission
blindly.

Version preparation retries recognize only files already equal to their
reviewed output and refuse any unrelated dirty, staged or untracked path.
Commit, line, propagation and patch retries likewise revalidate their exact
inputs. No recovery path authorizes discarding user work.

## Reference

### Installation, existing clones and synchronization

The Binaries workflow builds Linux and macOS archives for x86-64 and ARM64,
plus Windows x86-64. Verify an archive against `SHA256SUMS` before unpacking,
keep the bundle together and add its `bin` directory to `PATH`. A compatible
Julia installation is needed for development. Ramure includes its embedded Git
fallback; an optional compatible system Git 2.38 or newer can be selected
without making Git part of the user workflow. A successful TagBot run selects
a release published during that run; if several versions are released together,
dispatch Binaries once per tag. To recover an interrupted upload, rerun the
failed publish job while its original artifacts are available (three days).
Existing files must match; a complete release is left untouched.

Local activation can be removed by previewing `ramure uninit --dry-run` and
applying its pin with `ramure uninit --expect PIN`; this clears only the local
Ramure schema registration. Shared initialization preserves existing settings
and refuses linked, conflicted or unsafe `Project.toml` files. Local
registration is shared by linked worktrees.

To synchronize a tracked branch, run `ramure fetch`, inspect `ramure plan sync`,
then apply only a clean fast-forward with `ramure sync --expect PIN`. Diverged
branches need manual review. This synchronizes Git only; run `ramure doctor`
before instantiating a team manifest.

### Inspect projects, manifests and script targets

The original diagnostic commands remain available:

```sh
ramure status julia
ramure doctor
ramure check
ramure check --ci
```

Plain `ramure status` is the new local intent report; `ramure status julia` is
the original Julia diagnostic. `doctor` checks the selected manifest and path
dependency graph offline. `status julia` lists the selected manifest, locked
sources and local checkout versions. `check --ci` validates declared settings,
branch names, script paths, package identities, UUIDs, versions and compatibility
without executing project code or resolving dependencies. Exit status zero for
`doctor` means metadata is consistent, not that packages are installed or tests
passed.

Script targets remain in the project's existing `Project.toml`:

```toml
[ramure.targets.test]
script = "test/runtests.jl"
extras = ["Test"]
```

Use `ramure new script simulate` to create a target and
`ramure run simulate` to run it. Extras must already be declared in `[extras]`
or `[weakdeps]`. `RAMURE_JULIA` selects a compatible Julia executable. The
runner uses the applicable manifest, normalizes local paths and rejects shared
dependency resolution changes. A standalone project without a manifest gets a
temporary baseline; workspace projects should be instantiated first. Temporary
environments are removed after execution, subject to the documented hard-link
and ignore rules. Only run trusted projects. Julia callers can use
`create_target!`, `prepare_target!`, `with_target` and `run_target` for separate
preparation and execution.

### Isolated sessions

The original isolated-session forms remain available:

```sh
ramure checkout navigation --isolated --dry-run
ramure checkout navigation --isolated
ramure status julia --session navigation
ramure run --session navigation play
ramure resolve --session navigation
```

They use worktrees under `~/.julia/dev/.ramure/` and never discard worktrees
automatically. Ownership, branch occupation, incomplete Git operations and
dirty files block reuse. Set `RAMURE_WORKSPACE` consistently for a separate
coordinator and `RAMURE_SESSION_PARENT` to choose another existing parent.
Session status checks package names, UUIDs, versions and worktree paths without
rewriting files.

Declare an unpublished source separately from feature members with
`local_sources = ["Renderer"]` and a matching `[ramure.repositories.Renderer]`
entry. The key must match the package name. Local sources are visible in the
generated session environment but excluded from grouped checkout, integration
and release. `ramure resolve --session navigation --from /path/to/project` can
import trusted local manifest paths; registry dependencies are resolved afresh
and Pkg may download them. Existing parent files are not replaced. The Julia
API provides `open_session!`, `session_sources`, `session_status`,
`session_context` and `resolve_session!`.

### Tests

The original battery commands remain available:

```sh
ramure plan test navigation default bounds
ramure test navigation default bounds --jobs 2 --threads 4
ramure test navigation default bounds --timeout 600 --only Physics:bounds --expect PIN
```

Each instance tests a private checkout of the reviewed commit with a private
writable depot. The default instance uses Julia's automatic bounds checks; the
`bounds` instance forces them on. `--jobs` controls concurrency, `--threads`
accepts compute threads or `compute,interactive`, and `--timeout` limits each
process group when GNU `timeout` or `gtimeout` is available. `--only` repeats
selected cells, `--committed` excludes local edits, and `--expect` binds the
reviewed plan. Missing suites report `no_suite`; failed or empty runs return a
nonzero status. Tests are trusted code, not a sandbox. Feature tables also
accept `build_before_test` and `copy_stacks`; building requires the reviewed
`--expect` pin and may run arbitrary package code or download dependencies.
`--threads 1,1` selects separate compute and interactive pools, with at most 64
threads per job. Timeout zero is unlimited; nonzero limits go up to 86400
seconds and use a five-second kill grace period. The Julia API is `battery_plan`,
`battery_pin` and `run_battery`, with `started` and `progress` callbacks.

On a trusted CI runner, `ramure qualify PROFILE EVIDENCE NEW_CATALOGUE` runs the
project's test entry and writes a catalogue only after success and input
verification. `ramure qualification PROFILE [CATALOGUE]` checks a trusted TOML
catalogue for the exact manifest bytes, Julia version, platform (`Sys.MACHINE`)
and profile. Receipts bind dependency selection, not later application code.
Use a disposable runner without publishing credentials and distribute catalogues
through a trusted channel. The Julia API is `qualify!` and
`qualification_status`.

### Legacy v0.2 command forms

Ramure 0.3.1 keeps distinct legacy forms on their original handler for
compatibility. They do not acquire the new intent JSON projection, approval
flow or intent ledger merely by being run beside the new commands.

| Legacy form | 0.3.1 intent alternative or distinction |
| --- | --- |
| `ramure checkout NAME [--isolated] [--dry-run]` | Use `ramure checkout --name NAME [--offline] [--dry-run \| --expect PIN]` for the reviewed intent flow. Plain `checkout NAME` is still the old immediate handler; `--isolated` remains a legacy session option |
| `ramure integrate NAME --test [--isolated] [--local-ahead] [--expect PIN]` | Use `ramure integrate NAME [--offline] [--dry-run \| --expect PIN]`; the intent executor supplies candidate validation. Exact `--test` forms stay legacy |
| `ramure publish NAME --test [--product-tags \| --all-tags] [--expect PIN]` | Use `ramure publish NAME [--local] [--tag-mode auto\|registry\|product\|local] [--wait] [--dry-run \| --expect PIN]`. Exact `--test` forms retain the old local-publication behavior |
| `ramure push dev\|integrate\|publish NAME [--isolated] --expect PIN` | Use `ramure push NAME [--dry-run \| --expect PIN]` for automatic dev/publication delivery based on the completed journal. Use the legacy form when an explicit mode or isolated integration push is required |
| `ramure resume NAME`, `ramure resume NAME [--isolated] --expect PIN`, `ramure resume publication NAME --expect PIN` | Use `ramure resume [--name NAME] [--local] [--dry-run \| --expect PIN]` for intent recovery. Exact legacy forms keep their original journals and pins |
| `ramure release set FEATURE PACKAGE CHANGE` and `ramure release check FEATURE` | Use `ramure release FEATURE [--set PACKAGE=CHANGE ...]` for a read-only preview and `ramure prepare FEATURE --set ...` for reviewed file edits. Legacy `release set` saves choices under Git metadata; new `--set` does not |
| `ramure plan publish FEATURE` or `ramure plan publish PATH CHANGE ...` | Use `ramure release FEATURE` for the integrated matrix, or retain the old independent-path planner when that is specifically wanted |

For example, the legacy deferred integration sequence remains:

```sh
ramure plan integrate navigation
ramure integrate navigation --test --expect INTEGRATION_PIN
ramure plan push integrate navigation
ramure push integrate navigation --expect PUSH_PIN
```

Those commands use the original journal and review pins; they do not create new
intent ledger entries. The original `plan checkout`, `plan integrate`, `plan adopt`, `adopt`, `plan
push`, `plan test`, `test`, `run`, `new script`, `resolve`, `docs`, `qualify`,
`qualification`, `fetch`, `plan sync`, `sync`, `doctor`, `check`, existing-repository
`init` and `status julia` forms remain available as documented above. Integration,
adoption and push plans can contact origins; checkout and resume verify origins
before modifying online checkouts. Other planning commands use local refs.
Existing local merges can still be reviewed with `ramure plan adopt NAME` and
recorded with `ramure adopt NAME --test --expect PIN`; adoption does not move
branches or send commits. Deferred legacy pushes remain explicit, fast-forward
only and atomic per repository.

### Package generation and committed documentation

Load PkgTemplates alongside Ramure in a tooling environment; neither becomes a
dependency of the generated package:

```julia
using PkgTemplates, Ramure
Ramure.package_template(user="Example", forge=:github)("FirstPackage")
Ramure.package_template(user="Team", forge=:gitlab, host="git.example.org",
    ssh=true)("SecondPackage")
```

The factories start at 0.1.0 and configure local `main` and `dev` branches at
the generated commit. Create and publish remotes separately. For another forge
or an existing template, combine `Ramure.template_plugin()` with the desired
PkgTemplates plugins. A regular PkgTemplates template is unchanged.

Declare a repository named `Documentation` and include it in a feature's
members to use `ramure docs` and `ramure docs docs/src/index.md`. The reader
lists or prints committed Markdown blobs under `docs/src` at the exact revision;
it does not evaluate Documenter code, deploy documentation or include local
edits.

## Contributing

Run `julia --project=. -e 'using Pkg; Pkg.test()'` in a checkout. Tests use
disposable local repositories and require no forge credentials. Start features
from `dev`, integrate by merge, qualify the exact tree on `main`, then register
it. TagBot tags the registered commit. CI runs the project's own
`ramure check --ci` alongside tests on Linux, macOS and Windows.

Distributed under the [European Union Public Licence 1.2](LICENSE).

# Ramure.jl

[![CI](https://github.com/Mirage-Interactive-Fr/Ramure.jl/actions/workflows/CI.yml/badge.svg)](https://github.com/Mirage-Interactive-Fr/Ramure.jl/actions/workflows/CI.yml)

**Work on one feature across several Julia repositories.** Ramure is a Git-based
CLI and Julia library. It can prepare matching branches, test a group of
packages and coordinate releases while each project keeps its own version.

[Quick start](#quick-start) · [Multiple repositories](#multiple-repositories) ·
[Tests](#tests) · [Versions and releases](#versions-and-releases) ·
[Reference](#reference)

## Quick start

Requires Julia 1.13+ and Git 2.31+. In the Julia REPL, press `]` to enter
package mode and install the CLI from General.

```text
pkg> app add Ramure
```

Put `~/.julia/bin` on your PATH if needed. In a terminal, open an existing
Julia Git repository and try the following commands.

```sh
ramure --help
ramure status
ramure init --dry-run
```

The preview leaves the repository untouched. Pick one way to start.

| Goal | Command | What changes |
| --- | --- | --- |
| Try Ramure privately | `ramure init --local` | A setting in the clone's Git configuration |
| Share settings with contributors | `ramure init --shared` | A `[ramure]` table in the root `Project.toml` for you to review and commit |
| Prefer shared settings when safe | `ramure init` | Falls back to local registration if needed |

You can adopt Ramure midway through a project. Your branches, commits and
tags remain ordinary Git objects. Keep using Git alongside Ramure or stop
using Ramure at any time. No history conversion is required.

For Julia scripts, install the library separately with `import Pkg; Pkg.add("Ramure")`.
The CLI installation alone does not add a dependency to your project.

## Multiple repositories

Suppose a navigation change spans an application called Game and a library
called Physics. You already have two clean Git clones, each with a local
`dev` branch synchronized with `origin/dev`. Create or edit `Project.toml`
in their parent directory. Replace the example URLs with the exact output
of `git remote get-url origin` in each clone.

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

```sh
ramure checkout navigation --dry-run
ramure checkout navigation
```

Run the preview from the parent directory. If the proposed changes look
right, run the second command to select or create `feature/navigation`
in both clones, starting from each repository's own integration branch.

Only listed members participate. `depends_on` orders Physics before Game.
Julia's package manager still controls dependency resolution. Use a Julia
workspace or an [isolated session](#isolated-sessions) when you need local
package sources to resolve together.

Commit your changes in each repository with Git. Then review the integration
and run the candidate tests. Replace each placeholder with the digest from
the immediately preceding plan.

```sh
ramure plan integrate navigation
ramure integrate navigation --test --expect INTEGRATION_PIN
ramure plan push integrate navigation
ramure push integrate navigation --expect PUSH_PIN
```

Integration moves local branches. Only the last command sends commits to the remote.
You can defer the push. Ramure never stashes your changes or forces a push.
Git updates are atomic per repository, so a group can require recovery after
an interruption. Run tests only on trusted code.

## Tests

From the same directory, preview the committed snapshots and run each
package suite twice, once normally and once with bounds checking forced on.

```sh
ramure plan test navigation default bounds
ramure test navigation default bounds --jobs 2 --threads 4
```

This allows two concurrent jobs with four Julia compute threads each.
Start with `--jobs 1 --threads 1` on a small machine. The CLI reports
missing suites as `no_suite`. Check the results for each member.

For named thread budgets and performance experiments, see the
[Prismatique examples](https://github.com/Mirage-Interactive-Fr/Prismatique.jl).

## Versions and releases

In each repository's own `Project.toml`, set `kind = "application"`
under `[ramure]` for a standalone product. Libraries default to
`kind = "package"`. A product milestone and a library fix can ship together.

| Project | Change | Example |
| --- | --- | --- |
| Game | Application milestone | 1.8.2 → 2.0.0 |
| Physics | Library bug fix | 1.4.1 → 1.4.2 |

```sh
ramure plan publish ./Physics fix ./Game 2.0.0
```

```julia
using Ramure
@assert next_version(v"0.4.2", :feature) == v"0.4.3"
@assert next_version(v"1.4.2", :feature) == v"1.5.0"
releases = plan_release(["./Physics" => :fix, "./Game" => "2.0.0"])
```

Use `fix`, `feature`, `breaking`, `patch`, `minor`, `major` or a custom
three-part stable version. Features are compatible additions. Before 1.0,
a package feature proposes a patch and an incompatible change a minor bump.
Julia treats every 0.0.x as a separate compatibility boundary. Applications
may request major versions independently of API changes.

The planner assumes one deliverable per repository root and compares each
proposal to its current project version and local v-prefixed version tags.
It does not infer API compatibility or check published registry versions.

For a group, use `ramure plan publish navigation` to review all members.
Prepare version and compatibility changes in the repositories before
integration. `ramure release check navigation` verifies the plan and prints
a digest for each tag policy. Publishing locally, pushing to a forge and
registering in General are separate operations.

### Require CI before publication

On GitHub, you can require a successful workflow and specific jobs on the
exact integration commit. Projects without this setting need no CI client.

<details>
<summary>Configure required GitHub Actions jobs</summary>

Add this table to the Project.toml of each package or application that needs
a release gate. Use the exact job names displayed by GitHub Actions.

```toml
[ramure.ci]
provider = "github"
workflow = "CI.yml"
required_jobs = ["Linux", "Windows", "macOS"]
```

Run the workflow on pushes to the integration branch (normally dev). Install
the GitHub CLI on the publishing host and authenticate it for read access to
Actions. After pushing dev, wait for the workflow to complete. Ramure checks
the latest push run for that branch and exact commit. The workflow and every
listed job must succeed. Missing, skipped or duplicate required jobs block
publication. Re-run failed jobs and retry the same operation. Update the list
when renaming jobs or changing the platform matrix.

The policy comes from each integrated commit. Ramure checks the group before
creating release refs, on resumption and before sending pending releases.
The release commit has the same tree as the tested commit. This policy adds
no CI requests to local work, integration, dev pushes or offline planning.
Omit the table to disable the gate. Only github.com is supported here.
Direct Git operations and external registry requests remain independent.

</details>

## Reference

<details>
<summary>Installation, existing clones and synchronization</summary>

### Standalone archives

The Binaries workflow builds Linux and macOS archives for x86-64 and
ARM64, plus Windows x86-64. Verify the archive against `SHA256SUMS`
before unpacking it. Keep the bundle together and add its `bin` directory
to PATH. Git and a compatible Julia installation are needed for development.

A successful TagBot run selects a release published during that run.
If several versions were released together, dispatch Binaries once for
each tag. To recover an interrupted upload, rerun the failed publish job
while the original build artifacts are available (three days). Existing
files must match. A complete release is verified and left untouched.

### Start in an existing local repository

Run `ramure init` from anywhere in a clone to add a minimal `[ramure]` section
to the root Project.toml. Review the unstaged change before committing.
Existing settings are preserved. Preview with `ramure init --dry-run`.
To apply only the action you reviewed, copy the identifier printed after
`Review` and run `ramure init --expect PIN`, replacing `PIN` with that identifier.
Keep the same mode flags for both commands. If the proposed action changes
or the shared file has been edited, preview again before applying.

When sharing is unsafe (for example during a conflict), Ramure explains why
and registers the clone locally with `ramure.schema=1` in Git configuration.
Run the same command again after resolving the issue. Local registration is
shared by linked worktrees and can be removed with
`git config --local --unset ramure.schema`.
Use `--local` to leave the working tree untouched or `--shared` to require
shared settings without fallback. Initialization needs no remote or commit.
It never stages files, changes branches or installs dependencies.

### Synchronize a tracked Git branch

Run `ramure fetch` to refresh remote references, then `ramure plan sync`
to compare the current branch with its cached upstream. Inspect the changes
before running `ramure sync --expect PIN` with the printed review pin.
Only clean fast-forwards are supported. Diverged branches need manual review.
This operation synchronizes Git only. Run `ramure doctor` to inspect the new
Julia metadata before instantiating the team manifest.

</details>

<details>
<summary>Inspect environments, manifests and branch settings</summary>

### Inspect a project

Run these commands from a project root.

```sh
ramure status
ramure status julia
ramure doctor
ramure check --ci
```

`ramure doctor` checks the selected manifest and path dependency graph offline.
It distinguishes missing locks, source identity problems and dependency changes.
Code-only edits require no repair. Exit code zero means metadata is consistent,
not that the packages are installed or their tests have passed.

`ramure status` reports the current commit, branch and working tree state.
The Julia diagnostic and CI check validate declared project settings,
branch names and script paths without executing scripts. They do not resolve
dependencies or execute package imports. `ramure status julia` also lists the
manifest selected by Julia, each locked source and version, and the version
declared by local checkouts. A mismatch or missing path requires review.
Registry labels come from the manifest and do not verify registry contents. Invalid input returns exit code 1.

When a manifest is present, `ramure check --ci` rejects missing local packages,
identity or version mismatches, and direct source declarations that would
redirect local dependencies. For the project and its local checkouts, it
checks that required dependencies are locked under the correct name and UUID.
It also checks versioned entries against declared compatibility, including
optional dependencies when present. Standalone projects without a manifest can still validate
their settings. For a Julia workspace, run `julia --project=. -e 'using Pkg; Pkg.instantiate()'`
at its root before CI or target execution. The CI check uses Julia’s compatibility
parser without resolving or modifying the lock. Use `ramure check` for settings alone.

Optional settings live in the project's existing `Project.toml`.

```toml
[ramure]
schema = 1
kind = "package"
integration_line = "dev"
publication_line = "main"
maintenance_suffix = "dev"
work_prefixes = ["feature/", "fix/", "bugfix/", "hotfix/", "work/"]

[ramure.targets.play]
script = "scripts/play.jl"
```

The suffix and prefixes describe branch roles for clients. Coordinated work always uses `feature/`.
Paths must resolve to files inside the project. Set the project kind explicitly to override automatic detection.

</details>

<details>
<summary>Plan a feature, integrate with Julia and recover interrupted work</summary>

### Plan a feature

Pass one path and expected origin URL per member. Update tracking refs yourself
first and use credential-free URLs. Only listed repositories participate.

```sh
ramure plan checkout navigation \
  ./Physics https://example.org/studio/Physics.jl.git \
  ./Game https://example.org/studio/Game.jl.git
```

The proposed name is `feature/navigation` throughout. The bases are the
individual integration commits. The planner refuses dirty checkouts, missing
or different tracking bases, repeated repositories, occupied features and
unexpected origins. A local feature must contain the current base. A feature
known only on the remote, or with a different tracked tip, needs review.
A missing local tracking ref does not prove a remote branch is absent.

Declare a feature once in a trusted workspace Project.toml. The workspace may
sit outside all source checkouts. Refer to it with `RAMURE_WORKSPACE` when
launching from a different directory.

After committing the work, use the library to inspect candidate commits and
approve integration. Supply a function that tests the exact candidates and
returns true on success.

```julia
using Ramure
members = feature_members("navigation")
integrate!("navigation", members; validate=qualify_candidates)
```

The callback receives one dictionary per member with keys including
`root`, `base`, `tip` and `candidate`. Run candidate tests in isolation.
The integration branch must be free in every worktree. Only the local
integration refs move. Each update checks both expected heads under Git
locks. Other programs do not honor Ramure's cooperative locks.

Git has no transaction spanning repositories. Before marking a local operation
complete, Ramure checks the participating worktrees and refs again. A change
detected during this pass leaves the journal open for recovery. Other tools
can still change a repository after it has been checked. If interrupted, inspect
`operation_status(first(members).first)` and use `ramure resume navigation`
with the same workspace. Ramure recognizes a candidate already applied even
if the process stopped before recording it. A changed head or dirty worktree
blocks replay. The first member's common Git directory holds the journal.
During local updates, other members keep a temporary `ramure-participant.toml`
in their common Git directories. It points to the group journal, so changing
the order or selecting a subset cannot bypass an unfinished operation.
Resume with the original group before starting overlapping work.
After a hard crash inspect any remaining ramure.lock and its owner before
manual recovery. No rollback or force update is attempted.

</details>

<details>
<summary>Run scripts with optional dependencies</summary>

### Script environments

Create a script with `ramure new script simulate`, then edit
`scripts/simulate.jl` and run `ramure run simulate`. To enable an existing
extra such as Test, use `ramure new script verify Test`. The command appends
a target to Project.toml and preserves existing text. It refuses to replace
a script or target. Creating the script requires hard link support. Editors
can call `create_target!("simulate"; root, expected=project_text)` to reject
a stale view. The script and project are separate filesystem operations.
After an abrupt shutdown, check both before retrying.

Use the main project's UUID and compatibility entries. A target can activate
additional names already in `[extras]` or `[weakdeps]`. For example, this
repository runs its suite with `ramure run test`.

```toml
[ramure.targets.test]
script = "test/runtests.jl"
extras = ["Test"]
```

The runner reads the applicable versioned or workspace manifest, normalizes
local paths and rejects resolution changes to shared dependencies. Instantiate
a workspace first. For a standalone package without a manifest, Ramure resolves
a temporary baseline. The generated environment is removed when execution
ends. It lives under `.ramure/env` if ignored by Git, otherwise under the system
temporary directory. Installed packages and compilation caches follow Julia's
depot settings. Only run trusted projects. A script can activate a different
environment or start its own child processes.

Use `RAMURE_JULIA` to select an installed Julia executable of the same minor
version. To inspect the environment without starting the target script, use
`with_target("test") do dir, path` with a callback that consumes the paths
before returning.

An editor can call `prepare_target!(scratch, "test"; root)` from a separate
Julia process. Pass a new private empty directory. The result gives
`environment` (the `target` subdirectory) and `script` (the original file).
Start Julia with that environment only after preparation succeeds. Keep the
directory until the script exits and remove it on success, error or cancellation.
Ramure refuses to reuse a populated directory.

</details>

### Isolated sessions

<details>
<summary>Work in separate Git worktrees and resolve Julia sources</summary>

Use `ramure checkout navigation --isolated` to leave the usual directories in
place. The session returns worktree paths under `~/.julia/dev/.ramure/`.
A second call checks ownership before reuse. An unrelated directory, a branch
occupied elsewhere, an incomplete Git operation or dirty files block the
checkout. Worktrees are never discarded automatically.

From a member's usual project directory, set `RAMURE_WORKSPACE` to the
coordinator directory if it is separate. Preview the worktree destinations,
then inspect the UUID-to-path mapping and run the isolated script.

```sh
ramure checkout navigation --isolated --dry-run
ramure checkout navigation --isolated
ramure status julia --session navigation
ramure run --session navigation play
```

The last two commands reopen an existing session without fetching or
switching. They accept local edits and fail if a member is absent, belongs
to another repository, or is on the wrong branch. Status reports `unresolved`
when there is no shared environment. For a configured session it verifies
which manifest Julia selects for each member and checks package names, UUIDs,
versions and worktree paths. A mismatch stops target preparation without
rewriting any files. Set `RAMURE_SESSION_PARENT` consistently to use a
different existing parent directory.

If a feature needs an unpublished Julia package without changing its branch,
declare it separately from the repositories you edit. For example, add
`local_sources = ["Renderer"]` alongside `members` in
`[ramure.features.navigation]` and define the checkout in the same workspace:

```toml
[ramure.repositories.Renderer]
path = "../Renderer"
origin = "https://example.org/team/Renderer.jl.git"
```

The key must match the package name. Ramure checks the Git root, origin,
package identity and path. Only the generated session environment refers
to the checkout. The package stays on its current branch and is excluded
from grouped checkout, integration and release. Use trusted sources only.
Local edits are visible immediately, so this is not a reproducible snapshot.
`ramure status julia --session navigation` lists the paths and current commits.
An explicit source and an imported manifest must agree if both name a package.

For tools that need a persistent Julia workspace, run
`ramure resolve --session navigation` once after isolated checkout.
This creates a parent Project.toml and Manifest.toml outside the repositories.
It resolves all members together, including nested workspaces. To reuse
unregistered local packages, add `--from /path/to/trusted/project`.
Ramure imports local paths from that project's manifest, checks package
identities and prefers the session worktrees by UUID. Registry dependencies
are resolved afresh. Pkg may download dependencies. Existing parent files
are never replaced. The command requires a filesystem supporting hard links.

```julia
using Ramure
session = open_session!("navigation")
sources = session_sources(session)  # package UUID => canonical worktree path
run_target("play"; root=last(session.members).first, session)
```

The example assumes the last member declares the play target. Pkg resolves
the selected member paths, including packages from nested Julia workspaces.
A shared dependency resolving to a different source or version prevents
launch. Use a new Julia process when switching sessions.

If a reviewed local integration branch is ahead of its remote, the Julia API
can open an isolated worktree at that exact local commit. Supply both full
commit IDs from your review. Use the same values for preview and execution.

```julia
members = [directory => origin]
pins = Dict(origin => (reviewed_remote_commit => reviewed_local_commit))
rows = open_session!("navigation", members; reviewed_bases=pins, dry_run=true)
session = open_session!("navigation", members; reviewed_bases=pins)
```

The live remote, tracking ref and local branch must match the review, and
the local commit must descend from the remote commit. This operation never
publishes the local commits. Synchronize the integration branch before
integrating any feature.

</details>

<details>
<summary>Run test matrices, set timeouts and retry selected jobs</summary>

Review the package names and exact Git revisions before running trusted code.

```sh
ramure plan test navigation default bounds
ramure test navigation default bounds --jobs 2
```

By default each job uses one Julia compute thread. Use `--threads 1,1`
for suites that require a separate interactive pool, such as audio tests.
The first number selects compute threads and the second selects interactive
threads per job. Their sum cannot exceed 64. Two jobs with `--threads 1,1`
can run four Julia threads concurrently. Pass the corresponding profile values to
`run_battery` as shown in the Prismatique guide.

Use `--timeout 600` to limit each Julia test process group to ten minutes,
including resolution
and compilation. The default is unlimited. A nonzero limit requires GNU
`timeout` or `gtimeout` and supports up to 86400 seconds. After five seconds
of grace the timer forces termination. A timed-out instance fails and the
remaining jobs continue. The CLI prints `running` before preparing each snapshot
and reports the child process duration in milliseconds when it finishes.
This duration excludes snapshot preparation. A running line alone does not
confirm completion. Julia callers can pass `started` and `progress` callbacks
to `run_battery` to distinguish starts from final results.

To repeat selected cells, keep the same group, instances and local edit policy.
For packages requiring preparation, set `build_before_test = ["Sample"]` or
`copy_stacks = ["Sample"]` in the feature table. Both default to empty lists.
Review the plan and pass its pin with `--expect` before building. Pkg.build
runs in the test copy and may download dependencies or run arbitrary code.
The stack option sets JULIA_COPY_STACKS to 1 on Unix and 0 on Windows.

Use `ramure plan test navigation default bounds --only Sample:bounds` with a real
member name, then `ramure test navigation default bounds --only Sample:bounds --expect PIN`.
Repeat `--only` for additional cells. The pin covers the full workspace plan, including
repositories outside the selection. Only selected results count toward this exit status.

Each instance runs `Pkg.test` on a private checkout of the member commit with a private
writable depot. The default instance uses Julia's automatic bounds checks.
The bounds instance forces checks on. The Julia API returns results in
dependency order. An absent test suite is shown as `no_suite`.
An empty run, a failed test or a dirty member gives a nonzero exit status.
Add `--committed` to both commands to explicitly exclude local edits.
This runs trusted code with the caller's permissions. It does not sandbox tests.
If a feature includes a Julia workspace member, include all its workspace peers.
Ramure checks out each reviewed commit, resolves the temporary workspace and
verifies the package paths before testing. Other members use their own project. Paths
outside a snapshot require a separate workspace resolution.

</details>

<details>
<summary>Verify a qualification receipt</summary>

On a trusted CI runner, instantiate the locked environment in a clean checkout.
Run `ramure qualify default ci/123 qualification.toml` to execute
`test/runtests.jl` in a fresh Julia with `RAMURE_PROFILE=default`.
The command runs project code with the runner's permissions. Use a disposable
runner without publishing credentials. It writes a new catalogue only after
the test entry returns successfully and the input files still match. Use
a unique evidence identifier that points to retained CI logs. Review the
embedded manifest before distributing the catalogue through a trusted channel.
For a project with a test target or a test project, Ramure calls
`Pkg.test(; allow_reresolve=false)` so Julia loads the declared test
dependencies without relaxing the lock. Use the actual run profile
(for example `dev`) when generating a catalogue for an application.

Run `ramure qualification PROFILE CATALOGUE` against a trusted TOML catalogue.
A zero exit status requires a passing record for the exact manifest bytes,
Julia version, platform (Sys.MACHINE) and profile. The catalogue uses
`schema = 1` and an array of `[[runs]]` containing `manifest_sha256`, `julia`,
`platform`, `profile`, `passed` and an `evidence` identifier. Distribution
records also carry the full manifest text in `manifest` and
the project file digest in `project_sha256`.

Trust in the publisher comes from the distribution channel. A receipt covers
the dependency selection. Application code can still change after the test.
Allowed local paths are `.` for the owning project and declared Julia
workspace members inside its directory. Their names, UUIDs and versions
must match the manifest. The receipt binds every member's Project.toml,
including unnamed test environments, through `workspace_sha256`.
External or linked member projects need separate qualification.

</details>

<details>
<summary>Plan versions, integrate, push later, publish tags and resume</summary>

Ramure accepts workspace-based release plans. Choices
use package names. They are stored locally under Git metadata and can be
overridden for a preview with `release_matrix("navigation"; choices=...)`.

```sh
ramure plan publish navigation
ramure release set navigation Game 2.0.0
ramure release set navigation Physics patch
ramure release check navigation
```

A new Julia package can publish its declared version (for example 0.1.0)
without incrementing it. When main and dev already point to the same commit,
select the package explicitly with `ramure release set navigation Physics 0.1.0`.
An unchanged package is otherwise skipped. Use a full clone with tags.
Ramure checks local version tags and release commits, then checks origin tags
before publication. Verify registry availability separately.

The matrix compares the current publication commit to the integrated
Project.toml. After the first release, a version must increase and match the
prepared project version. Blockers include dependency UUID disagreement,
missing or incompatible bounds among members, tags and development paths.
A proposal never rewrites another package's compatibility entries.

An application can include packages from its Julia `[workspace]`. A local
source must point to a declared member committed in the same tree. Ramure
checks the member's name, UUID and version against the application's
dependencies and checks the members' dependencies against the release group.
External development paths and revision overrides block publication.

The integrated root needs a version. If the previous application commit
lacked a root Project.toml, or its workspace had neither a root version
nor a UUID, exactly one stable `vX.Y.Z` tag
on its publication commit supplies the baseline. A tag on another branch
still counts towards the minimum next version.

An interactive client can pass the displayed rows back to Ramure. The
following edit fails if another client changed the matrix while it was
open. Refresh the display before asking the user to retry.

```julia
rows = release_matrix("navigation"; root)
set_release!(root, "navigation", "Game", "2.0.0"; expected=rows)
```

The lock serializes edits to the choices for this feature. Git operations
remain independent. Publication checks the branch tips again.

For an isolated session, first commit the work in every member. Leave each
integration branch free in all worktrees. Ramure will stop if one is occupied.
From a member with the same workspace and session parent, run

```sh
ramure plan integrate navigation --isolated
ramure integrate navigation --test --isolated --expect PIN
```

Replace PIN with the review digest printed after the ordered branch pairs.
It binds the origins, paths, feature tips, integration bases and current checkouts.
After an interruption, use `ramure resume navigation --isolated --expect PIN`
with the original digest. Omit `--isolated` throughout for an in-place group.
A remote, dirty, or occupied branch discrepancy requires inspection before retrying.

For a second local integration before sending any changes, use the same explicit
option in both steps. The local integration branch must descend from the cached
origin revision, which Ramure also checks against the server.

```sh
ramure plan integrate navigation --isolated --local-ahead
ramure integrate navigation --test --isolated --local-ahead --expect PIN
```

Review both commit IDs for each repository. The digest covers both. Resume with
the original digest as above. The usual integration push includes earlier local
commits. If the journal has since changed, review all accumulated commits on
the integration lines of the named group from the original workspace.

```sh
ramure plan push dev navigation
ramure push dev navigation --expect PIN
```

Only fast-forwards are allowed. After partial delivery, run the plan again
and use its new digest. Already synchronized repositories are skipped.

To send the completed integration, review the destinations and commits first.
Each push has its own digest. Send the integration before preparing a publication,
which replaces the local operation journal.

```sh
ramure plan push integrate navigation --isolated
ramure push integrate navigation --isolated --expect INTEGRATION_PUSH_PIN
ramure release check navigation
ramure publish navigation --test --product-tags --expect RELEASE_PIN
ramure plan push publish navigation
ramure push publish navigation --expect PUBLICATION_PUSH_PIN
```

For an existing local Git merge made outside Ramure, check out the clean
integration branch in each participating repository. Its parents must be
the current remote integration commit and the named feature tip, in that
order. The feature must descend from the remote base and the merge must
have exactly the feature tree. Review and test that group before sending it.

```sh
ramure plan adopt navigation
ramure adopt navigation --test --expect ADOPTION_PIN
ramure plan push integrate navigation
ramure push integrate navigation --expect PUSH_PIN
```

Adoption records the existing commits in the local operation journal.
It does not move branches, create another merge or send anything.

Integration sends the integration branch alone. Publication sends both release
branches and any tags created by that operation. Git must support atomic pushes
per repository. There is no transaction across repositories. After a network
failure, review again and repeat with the same digest. Ramure skips completed
repositories and stops on unexpected refs. Avoid concurrent remote writers.

`ramure integrate navigation --test` and `ramure publish navigation --test`
execute project tests in disposable clones of the candidate commits. Use
only on trusted code. For multiple package roots, Ramure resolves the exact
candidate paths together in a fresh parent environment and runs `Pkg.test`
without allowing a fallback resolution. This checks joint compatibility
independently of individual manifests. A single package uses its own project.
For applications, nested packages, or checks against production locks, pass
a dedicated validator to `integrate!` or `publish!`. Publication requires
both release branches to be unoccupied. Updates are local. Registry tags are
deferred to TagBot. For standalone products `publish!(name; validate,
tag_mode=:local)` creates local tags as part of the per-repository transaction.

For mixed groups, copy the product pin from `ramure release check navigation`
and run `ramure publish navigation --test --product-tags --expect PIN`.
This creates local tags only for applications. If your registry expects
maintainers to tag packages themselves, use the `all-tags` pin with
`ramure publish navigation --test --all-tags --expect PIN`. This creates
one root version tag per changed repository and the explicitly declared workspace tags below. Without either flag use the registry
pin and leave tag creation to the registry workflow. Ramure checks remote
version tags before publication and again before sending pending updates. Ramure checks the reviewed commits, versions, origins,
membership and tag policy again after testing and before moving any branch.
For a separately registered package inside a workspace, declare the member
directory and its tag prefix in the root Project.toml. The directory must
appear in `[workspace].projects`. For example, with `--all-tags` this makes
`runtime-v1.1.1` and the root tag point to the same release commit when
the version in `runtime/Project.toml` advances to 1.1.1.

```toml
[workspace]
projects = ["runtime"]

[ramure.member_tags]
runtime = "runtime-v"
```

Ramure reads member versions from committed files. A changed member tree
requires a version increase. Unchanged members receive no tag. Prefixes
must be unique and end in `-v`. Review the extra tags before publishing.
They share the root's Git transaction and are omitted in the other modes.

If the process stops after writing the publication journal, use
`ramure resume publication navigation --expect PIN` with the original pin.
Inspect progress with `pending_publication("navigation"; root)`. The result
lists the original rows, completed package names inferred from Git, the pin
and the tag policy. A completed operation returns `nothing`. Resume reconstructs
the reviewed versions and dependency order, rejects changed choices or tags,
then checks the qualified commits and origins before advancing remaining refs.
Each repository is updated separately, so a partially applied group is possible.

</details>

<details>
<summary>Generate packages with PkgTemplates</summary>

Load PkgTemplates alongside Ramure in your tooling environment. Neither tool
becomes a dependency of the package you generate.

```julia
using PkgTemplates, Ramure
Ramure.package_template(user="Example", forge=:github)("FirstPackage")
Ramure.package_template(user="Team", forge=:gitlab, host="git.example.org",
    ssh=true)("SecondPackage")
```

The factories start at 0.1.0 and set up local main and dev branches at the
same generated commit. GitLab uses GitLab CI in place of GitHub workflows.
The remote URL is configured locally. Create the remote and publish the
branches separately. A regular PkgTemplates template stays unchanged.

For another forge or an existing template, add `Ramure.template_plugin()`
alongside `ProjectFile(version=v"0.1.0")` and `Git(branch="main")`.
Choose a stable project version and match the plugin's `publication` to Git's
branch. With Git disabled, only project metadata is generated. A separate
test project keeps its native Pkg.test workflow.

</details>

<details>
<summary>Browse shared documentation</summary>

Declare a repository named `Documentation` under `[ramure.repositories]`
and include it in `[ramure.features.documentation].members`. Run `ramure docs`
to list the committed Markdown pages under its `docs/src` directory and the
exact revision. Use `ramure docs docs/src/index.md` to print a page.
The reader checks the configured origin, reads regular Git blobs only and
never evaluates Documenter code, triggers deployment or includes local edits.

</details>

## Contributing

Run `julia --project=. -e 'using Pkg; Pkg.test()'` in a checkout. Tests use
disposable local repositories and require no forge credentials. Start features
from `dev`. Integrate by merge, qualify the exact tree on `main`, then
register it. TagBot tags the registered commit. CI runs the project's own
`ramure check --ci` alongside tests on Linux, macOS and Windows.

Distributed under the [European Union Public Licence 1.2](LICENSE).

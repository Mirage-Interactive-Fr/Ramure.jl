# Ramure.jl

[![CI](https://github.com/Mirage-Interactive-Fr/Ramure.jl/actions/workflows/CI.yml/badge.svg)](https://github.com/Mirage-Interactive-Fr/Ramure.jl/actions/workflows/CI.yml)

Plan work across Julia packages in separate Git repositories. Ramure checks
each repository's own integration branch and proposes a version for each
deliverable. A game can ship a major release while a library ships a patch.

**0.1 is read-only.** All checks use local data. No command fetches, stashes,
changes branches, modifies project files, creates tags or pushes to a forge.
A successful plan describes a point in time. Revalidate it before making changes.

## Install

Use Julia 1.13 or later and Git 2.31 or later. Before registration in General,
install from the public repository in the Julia package prompt.

```text
pkg> app add https://github.com/Mirage-Interactive-Fr/Ramure.jl
```

With Julia's app directory on your PATH, type `ramure --help`. To try the
checkout without installing a shim, run `julia --project=. -m Ramure --help`.
For the library, use `Pkg.add(url="https://github.com/Mirage-Interactive-Fr/Ramure.jl")`.

## Inspect a project

Run these commands from a project root.

```sh
ramure status
ramure status julia
ramure check --ci
```

Git status reports the current commit, branch and working tree state.
The Julia diagnostic and CI check validate declared project settings,
branch names and script paths without executing scripts. They do not resolve
dependencies or verify runtime imports. Invalid input returns exit code 1.

Optional settings live in the project's existing `Project.toml`.

```toml
[ramure]
schema = 1
kind = "package"
integration_line = "dev"
publication_line = "main"

[ramure.targets.play]
script = "scripts/play.jl"
```

Paths must resolve to files inside the project. Without an explicit kind,
the default is `package`, or `application` when an `[etendu]` table exists.

## Plan a feature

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

## Plan independent releases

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

## Contributing

Run `julia --project=. -e 'using Pkg; Pkg.test()'` in a checkout. Tests use
disposable local repositories and require no forge credentials. Start features
from `dev`. Integrate by merge, qualify the exact tree on `main`, then
register it. TagBot tags the registered commit. CI runs the project's own
`ramure check --ci` alongside tests on Linux, macOS and Windows.

Distributed under the [European Union Public Licence 1.2](LICENSE).

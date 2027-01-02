# Use full ref names and read-only Git plumbing. Never refresh the tracking refs.
function git(root, args...)
    cmd = git_command(vcat(String["--no-optional-locks", "--no-replace-objects", "-c", "core.fsmonitor=false", "-C", root], String[args...]))
    return chomp(read(cmd, String)) |> String
end

struct Repository
    root::String
    head::String
    branch::String
    dirty::Bool
end

"""Inspect the checkout containing dir, including untracked files."""
function inspect_repo(dir::AbstractString=pwd())
    root = realpath(git(dir, "rev-parse", "--show-toplevel"))
    head = git(root, "rev-parse", "--verify", "HEAD")
    branch = git(root, "branch", "--show-current")
    dirty = !isempty(git(root, "status", "--porcelain=v1", "--untracked-files=normal"))
    return Repository(root, head, branch, dirty)
end

struct Checkout
    root::String
    branch::String
    base::String
    tip::String
    action::Symbol
end

function check_branch(root, branch)
    startswith(branch, "-") && invalid("Invalid branch: $branch")
    git(root, "check-ref-format", "refs/heads/$branch")
end

function check_idle(root)
    for file in ("MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-apply",
                 "rebase-merge", "sequencer", "BISECT_LOG", "index.lock")
        path = git(root, "rev-parse", "--path-format=absolute", "--git-path", file)
        ispath(path) && invalid("Git operation in progress: $file")
    end
end

function checkout_row(p, branch, origin; reviewed=nothing)
    r = inspect_repo(p.root)
    check_branch(p.root, p.publication)
    r.root == p.root || invalid("Expected repository root: $(p.root)")
    r.dirty && invalid("Uncommitted changes in $(r.root)")
    check_idle(r.root)
    check_branch(r.root, p.integration)
    check_branch(r.root, branch)
    branch in (p.integration, p.publication) && invalid("Feature overlaps a reserved branch")
    actual = git(r.root, "remote", "get-url", "origin")
    actual == origin || invalid("Unexpected origin in $(p.root)")
    refs = Dict{String,String}()
    for row in split(git(r.root, "for-each-ref", "--format=%(refname) %(objectname)",
                         "refs/heads", "refs/remotes/origin"), '\n'; keepempty=false)
        key, oid = split(row, ' ')
        refs[key] = oid
    end
    localref(name) = get(refs, "refs/heads/$name", "")
    remote(name) = get(refs, "refs/remotes/origin/$name", "")
    base = localref(p.integration)
    tracked = remote(p.integration)
    if isnothing(reviewed)
        !isempty(base) && base == tracked ||
            invalid("Missing or unsynchronized $(p.integration) in $(p.root)")
    else
        !isempty(base) && !isempty(tracked) && reviewed == (tracked => base) ||
            invalid("Reviewed integration revisions changed at $(p.root)")
        git(r.root, "merge-base", "--is-ancestor", tracked, base)
    end
    for item in split(git(r.root, "worktree", "list", "--porcelain", "-z"), '\0')
        if item == "branch refs/heads/$branch" && r.branch != branch
            invalid("Feature already checked out in another worktree")
        end
    end
    tip, upstream = localref(branch), remote(branch)
    if isempty(tip) && isempty(upstream)
        for ref in keys(refs), prefix in ("refs/heads/", "refs/remotes/origin/")
            name = prefix * branch
            (startswith(ref, name * "/") || startswith(name, ref * "/")) &&
                invalid("Branch namespace collision: $ref")
        end
        return Checkout(p.root, branch, base, base, :create)
    end
    isempty(tip) && invalid("Remote-only feature requires explicit adoption")
    !isempty(upstream) && upstream != tip && invalid("Feature and tracking ref differ")
    git(r.root, "merge-base", "--is-ancestor", base, tip)
    return Checkout(p.root, branch, base, tip, r.branch == branch ? :current : :select)
end

"""
    plan_checkout(feature, members)

Inspect an explicit iterable of repository path => expected origin URL pairs.
Require local integration refs to match the last known origin refs. Existing
features must contain the current base. Returns suggestions, never writes.
"""
plan_checkout(feature::AbstractString, members) = _checkout_rows(feature, members, Dict())

function _checkout_rows(feature, members, reviewed_bases)
    isempty(feature) && invalid("Missing feature name")
    startswith(feature,"-") && invalid("Feature names cannot start with a dash")
    startswith(feature, "feature/") && invalid("Pass the feature name without feature/")
    rows = Checkout[]
    seen = Set{String}()
    for (dir, origin) in members
        p = read_project(dir)
        common = realpath(git(p.root, "rev-parse", "--path-format=absolute", "--git-common-dir"))
        common in seen && invalid("Duplicate repository: $(p.root)")
        push!(seen, common)
        push!(rows, checkout_row(p, "feature/$feature", origin; reviewed=get(reviewed_bases, origin, nothing)))
    end
    isempty(rows) && invalid("No repositories requested")
    return rows
end

"""Compare the checked-out branch to its cached upstream without fetching or merging."""
function sync_status(dir=pwd())
    root = realpath(git(dir,"rev-parse","--show-toplevel"))
    branch = git(root,"branch","--show-current")
    head = git(root,"rev-parse","--revs-only","HEAD")
    upstream = isempty(branch) ? "" : git(root,"for-each-ref","--format=%(upstream)","refs/heads/"*branch)
    tip = isempty(upstream) ? "" : git(root,"rev-parse","--revs-only",upstream)
    ahead = behind = 0
    environment_files = String[]
    state = if isempty(head)
        :unborn
    elseif isempty(branch)
        :detached
    elseif isempty(upstream)
        :untracked
    elseif isempty(tip)
        :missing
    elseif head == tip
        :current
    elseif git(root,"rev-parse","--is-shallow-repository") == "true"
        :shallow
    else
        ahead,behind = parse.(Int,split(git(root,"rev-list","--left-right","--count",head*"..."*tip)))
        if behind > 0
            paths = git(root,"diff","--no-ext-diff","--no-textconv","--no-renames","--name-only","-z",head,tip,
                "--",":(glob)**/Project.toml",":(glob)**/Manifest*.toml",":(glob)**/JuliaProject.toml",":(glob)**/JuliaManifest*.toml")
            append!(environment_files,split(paths,'\0';keepempty=false))
        end
        behind == 0 ? :ahead : ahead == 0 ? :behind : :diverged
    end
    pin = bytes2hex(sha256(join((root,branch,head,upstream,tip),'\0')))
    return (;root,branch,head,upstream,tip,ahead,behind,state,environment=!isempty(environment_files),environment_files,pin)
end

"""Fetch remote refs only. No recursive submodule updates or working tree changes."""
function fetch_updates!(dir=pwd())
    git(dir,"fetch","--all","--no-recurse-submodules","--no-write-fetch-head","--no-auto-maintenance")
    return sync_status(dir)
end

"""Apply only a reviewed fast-forward from the cached upstream, without stashing."""
function sync_branch!(dir=pwd();expected)
    root = realpath(git(dir,"rev-parse","--show-toplevel"))
    return with_locks([root=>""]) do
        check_idle(root)
        inspect_repo(root).dirty && invalid("Review uncommitted changes before synchronizing")
        plan = sync_status(root)
        plan.pin == expected || invalid("Synchronization plan changed. Review again.")
        plan.state === :behind || invalid("Expected an incoming fast-forward")
        git(root,"-c","merge.autoStash=false","-c","submodule.recurse=false","merge",
            "--ff-only","--no-autostash","--no-overwrite-ignore",plan.tip)
        git(root,"rev-parse","HEAD") == plan.tip || invalid("Unexpected revision after synchronization")
        sync_status(root)
    end
end

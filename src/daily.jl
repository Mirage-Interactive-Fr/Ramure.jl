# Daily local workflow: offline workspace status, membership and staged commits.
# Internals are daily_ prefixed. Nothing here contacts a remote: origins come
# from local configuration and ahead/behind counts use cached tracking refs.

"""
    local_members(root, name=nothing)

Return the `path => origin` pairs selected for daily work under `root`.
With a feature `name`, read the members declared in the workspace project at
`root` in dependency order; a member without a declared origin pairs with an
empty string. With `name === nothing`, return only the repository containing
`root`, paired with its configured origin URL or an empty string when no
`origin` remote exists.
"""
function local_members(root, name=nothing)
    name isa Union{Nothing, AbstractString} || invalid("Expected a feature name or nothing")
    dir = realpath(root)
    if isnothing(name)
        top = daily_toplevel(dir)
        return [top => daily_origin(top)]
    end
    key = String(name)
    cfg = definitions(dir)
    features = table(cfg, "features")
    haskey(features, key) || invalid("Undeclared feature: $key")
    feature = table(features, key)
    checkkeys(feature, ("members", "depends_on", "releases", "build_before_test", "copy_stacks", "local_sources"), "feature $key")
    names = toposort(get(feature, "members", nothing), table(feature, "depends_on"))
    repos = table(cfg, "repositories")
    members = Pair{String, String}[]
    for member in names
        row = table(repos, member)
        checkkeys(row, ("path", "origin"), "repository $member")
        path = expanduser(field(row, "path", ""))
        origin = get(row, "origin", "")
        origin isa String || invalid("Expected a string origin for repository $member")
        push!(members, realpath(joinpath(dir, path)) => origin)
    end
    return members
end

"""
    workspace_status(root, name=nothing)

Inspect the repositories selected by `local_members(root, name)` without
contacting any remote. Returns one row per repository with the fields `path`,
`branch`, `dirty`, `ahead`, `behind`, `origin`, `staged` and `head`. `staged`
lists the paths whose index entries differ from HEAD, or the conflicted paths
when the index has unresolved entries. `ahead` and `behind` count commits
between HEAD and the cached `refs/remotes/origin/<branch>` ref and stay zero
when the branch or that ref is unknown. Repositories without an `origin`
remote report an empty `origin`, repositories without commits report an empty
`head`, and detached checkouts report an empty `branch`.
"""
function workspace_status(root, name=nothing)
    return [daily_status_row(path) for (path, _) in local_members(root, name)]
end

"""
    commit_plan(root, name, message)

Plan a commit of the currently staged changes in the repositories selected by
`local_members(root, name)` with `message`. Returns a named tuple with the
fields `root`, `name`, `message`, `rows`, `entries` and `pin`. Each row carries
`path`, `root`, `origin`, `branch`, `head`, `files`, `staged`, `commit` and
`state`: `files` and `staged` list the staged paths, `commit` is `nothing`
until the plan is applied, and `state` is `:staged` or `:empty`. Repositories
with nothing staged are planned as `:empty` and skipped when applied.
`entries` holds the parsed index entries binding each row.

The plan is read-only. It refuses repositories with a Git operation in
progress, unresolved index conflicts, or staged paths that also have unstaged
edits, and it refuses duplicate repositories and members that are not
repository roots. The `pin` binds the message, the membership and the exact
staged content so a later apply can detect any change.
"""
function commit_plan(root, name, message)
    message isa AbstractString || invalid("Expected a commit message")
    text = String(message)
    isempty(strip(text)) && invalid("Empty commit message")
    occursin('\0', text) && invalid("Invalid commit message")
    members = local_members(root, name)
    rows = NamedTuple[]
    entries = []
    seen = Set{String}()
    for (path, origin) in members
        row, planned = daily_plan_row(path, origin)
        common = common_dir(row.path)
        common in seen && invalid("Duplicate repository: $(row.path)")
        push!(seen, common)
        push!(rows, row)
        push!(entries, planned)
    end
    isempty(rows) && invalid("No repositories requested")
    pin = daily_commit_pin(text, rows, entries)
    return (; root=realpath(root), name=isnothing(name) ? nothing : String(name),
            message=text, rows=rows, entries=entries, pin=pin)
end

"""
    commit_group!(plan)

Apply a reviewed `commit_plan`. Every `:staged` row is rechecked against the
plan (HEAD, branch and the exact staged content) and then committed with a
standard `git commit`, so hooks run and a hook failure aborts that repository
with a `ProcessFailedException`. Only the index is committed: worktree files,
untracked files and unstaged edits are never touched. `:empty` rows are
skipped after rechecking that their index is still empty.

Each committed repository records a durable receipt in `ramure-commit.toml`
inside its common Git directory. Retrying the same plan verifies recorded
receipts and skips those rows (`:existing`), reconciles a commit that landed
before a failure was reported, and refuses receipts whose commit left the
current history. The receipt of an older completed plan does not block a new
plan. Returns `(; rows, pin)` with row states `:committed`, `:existing` or
`:empty`.
"""
function commit_group!(plan)
    plan isa NamedTuple || invalid("Expected a plan from commit_plan")
    all(key -> hasproperty(plan, key), (:root, :name, :message, :rows, :entries, :pin)) ||
        invalid("Expected a plan from commit_plan")
    rows, entries = plan.rows, plan.entries
    daily_commit_pin(plan.message, rows, entries) == plan.pin || invalid("Invalid commit plan")
    members = local_members(plan.root, plan.name)
    length(members) == length(rows) == length(entries) || invalid("Commit membership changed")
    return with_locks(members) do
        local_members(plan.root, plan.name) == members || invalid("Commit membership changed")
        for ((path, _), row) in zip(members, rows)
            realpath(path) == row.path || invalid("Commit membership changed")
        end
        results = NamedTuple[]
        for (row, planned) in zip(rows, entries)
            if row.state === :empty
                daily_check_unmerged(row.path)
                paths, _ = daily_index_entries(row.path, daily_base(row.path, daily_head(row.path)))
                isempty(paths) || invalid("Index changed at $(row.path). Review the commit plan again.")
                push!(results, daily_result_row(row, nothing, :empty))
                continue
            end
            row.state === :staged || invalid("Invalid commit plan")
            push!(results, daily_commit_row(row, planned, plan.message, plan.pin))
        end
        return (; rows=results, pin=plan.pin)
    end
end

function daily_toplevel(path)
    io = IOBuffer()
    cmd = `$(git_cmd()) --no-optional-locks --no-replace-objects -c core.fsmonitor=false -C $path rev-parse --show-toplevel`
    success(pipeline(cmd; stdout=io, stderr=devnull)) || invalid("Not a Git repository: $path")
    return realpath(chomp(String(take!(io))))
end

function daily_origin(root)
    "origin" in split(git(root, "remote"), '\n'; keepempty=false) || return ""
    return git(root, "remote", "get-url", "origin")
end

# Resolve a single ref to its object ID, or return an empty string when the
# ref does not exist locally. Never fetches or refreshes tracking refs.
function daily_verify(root, ref)
    io = IOBuffer()
    cmd = `$(git_cmd()) --no-optional-locks --no-replace-objects -c core.fsmonitor=false -C $root rev-parse --verify $ref`
    success(pipeline(cmd; stdout=io, stderr=devnull)) || return ""
    return chomp(String(take!(io)))
end

daily_head(root) = daily_verify(root, "HEAD")

# The diff base for the index: HEAD, or the empty tree on an unborn branch.
function daily_base(root, head)
    isempty(head) || return head
    cmd = `$(git_cmd()) --no-optional-locks --no-replace-objects -c core.fsmonitor=false -C $root hash-object -t tree --stdin`
    return chomp(read(pipeline(cmd; stdin=devnull), String))
end

# Parse `git diff --raw -z` output into (path, mode, oid, status) entries.
# The new mode and object ID plus the status letter determine the committed
# content, so equal entry vectors mean equal commits.
function daily_parse_entries(raw)
    fields = split(raw, '\0'; keepempty=false)
    iseven(length(fields)) || invalid("Unexpected Git diff output")
    entries = NamedTuple{(:path, :mode, :oid, :status), Tuple{String, String, String, String}}[]
    index = 1
    while index <= length(fields)
        parts = split(fields[index], ' '; keepempty=false)
        length(parts) == 5 || invalid("Unexpected Git diff output")
        push!(entries, (; path=String(fields[index + 1]), mode=String(parts[2]),
                        oid=String(parts[4]), status=String(parts[5])))
        index += 2
    end
    return entries
end

function daily_index_entries(root, base)
    raw = git(root, "diff", "--cached", "--raw", "-z", "--no-renames",
              "--no-ext-diff", "--no-textconv", base, "--")
    entries = daily_parse_entries(raw)
    return sort!([entry.path for entry in entries]), entries
end

function daily_commit_entries(root, base, head)
    raw = git(root, "diff", "--raw", "-z", "--no-renames",
              "--no-ext-diff", "--no-textconv", base, head, "--")
    return daily_parse_entries(raw)
end

# Conflicted paths come from the diff unmerged filter, whose output format is
# stable, instead of parsing the stage entries of ls-files.
function daily_staged_paths(root, head)
    if !isempty(git(root, "ls-files", "-u", "-z"))
        unmerged = git(root, "diff", "--name-only", "-z", "--diff-filter=U", "--no-renames",
                       "--no-ext-diff", "--no-textconv", "--")
        return sort!(unique!([String(path) for path in split(unmerged, '\0'; keepempty=false)]))
    end
    paths, _ = daily_index_entries(root, daily_base(root, head))
    return paths
end

function daily_check_unmerged(root)
    isempty(git(root, "ls-files", "-u", "-z")) || invalid("Unresolved conflicts at $root")
    return nothing
end

# A staged path that also has unstaged edits would commit content the user
# cannot see in the worktree, so refuse it instead of guessing.
function daily_check_partial(root, staged)
    isempty(staged) && return nothing
    changed = git(root, "diff", "--name-only", "-z", "--no-renames",
                  "--no-ext-diff", "--no-textconv", "--")
    dirty = Set(String(path) for path in split(changed, '\0'; keepempty=false))
    conflicts = sort!([path for path in staged if path in dirty])
    isempty(conflicts) ||
        invalid("Staged paths also have unstaged edits at $root: $(join(conflicts, ", "))")
    return nothing
end

function daily_status_row(path)
    top = daily_toplevel(path)
    top == realpath(path) || invalid("Expected a repository root: $path")
    branch = git(top, "branch", "--show-current")
    head = daily_head(top)
    dirty = !isempty(git(top, "status", "--porcelain=v1", "--untracked-files=normal"))
    origin = daily_origin(top)
    staged = daily_staged_paths(top, head)
    ahead = behind = 0
    if !isempty(branch) && !isempty(head)
        tip = daily_verify(top, "refs/remotes/origin/$branch")
        if !isempty(tip)
            counts = split(git(top, "rev-list", "--left-right", "--count", "$head...$tip"))
            ahead, behind = parse(Int, counts[1]), parse(Int, counts[2])
        end
    end
    return (; path=top, branch, dirty, ahead, behind, origin, staged, head)
end

function daily_plan_row(path, origin)
    top = daily_toplevel(path)
    top == realpath(path) || invalid("Expected a repository root: $path")
    check_idle(top)
    daily_check_unmerged(top)
    branch = git(top, "branch", "--show-current")
    head = daily_head(top)
    paths, entries = daily_index_entries(top, daily_base(top, head))
    daily_check_partial(top, paths)
    state = isempty(paths) ? :empty : :staged
    row = (; path=top, root=top, origin=origin, branch=branch, head=head,
            files=paths, staged=paths, commit=nothing, state=state)
    return row, entries
end

function daily_result_row(row, commit, state)
    return (; path=row.path, root=row.root, origin=row.origin, branch=row.branch,
            head=row.head, files=row.files, staged=row.staged, commit=commit, state=state)
end

function daily_commit_pin(message, rows, entries)
    io = IOBuffer()
    put(value) = print(io, ncodeunits(value), ':', value)
    put("ramure-commit-v1")
    put(message)
    for (row, planned) in zip(rows, entries)
        for value in (row.path, row.origin, row.branch, row.head, string(row.state))
            put(value)
        end
        for entry in planned
            for value in (entry.path, entry.mode, entry.oid, entry.status)
                put(value)
            end
        end
    end
    return bytes2hex(sha256(take!(io)))
end

daily_receipt(root) = joinpath(common_dir(root), "ramure-commit.toml")

# Return the recorded commit when this exact plan already committed the row and
# that commit is still in the current history, and nothing otherwise. A receipt
# from a different plan is history and never blocks a new plan.
function daily_receipt_skip(row, pin)
    file = daily_receipt(row.path)
    (ispath(file) || islink(file)) || return nothing
    islink(file) && invalid("Linked commit receipt at $(row.path)")
    isfile(file) || invalid("Invalid commit receipt at $(row.path)")
    data = TOML.parsefile(file)
    get(data, "pin", nothing) == pin || return nothing
    get(data, "complete", false) === true || invalid("Incomplete commit receipt at $file")
    commit = get(data, "commit", "")
    commit isa String && occursin(r"^(?:[0-9a-f]{40}|[0-9a-f]{64})$", commit) ||
        invalid("Invalid commit receipt at $file")
    cmd = `$(git_cmd()) --no-optional-locks --no-replace-objects -c core.fsmonitor=false -C $(row.path) merge-base --is-ancestor $commit HEAD`
    success(cmd) || invalid("Commit receipt does not match HEAD at $(row.path)")
    return commit
end

function daily_write_receipt(row, message, pin, commit)
    data = Dict{String, Any}("pin" => pin, "message" => message, "path" => row.path,
        "branch" => row.branch, "head" => row.head, "commit" => commit,
        "staged" => row.staged, "complete" => true)
    write_journal(daily_receipt(row.path), data)
    return nothing
end

# A previous attempt may have created the planned commit and only then failed,
# for example in a hook. Recognise it by its parent, its exact tree change and
# a clean index instead of committing a second time.
function daily_reconcile(row, entries, head)
    isempty(head) && return false
    isempty(git(row.path, "ls-files", "-u", "-z")) || return false
    git(row.path, "show", "-s", "--format=%P", head) == row.head || return false
    daily_commit_entries(row.path, daily_base(row.path, row.head), head) == entries || return false
    paths, _ = daily_index_entries(row.path, head)
    return isempty(paths)
end

function daily_commit_row(row, entries, message, pin)
    path = row.path
    skipped = daily_receipt_skip(row, pin)
    if !isnothing(skipped)
        return daily_result_row(row, skipped, :existing)
    end
    head = daily_head(path)
    if head != row.head
        daily_reconcile(row, entries, head) ||
            invalid("HEAD changed at $path. Review the commit plan again.")
        daily_write_receipt(row, message, pin, head)
        return daily_result_row(row, head, :existing)
    end
    git(path, "branch", "--show-current") == row.branch ||
        invalid("Branch changed at $path. Review the commit plan again.")
    check_idle(path)
    daily_check_unmerged(path)
    paths, current = daily_index_entries(path, daily_base(path, head))
    current == entries || invalid("Index changed at $path. Review the commit plan again.")
    daily_check_partial(path, paths)
    run(`$(git_cmd()) --no-optional-locks --no-replace-objects -c core.fsmonitor=false -C $path commit -q -m $message`)
    created = daily_head(path)
    (!isempty(created) && created != head) || invalid("Commit did not advance HEAD at $path")
    git(path, "show", "-s", "--format=%P", created) == head ||
        invalid("Unexpected commit parents at $path")
    daily_write_receipt(row, message, pin, created)
    return daily_result_row(row, created, :committed)
end

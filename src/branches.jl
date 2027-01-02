# Branch and worktree reviews read local refs and worktree registrations only.
# Planning never writes: no ref, index, journal or lock is touched. Applying a
# reviewed switch rebuilds the plan, requires the same pin under the repository
# lock, and moves a clean checkout with Git's non-overwriting options. No
# remote is contacted and no ref is created, moved or deleted here.
export branches_plan, branches_apply!

const BRANCHES_SCHEMA = 1

# Resolve a full ref name to its object id, or "" when the ref does not exist.
function branches_oid(root, ref)
    try
        return git(root, "rev-parse", "--verify", "--quiet", ref)
    catch err
        err isa ProcessFailedException || rethrow()
        return ""
    end
end

# Validate a branch name given on the command line. Git's own ref-format
# rejection surfaces as ArgumentError rather than a raw process failure.
function branches_name(root, branch)
    isempty(branch) && invalid("Missing branch name")
    any(isspace, branch) && invalid("Invalid branch name: $branch")
    try
        check_branch(root, branch)
    catch err
        err isa ProcessFailedException || rethrow()
        invalid("Invalid branch name: $branch")
    end
    return branch
end

# Parse `git worktree list --porcelain -z` into one named tuple per worktree.
# Every attribute belongs to the most recently listed worktree.
function branches_worktrees(root)
    rows = NamedTuple[]
    for item in split(git(root, "worktree", "list", "--porcelain", "-z"), '\0')
        if startswith(item, "worktree ")
            push!(rows, (; path=String(chopprefix(item, "worktree ")), head="", branch="",
                detached=false, locked=false, prunable=false))
        elseif isempty(rows)
            continue
        elseif startswith(item, "HEAD ")
            rows[end] = merge(rows[end], (; head=String(chopprefix(item, "HEAD "))))
        elseif item == "detached"
            rows[end] = merge(rows[end], (; detached=true))
        elseif startswith(item, "branch refs/heads/")
            rows[end] = merge(rows[end], (;
                branch=String(chopprefix(chopprefix(item, "branch "), "refs/heads/"))))
        elseif startswith(item, "locked")
            rows[end] = merge(rows[end], (; locked=true))
        elseif startswith(item, "prunable")
            rows[end] = merge(rows[end], (; prunable=true))
        end
    end
    return rows
end

# Flatten every field instead of hashing Dict or NamedTuple string syntax.
function branches_pin(action, root, args, rows, steps, external, extra=())
    parts = Any["ramure-branches", BRANCHES_SCHEMA, string(action), root, external]
    push!(parts, length(args))
    append!(parts, args)
    push!(parts, length(steps))
    append!(parts, steps)
    push!(parts, length(rows))
    for row in rows
        names = sort!(collect(keys(row)))
        push!(parts, length(names))
        for name in names
            push!(parts, name, row[name])
        end
    end
    for value in extra
        push!(parts, value)
    end
    return intent_digest(parts...)
end

"""
    branches_plan(root::String, args::Vector{String})

Review local branches and worktrees without writing anything. `args` is
`["branch"]` to list local branches with their tips, upstreams and occupying
worktrees, `["worktree"]` to list registered worktrees, or `["switch", branch]`
to review switching the checkout at `root` to an existing local branch.

The returned NamedTuple has `pin` (a deterministic digest of the reviewed
state), `root`, `args`, `action` (`:branch`, `:worktree` or `:switch`), public
sanitized `rows`, `steps` and `external=false` (nothing leaves the machine).
A switch plan also carries `branch`, `tip`, `from`, `head` and `current`
(whether the checkout already rests on `branch`).

Planning a switch refuses dirty or busy checkouts, branches checked out in
another worktree, malformed names and names without a local ref. Lists stay
available on dirty or detached checkouts. No ref, index, journal or lock is
written by planning.
"""
function branches_plan(root::String, args::Vector{String})
    isempty(args) && invalid("Missing branch action")
    args = String[args...]
    action = Symbol(args[1])
    action in (:branch, :worktree, :switch) || invalid("Unknown branch action: $(args[1])")
    if action === :switch
        length(args) == 2 || invalid("Expected exactly one branch name")
    else
        length(args) == 1 || invalid("Unexpected arguments for $(args[1])")
    end
    repo = inspect_repo(root)
    root = repo.root
    if action === :switch
        branch = branches_name(root, args[2])
        repo.dirty && invalid("Uncommitted changes in $root")
        check_idle(root)
        tip = branches_oid(root, "refs/heads/" * branch)
        isempty(tip) && invalid("Missing local branch $branch")
        current = repo.branch == branch
        for worktree in branches_worktrees(root)
            worktree.branch == branch && !current &&
                invalid("Branch $branch is checked out in another worktree")
        end
        from = isempty(repo.branch) ? "(detached)" : repo.branch
        rows = [intent_row(root=root, from=from, branch=branch, tip=tip,
            head=repo.head, current=current)]
        if current
            steps = ["Already on $branch; verify the checkout matches $tip"]
        else
            steps = ["Switch the clean checkout from $from to $branch",
                "Verify the checkout reaches $tip without overwriting local work"]
        end
        pin = branches_pin(action, root, args, rows, steps, false,
            (branch, repo.branch, repo.head, tip))
        return (; pin, root, args, action, branch, tip, from, head=repo.head,
            current, rows, steps, external=false)
    end
    worktrees = branches_worktrees(root)
    if action === :branch
        occupied = Dict{String,String}()
        for worktree in worktrees
            isempty(worktree.branch) || (occupied[worktree.branch] = worktree.path)
        end
        rows = Dict{String,String}[]
        output = git(root, "for-each-ref",
            "--format=%(refname)%00%(objectname)%00%(upstream)", "refs/heads")
        for line in split(output, '\n'; keepempty=false)
            fields = split(line, '\0'; keepempty=true)
            length(fields) == 3 || invalid("Unexpected Git ref listing")
            name = String(chopprefix(fields[1], "refs/heads/"))
            push!(rows, intent_row(branch=name, tip=String(fields[2]),
                current=(name == repo.branch), worktree=get(occupied, name, ""),
                upstream=String(chopprefix(fields[3], "refs/remotes/"))))
        end
        steps = ["Inspect local branches, their tips and worktrees without writing"]
        pin = branches_pin(action, root, args, rows, steps, false)
        return (; pin, root, args, action, rows, steps, external=false)
    end
    rows = [intent_row(path=worktree.path, head=worktree.head, branch=worktree.branch,
        detached=worktree.detached, locked=worktree.locked, prunable=worktree.prunable,
        current=(ispath(worktree.path) && realpath(worktree.path) == root))
        for worktree in worktrees]
    steps = ["Inspect registered worktrees without writing"]
    pin = branches_pin(action, root, args, rows, steps, false)
    return (; pin, root, args, action, rows, steps, external=false)
end

"""
    branches_apply!(plan)

Rebuild a reviewed plan and require the same `pin`. List plans only recheck
the current state and write nothing. A switch plan rechecks under the
repository lock, then moves the clean checkout with
`git switch --no-overwrite-ignore --no-guess` and verifies the resulting
branch, revision and cleanliness. The only accepted stale plan is a switch
whose own effect already completed: the checkout rests on the reviewed branch
at the reviewed tip. Returns the fresh plan with `state=:complete`.
"""
function branches_apply!(plan)
    fresh = branches_plan(plan.root, plan.args)
    if fresh.pin != plan.pin
        completed = fresh.action === :switch && plan.action === :switch &&
            fresh.current && fresh.branch == plan.branch &&
            fresh.tip == plan.tip && fresh.head == plan.tip
        completed || invalid("Branch plan changed. Review again.")
        return merge(fresh, (; state=:complete))
    end
    fresh.action === :switch || return merge(fresh, (; state=:complete))
    return with_locks([fresh.root => ""]) do
        current = branches_plan(fresh.root, fresh.args)
        current.pin == plan.pin || invalid("Branch plan changed. Review again.")
        current.current && return merge(current, (; state=:complete))
        root = current.root
        git(root, "-c", "submodule.recurse=false", "-c", "merge.autoStash=false",
            "switch", "--quiet", "--no-overwrite-ignore", "--no-guess", current.branch)
        after = inspect_repo(root)
        after.branch == current.branch && after.head == current.tip && !after.dirty ||
            invalid("Checkout changed at $root")
        return merge(branches_plan(root, current.args), (; state=:complete))
    end
end

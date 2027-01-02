# Offline operations deliberately use local refs only. Online membership and
# origin verification remain separate from these helpers.

export offline_plan, offline_apply!

function offline_mode(mode::Symbol)
    mode in (:checkout, :integrate) || invalid("Offline mode must be :checkout or :integrate")
    return mode
end

function offline_name(name::AbstractString)
    text = String(name)
    isempty(strip(text)) && invalid("Missing feature name")
    startswith(text, "-") && invalid("Feature names cannot start with a dash")
    startswith(text, "feature/") && invalid("Pass the feature name without feature/")
    return text
end

# Resolve the same ordered feature membership as feature_members, but treat
# origins as optional, unused configuration. A configuration with no feature or
# repository tables denotes the single project at root.
function offline_members(root::AbstractString, name::AbstractString)
    dir = realpath(root)
    cfg = definitions(dir)
    features = table(cfg, "features")
    repositories = table(cfg, "repositories")
    if !haskey(features, name)
        isempty(features) && isempty(repositories) || invalid("Undeclared feature: $name")
        return [dir]
    end
    feature = table(features, name)
    checkkeys(feature, ("members", "depends_on", "releases", "build_before_test", "copy_stacks", "local_sources"),
              "feature $name")
    names = toposort(get(feature, "members", nothing), table(feature, "depends_on"))
    for option in ("build_before_test", "copy_stacks")
        values = get(feature, option, String[])
        values isa AbstractVector && all(v -> v isa String && v in names, values) && allunique(values) ||
            invalid("Expected distinct feature members for $option")
    end
    local_names = get(feature, "local_sources", String[])
    local_names isa AbstractVector && allunique(local_names) &&
        all(k -> k isa String && k ∉ names && haskey(repositories, k), local_names) ||
        invalid("Expected distinct local_sources outside the feature members for $name")
    for key in local_names
        row = table(repositories, key)
        checkkeys(row, ("path", "origin"), "repository $key")
        field(row, "path", "")
    end
    members = String[]
    for key in names
        row = table(repositories, key)
        checkkeys(row, ("path", "origin"), "repository $key")
        path = expanduser(field(row, "path", ""))
        push!(members, realpath(joinpath(dir, path)))
    end
    allunique(members) || invalid("Duplicate repository path")
    return members
end

# Plans expose paths, not path => origin pairs. Accept pairs when reading a
# plan as a convenience for callers converting an existing online group.
function offline_member_paths(members)
    members isa AbstractVector || invalid("Expected offline member paths")
    result = String[]
    for member in members
        path = member isa Pair ? first(member) : member
        path isa AbstractString || invalid("Invalid offline member path")
        push!(result, realpath(path))
    end
    isempty(result) && invalid("No repositories requested")
    allunique(result) || invalid("Duplicate repository path")
    return result
end

offline_pairs(members) = [root => "" for root in members]

function offline_local_refs(root)
    refs = Dict{String,String}()
    output = git(root, "for-each-ref", "--format=%(refname) %(objectname)", "refs/heads")
    for line in split(output, '\n'; keepempty=false)
        ref, oid = split(line, ' '; limit=2)
        refs[String(ref)] = String(oid)
    end
    return refs
end

function offline_oid(value, label; allow_empty=false)
    value isa AbstractString || invalid("Invalid $label")
    text = String(value)
    allow_empty && isempty(text) && return text
    occursin(r"^(?:[0-9a-f]{40}|[0-9a-f]{64})\z", text) || invalid("Invalid $label")
    return text
end

function offline_normalize_rows(rows)
    rows isa AbstractVector || invalid("Expected offline rows")
    result = Dict{String,String}[]
    for row in rows
        row isa AbstractDict || invalid("Invalid offline row")
        copy = Dict{String,String}()
        for (key, value) in row
            key isa AbstractString || invalid("Invalid offline row key")
            value isa AbstractString || invalid("Invalid offline row value")
            copy[String(key)] = String(value)
        end
        push!(result, copy)
    end
    return result
end

# Candidate IDs and progress states are intentionally excluded: candidates are
# created after review, and state changes must not change the reviewed plan.
function offline_pin(root, name, mode, members, rows)
    length(members) == length(rows) || invalid("Offline membership changed")
    io = IOBuffer()
    function put(value)
        text = string(value)
        print(io, ncodeunits(text), ':', text)
    end
    put("ramure-offline-v1")
    put(root)
    put(name)
    put(mode)
    put(length(members))
    fields = ("root", "dev", "branch", "base", "tip", "previous", "previous_oid",
              "action", "publication", "seed")
    for (member, row) in zip(members, rows)
        row isa AbstractDict || invalid("Invalid offline row")
        get(row, "root", nothing) == member || invalid("Operation membership changed")
        for key in fields
            value = get(row, key, key == "seed" ? "" : nothing)
            value isa AbstractString || invalid("Missing offline row field: $key")
            put(value)
        end
    end
    return bytes2hex(sha256(take!(io)))
end

function offline_fresh_plan(root, name, mode, members)
    rows = Dict{String,String}[]
    seen = Set{String}()
    branch = "feature/" * name
    for path in members
        common = common_dir(path)
        common in seen && invalid("Duplicate repository: $path")
        push!(seen, common)
        project = read_project(path)
        repo = inspect_repo(path)
        project.root == path && repo.root == path || invalid("Expected repository root: $path")
        isempty(repo.branch) && invalid("Detached checkout at $path")
        repo.dirty && invalid("Dirty checkout at $path")
        check_idle(path)
        dev = project.integration
        publication = project.publication
        check_branch(path, dev)
        check_branch(path, publication)
        check_branch(path, branch)
        branch in (dev, publication) && invalid("Feature overlaps a reserved branch")
        refs = offline_local_refs(path)
        repo.head == get(refs, "refs/heads/" * repo.branch, "") ||
            invalid("Working copy ref changed at $path")
        base = get(refs, "refs/heads/$dev", "")
        seed = ""
        if isempty(base)
            mode === :checkout || invalid("Missing integration branch $dev at $path")
            base = get(refs, "refs/heads/$publication", "")
            isempty(base) && invalid("Missing publication branch $publication at $path")
            # This records permission to create dev, not permission to replace
            # an existing ref. The apply path uses non-forcing branch creation.
            seed = dev
        end
        offline_oid(base, "integration base")
        tip = get(refs, "refs/heads/$branch", "")
        if isempty(tip)
            mode === :checkout || invalid("Missing feature $branch at $path")
            tip = base
            action = "create"
            for ref in keys(refs)
                (startswith(ref, "refs/heads/$branch/") ||
                 startswith("refs/heads/$branch", ref * "/")) &&
                    invalid("Branch namespace collision: $ref")
            end
        else
            offline_oid(tip, "feature tip")
            action = repo.branch == branch ? "current" : "select"
            git(path, "merge-base", "--is-ancestor", base, tip)
        end
        occupied(path, branch) && repo.branch != branch &&
            invalid("Feature branch is in use at $path")
        if mode === :integrate
            tip == base && invalid("No changes to integrate in $path")
            occupied(path, dev) && invalid("Integration branch is in use at $path")
        end
        push!(rows, Dict{String,String}(
            "root"=>path, "dev"=>dev, "branch"=>branch, "base"=>base, "tip"=>tip,
            "previous"=>repo.branch, "previous_oid"=>repo.head, "action"=>action,
            "publication"=>publication, "seed"=>seed))
    end
    isempty(rows) && invalid("No repositories requested")
    pin = offline_pin(root, name, mode, members, rows)
    return (;root, name, mode, members=collect(members), rows, pin)
end

function offline_journal_mode(mode::Symbol)
    return "offline-" * string(mode)
end

function offline_journal_mode(mode::AbstractString)
    mode == "offline-checkout" && return :checkout
    mode == "offline-integrate" && return :integrate
    invalid("Unexpected offline operation")
end

function offline_read_journal(file)
    islink(file) && invalid("Linked operation journal at $file")
    ispath(file) || return nothing
    isfile(file) || invalid("Invalid operation journal at $file")
    return TOML.parsefile(file)
end

function offline_same_identity(data, root, name, mode)
    return get(data, "offline", false) === true &&
           get(data, "workspace", "") == root &&
           get(data, "name", "") == name &&
           get(data, "mode", "") == offline_journal_mode(mode)
end

function offline_data_plan(data)
    root = realpath(get(data, "workspace", ""))
    name = offline_name(get(data, "name", ""))
    mode = offline_journal_mode(get(data, "mode", ""))
    members = offline_member_paths(get(data, "members", nothing))
    rows = offline_normalize_rows(get(data, "rows", nothing))
    pin = get(data, "pin", "")
    pin isa AbstractString || invalid("Invalid offline review pin")
    offline_pin(root, name, mode, members, rows) == pin || invalid("Offline journal changed")
    if mode === :integrate
        for row in rows
            haskey(row, "candidate") && offline_validate_candidate(row)
        end
    end
    return (;root, name, mode, members, rows, pin=String(pin))
end

function offline_matching_plan(data, root, name, mode, members)
    offline_same_identity(data, root, name, mode) || return nothing
    plan = offline_data_plan(data)
    plan.members == members || invalid("Offline membership changed")
    return plan
end

# A completed journal is reused only while its exact final state is still
# present. If the feature has advanced, a fresh plan can be made for the next
# integration instead of being trapped by the previous completed journal.
function offline_final_state(plan, data)
    get(data, "complete", false) === true || return false
    all(row -> get(row, "state", "") == "done", plan.rows) || return false
    try
        for (row, root) in zip(plan.rows, plan.members)
            offline_check_row(row, root, plan.mode, plan.name) == :done || return false
        end
        return true
    catch err
        err isa Union{ArgumentError,ProcessFailedException} || rethrow()
        return false
    end
end

"""
    offline_plan(root, name, mode::Symbol)

Inspect an offline feature group and return `(root, name, mode, members, rows,
pin)`. `members` is the ordered vector of real repository paths. `:checkout`
uses only local branches and may record a missing integration branch to be
seeded from the publication branch (normally `main`). `:integrate` requires an
existing integration branch and an existing, descending feature branch.
Planning does not create refs, commits, worktrees, or journal entries and never
consults an origin. A matching incomplete journal is returned for recovery.
"""
function offline_plan(root::AbstractString, name::AbstractString, mode::Symbol)
    dir = realpath(root)
    feature = offline_name(name)
    selected = offline_mode(mode)
    members = offline_members(dir, feature)
    file = journal(first(members))
    data = offline_read_journal(file)
    if !isnothing(data)
        plan = offline_matching_plan(data, dir, feature, selected, members)
        if !isnothing(plan) && (get(data, "complete", false) !== true || offline_final_state(plan, data))
            return plan
        end
    end
    return offline_fresh_plan(dir, feature, selected, members)
end

function offline_candidates!(rows)
    for row in rows
        root, base, tip = row["root"], row["base"], row["tip"]
        tree = git(root, "merge-tree", "--write-tree", base, tip)
        message = "Integrate " * row["branch"] * " into " * row["dev"] *
                  "\n\nRamure-Work: " * row["branch"] * "\nRamure-Target: " * row["dev"]
        row["candidate"] = git(root, "-c", "commit.gpgsign=false", "commit-tree",
                               tree, "-p", base, "-p", tip, "-m", message)
    end
    return rows
end

function offline_validate_candidate(row)
    root, base, tip = row["root"], row["base"], row["tip"]
    candidate = offline_oid(get(row, "candidate", ""), "integration candidate")
    git(root, "show", "-s", "--format=%P", candidate) == "$base $tip" ||
        invalid("Unexpected candidate parents")
    git(root, "rev-parse", "$(candidate)^{tree}") == git(root, "rev-parse", "$(tip)^{tree}") ||
        invalid("Unexpected integration tree")
    git(root, "merge-base", "--is-ancestor", base, tip)
    return candidate
end

function offline_row_context(row, root, mode, name)
    get(row, "root", nothing) == root || invalid("Operation membership changed")
    project = read_project(root)
    repo = inspect_repo(root)
    project.root == root && repo.root == root || invalid("Expected repository root: $root")
    isempty(repo.branch) && invalid("Detached checkout at $root")
    repo.dirty && invalid("Dirty checkout at $root")
    check_idle(root)
    dev = get(row, "dev", "")
    branch = get(row, "branch", "")
    publication = get(row, "publication", "")
    dev == project.integration && publication == project.publication && branch == "feature/" * name ||
        invalid("Operation branches changed at $root")
    check_branch(root, dev)
    check_branch(root, publication)
    check_branch(root, branch)
    branch in (dev, publication) && invalid("Feature overlaps a reserved branch")
    for key in ("base", "tip", "previous_oid")
        offline_oid(get(row, key, ""), key)
    end
    get(row, "previous", "") isa AbstractString || invalid("Invalid previous branch")
    get(row, "action", "") in ("create", "select", "current") || invalid("Invalid offline action")
    seed = get(row, "seed", "")
    seed in ("", dev) || invalid("Invalid integration seed")
    mode === :checkout || isempty(seed) || invalid("Integration cannot seed a branch")
    state = get(row, "state", "pending")
    state in ("pending", "applying", "done") || invalid("Invalid offline progress state")
    refs = offline_local_refs(root)
    repo.head == get(refs, "refs/heads/" * repo.branch, "") ||
        invalid("Working copy ref changed at $root")
    return project, repo, refs, state
end

# Return :done when the exact requested result is already present. Otherwise
# return the non-destructive action to perform. A done journal row is never
# reapplied if its ref has moved backwards or sideways.
function offline_check_row(row, root, mode, name)
    project, repo, refs, state = offline_row_context(row, root, mode, name)
    dev, branch = row["dev"], row["branch"]
    base, tip = row["base"], row["tip"]
    dev_oid = get(refs, "refs/heads/$dev", "")
    feature_oid = get(refs, "refs/heads/$branch", "")
    if mode === :integrate
        candidate = offline_validate_candidate(row)
        final = dev_oid == candidate && feature_oid == tip
        if state == "done"
            final || invalid("Integration ref moved at $root")
            return :done
        end
        final && return :done
        dev_oid == base || invalid("Integration ref moved at $root")
        feature_oid == tip || invalid("Feature moved at $root")
        repo.branch == row["previous"] && repo.head == row["previous_oid"] ||
            invalid("Working copy changed at $root")
        occupied(root, dev) && invalid("Integration branch is in use at $root")
        occupied(root, branch) && repo.branch != branch &&
            invalid("Feature branch is in use at $root")
        return :integrate
    end

    final = dev_oid == base && feature_oid == tip && repo.branch == branch && repo.head == tip
    if state == "done"
        final || invalid("Checkout ref moved at $root")
        return :done
    end
    final && return :done
    seed = get(row, "seed", "")
    if isempty(seed)
        dev_oid == base || invalid("Integration ref moved at $root")
    else
        dev_oid in ("", base) || invalid("Integration ref moved at $root")
    end
    action = row["action"]
    if action == "create"
        if state == "applying" && feature_oid == tip
            # The branch half of a previous switch may have completed.
        else
            isempty(feature_oid) || invalid("Feature appeared at $root")
        end
    else
        feature_oid == tip || invalid("Feature moved at $root")
    end
    repo.branch == row["previous"] && repo.head == row["previous_oid"] ||
        invalid("Working copy changed at $root")
    occupied(root, branch) && repo.branch != branch &&
        invalid("Feature branch is in use at $root")
    return action == "create" && feature_oid == tip ? :select : Symbol(action)
end

function offline_git_command(root, args...)
    return git_command(vcat(String["--no-optional-locks", "--no-replace-objects",
                           "-c", "core.fsmonitor=false", "-C", root], String[args...]))
end

function offline_seed!(row)
    root, dev, base = row["root"], row["dev"], row["base"]
    isempty(get(row, "seed", "")) && return
    current = get(offline_local_refs(root), "refs/heads/$dev", "")
    if !isempty(current)
        current == base || invalid("Integration ref moved at $root")
        return
    end
    # git branch without -f is a compare-and-create operation: an unexpectedly
    # occupied ref makes the command fail rather than replacing user work.
    git(root, "branch", "--no-track", dev, base)
    headref(root, dev) == base || invalid("Integration seed changed at $root")
    return
end

function offline_apply_row(row, action, mode, name)
    root, branch, dev = row["root"], row["branch"], row["dev"]
    base, tip = row["base"], row["tip"]
    if mode === :checkout
        offline_seed!(row)
        # A reference-transaction hook may have touched the checkout while the
        # seed was created. Do not switch over such a change.
        after_seed = offline_check_row(row, root, mode, name)
        after_seed == :done && return
        after_seed == action || invalid("Checkout plan changed at $root")
        inspect_repo(root).dirty && invalid("Dirty checkout at $root")
        check_idle(root)
        if action == :create
            git(root, "-c", "submodule.recurse=false", "-c", "merge.autoStash=false",
                "switch", "--no-overwrite-ignore", "--no-track", "-c", branch, base)
        elseif action == :select
            git(root, "-c", "submodule.recurse=false", "-c", "merge.autoStash=false",
                "switch", "--no-overwrite-ignore", "--no-guess", branch)
        elseif action != :current
            invalid("Unexpected checkout action")
        end
        after = inspect_repo(root)
        after.branch == branch && after.head == tip && !after.dirty || invalid("Checkout changed")
        headref(root, dev) == base || invalid("Integration ref moved at $root")
    else
        candidate = offline_validate_candidate(row)
        command = offline_git_command(root, "update-ref", "--no-deref", "--stdin",
                                      "-m", "Ramure offline integration")
        # Git rejects a ref named twice in one stdin transaction, so the planned
        # dev value is enforced by the update's old value, not a verify line.
        input = "verify refs/heads/$branch $tip\n" *
                "update refs/heads/$dev $candidate $base\n"
        run(pipeline(command; stdin=IOBuffer(input)))
        headref(root, dev) == candidate || invalid("Integration update was not confirmed")
        headref(root, branch) == tip || invalid("Feature moved at $root")
        after = inspect_repo(root)
        after.branch == row["previous"] && after.head == row["previous_oid"] && !after.dirty ||
            invalid("Working copy changed at $root")
    end
    return
end

function offline_apply_data(file, data, group)
    plan = offline_data_plan(data)
    data["rows"] = plan.rows
    data["members"] = plan.members
    get(data, "complete", false) === true && return data
    members, rows = plan.members, plan.rows
    length(group) == length(members) && first.(group) == members || invalid("Operation membership changed")
    # Preflight every participant before the first mutation, including rows
    # whose recorded progress says that they were already applied.
    for (row, root) in zip(rows, members)
        offline_check_row(row, root, plan.mode, plan.name)
    end
    mark_participants(file, group)
    for (row, root) in zip(rows, members)
        action = offline_check_row(row, root, plan.mode, plan.name)
        if action != :done
            row["state"] = "applying"
            write_journal(file, data)
            action = offline_check_row(row, root, plan.mode, plan.name)
            action == :done || offline_apply_row(row, action, plan.mode, plan.name)
            offline_check_row(row, root, plan.mode, plan.name) == :done ||
                invalid("Group changed before completion at $root")
        end
        row["state"] = "done"
        write_journal(file, data)
    end
    # Hooks can touch an earlier member during a later ref transaction.
    for (row, root) in zip(rows, members)
        offline_check_row(row, root, plan.mode, plan.name) == :done ||
            invalid("Group changed before completion at $root")
    end
    return finish_group(file, data, group)
end

function offline_plan_parts(plan)
    for key in (:root, :name, :mode, :members, :rows, :pin)
        hasproperty(plan, key) || invalid("Invalid offline plan")
    end
    root = realpath(getproperty(plan, :root))
    name = offline_name(getproperty(plan, :name))
    mode = offline_mode(getproperty(plan, :mode))
    members = offline_member_paths(getproperty(plan, :members))
    rows = offline_normalize_rows(getproperty(plan, :rows))
    pin = getproperty(plan, :pin)
    pin isa AbstractString || invalid("Invalid offline review pin")
    offline_pin(root, name, mode, members, rows) == pin || invalid("Offline plan changed")
    return root, name, mode, members, rows, String(pin)
end

"""
    offline_apply!(plan; validate=nothing)

Apply exactly the reviewed offline plan under the ordinary Ramure group locks.
New integrations require `validate`; it receives a deep copy of the rows after
`candidate` has been created and must return `true`. Checkout ignores this
keyword, matching the existing checkout operation. No callback is rerun for a
journaled recovery, whose candidates were already validated before the journal
was written.

Repeating this call with the same plan resumes pending row progress or returns
the completed journal. Every retry rechecks configured paths, clean worktrees,
occupied branches, expected old refs, and candidate parents. Only local refs
and checkouts are changed; no origin, tracking ref, or user file is reset.
"""
function offline_apply!(plan; validate=nothing)
    root, name, mode, members, rows, pin = offline_plan_parts(plan)
    offline_members(root, name) == members || invalid("Offline membership changed")
    group = offline_pairs(members)
    file = journal(first(members))
    return with_locks(group; recovering=file) do
        offline_members(root, name) == members || invalid("Offline membership changed")
        data = offline_read_journal(file)
        if !isnothing(data) && offline_same_identity(data, root, name, mode)
            stored = offline_data_plan(data)
            stored.members == members || invalid("Offline membership changed")
            if stored.pin == pin
                if get(data, "complete", false) === true
                    offline_final_state(stored, data) || invalid("Offline plan changed")
                    return finish_group(file, data, group)
                end
                return offline_apply_data(file, data, group)
            end
            get(data, "complete", false) === true ||
                invalid("Pending group operation. Resume from $file")
        elseif !isnothing(data) && get(data, "complete", false) !== true
            invalid("Pending group operation. Resume from $file")
        end

        # A complete journal for an older plan may be replaced only by a plan
        # that still matches a fresh, fully checked local preflight.
        fresh = offline_fresh_plan(root, name, mode, members)
        fresh.pin == pin || invalid("Offline plan changed")
        rows = fresh.rows
        if mode === :integrate
            validate === nothing && invalid("Integration requires candidate validation")
            offline_candidates!(rows)
            validate(deepcopy(rows)) === true || invalid("Candidate qualification failed")
        end
        offline_fresh_plan(root, name, mode, members).pin == pin ||
            invalid("Offline plan changed during validation")
        for row in rows
            row["state"] = "pending"
        end
        data = Dict{String,Any}(
            "offline"=>true, "workspace"=>root, "name"=>name,
            "mode"=>offline_journal_mode(mode), "complete"=>false,
            "members"=>members, "rows"=>rows, "pin"=>pin)
        write_journal(file, data)
        return offline_apply_data(file, data, group)
    end
end

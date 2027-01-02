# Operations are local. Locks coordinate cooperating processes. Updates of Git
# refs additionally compare the planned object IDs under Git's own locks.
common_dir(root) = realpath(git(root, "rev-parse", "--path-format=absolute", "--git-common-dir"))
journal(root) = joinpath(common_dir(root), "ramure-operation.toml")
headref(root, name) = git(root, "rev-parse", "--verify", "refs/heads/$name")
participant_file(dir) = joinpath(dir, "ramure-participant.toml")

# A later operation may use a different first member. Check both this
# repository's own journal and any group it joined before the interruption.
function check_participant(dir, recovering)
    local_file = joinpath(dir, "ramure-operation.toml")
    marker = participant_file(dir)
    files = [local_file]
    if ispath(marker) || islink(marker)
        isfile(marker) && !islink(marker) || invalid("Invalid participant record at $dir")
        record = TOML.parsefile(marker)
        length(record) == 1 || invalid("Unexpected participant record at $dir")
        owner = get(record, "journal", "")
        owner isa String && isabspath(owner) && basename(owner) == "ramure-operation.toml" &&
            isfile(owner) && !islink(owner) || invalid("Inspect missing group journal at $dir")
        push!(files, owner)
    end
    for file in files
        islink(file) && invalid("Linked operation journal at $dir")
        ispath(file) || continue
        file == recovering && continue
        get(TOML.parsefile(file), "complete", false) === true ||
            invalid("Pending group operation. Resume from $file")
    end
end

function with_locks(f, members; recovering=nothing)
    locations = sort!([common_dir(first(m)) for m in members])
    allunique(locations) || invalid("Duplicate repository")
    held = Any[]
    try
        for location in locations
            path = joinpath(location, "ramure.lock")
            lock = mkpidlock(path; wait=false, mode=0o600)
            push!(held, lock)
        end
        foreach(dir -> check_participant(dir, recovering), locations)
        return f()
    finally
        foreach(close, reverse(held))
    end
end

function mark_participants(file, members)
    for (root, _) in Iterators.drop(members,1)
        write_journal(participant_file(common_dir(root)), Dict("journal"=>file))
    end
end

function finish_group(file, data, members)
    data["complete"] = true
    write_journal(file, data)
    for (root, _) in Iterators.drop(members,1)
        marker = participant_file(common_dir(root))
        isfile(marker) && !islink(marker) && TOML.parsefile(marker) == Dict("journal"=>file) &&
            rm(marker)
    end
    return data
end

function write_journal(file, data)
    mktemp(dirname(file)) do path, io
        TOML.print(io, data; sorted=true)
        close(io)
        Base.Filesystem.rename(path, file)
    end
end

"""Read the last operation from the first repository, without accessing a remote."""
operation_status(root=pwd()) = TOML.parsefile(journal(root))

function occupied(root, name)
    return "branch refs/heads/$name" in split(git(root, "worktree", "list", "--porcelain", "-z"), '\0')
end

# Recheck an explicit origin. Do not fetch, change credentials or follow a local
# branch's upstream setting. Refuse remote-only work until it is adopted.
function verify_origin(root, origin, dev, base, branch, tip; require_branch=false)
    git(root, "remote", "get-url", "origin") == origin || invalid("Origin changed at $root")
    remote = Dict{String,String}()
    for line in split(git(root, "ls-remote", "--refs", "origin", "refs/heads/$dev", "refs/heads/$branch"), '\n'; keepempty=false)
        oid, ref = split(line, '\t')
        remote[ref] = oid
    end
    get(remote, "refs/heads/$dev", "") == base || invalid("Remote base changed at $root")
    ref = "refs/heads/$branch"
    require_branch && !haskey(remote, ref) && invalid("Missing remote branch $branch at $root")
    if haskey(remote, ref)
        remote[ref] == tip || invalid("Remote feature changed at $root")
        git(root, "rev-parse", "--verify", "refs/remotes/origin/$branch") == tip ||
            invalid("Tracking ref changed at $root")
    end
end

function prepare(name, members, mode; local_ahead=false)
    pins = Dict{String,Pair{String,String}}()
    if local_ahead
        mode == "integrate" || invalid("Local bases require integration review")
        for (root,origin) in members
            haskey(pins,origin) && invalid("Duplicate origin in local review")
            dev = read_project(root).integration
            check_branch(root,dev)
            remote = git(root,"rev-parse","--verify","refs/remotes/origin/$dev")
            pins[origin] = remote => headref(root,dev)
        end
    end
    rows = _checkout_rows(name, members, pins)
    records = Dict{String,String}[]
    for (row, (_, origin)) in zip(rows, members)
        p = read_project(row.root)
        repo = inspect_repo(row.root)
        isempty(repo.branch) && invalid("Detached checkout at $(row.root)")
        if mode == "integrate"
            row.action == :create && invalid("Missing feature in $(row.root)")
            row.tip != row.base || invalid("No changes to integrate in $(row.root)")
            occupied(row.root, p.integration) && invalid("Integration branch is in use at $(row.root)")
        end
        remote = local_ahead ? first(pins[origin]) : row.base
        verify_origin(row.root, origin, p.integration, remote, row.branch, row.tip)
        push!(records, Dict("root"=>row.root, "base"=>row.base, "tip"=>row.tip,
                            "previous"=>repo.branch, "previous_oid"=>repo.head,
                            "dev"=>p.integration, "branch"=>row.branch, "action"=>string(row.action)))
        local_ahead && (last(records)["remote_base"] = remote)
    end
    return records
end

# Prepare every candidate before moving the first target. No working tree merges.
function candidates!(records)
    for r in records
        root, base, tip = r["root"], r["base"], r["tip"]
        tree = git(root, "merge-tree", "--write-tree", base, tip)
        message = "Integrate " * r["branch"] * " into " * r["dev"] *
                  "\n\nRamure-Work: " * r["branch"] * "\nRamure-Target: " * r["dev"]
        r["candidate"] = git(root, "commit-tree", tree, "-p", base, "-p", tip, "-m", message)
    end
end

function check_record(r, member, mode, name)
    root, branch, dev = r["root"], r["branch"], r["dev"]
    realpath(first(member)) == root && branch == "feature/$name" || invalid("Operation membership changed")
    p = read_project(root)
    p.integration == dev || invalid("Integration line changed")
    check_branch(root, branch)
    check_branch(root, dev)
    repo = inspect_repo(root)
    repo.dirty && invalid("Dirty checkout at $root")
    git(root, "remote", "get-url", "origin") == last(member) || invalid("Origin changed")
    base, tip = r["base"], r["tip"]
    current = headref(root, dev)
    if mode == "integrate" && current == r["candidate"]
        headref(root, branch) == tip || invalid("Feature advanced after integration")
        return :done
    end
    current == base || invalid("Integration ref moved at $root")
    reviewed = haskey(r,"remote_base") ? (r["remote_base"] => base) : nothing
    row = checkout_row(p, branch, last(member);reviewed)
    row.tip == tip || invalid("Feature moved at $root")
    if mode == "checkout" && row.action == :current
        return :done
    end
    repo.branch == r["previous"] && repo.head == r["previous_oid"] ||
        invalid("Working copy changed at $root")
    verify_origin(root, last(member), dev, get(r,"remote_base",base), branch, tip)
    if mode == "integrate"
        occupied(root, dev) && invalid("Integration branch is in use at $root")
        headref(root, branch) == tip || invalid("Missing feature")
        candidate = r["candidate"]
        git(root, "show", "-s", "--format=%P", candidate) == "$base $tip" ||
            invalid("Unexpected candidate parents")
        git(root, "rev-parse", "$candidate^{tree}") == git(root, "rev-parse", "$tip^{tree}") ||
            invalid("Unexpected integration tree")
    elseif row.action == :create && r["action"] != "create"
        invalid("Previously selected branch disappeared")
    end
    return row.action
end

function apply_record(r, action, mode)
    root, branch, dev = r["root"], r["branch"], r["dev"]
    base, tip = r["base"], r["tip"]
    if mode == "checkout"
        if action == :create
            git(root, "switch", "--no-overwrite-ignore", "--no-track", "-c", branch, base)
        else
            git(root, "switch", "--no-overwrite-ignore", "--no-guess", branch)
        end
        after = inspect_repo(root)
        after.branch == branch && after.head == tip && !after.dirty || invalid("Checkout changed")
    else
        candidate = r["candidate"]
        cmd = `$(git_cmd()) -C $root update-ref --no-deref --stdin -m "Ramure integration"`
        input = "verify refs/heads/$branch $tip\nupdate refs/heads/$dev $candidate $base\n"
        run(pipeline(cmd; stdin=IOBuffer(input)))
    end
end

function apply_group(file, data, members)
    rows = data["rows"]
    mode = data["mode"]
    mode in ("checkout", "integrate") || invalid("Unexpected operation")
    length(rows) == length(members) || invalid("Membership changed")
    for (r, member) in zip(rows, members)
        check_record(r, member, mode, data["name"])
    end
    mark_participants(file, members)
    for (r, member) in zip(rows, members)
        action = check_record(r, member, mode, data["name"])
        if action != :done
            apply_record(r, action, mode)
        end
        r["state"] = "done"
        write_journal(file, data)
    end
    # A later checkout or ref transaction can run hooks touching earlier members.
    for (r, member) in zip(rows, members)
        check_record(r, member, mode, data["name"]) == :done ||
            invalid("Group changed before completion at " * r["root"])
    end
    return finish_group(file, data, members)
end

function integration_pin(name, group, rows)
    length(group) == length(rows) || invalid("Integration group changed")
    io = IOBuffer()
    for ((_,origin),r) in zip(group,rows)
        if haskey(r,"remote_base")
            remote = r["remote_base"]
            print(io,"local-ahead-v1:",ncodeunits(remote),':',remote)
        end
        for value in ("integration-v1",name,origin,r["root"],r["dev"],r["base"],
                      r["branch"],r["tip"],r["previous"],r["previous_oid"])
            print(io,ncodeunits(value),':',value)
        end
    end
    return bytes2hex(sha256(take!(io)))
end

"""Preflight the ordered group against its origins without creating merge commits."""
function integration_review(name, members=feature_members(name); local_ahead=false)
    group = collect(members)
    rows = prepare(name,group,"integrate";local_ahead)
    return (;rows,pin=integration_pin(name,group,rows))
end

function start_group(name, members, mode, validate; expected=nothing, local_ahead=false, reviewed_rows=nothing)
    local_ahead && isnothing(expected) && invalid("Local integration requires a review pin")
    group = collect(members)
    rows = prepare(name, group, mode;local_ahead)
    isnothing(reviewed_rows) || reviewed_rows == rows || invalid("Checkout plan changed")
    pin = mode == "integrate" ? integration_pin(name,group,rows) : nothing
    isnothing(expected) || expected == pin || invalid("Integration plan changed")
    file = journal(first(group).first)
    return with_locks(group) do
        if isfile(file)
            TOML.parsefile(file)["complete"] || invalid("An incomplete operation needs review")
        end
        rows == prepare(name, group, mode;local_ahead) || invalid("Plan changed")
        if mode == "integrate"
            candidates!(rows)
            validate(deepcopy(rows)) === true || invalid("Candidate qualification failed")
        end
        data = Dict{String,Any}("mode"=>mode, "name"=>String(name), "complete"=>false, "rows"=>rows)
        isnothing(expected) || (data["review"] = pin)
        write_journal(file, data)
        return apply_group(file, data, group)
    end
end

"""Switch a clean, explicitly selected group in place. Requires up-to-date origin refs."""
checkout!(name, members=feature_members(name)) = start_group(name, members, "checkout", nothing)

"""Merge a feature into unoccupied local integration branches after candidate validation."""
integrate!(name, members=feature_members(name); validate, expected=nothing, local_ahead=false) =
    start_group(name, members, "integrate", validate; expected, local_ahead)

"""Resume an interrupted local operation only if its participants and expected refs still match."""
function resume!(name, members=feature_members(name); expected=nothing)
    group = collect(members)
    isempty(group) && invalid("Empty group")
    file = journal(first(group).first)
    return with_locks(group; recovering=file) do
        data = TOML.parsefile(file)
        data["name"] == name || invalid("Different pending feature")
        any(r -> haskey(r,"remote_base"),data["rows"]) && isnothing(expected) &&
            invalid("Local integration requires a review pin")
        if haskey(data,"review") || !isnothing(expected)
            data["mode"] == "integrate" && get(data,"review",nothing) == expected &&
                expected == integration_pin(name,group,data["rows"]) ||
                invalid("Expected the original integration review")
        end
        data["complete"] && return data
        return apply_group(file, data, group)
    end
end

"""Review existing local two-parent merges against their original feature and remote base."""
function adoption_review(name, members=feature_members(name))
    group = collect(members)
    isempty(group) && invalid("Empty group")
    allunique(common_dir(first(m)) for m in group) || invalid("Duplicate repository")
    records = Dict{String,String}[]
    branch = "feature/$name"
    for (root, origin) in group
        p = read_project(root)
        repo = inspect_repo(root)
        dev = p.integration
        repo.root == p.root && repo.branch == dev && !repo.dirty ||
            invalid("Check out a clean $dev at $root")
        check_branch(root,dev)
        check_branch(root,branch)
        branch in (dev,p.publication) && invalid("Feature overlaps a reserved branch")
        check_idle(root)
        candidate = headref(root,dev)
        base = git(root,"rev-parse","--verify","refs/remotes/origin/$dev")
        tip = headref(root,branch)
        tip != base && repo.head == candidate &&
            git(root,"show","-s","--format=%P",candidate) == "$base $tip" ||
            invalid("Expected an integration of $branch directly onto origin/$dev at $root")
        git(root,"merge-base","--is-ancestor",base,tip)
        git(root,"rev-parse","$candidate^{tree}") == git(root,"rev-parse","$tip^{tree}") ||
            invalid("Merge differs from the feature at $root")
        push_destination(root,origin)
        verify_origin(root,origin,dev,base,branch,tip)
        push!(records,Dict("root"=>repo.root,"dev"=>dev,"branch"=>branch,"base"=>base,
            "tip"=>tip,"candidate"=>candidate,"previous"=>dev,"previous_oid"=>candidate,
            "action"=>"adopt","state"=>"done"))
    end
    return (;rows=records,pin=integration_pin(name,group,records))
end

"""Test and record a reviewed local integration without moving any local or remote ref."""
function adopt_integration!(name, members=feature_members(name); expected, validate)
    group = collect(members)
    isempty(group) && invalid("Empty group")
    return with_locks(group) do
        review = adoption_review(name,group)
        review.pin == expected || invalid("Adoption plan changed")
        validate(deepcopy(review.rows)) === true || invalid("Candidate qualification failed")
        adoption_review(name,group) == review || invalid("Integration changed during qualification")
        data = Dict{String,Any}("name"=>name,"mode"=>"integrate","complete"=>true,
                                "review"=>review.pin,"rows"=>review.rows)
        write_journal(journal(first(group).first),data)
        return data
    end
end

# Resolve the exact candidate trees together. Only the disposable parent
# project receives path sources, so no developer project is rewritten.
function test_package_group(directory, paths)
    names = String[]
    deps, sources = Dict{String,String}(), Dict{String,Dict{String,String}}()
    for path in paths
        project = TOML.parsefile(joinpath(path, "Project.toml"))
        name, id = field(project, "name", ""), field(project, "uuid", "")
        haskey(deps,name) && invalid("Duplicate candidate name: $name")
        id in values(deps) && invalid("Repeated candidate UUID: $id")
        push!(names,name)
        deps[name] = id
        sources[name] = Dict("path"=>path)
    end
    open(joinpath(directory, "Project.toml"), "w") do io
        TOML.print(io, Dict("deps"=>deps, "sources"=>sources); sorted=true)
    end
    code = raw"""
    using Pkg, TOML
    Pkg.resolve()
    project = TOML.parsefile(Base.active_project())
    resolved = Pkg.dependencies()
    for name in ARGS
        dep = resolved[Base.UUID(project["deps"][name])]
        expected = project["sources"][name]["path"]
        dep.is_tracking_path && realpath(dep.source) == realpath(expected) ||
            error("Wrong candidate source for $name")
    end
    Pkg.test(ARGS; allow_reresolve=false)
    """
    cmd = julia_command(directory, ["-e",code,"--",names...])
    run(Cmd(addenv(cmd,"RAMURE_WORKSPACE"=>nothing); dir=directory))
    return true
end

# Use fresh worktrees instead of git archive: export-ignore and export-subst
# attributes must not change the tree under test. Never remove a user checkout.
function test_candidates(rows)
    mktempdir() do directory
        paths = String[]
        for (i, row) in enumerate(rows)
            path = joinpath(directory, string(i))
            # The clone owns all of its refs and its own index. Shared local
            # objects are read through alternates, never through writable links.
            root = row["root"]
            run(`$(git_cmd()) clone --quiet --shared --no-checkout -- $root $path`)
            git(path, "switch", "--quiet", "--detach", row["candidate"])
            inspect_repo(path).head == row["candidate"] || invalid("Unexpected candidate")
            push!(paths, path)
        end
        length(paths) > 1 && return test_package_group(directory,paths)
        for path in paths
            cmd = julia_command(path, ["-e", "using Pkg; Pkg.test()"])
            run(Cmd(addenv(cmd,"RAMURE_WORKSPACE"=>nothing); dir=path))
        end
        return true
    end
end

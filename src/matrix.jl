"""A release proposal tied to exact local references, suitable for an editor grid."""
struct ReleaseRow
    root::String
    name::String
    kind::Symbol
    integration::String
    publication::String
    base::String
    tip::String
    previous::VersionNumber
    prepared::VersionNumber
    proposed::VersionNumber
    action::String
    blockers::Vector{String}
end

function selection(s)
    s = string(s)
    s in ("prepared", "none", "major", "minor", "patch", "feature", "fix", "breaking") ||
        version_number(s)
    return s
end

function release_file(root, name)
    joinpath(common_dir(root), "ramure-release-" * bytes2hex(sha256(String(name))) * ".toml")
end

function release_choices(root, name)
    features = table(definitions(root), "features")
    declared = table(table(features, name), "releases")
    file = release_file(root, name)
    return merge(declared, isfile(file) ? TOML.parsefile(file) : Dict{String,Any}())
end

release_snapshot(rows) = [(r.root,r.name,r.kind,r.integration,r.publication,r.base,r.tip,
    r.previous,r.prepared,r.proposed,r.action,copy(r.blockers)) for r in rows]

"""
    set_release!(root, name, package, choice; expected=nothing)

Save one choice under Git metadata. Pass the rows returned by `release_matrix`
as `expected` to reject a stale edit under the choices lock. Git references
can still change independently and are checked again at publication.
"""
function set_release!(root, name, package, choice; expected=nothing)
    members = feature_members(name, root)
    any(m -> read_project(m.first).name == package, members) || invalid("Unknown deliverable: $package")
    file = release_file(root, name)
    mkpidlock(file * ".lock"; wait=false) do
        if expected !== nothing
            release_snapshot(expected) == release_snapshot(release_matrix(name; root)) ||
                invalid("Release plan changed. Refresh before editing.")
        end
        action = selection(choice)
        if isdigit(first(action))
            rows = release_matrix(name; root, choices=Dict(package=>action))
            row = only(filter(r -> r.name == package, rows))
            check_version_floor(row.root, row.previous, row.proposed, invalid)
        end
        settings = isfile(file) ? TOML.parsefile(file) : Dict{String,Any}()
        settings[package] = action
        write_journal(file, settings)
    end
    return file
end

function check_version_floor(root, previous, proposed, report)
    proposed > previous || report("Version must increase beyond $previous")
    for tag in split(git(root, "tag", "--list", "v*"), '\n'; keepempty=false)
        v = tryparse(VersionNumber, tag[2:end])
        isnothing(v) || proposed > v || report("Version does not exceed $tag")
    end
end

function version_at(root, oid)
    data = TOML.parse(git(root, "show", oid * ":Project.toml"))
    return data, version_number(data["version"])
end

function matrix_row(root, choices)
    project = read_project(root)
    dev, mainline = project.integration, project.publication
    check_branch(root, dev)
    check_branch(root, mainline)
    base, tip = headref(root, mainline), headref(root, dev)
    git(root, "merge-base", "--is-ancestor", base, tip)
    old, previous = version_at(root, base)
    new, prepared = version_at(root, tip)
    get(new,"uuid", nothing) == get(old,"uuid",nothing) || invalid("Changed package identity")
    get(new,"name", project.name) == project.name || invalid("Unexpected project name")
    action = selection(get(choices, project.name, tip == base ? "none" : "prepared"))
    proposed = if action == "none"
        previous
    elseif action == "prepared"
        prepared
    elseif isdigit(first(action))
        version_number(action)
    else
        next_version(previous, Symbol(action); kind=project.kind)
    end
    blockers = String[]
    if action != "none"
        base == tip && push!(blockers, "No integrated work")
        check_version_floor(root, previous, proposed, message -> push!(blockers, message))
        proposed == prepared || push!(blockers, "Prepare version $proposed on $dev (currently $prepared)")
        for (dep, source) in table(new, "sources")
            (haskey(source,"path") || haskey(source,"rev")) &&
                push!(blockers, "Development source for $dep")
        end
    end
    return ReleaseRow(root, project.name, project.kind, dev, mainline, base, tip, previous, prepared,
                      proposed, action, blockers), (action == "none" ? old : new)
end

"""
    release_matrix(name; root=pwd(), choices=Dict())

Build a matrix from main and integrated development commits. The default uses
versions already prepared on the integration line. Choices are keyed by Julia
package name. Check all rows for blockers before approving the group.
"""
function release_matrix(name; root=get(ENV,"RAMURE_WORKSPACE",pwd()), choices=Dict())
    members = feature_members(name, root)
    settings = merge(release_choices(root, name), choices)
    rows = ReleaseRow[]
    metadata = Dict{String,Any}()
    for (dir, _) in members
        row, data = matrix_row(dir, settings)
        haskey(metadata, row.name) && invalid("Duplicate deliverable $(row.name)")
        metadata[row.name] = data
        push!(rows, row)
    end
    all(n -> haskey(metadata, n), keys(settings)) || invalid("Unknown release choice")
    edges = Dict(row.name => String[] for row in rows)
    # Keep declared prerequisites, then add direct dependencies between members.
    cfg = table(table(definitions(root), "features"), name)
    aliases = get(cfg, "members", String[])
    if !isempty(aliases)
        deps = table(cfg, "depends_on")
        ordered = toposort(aliases, deps)
        mapping = Dict(alias => row.name for (alias,row) in zip(ordered,rows))
        for (alias, prerequisites) in deps
            append!(edges[mapping[alias]], (mapping[x] for x in prerequisites))
        end
    end
    for row in rows
        row.action == "none" && continue
        data = metadata[row.name]
        for dep in rows
            deps = table(data, "deps")
            weak = table(data, "weakdeps")
            (haskey(deps, dep.name) || haskey(weak, dep.name)) || continue
            id = get(deps, dep.name, get(weak, dep.name, nothing))
            id == get(metadata[dep.name], "uuid", nothing) || invalid("UUID mismatch: $(dep.name)")
            haskey(deps,dep.name) && push!(edges[row.name],dep.name)
            spec = get(table(data,"compat"), dep.name, nothing)
            if isnothing(spec) || !(dep.proposed in Pkg.Types.semver_spec(spec))
                push!(row.blockers, "Check compat for $(dep.name) $(dep.proposed)")
            end
        end
    end
    sorted = toposort([r.name for r in rows], edges)
    return [only(filter(r -> r.name == key, rows)) for key in sorted]
end

"""Reject a blocked or empty release plan."""
function release_check(rows)
    any(r -> r.action != "none", rows) || invalid("No releases requested")
    errors = ["$(r.name): $msg" for r in rows for msg in r.blockers]
    isempty(errors) || invalid(join(errors, "\n"))
    return true
end

function check_publication(row, origin, candidate)
    root = row["root"]
    mainline, dev = row["main"], row["dev"]
    check_branch(root, mainline)
    check_branch(root, dev)
    base, tip = row["base"], row["tip"]
    current = (headref(root, mainline), headref(root, dev))
    if !isempty(candidate) && current == (candidate,candidate)
        git(root,"remote","get-url","origin") == origin || invalid("Origin changed at $root")
        if row["tag_mode"] == "local"
            git(root,"rev-parse","--verify","refs/tags/" * row["tag"]) == candidate ||
                invalid("Release tag changed at $root")
        end
        return true
    end
    current == (base,tip) || invalid("Stale release at $root")
    inspect_repo(root).dirty && invalid("Dirty checkout at $root")
    (occupied(root, mainline) || occupied(root, dev)) && invalid("Release lines occupied at $root")
    verify_origin(root, origin, dev, tip, mainline, base; require_branch=true)
    isempty(git(root, "ls-remote", "--tags", "origin", row["tag"])) || invalid("Remote tag exists")
    isempty(git(root, "tag", "--list", row["tag"])) || invalid("Local tag exists")
    git(root, "merge-base", "--is-ancestor", base, tip)
    if !isempty(candidate)
        git(root, "show", "-s", "--format=%P", candidate) == "$base $tip" ||
            invalid("Bad release parents")
        git(root,"rev-parse","$candidate^{tree}") == git(root,"rev-parse","$tip^{tree}") ||
            invalid("Bad release tree")
    end
    return false
end

publication_members(members) = [bytes2hex(sha256(path * "\0" * origin)) for (path,origin) in members]

function apply_publication(data, file, members)
    get(data,"members",nothing) == publication_members(members) || invalid("Publication membership changed")
    origins = Dict(members)
    items = data["rows"]
    for row in items
        check_publication(row, origins[row["root"]], row["candidate"])
    end
    for row in items
        root = row["root"]
        next = row["candidate"]
        if !check_publication(row, origins[root], next)
            mainline, dev = row["main"], row["dev"]
            base, tip, tag = row["base"], row["tip"], row["tag"]
            commands = "update refs/heads/$mainline $next $base\nupdate refs/heads/$dev $next $tip\n"
            commands *= row["tag_mode"] == "local" ? "create refs/tags/$tag $next\n" : "verify refs/tags/$tag " * repeat("0", length(next)) * "\n"
            run(pipeline(`git -C $root update-ref --no-deref --stdin -m "Ramure release"`; stdin=IOBuffer(commands)))
        end
        row["state"] = "done"
        write_journal(file, data)
    end
    data["complete"] = true
    write_journal(file, data)
    return data
end

"""Bind a publication review to ordered commits, choices, origins and tag policy."""
function release_pin(name, rows; root=get(ENV,"RAMURE_WORKSPACE",pwd()), tag_mode=:registry)
    origins = Dict(feature_members(name,root))
    io = IOBuffer()
    field(x) = print(io,ncodeunits(string(x)),":",x)
    field("ramure-publication-v1")
    field(name)
    field(tag_mode)
    for row in rows
        field(origins[row.root])
        for key in fieldnames(ReleaseRow)
            key == :blockers && continue
            field(getfield(row,key))
        end
        field(length(row.blockers))
        foreach(field,row.blockers)
    end
    return bytes2hex(sha256(take!(io)))
end

"""
    publish!(name; validate, root=pwd(), tag_mode=:registry, expected=nothing)

Prepare immutable release commits, validate the entire group and advance
local main and dev together per repository. The default defers tags to the
registry. Use :local for all tags or :product for application tags only.
Pass a release_pin as expected to require the exact reviewed plan.
No remote is modified.
"""
function publish!(name; validate, root=get(ENV,"RAMURE_WORKSPACE",pwd()), tag_mode=:registry, expected=nothing)
    tag_mode in (:registry,:local,:product) || invalid("Unexpected tag mode")
    members = feature_members(name,root)
    origins = Dict(members)
    plan = release_matrix(name; root)
    release_check(plan)
    pin = release_pin(name,plan; root,tag_mode)
    isnothing(expected) || expected == pin || invalid("Publication review is stale")
    function recheck()
        members == feature_members(name,root) || invalid("Publication membership changed")
        release_pin(name,release_matrix(name; root); root,tag_mode) == pin ||
            invalid("Publication plan changed during qualification")
    end
    mode(r) = tag_mode == :product ? (r.kind == :application ? :local : :registry) : tag_mode
    items = [Dict("root"=>r.root, "base"=>r.base, "tip"=>r.tip, "main"=>r.publication,
                  "dev"=>r.integration, "tag"=>"v$(r.proposed)", "tag_mode"=>string(mode(r)))
             for r in plan if r.action != "none"]
    for item in items
        check_publication(item, origins[item["root"]], "")
    end
    file = journal(first(members).first)
    return with_locks(members) do
        isfile(file) && !TOML.parsefile(file)["complete"] && invalid("Pending operation")
        recheck()
        for r in items
            check_publication(r, origins[r["root"]], "")
            r["candidate"] = git(r["root"], "commit-tree", r["tip"] * "^{tree}", "-p",
                                 r["base"], "-p", r["tip"], "-m", "Release " * r["tag"])
        end
        validate(deepcopy(items)) === true || invalid("Publication qualification failed")
        return mkpidlock(release_file(root,name) * ".lock"; wait=false) do
            recheck()
            data = Dict{String,Any}("name"=>name, "mode"=>"publish", "complete"=>false,
                                    "pin"=>pin, "members"=>publication_members(members), "rows"=>items)
            write_journal(file,data)
            return apply_publication(data,file,members)
        end
    end
end

"""Recheck and advance only outstanding local publications."""
function resume_publication!(name; root=get(ENV,"RAMURE_WORKSPACE",pwd()), expected=nothing)
    members = feature_members(name,root)
    return with_locks(members) do
        file = journal(first(members).first)
        data = TOML.parsefile(file)
        data["mode"] == "publish" && data["name"] == name || invalid("Different pending operation")
        isnothing(expected) || expected == data["pin"] || invalid("Different publication review")
        data["complete"] && return data
        return apply_publication(data,file,members)
    end
end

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
            row.proposed == row.previous && row.prepared != row.previous &&
                invalid("Initial version must match the integrated version")
            check_version_floor(row.root, row.previous, row.proposed, invalid; kind=row.kind, base=row.base)
        end
        settings = isfile(file) ? TOML.parsefile(file) : Dict{String,Any}()
        settings[package] = action
        write_journal(file, settings)
    end
    return file
end

function check_version_floor(root, previous, proposed, report; kind, base, applied_tag=nothing)
    proposed > previous || (proposed == previous && first_package_version(root,kind,base,applied_tag)) ||
        report("Version must increase beyond $previous")
    for tag in split(git(root, "tag", "--list", "v*"), '\n'; keepempty=false)
        tag == applied_tag && continue
        v = tryparse(VersionNumber, tag[2:end])
        isnothing(v) || proposed > v || report("Version does not exceed $tag")
    end
end

"""Return the extra tags for changed workspace packages in the integrated commit."""
function member_tags(row::ReleaseRow)
    row.action == "none" && return String[]
    data = TOML.parse(git(row.root,"show",row.tip*":Project.toml"))
    prefixes = member_prefixes(data)
    tags = String[]
    for path in sort!(collect(keys(prefixes)))
        file = path*"/Project.toml"
        function metadata(oid)
            item = git(row.root,"ls-tree",oid,"--",":(literal)"*file)
            occursin(r"^100(644|755) blob ",item) || invalid("Missing workspace member at $file")
            return TOML.parse(git(row.root,"show",oid*":"*file))
        end
        current = metadata(row.tip)
        name = field(current,"name","")
        id = field(current,"uuid","")
        !isempty(name) && tryparse(Base.UUID,id) !== nothing || invalid("Invalid package identity at $file")
        version = version_number(get(current,"version",nothing))
        if !isempty(git(row.root,"ls-tree",row.base,"--",":(literal)"*path))
            old = metadata(row.base)
            get(old,"name",nothing)==name && get(old,"uuid",nothing)==id ||
                invalid("Workspace package identity changed at $file")
            prior = version_number(get(old,"version",nothing))
            version >= prior || invalid("Version decreased for $name")
            if version == prior
                git(row.root,"rev-parse",row.base*":"*path) == git(row.root,"rev-parse",row.tip*":"*path) ||
                    invalid("Prepare a new version for changed workspace member $name")
                continue
            end
        end
        push!(tags,prefixes[path]*string(version))
    end
    return tags
end

function tag_parts(tag)
    parts = match(r"^((?:[A-Za-z0-9][A-Za-z0-9_-]*-)?v)([0-9]+\.[0-9]+\.[0-9]+)\z",tag)
    isnothing(parts) && invalid("Invalid release tag")
    return String(parts[1]),version_number(String(parts[2]))
end

publication_tags(row) = [row["tag"]; get(row,"member_tags",String[])]

# Local tracking refs may omit tags published by other maintainers.
function check_remote_version(root, tag)
    prefix,proposed = tag_parts(tag)
    refs = git(root,"ls-remote","--refs","--tags","origin","refs/tags/"*prefix*"*")
    for line in split(refs,'\n';keepempty=false)
        ref = last(split(line,'\t'))
        v = tryparse(VersionNumber,chopprefix(ref,"refs/tags/"*prefix))
        isnothing(v) || proposed > v || invalid("Version does not exceed remote $ref")
    end
end

function version_at(root, oid; previous_application=false)
    # Only an absent file on the previous application commit permits bootstrap.
    # A bad tree, unreadable blob or malformed document must still fail.
    bootstrap = previous_application &&
        isempty(git(root, "ls-tree", "--name-only", oid, "--", "Project.toml"))
    data = bootstrap ? Dict{String,Any}() : TOML.parse(git(root, "show", oid * ":Project.toml"))
    if !haskey(data,"version")
        previous_application && (bootstrap || haskey(data,"workspace")) && !haskey(data,"uuid") ||
            invalid("Missing version at $oid")
        tags = split(git(root,"tag","--points-at",oid,"--list","v*"), '\n'; keepempty=false)
        releases = filter(t -> occursin(r"^v[0-9]+\.[0-9]+\.[0-9]+$",t),tags)
        length(releases) == 1 || invalid("Expected one exact stable application tag at $oid")
        return data, version_number(String(only(releases)[2:end]))
    end
    return data, version_number(data["version"])
end

# Read internal applications from the integrated tree, never the active worktree.
function release_documents(row, project)
    docs = Dict(""=>project)
    row.kind == :application || return docs
    paths = get(table(project,"workspace"),"projects",String[])
    paths isa AbstractVector || invalid("Expected workspace projects")
    for path in paths
        path isa String && !isabspath(path) && !occursin(r"[:\\]",path) &&
            all(part -> !(part in ("",".","..")),split(path,'/')) ||
            invalid("Invalid release workspace path")
        haskey(docs,path) && invalid("Duplicate workspace member $path")
        file = path * "/Project.toml"
        item = git(row.root,"ls-tree",row.tip,"--",":(literal)" * file)
        occursin(r"^100(644|755) blob ",item) || invalid("Missing committed project at $file")
        docs[path] = TOML.parse(git(row.root,"show",row.tip * ":" * file))
    end
    return docs
end

function internal_source(docs, directory, data, dep, source)
    path = get(source,"path",nothing)
    path isa String && !isempty(path) && length(source)==1 && !isabspath(path) &&
        !occursin(r"[:\\]",path) || return false
    parts = isempty(directory) ? String[] : String.(split(directory,'/'))
    descending = false
    for part in split(path,'/')
        if part == ".."
            (descending || isempty(parts)) && return false
            pop!(parts)
        elseif !(part in ("","."))
            descending = true
            push!(parts,part)
        end
    end
    target = join(parts,"/")
    target != directory && haskey(docs,target) || return false
    member = docs[target]
    id = get(table(data,"deps"),dep,get(table(data,"weakdeps"),dep,nothing))
    return id isa String && get(member,"name",nothing)==dep && get(member,"uuid",nothing)==id
end

function matrix_row(root, choices, recovery=nothing)
    project = read_project(root)
    dev, mainline = project.integration, project.publication
    check_branch(root, dev)
    check_branch(root, mainline)
    base, tip = headref(root, mainline), headref(root, dev)
    applied_tag = nothing
    if recovery !== nothing
        if base == tip == recovery["candidate"] && recovery["tag_mode"] == "local"
            applied_tag = recovery["tag"]
        end
        base, tip = recovery["base"], recovery["tip"]
    end
    git(root, "merge-base", "--is-ancestor", base, tip)
    old, previous = version_at(root, base; previous_application=project.kind == :application)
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
        base == tip && !(previous == proposed && first_package_version(root,project.kind,base,applied_tag)) &&
            push!(blockers, "No integrated work")
        check_version_floor(root, previous, proposed, message -> push!(blockers, message); kind=project.kind, base, applied_tag)
        proposed == prepared || push!(blockers, "Prepare version $proposed on $dev (currently $prepared)")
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
    return reviewed_matrix(name, root, choices, Dict())
end

function reviewed_matrix(name, root, choices, recovery)
    members = feature_members(name, root)
    settings = merge(release_choices(root, name), choices)
    rows = ReleaseRow[]
    metadata = Dict{String,Any}()
    for (dir, _) in members
        row, data = matrix_row(dir, settings, get(recovery,dir,nothing))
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
        for tag in member_tags(row)
            prefix,version = tag_parts(tag)
            for other in split(git(row.root,"tag","--list",prefix*"*"),'\n';keepempty=false)
                applied = get(recovery,row.root,nothing)
                if applied !== nothing && other == tag && tag in get(applied,"member_tags",String[]) &&
                        headref(row.root,row.publication)==applied["candidate"]
                    continue
                end
                previous = tryparse(VersionNumber,chopprefix(other,prefix))
                isnothing(previous) || version > previous || push!(row.blockers,"Version does not exceed $other")
            end
        end
        docs = release_documents(row,metadata[row.name])
        for (directory,data) in sort!(collect(docs);by=first)
            for (dep,source) in sort!(collect(table(data,"sources"));by=first)
                source isa AbstractDict || invalid("Expected source table for $dep")
                if haskey(source,"rev") || haskey(source,"path") && !internal_source(docs,directory,data,dep,source)
                    push!(row.blockers, "Development source for $dep")
                end
            end
            check_release_edges!(row,rows,data,edges,metadata,docs)
        end
        unique!(edges[row.name])
    end
    sorted = toposort([r.name for r in rows], edges)
    return [only(filter(r -> r.name == key, rows)) for key in sorted]
end

function check_release_edges!(row,rows,data,edges,metadata,docs)
    deps = table(data,"deps")
    weak = table(data,"weakdeps")
    compat = table(data,"compat")
    internal = Set{String}()
    for (path,member) in sort!(collect(docs);by=first)
        isempty(path) && continue
        name = get(member,"name",nothing)
        isnothing(name) && continue
        name in internal && invalid("Duplicate workspace project $name")
        push!(internal,name)
        id = get(deps,name,get(weak,name,nothing))
        isnothing(id) && continue
        id == get(member,"uuid",nothing) || invalid("Workspace UUID mismatch: $name")
        spec = get(compat,name,nothing)
        if isnothing(spec) || !(version_number(member["version"]) in Pkg.Types.semver_spec(spec))
            push!(row.blockers,"Check workspace compat for $name")
        end
    end
    for dep in rows
        id = get(deps,dep.name,get(weak,dep.name,nothing))
        isnothing(id) && continue
        if dep.name in internal
            dep.name == row.name || invalid("Ambiguous workspace dependency: $(dep.name)")
            continue
        end
        id == get(metadata[dep.name],"uuid",nothing) || invalid("UUID mismatch: $(dep.name)")
        # A nested environment can consume the root package of its own release.
        external = dep.name != row.name || data === docs[""]
        external && haskey(deps,dep.name) && push!(edges[row.name],dep.name)
        spec = get(compat,dep.name,nothing)
        if isnothing(spec) || !(dep.proposed in Pkg.Types.semver_spec(spec))
            push!(row.blockers,"Check compat for $(dep.name) $(dep.proposed)")
        end
    end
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
    inspect_repo(root).dirty && invalid("Dirty checkout at $root")
    if !isempty(candidate)
        git(root, "show", "-s", "--format=%P", candidate) == (base == tip ? base : "$base $tip") ||
            invalid("Bad release parents")
        git(root,"rev-parse","$candidate^{tree}") == git(root,"rev-parse","$tip^{tree}") ||
            invalid("Bad release tree")
    end
    if !isempty(candidate) && current == (candidate,candidate)
        git(root,"remote","get-url","origin") == origin || invalid("Origin changed at $root")
        for tag in publication_tags(row)
            if row["tag_mode"] == "local"
                git(root,"rev-parse","--verify","refs/tags/" * tag) == candidate ||
                    invalid("Release tag changed at $root")
            else
                isempty(git(root,"tag","--list",tag)) || invalid("Unexpected local tag at $root")
            end
        end
        return true
    end
    current == (base,tip) || invalid("Stale release at $root")
    (occupied(root, mainline) || occupied(root, dev)) && invalid("Release lines occupied at $root")
    verify_origin(root, origin, dev, tip, mainline, base; require_branch=true)
    for tag in publication_tags(row)
        check_remote_version(root,tag)
        isempty(git(root, "tag", "--list", tag)) || invalid("Local tag exists")
    end
    git(root, "merge-base", "--is-ancestor", base, tip)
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
    mark_participants(file, members)
    for row in items
        root = row["root"]
        next = row["candidate"]
        if !check_publication(row, origins[root], next)
            mainline, dev = row["main"], row["dev"]
            base, tip = row["base"], row["tip"]
            commands = "update refs/heads/$mainline $next $base\nupdate refs/heads/$dev $next $tip\n"
            for tag in publication_tags(row)
                commands *= row["tag_mode"] == "local" ? "create refs/tags/$tag $next\n" : "verify refs/tags/$tag " * repeat("0", length(next)) * "\n"
            end
            run(pipeline(`$(git_cmd()) -C $root update-ref --no-deref --stdin -m "Ramure release"`; stdin=IOBuffer(commands)))
        end
        row["state"] = "done"
        write_journal(file, data)
    end
    for row in items
        check_publication(row, origins[row["root"]], row["candidate"]) ||
            invalid("Release changed before completion at " * row["root"])
    end
    return finish_group(file, data, members)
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
    tag_mode in (:registry,:local,:product,:configured) || invalid("Unexpected tag mode")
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
    mode(r) = publication_tag_mode(r,tag_mode)
    items = [Dict("root"=>r.root, "base"=>r.base, "tip"=>r.tip, "main"=>r.publication,
                  "dev"=>r.integration, "tag"=>"v$(r.proposed)", "tag_mode"=>string(mode(r)),
                  "member_tags"=>tag_mode in (:local,:configured) && mode(r) === :local ? member_tags(r) : String[])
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
            parents = r["base"] == r["tip"] ? ["-p",r["base"]] : ["-p",r["base"],"-p",r["tip"]]
            r["candidate"] = git(r["root"], "commit-tree", r["tip"] * "^{tree}",
                                 parents..., "-m", "Release " * r["tag"])
        end
        check_publication_ci(items, origins)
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

function publication_tag_mode(row,mode)
    mode === :configured && return configured_tag_mode(row)
    mode === :product ? (row.kind === :application ? :local : :registry) : mode
end

# Rebuild the approved matrix from the original commits. A crash can occur
# after update-ref but before the corresponding journal state is flushed.
function recovery_review(name, root, members, data)
    data["members"] == publication_members(members) || invalid("Publication membership changed")
    items = data["rows"]
    originals = Dict(item["root"]=>item for item in items)
    length(originals) == length(items) || invalid("Duplicate publication entry")
    for item in items, key in ("base","tip","candidate")
        occursin(r"^(?:[0-9a-f]{40}|[0-9a-f]{64})\z",item[key]) || invalid("Invalid publication commit")
    end
    rows = reviewed_matrix(name,root,Dict(),originals)
    release_check(rows)
    modes = filter(m -> release_pin(name,rows;root,tag_mode=m) == data["pin"], (:product,:registry,:local,:configured))
    length(modes) == 1 || invalid("Publication review changed")
    mode = only(modes)
    selected = filter(r -> r.action != "none",rows)
    length(selected) == length(items) || invalid("Publication scope changed")
    completed = String[]
    for (r,item) in zip(selected,items)
        (item["root"],item["dev"],item["main"],item["tag"],item["tag_mode"]) ==
            (r.root,r.integration,r.publication,"v$(r.proposed)",string(publication_tag_mode(r,mode))) ||
            invalid("Publication entry changed")
        get(item,"member_tags",String[]) == (mode in (:local,:configured) && publication_tag_mode(r,mode) === :local ? member_tags(r) : String[]) ||
            invalid("Workspace tags changed")
        candidate = item["candidate"]
        current = (headref(r.root,r.publication),headref(r.root,r.integration))
        if current == (candidate,candidate)
            push!(completed,r.name)
        elseif current != (r.base,r.tip)
            invalid("Stale release at $(r.root)")
        end
    end
    return (; rows, completed, pin=data["pin"], tag_mode=mode)
end

"""Inspect a pending local publication without contacting remotes or changing branches."""
function pending_publication(name; root=get(ENV,"RAMURE_WORKSPACE",pwd()))
    members = feature_members(name,root)
    file = journal(first(members).first)
    isfile(file) || return nothing
    data = TOML.parsefile(file)
    data["complete"] && return nothing
    data["mode"] == "publish" && data["name"] == name || invalid("Different pending operation")
    return recovery_review(name,root,members,data)
end

"""Recheck and advance only outstanding local publications."""
function resume_publication!(name; root=get(ENV,"RAMURE_WORKSPACE",pwd()), expected=nothing)
    members = feature_members(name,root)
    file = journal(first(members).first)
    return with_locks(members; recovering=file) do
        data = TOML.parsefile(file)
        data["mode"] == "publish" && data["name"] == name || invalid("Different pending operation")
        isnothing(expected) || expected == data["pin"] || invalid("Different publication review")
        data["complete"] && return data
        return mkpidlock(release_file(root,name) * ".lock"; wait=false) do
            recovery_review(name,root,members,data)
            check_publication_ci(data["rows"], Dict(members))
            apply_publication(data,file,members)
        end
    end
end

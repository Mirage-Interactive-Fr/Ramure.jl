"""Describe the worktrees assigned to one named feature. The primary checkouts stay in place."""
struct Session
    name::String
    directory::String
    members::Vector{Pair{String,String}}
end

function session_directory(name, group, parent)
    isdir(parent) || invalid("Choose an existing session parent")
    roots = sort([common_dir(first(m)) for m in group])
    key = bytes2hex(sha256(join([String(name); roots], '\0')))[1:16]
    return joinpath(realpath(parent), ".ramure", "session-" * key)
end

function session_for(name, group, parent)
    directory = session_directory(name, group, parent)
    isempty(group) && invalid("Empty session")
    members = Pair{String,String}[]
    for (root, origin) in group
        dest = joinpath(directory, basename(realpath(root)))
        any(m -> lowercase(first(m)) == lowercase(dest), members) && invalid("Duplicate checkout name")
        push!(members, dest => origin)
    end
    return Session(String(name), directory, members)
end

function verify_directory(dir)
    for path in (dirname(dir), dir)
        islink(path) && invalid("Refusing symbolic link at $path")
        ispath(path) && !isdir(path) && invalid("Expected a directory at $path")
    end
end

function existing_session_member(dest, root, name)
    islink(dest) && invalid("Refusing symbolic link at $dest")
    ispath(dest) || return false
    isdir(dest) && isfile(joinpath(dest, ".git")) &&
        common_dir(dest) == common_dir(root) || invalid("Unrelated directory at $dest")
    info = inspect_repo(dest)
    info.root == realpath(dest) && info.branch == "feature/$name" ||
        invalid("Session checkout changed at $dest")
    return true
end

"""
    open_session!(name, members=feature_members(name); parent=joinpath(homedir(), ".julia", "dev"))

Prepare linked Git worktrees. A retry recognizes matching sessions, never resets
a checkout and refuses unrelated occupants. Each destination is stable for the
same feature and set of repositories. No worktree is automatically removed.
Use dry_run=true to inspect the checked rows without writing. An optional
reviewed_bases dictionary maps each reviewed origin URL to a pair of full
remote and local integration commit IDs. Only local descendants are accepted.
The ordinary checkout, integration and publication policies remain unchanged.
"""
function open_session!(name, members=feature_members(name); parent=session_parent(),
                       reviewed_bases=Dict(), dry_run=false)
    group = collect(members)
    pins = Dict{String,Pair{String,String}}(reviewed_bases)
    all(key -> count(m -> last(m) == key, group) == 1, keys(pins)) ||
        invalid("Each reviewed base must identify exactly one origin")
    session = session_for(name, group, parent)
    verify_directory(session.directory)
    function preflight()
        selected = Pair{String,String}[]
        for ((root, origin), (dest, _)) in zip(group, session.members)
            existing = existing_session_member(dest, root, name)
            push!(selected, (existing ? dest : root) => origin)
        end
        rows = _checkout_rows(name, selected, pins)
        for (r, (dest, origin)) in zip(rows, session.members)
            r.action == :current && r.root != realpath_if_present(dest) &&
                invalid("Feature is already open in the original checkout")
            p = read_project(r.root)
            remote_base = haskey(pins, origin) ? first(pins[origin]) : r.base
            verify_origin(r.root, origin, p.integration, remote_base, r.branch, r.tip)
        end
        return rows
    end
    rows = preflight()
    dry_run && return rows
    return with_locks(group) do
        verify_directory(session.directory)
        rows == preflight() || invalid("Session plan changed")
        mkpath(session.directory)
        for (r, (dest, _)) in zip(rows, session.members)
            r.action == :current && continue
            verify_directory(session.directory)
            (ispath(dest) || islink(dest)) && invalid("Destination appeared: $dest")
            headref(r.root, read_project(r.root).integration) == r.base || invalid("Base moved")
            if r.action == :create
                git(r.root, "worktree", "add", "--no-track", "-b", r.branch, dest, r.base)
            else
                headref(r.root, r.branch) == r.tip || invalid("Feature moved")
                git(r.root, "worktree", "add", dest, r.branch)
            end
            existing_session_member(dest, r.root, name) &&
                inspect_repo(dest).head == r.tip || invalid("Worktree requires review: $dest")
        end
        return session
    end
end

realpath_if_present(path) = ispath(path) ? realpath(path) : nothing

"""Index the packages and subpackages declared in session workspaces by UUID."""
function session_sources(session::Session)
    sources = Dict{String,String}()
    seen = Set{String}()
    function register(path, root)
        dir = realpath(path)
        dir in seen && return
        loc = relpath(dir, root)
        (isabspath(loc) || first(splitpath(loc)) == "..") && invalid("Workspace member outside checkout")
        push!(seen, dir)
        project = TOML.parsefile(joinpath(dir, "Project.toml"))
        if haskey(project, "uuid") && haskey(project, "name")
            id = project["uuid"]
            haskey(sources, id) && invalid("Repeated package identity: $id")
            sources[id] = dir
        end
        for child in get(table(project, "workspace"), "projects", String[])
            register(joinpath(dir, child), root)
        end
    end
    for (dir, _) in session.members
        inspect_repo(dir).branch == "feature/" * session.name || invalid("Wrong session branch")
        register(dir, realpath(dir))
    end
    return sources
end

session_parent() = get(ENV, "RAMURE_SESSION_PARENT", joinpath(homedir(), ".julia", "dev"))

"""Check the manifest Julia selects for every member, without resolving or importing packages."""
function session_status(session::Session)
    sources = session_sources(session)
    root = session.directory
    project = joinpath(root,"Project.toml")
    if !isfile(project)
        check_session_destination(root)
        return (;state=:unresolved,manifest=nothing,sources,problems=String[])
    end
    manifest = Base.project_file_manifest_path(project)
    problems = String[]
    if isnothing(manifest) || dirname(abspath(manifest)) != abspath(root)
        push!(problems,"No shared manifest in $root")
    else
        for dir in unique(vcat(first.(session.members),collect(values(sources))))
            file = Base.project_file_manifest_path(joinpath(dir,"Project.toml"))
            file == manifest || push!(problems,"$dir selects $(something(file,"no manifest")) instead of $manifest")
        end
        report = julia_status(root)
        report.manifest == manifest || invalid("Session manifest changed during review")
        issues, _ = lock_problems(root,TOML.parsefile(project),report)
        append!(problems,issues)
        locked = Dict(row.uuid=>row for row in report.entries)
        for (uuid,path) in sort!(collect(sources);by=first)
            data = TOML.parsefile(joinpath(path,"Project.toml"))
            name = data["name"]
            row = get(locked,uuid,nothing)
            if row === nothing
                push!(problems,"$name ($uuid) missing from $manifest")
            elseif row.name != name || isnothing(row.path) || !isdir(row.path) || realpath(row.path) != path
                push!(problems,"$name ($uuid) expected $path, found $(something(row.path,"non-local source"))")
            end
        end
    end
    return (;state=isempty(problems) ? :matched : :mismatch,manifest,sources,problems)
end

function checked_session_sources(session)
    report = session_status(session)
    isempty(report.problems) || invalid(join(report.problems,"\n"))
    return report.sources
end

"""
    session_context(name; root=pwd(), workspace=..., parent=...)

Find an existing feature session from a member's usual project directory.
Return the corresponding project root and session without switching branches,
writing files or contacting a remote. Dirty worktrees are allowed for running
local edits. All members must still belong to the declared repositories.
"""
function session_context(name::AbstractString; root=pwd(), workspace=nothing, parent=session_parent())
    isempty(name) && invalid("Missing feature name")
    startswith(name,"feature/") && invalid("Pass the feature name without feature/")
    current = inspect_repo(root).root
    check_branch(current,"feature/$name")
    config = isnothing(workspace) ? get(ENV, "RAMURE_WORKSPACE", current) : workspace
    group = feature_members(name, config)
    session = session_for(name, group, parent)
    verify_directory(session.directory)
    selected = nothing
    seen = Set{String}()
    for ((original,origin),(dest,_)) in zip(group, session.members)
        common = common_dir(original)
        common in seen && invalid("Duplicate repository: $original")
        push!(seen, common)
        existing_session_member(dest,original,name) || invalid("Missing session member: $dest")
        git(dest, "remote", "get-url", "origin") == origin || invalid("Origin changed at $dest")
        current in (realpath(original),realpath(dest)) || continue
        relative = relpath(realpath(root),current)
        candidate = relative == "." ? dest : normpath(joinpath(dest,relative))
        isdir(candidate) && realpath(candidate) == candidate ||
            invalid("Session directory is missing or linked: $candidate")
        file = joinpath(candidate,"Project.toml")
        isfile(file) && !islink(file) || invalid("Missing regular session project at $candidate")
        selected = candidate
    end
    isnothing(selected) && invalid("Current project is not a member of this feature")
    file = joinpath(session.directory,"Project.toml")
    if isfile(file)
        data = TOML.parsefile(file)
        locals = session_local_sources(name,config)
        get(data,"ramure_local_sources",String[]) == [row.name for row in locals] ||
            invalid("Session local source list changed. Review the shared environment.")
        for row in locals
            get(table(data,"deps"),row.name,nothing) == row.id &&
                get(table(table(data,"sources"),row.name),"path",nothing) == row.path ||
                invalid("Session local source changed for $(row.name)")
        end
    end
    return (;root=selected, session)
end

"""Inspect explicitly declared local Julia dependencies without switching their branches."""
function session_local_sources(name, workspace=get(ENV,"RAMURE_WORKSPACE",pwd()))
    config = definitions(workspace)
    feature = table(table(config,"features"),name)
    keys = get(feature,"local_sources",String[])
    isempty(keys) && return NamedTuple[]
    group = feature_members(name,workspace)
    occupied = Set(common_dir(first(m)) for m in group)
    ids = Set{String}()
    repos = table(config,"repositories")
    return map(sort(keys)) do key
        row = table(repos,key)
        path = realpath(joinpath(workspace,expanduser(row["path"])))
        file = joinpath(path,"Project.toml")
        isfile(file) && !islink(file) || invalid("Missing regular Project.toml for $key")
        realpath(git(path,"rev-parse","--show-toplevel")) == path || invalid("Expected repository root for $key")
        common = common_dir(path)
        common in occupied && invalid("Repeated repository for local source $key")
        push!(occupied,common)
        origin = git(path,"remote","get-url","origin")
        origin == row["origin"] || invalid("Origin changed for local source $key")
        bytes = read(file)
        digest = bytes2hex(sha256(bytes))
        data = TOML.parse(String(bytes))
        field(data,"name","") == key || invalid("Local package name differs from $key")
        id = string(Base.UUID(field(data,"uuid","")))
        id in ids && invalid("Repeated local package UUID for $key")
        push!(ids,id)
        (;name=key,id,path,origin,digest,head=git(path,"rev-parse","--verify","HEAD"))
    end
end

function session_project(session, from, locals=NamedTuple[])
    selected = session_sources(session)
    deps = Dict{String,String}()
    sources = Dict{String,Dict{String,String}}()
    if !isnothing(from)
        project = joinpath(realpath(from), "Project.toml")
        isfile(project) || invalid("Missing source project")
        file = Base.project_file_manifest_path(project)
        isnothing(file) && invalid("Missing source manifest")
        data = TOML.parsefile(file)
        startswith(get(data, "manifest_format", ""), "2.") || invalid("Expected a Julia v2 manifest")
        for (name, rows) in table(data, "deps"), row in rows
            id = row["uuid"]
            (haskey(selected, id) || !haskey(row, "path")) && continue
            path = realpath(joinpath(dirname(file), row["path"]))
            metadata = TOML.parsefile(joinpath(path, "Project.toml"))
            get(metadata, "name", nothing) == name && get(metadata, "uuid", nothing) == id ||
                invalid("Source identity changed for $name")
            haskey(deps, name) && invalid("Ambiguous source: $name")
            deps[name] = id
            sources[name] = Dict("path"=>path)
        end
    end
    if !isempty(locals)
        names = Set(TOML.parsefile(joinpath(p,"Project.toml"))["name"] for p in values(selected))
        for row in locals
            (row.name in names || haskey(selected,row.id)) &&
                invalid("Local source conflicts with session member: $(row.name)")
            if haskey(deps,row.name) || row.id in values(deps)
                get(deps,row.name,nothing) == row.id && sources[row.name]["path"] == row.path ||
                    invalid("Local source conflicts with imported manifest: $(row.name)")
            end
            deps[row.name] = row.id
            sources[row.name] = Dict("path"=>row.path)
        end
    end
    projects = sort!([basename(first(member)) for member in session.members])
    project = Dict{String,Any}("workspace"=>Dict("projects"=>projects), "deps"=>deps, "sources"=>sources)
    isempty(locals) || (project["ramure_local_sources"] = [row.name for row in locals])
    return project
end

function check_session_destination(dir)
    verify_directory(dir)
    for name in readdir(dir)
        occursin(r"^(Julia)?(Project|Manifest(-v[0-9.]+)?)\.toml$"i, name) &&
            invalid("Session environment already exists: $name")
    end
end

"""
    resolve_session!(name; from=nothing, root=pwd(), workspace=nothing, parent=session_parent())

Create a shared Julia workspace above the feature worktrees. Optionally import
local path dependencies from a trusted project with a manifest. Session members
take precedence by UUID. Existing session environments are never replaced.
"""
function resolve_session!(name; from=nothing, root=pwd(), workspace=nothing, parent=session_parent(),
                          expected_sources=nothing)
    session = session_context(name; root, workspace, parent).session
    dir = session.directory
    return with_locks(session.members) do
        check_session_destination(dir)
        config = isnothing(workspace) ? get(ENV,"RAMURE_WORKSPACE",inspect_repo(root).root) : workspace
        locals = session_local_sources(name,config)
        isnothing(expected_sources) || locals == expected_sources || invalid("Local sources changed. Review again.")
        project = session_project(session, from, locals)
        selected = session_sources(session)
        mktempdir(dir) do stage
            trial = deepcopy(project)
            trial["workspace"]["projects"] = joinpath.("..", project["workspace"]["projects"])
            save(file, data) = open(io -> TOML.print(io, data; sorted=true), file, "w")
            save(joinpath(stage, "Project.toml"), trial)
            host = "using Pkg; VERSION.major == $(VERSION.major) && VERSION.minor == $(VERSION.minor) || error(\"Session Julia minor differs from host\"); "
            verify = "Pkg.is_manifest_current(Pkg.Types.Context()) === true || error(\"Stale workspace manifest\")"
            run(julia_command(stage, ["-e", host * "Pkg.resolve(;io=devnull); " * verify]))
            manifest = manifest_data(joinpath(stage, "Manifest.toml"))
            locked = identities(manifest)
            for (package, id) in project["deps"]
                haskey(locked, id) && locked[id][3] == project["sources"][package]["path"] ||
                    invalid("Wrong local source for $package")
            end
            for (id, path) in selected
                haskey(locked, id) && locked[id][3] == path || invalid("Wrong workspace source for $id")
            end
            save(joinpath(stage, "Project.toml"), project)
            save(joinpath(stage, "Manifest.toml"), manifest)
            check_session_destination(dir)
            session_context(name; root, workspace, parent).session.members == session.members &&
                session_sources(session) == selected && session_local_sources(name,config) == locals &&
                session_project(session, from, locals) == project ||
                invalid("Session changed during resolution")
            installed = Pair{String,String}[]
            try
                for file in ("Manifest.toml", "Project.toml")
                    src, dst = joinpath(stage, file), joinpath(dir, file)
                    hardlink(src, dst)
                    push!(installed, src=>dst)
                end
                run(julia_command(dir, ["-e", host * verify]))
            catch
                for (src, dst) in reverse(installed)
                    !islink(dst) && isfile(dst) && samefile(src, dst) && rm(dst)
                end
                rethrow()
            end
            return joinpath(dir, "Manifest.toml")
        end
    end
end

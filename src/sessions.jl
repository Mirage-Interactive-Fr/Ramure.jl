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
function open_session!(name, members=feature_members(name); parent=joinpath(homedir(), ".julia", "dev"),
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

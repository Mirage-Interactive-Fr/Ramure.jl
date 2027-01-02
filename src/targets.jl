"""Validate and return the extra dependency names supplied by a script target."""
function target_extras(data, row)
    extra = get(row, "extras", String[])
    extra isa AbstractVector && all(x -> x isa String, extra) && allunique(extra) ||
        invalid("Target extras must be an array of distinct dependency names")
    for name in extra
        ids = Set(get(section, name, nothing) for section in
                  (table(data, k) for k in ("deps", "weakdeps", "extras")) if haskey(section, name))
        length(ids) == 1 || invalid("Undeclared or ambiguous dependency: $name")
    end
    return String[extra...]
end

function absolute_source!(entry, root)
    haskey(entry, "path") && (entry["path"] = realpath(joinpath(root, entry["path"])))
    return entry
end

function manifest_data(file)
    data = TOML.parsefile(file)
    startswith(get(data, "manifest_format", ""), "2.") || invalid("Expected a Julia v2 manifest")
    for rows in values(table(data, "deps")), row in rows
        absolute_source!(row, dirname(file))
    end
    return data
end

function identities(manifest)
    result = Dict{String,Any}()
    for (name, rows) in table(manifest, "deps"), row in rows
        id = row["uuid"]
        haskey(result, id) && invalid("Duplicate UUID in manifest: $id")
        result[id] = (name, (get(row, k, "") for k in
            ("version", "path", "git-tree-sha1", "repo-url", "repo-rev", "repo-subdir"))...)
    end
    return result
end

function check_shared(primary, derived)
    a, b = identities(primary), identities(derived)
    for (uuid, value) in a
        haskey(b, uuid) || continue
        b[uuid] == value || invalid("Target changes version or source of $(first(value))")
    end
    for (id, value) in b, (other, original) in a
        first(original) == first(value) && id != other &&
            invalid("Inconsistent UUID for $(first(value))")
    end
end

function target_project(root, data, extras, selected)
    deps = copy(table(data, "deps"))
    for name in extras
        for key in ("extras", "weakdeps")
            src = table(data, key)
            haskey(src, name) && (deps[name] = src[name])
        end
    end
    sources = Dict{String,Any}()
    for (name, source) in table(data, "sources")
        haskey(deps, name) && (sources[name] = absolute_source!(copy(source), root))
    end
    if haskey(data, "name") && haskey(data, "uuid") && isfile(joinpath(root, get(data, "entryfile", joinpath("src", data["name"] * ".jl"))))
        deps[data["name"]] = data["uuid"]
        sources[data["name"]] = Dict("path"=>root)
    end
    for (name, id) in deps
        haskey(selected, id) && (sources[name] = Dict("path"=>selected[id]))
    end
    compat = filter(pair -> first(pair) == "julia" || haskey(deps, first(pair)), table(data, "compat"))
    return Dict{String,Any}("deps"=>deps, "compat"=>compat, "sources"=>sources)
end

function child_julia()
    binary = joinpath(Sys.BINDIR, Sys.iswindows() ? "julia.exe" : "julia")
    return get(ENV, "RAMURE_JULIA", isfile(binary) ? binary : "julia")
end

function julia_command(dir, args)
    cmd = Cmd([child_julia(), "--startup-file=no", "--history-file=no", "--project=$dir", args...])
    return addenv(cmd, "JULIA_LOAD_PATH" => (Sys.iswindows() ? "@;@stdlib" : "@:@stdlib"))
end

# Declare the transitive session closure in a sibling environment of the
# disposable workspace. Julia can then resolve unregistered paths without
# exposing those packages as direct imports of the target.
function session_closure!(dir, project, selected)
    isempty(selected) && return
    direct = table(project, "deps")
    queue = collect(pairs(direct))
    seen = Set{String}()
    nested = Dict{String,String}()
    sources = Dict{String,Any}()
    while !isempty(queue)
        name, id = pop!(queue)
        haskey(selected, id) || continue
        path = selected[id]
        metadata = TOML.parsefile(joinpath(path, "Project.toml"))
        get(metadata, "name", nothing) == name && get(metadata, "uuid", nothing) == id ||
            invalid("Session identity mismatch for $name")
        id in seen && continue
        push!(seen, id)
        if get(direct, name, nothing) != id
            !haskey(direct, name) && get(nested, name, id) == id ||
                invalid("Conflicting session UUIDs for $name")
            nested[name] = id
            sources[name] = Dict("path"=>path)
        end
        append!(queue, pairs(table(metadata, "deps")))
    end
    isempty(nested) && return
    member = mkdir(joinpath(dir, "session"))
    open(joinpath(member, "Project.toml"), "w") do io
        TOML.print(io, Dict("deps"=>nested, "sources"=>sources); sorted=true)
    end
    project["workspace"] = Dict("projects"=>["session"])
end

function materialize(dir, project, seed, selected=Dict())
    mkdir(dir)
    session_closure!(dir, project, selected)
    open(joinpath(dir, "Project.toml"), "w") do io
        TOML.print(io, project; sorted=true)
    end
    manifest = joinpath(dir, "Manifest.toml")
    if !isnothing(seed)
        open(manifest, "w") do io
            TOML.print(io, seed; sorted=true)
        end
    end
    code = "using Pkg; VERSION.major == $(VERSION.major) && VERSION.minor == $(VERSION.minor) || error(\"Target Julia minor differs from host\"); Pkg.resolve(;io=devnull); Pkg.instantiate(;allow_autoprecomp=false,io=devnull)"
    run(julia_command(dir, ["-e", code]))
    return manifest_data(manifest)
end

# Use project-local scratch only when Git actually ignores it. Never follow a
# pre-existing link or reuse an arbitrary directory as the generated environment.
function scratch_parent(root)
    dir = joinpath(root, ".ramure", "env")
    for path in (dirname(dir), dir)
        islink(path) && invalid("Linked scratch directory: $path")
    end
    if ispath(joinpath(root, ".git")) &&
       success(pipeline(`$(git_cmd()) --no-optional-locks -C $root check-ignore -q -- .ramure/env/Project.toml`;
                        stdout=devnull, stderr=devnull))
        mkpath(dir)
        return dir
    end
    return tempdir()
end

"""
    with_target(f, name; root=pwd())

Resolve a disposable execution environment for a trusted target. Call
`f(directory, script)` only if all shared manifest identities match. The
environment exists exclusively during the callback.
"""
function with_target(f, name; root=pwd(), session=nothing)
    return mktempdir(scratch_parent(realpath(root))) do scratch
        prepared = prepare_target!(scratch, name; root, session)
        f(prepared.environment, prepared.script)
    end
end

"""
    prepare_target!(scratch, name; root=pwd(), session=nothing)

Resolve a trusted target for a host that starts and monitors a separate process.
Supply a private, empty directory. The returned named tuple contains the
absolute path of the environment under `scratch/target` and the original script.
The host owns the directory and must clean it up after the process exits or
preparation fails. Use [`with_target`](@ref) for scoped execution.
"""
function prepare_target!(scratch::AbstractString, name; root=pwd(), session=nothing)
    isdir(scratch) && !islink(scratch) && isempty(readdir(scratch)) ||
        invalid("Target preparation requires a private empty directory")
    scratch = realpath(scratch)
    selected = isnothing(session) ? Dict{String,String}() : checked_session_sources(session)
    p = read_project(root)
    haskey(p.targets, name) || invalid("Unknown target: $name")
    project = joinpath(p.root, "Project.toml")
    data = TOML.parsefile(project)
    row = data["ramure"]["targets"][name]
    extra = target_extras(data, row)
    file = Base.project_file_manifest_path(project)
    require_workspace_lock(project, data, file)
    primary = isnothing(file) ? materialize(joinpath(scratch, "base"), target_project(p.root, data, String[], selected), nothing, selected) :
              manifest_data(file)
    for rows in values(table(primary, "deps")), dep in rows
        id = dep["uuid"]
        haskey(selected, id) || continue
        for key in ("git-tree-sha1", "repo-url", "repo-rev", "repo-subdir", "pinned")
            delete!(dep, key)
        end
        dep["path"] = selected[id]
        metadata = TOML.parsefile(joinpath(selected[id], "Project.toml"))
        haskey(metadata, "version") && (dep["version"] = metadata["version"])
    end
    env = joinpath(scratch, "target")
    resolved = materialize(env, target_project(p.root, data, extra, selected), primary, selected)
    check_shared(primary, resolved)
    for (id, identity) in identities(resolved)
        haskey(selected, id) || continue
        identity[3] == selected[id] || invalid("Incorrect session source for $(identity[1])")
    end
    return (; environment=env, script=p.targets[name])
end

"""Run a named script in a new Julia process rooted at the owning project."""
function run_target(name; root=pwd(), args=String[], session=nothing)
    with_target(name; root, session) do env, file
        command = julia_command(env, [file, args...])
        run(Cmd(command; dir=realpath(root)))
    end
    return nothing
end

"""
    julia_status(root=pwd())

Inspect Julia's selected manifest without resolving or importing dependencies.
Compare path entries against their local project metadata. Registry labels and
tree hashes describe the lock only. Repository URLs are never returned.
"""
function julia_status(root=pwd())
    file = Base.project_file_manifest_path(joinpath(realpath(root), "Project.toml"))
    entries = NamedTuple[]
    isnothing(file) && return (; manifest=file, entries)
    locked_data = TOML.parsefile(file)
    startswith(get(locked_data, "manifest_format", ""), "2.") ||
        invalid("Expected a Julia v2 manifest")
    deps = table(locked_data, "deps")
    for name in sort!(collect(keys(deps))), row in deps[name]
        uuid = row["uuid"]
        locked = get(row, "version", nothing)
        tree = get(row, "git-tree-sha1", nothing)
        registry = get(row, "registries", nothing)
        path = actual = nothing
        state = :locked
        source = haskey(row, "repo-url") ? :git :
            !isnothing(registry) || !isnothing(tree) ? :registry : :bundled
        if haskey(row, "path")
            source = :path
            path = normpath(joinpath(dirname(file), row["path"]))
            project = joinpath(path, "Project.toml")
            if !isfile(project)
                state = :missing
            else
                data = TOML.parsefile(project)
                actual = get(data, "version", nothing)
                state = if get(data, "name", nothing) != name || get(data, "uuid", nothing) != uuid
                    :identity_mismatch
                elseif actual != locked
                    :version_mismatch
                else
                    :matched
                end
            end
        end
        push!(entries, (; name, uuid, locked, source, tree, registry, path, actual, state))
    end
    return (; manifest=file, entries)
end

# Match by UUID as multiple packages with the same name can coexist in a lock.
# Optional dependencies constrain an installed package without requiring it.
function check_locked_dependencies!(problems, project, entries, owner)
    compat = table(project, "compat")
    weak = table(project, "weakdeps")
    for section in ("deps", "weakdeps", "extras")
        for (name, uuid) in table(project, section)
            # Julia treats identical declarations in deps and weakdeps as optional.
            section == "deps" && get(weak, name, nothing) == uuid && continue
            row = get(entries, uuid, nothing)
            if isnothing(row)
                section == "deps" && push!(problems, "$owner: $name ($uuid) missing from manifest")
            elseif row.name != name
                push!(problems, "$owner: $name ($uuid) locked under $(row.name)")
            elseif haskey(compat, name) && !isnothing(row.locked)
                spec = field(compat, name, "")
                VersionNumber(row.locked) in Pkg.Types.semver_spec(spec) ||
                    push!(problems, "$owner: $name $(row.locked) outside compat $spec")
            end
        end
    end
end

function require_workspace_lock(project, data, file)
    if isnothing(file) && (haskey(data, "workspace") || !isnothing(Base.base_project(project)))
        invalid("Instantiate the Julia workspace before preparing targets or running CI")
    end
end

"""Reject stale paths, missing dependencies, incompatible versions and source redirects in CI."""
function check_julia(root=pwd())
    report = julia_status(root)
    project = joinpath(realpath(root), "Project.toml")
    data = TOML.parsefile(project)
    require_workspace_lock(project, data, report.manifest)
    isnothing(report.manifest) && return report
    problems, _ = lock_problems(root,data,report)
    isempty(problems) || invalid(join(problems, "\n"))
    return report
end

function lock_problems(root,data,report)
    sources = table(data, "sources")
    review = false
    problems = String[]
    entries = Dict(row.uuid => row for row in report.entries)
    length(entries) == length(report.entries) || invalid("Duplicate UUID in manifest")
    check_locked_dependencies!(problems, data, entries, "Project.toml")
    for row in report.entries
        if row.source == :path && row.state != :matched
            review |= row.state in (:missing,:identity_mismatch)
            push!(problems, "$(row.name) $(row.state) (locked=$(row.locked), checkout=$(row.actual))")
        elseif row.source == :path && realpath(row.path) != realpath(root)
            member = TOML.parsefile(joinpath(row.path, "Project.toml"))
            check_locked_dependencies!(problems, member, entries, row.name)
        end
        haskey(sources, row.name) || continue
        get(table(data, "deps"), row.name, nothing) == row.uuid || continue
        source = table(sources, row.name)
        if haskey(source, "path")
            expected = joinpath(root, source["path"])
            if row.source != :path || !isdir(expected) || !isdir(row.path) ||
                    realpath(expected) != realpath(row.path)
                review = true
                push!(problems, "$(row.name) declared path differs from manifest")
            end
        elseif haskey(source, "url") && row.source == :path
            review = true
            push!(problems, "$(row.name) remote source overrides local path on resolution")
        end
    end
    return problems, review
end

"""
    create_target!(name; root=pwd(), extras=String[], expected=nothing)

Create a Julia script and append its target to the owning project. Editors
can supply the exact Project.toml text they displayed as `expected`.
Return the absolute script path. No code is run or dependency installed.
"""
function create_target!(name::AbstractString; root=pwd(), extras=String[], expected=nothing)
    occursin(r"\A[A-Za-z][A-Za-z0-9_-]{0,95}\z", name) &&
        !occursin(r"^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])$"i, name) ||
        invalid("Use a portable script name without an extension")
    root = realpath(root)
    file = joinpath(root, "Project.toml")
    dir = joinpath(root, "scripts")
    relative = "scripts/$name.jl"
    path = joinpath(dir, "$name.jl")
    mkpidlock(file * ".ramure.lock"; wait=false) do
        isfile(file) && !islink(file) || invalid("Expected a regular Project.toml")
        original = read(file, String)
        isnothing(expected) || expected == original || invalid("Project changed, refresh before saving")
        project = read_project(root)
        any(k -> lowercase(k) == lowercase(name), keys(project.targets)) &&
            invalid("Target already exists: $name")
        islink(dir) && invalid("Linked scripts directory")
        if ispath(dir)
            isdir(dir) || invalid("Expected a scripts directory")
            any(f -> lowercase(f) == lowercase(basename(path)), readdir(dir)) &&
                invalid("Script already exists: $relative")
        end
        data = TOML.parse(original)
        row = Dict{String,Any}("script"=>relative, "extras"=>collect(extras))
        target_extras(data, row)
        cfg = get!(data, "ramure", Dict{String,Any}())
        targets = get!(cfg, "targets", Dict{String,Any}())
        targets[name] = row
        addition = "[ramure.targets.$name]\n" * sprint(io -> TOML.print(io, row; sorted=true))
        updated = original * "\n\n" * addition
        TOML.parse(updated) == data || invalid("Cannot append target to this project layout")
        body = "# Run with ramure run $name\nfunction main(args)\n    println(\"$name\")\nend\n\nmain(ARGS)\n"
        mktemp(root) do staged, io
            write(io, updated)
            close(io)
            chmod(staged, filemode(file) & 0o777)
            created = !isdir(dir)
            created && mkdir(dir)
            try
                mktemp(dir) do draft, stream
                    write(stream, body)
                    close(stream)
                    islink(dir) && invalid("Scripts directory changed")
                    hardlink(draft, path) # Exclusive creation even if a concurrent writer won.
                    try
                        !islink(file) && read(file, String) == original ||
                            invalid("Project changed during creation")
                        Base.Filesystem.rename(staged, file)
                    catch
                        !islink(path) && isfile(path) && samefile(path, draft) &&
                            read(path, String) == body && rm(path)
                        rethrow()
                    end
                end
            catch
                created && !islink(dir) && isdir(dir) && isempty(readdir(dir)) && rm(dir)
                rethrow()
            end
        end
        return path
    end
end

"""
    doctor(root=pwd())

Inspect dependency metadata without loading code or contacting registries.
A consistent graph says nothing about installation or test results. A missing
or redirected source needs review before attempting any resolution.
"""
function doctor(root=pwd())
    root = realpath(root)
    project = joinpath(root,"Project.toml")
    data = TOML.parsefile(project)
    report = julia_status(root)
    manifest = report.manifest
    entries = report.entries
    isnothing(manifest) && return (;state=:unlocked,manifest,entries,
        problems=["No manifest. Restore the team lock or explicitly choose a new resolution."])
    problems, review = lock_problems(root,data,report)
    graph = table(TOML.parsefile(manifest),"deps")
    for row in entries
        row.source == :path && row.state == :matched || continue
        member = TOML.parsefile(joinpath(row.path,"Project.toml"))
        weak = table(member,"weakdeps")
        expected = Dict(k=>v for (k,v) in table(member,"deps") if get(weak,k,nothing) != v)
        locked = only(r for r in graph[row.name] if r["uuid"] == row.uuid)
        edges = get(locked,"deps",String[])
        matches = edges isa AbstractDict ? edges == expected : Set(edges) == Set(keys(expected))
        matches || push!(problems,"$(row.name): local dependency graph differs from manifest")
    end
    state = review ? :review : isempty(problems) ? :consistent : :repair
    return (;state,manifest,entries,problems)
end

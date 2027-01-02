# Reviewed, local index updates. Public rows contain metadata only; file
# contents and the exact index are represented by digests in the payload.
export indexops_plan, indexops_apply!

const INDEXOPS_SCHEMA = 1

function indexops_root(root)
    top = realpath(git(root, "rev-parse", "--show-toplevel"))
    realpath(root) == top || invalid("Expected a repository root: $root")
    return top
end

function indexops_path(root, value)
    isempty(value) && invalid("Empty index path")
    occursin('\0', value) && invalid("Invalid index path")
    text = Sys.iswindows() ? replace(value, "\\" => "/") : value
    directory = endswith(text, "/") || endswith(text, "/.")
    if isabspath(text)
        text = relpath(abspath(text), root)
        Sys.iswindows() && (text = replace(text, "\\" => "/"))
        directory = directory || endswith(text, "/") || endswith(text, "/.")
    end
    isabspath(text) && invalid("Index path outside the repository")
    Sys.iswindows() && occursin(':', text) && invalid("Invalid Windows index path")
    normalized = String[]
    for part in split(text, '/'; keepempty=true)
        if isempty(part) || part == "."
            continue
        elseif part == ".."
            invalid("Index paths cannot contain '..'")
        end
        push!(normalized, String(part))
    end
    isempty(normalized) && return "."
    return join(normalized, "/") * (directory ? "/" : "")
end

function indexops_request(root, args)
    length(args) >= 2 || invalid("Expected add or unstage and at least one path")
    action = args[1]
    action in ("add", "unstage") || invalid("Unknown index operation: $action")
    requests = String[indexops_path(root, value) for value in args[2:end]]
    return action, requests
end

indexops_spec(path) = path == "." ? "." : ":(top,literal)" * path
indexops_specs(paths) = [indexops_spec(path) for path in unique(paths)]
indexops_nul(raw) = String[String(value) for value in split(raw, '\0'; keepempty=false)]

function indexops_head(root)
    head = try
        git(root, "rev-parse", "--revs-only", "HEAD")
    catch err
        err isa ProcessFailedException || rethrow()
        ""
    end
    isempty(head) || occursin(r"^(?:[0-9a-f]{40}|[0-9a-f]{64})$", head) ||
        invalid("Invalid HEAD")
    return head
end

function indexops_check(root)
    check_idle(root)
    isempty(git(root, "ls-files", "-u", "-z")) || invalid("Unresolved index conflicts")
    return nothing
end

function indexops_index_entries(root)
    entries = NamedTuple[]
    for record in split(git(root, "ls-files", "--stage", "-z"), '\0'; keepempty=false)
        fields = split(record, '\t'; limit=2)
        length(fields) == 2 || invalid("Unexpected Git index output")
        meta = split(fields[1], ' '; keepempty=false)
        length(meta) == 3 || invalid("Unexpected Git index output")
        meta[3] == "0" || invalid("Unresolved index conflicts")
        push!(entries, (path=String(fields[2]), mode=String(meta[1]), oid=String(meta[2])))
    end
    sort!(entries, by=entry -> (entry.path, entry.mode, entry.oid))
    return entries
end

function indexops_tree_entries(root, head, spec)
    isempty(head) && return NamedTuple[]
    entries = NamedTuple[]
    for record in split(git(root, "ls-tree", "-r", "-z", head, "--", spec), '\0'; keepempty=false)
        fields = split(record, '\t'; limit=2)
        length(fields) == 2 || invalid("Unexpected Git tree output")
        meta = split(fields[1], ' '; keepempty=false)
        length(meta) == 3 || invalid("Unexpected Git tree output")
        push!(entries, (path=String(fields[2]), mode=String(meta[1]), oid=String(meta[3])))
    end
    return entries
end

function indexops_status(root, spec)
    raw = git(root, "status", "--porcelain=v1", "-z", "--untracked-files=all",
              "--no-renames", "--", spec)
    result = NamedTuple[]
    for record in split(raw, '\0'; keepempty=false)
        length(record) >= 4 || invalid("Unexpected Git status output")
        code = String(record[1:2])
        record[3] == ' ' || invalid("Unexpected Git status output")
        path = String(record[4:end])
        isempty(path) && invalid("Unexpected Git status output")
        push!(result, (path=path, x=String(code[1:1]), y=String(code[2:2])))
    end
    return result
end

# Query each requested path separately so a missing literal cannot be hidden by
# another argument (notably dot) and cause a partial apply.
function indexops_selection(root, head, requests)
    selected = Set{String}()
    statuses = Dict{Tuple{String,String,String},NamedTuple}()
    head_rows = Dict{String,NamedTuple}()
    for request in requests
        spec = indexops_spec(request)
        found = Set{String}()
        for path in indexops_nul(git(root, "ls-files", "-z", "--", spec))
            push!(found, path)
        end
        for entry in indexops_tree_entries(root, head, spec)
            push!(found, entry.path)
            previous = get(head_rows, entry.path, nothing)
            previous !== nothing && previous != entry && invalid("Repository changed during index review")
            head_rows[entry.path] = entry
        end
        for path in indexops_nul(git(root, "ls-files", "--others", "--exclude-standard", "-z", "--", spec))
            push!(found, path)
        end
        for status in indexops_status(root, spec)
            push!(found, status.path)
            key = (status.path, status.x, status.y)
            statuses[key] = status
        end
        if request != "." && isempty(found)
            native = indexops_native(root, request)
            isdir(native) && !islink(native) || invalid("Path did not match any files: $request")
        end
        union!(selected, found)
    end
    ordered_status = sort!(collect(values(statuses)), by=row -> (row.path, row.x, row.y))
    ordered_head = sort!(collect(values(head_rows)), by=row -> (row.path, row.mode, row.oid))
    return sort!(collect(selected)), ordered_status, ordered_head
end

# Git paths always use slash separators. Do not follow a symlinked parent when
# hashing a path; a final symlink is itself the Git object and is hashed as such.
function indexops_native(root, path)
    Sys.iswindows() && (occursin("\\", path) || occursin(':', path)) &&
        invalid("Invalid Windows index path")
    parts = split(path, '/'; keepempty=false)
    isempty(parts) && return root
    any(part -> part == "." || part == "..", parts) && invalid("Invalid repository path")
    current = root
    for i in 1:(length(parts) - 1)
        current = joinpath(current, String(parts[i]))
        islink(current) && invalid("Symbolic link directory in index path: $path")
    end
    return joinpath(root, String[parts...]...)
end

function indexops_file_state(root, path, gitlinks)
    native = indexops_native(root, path)
    if !ispath(native) && !islink(native)
        return (path=path, kind="missing", mode="", digest="")
    end
    mode = string(lstat(native).mode)
    if islink(native)
        return (path=path, kind="symlink", mode=mode, digest=bytes2hex(sha256(readlink(native))))
    elseif isdir(native)
        gitpath = joinpath(native, ".git")
        if path in gitlinks || (!islink(gitpath) && ispath(gitpath))
            oid = try
                git(native, "rev-parse", "--verify", "HEAD")
            catch err
                err isa ProcessFailedException || rethrow()
                ""
            end
            isempty(oid) || occursin(r"^(?:[0-9a-f]{40}|[0-9a-f]{64})$", oid) ||
                invalid("Invalid nested repository HEAD")
            return (path=path, kind="gitlink", mode=mode, digest=oid)
        end
        return (path=path, kind="directory", mode=mode, digest="")
    elseif isfile(native)
        return (path=path, kind="file", mode=mode, digest=bytes2hex(sha256(read(native))))
    end
    invalid("Unsupported file type in index path: $path")
end

function indexops_file_states(root, paths, index_entries, head_entries)
    gitlinks = Set{String}()
    for entry in index_entries
        entry.mode == "160000" && push!(gitlinks, entry.path)
    end
    for entry in head_entries
        entry.mode == "160000" && push!(gitlinks, entry.path)
    end
    files = NamedTuple[]
    for path in paths
        push!(files, indexops_file_state(root, path, gitlinks))
    end
    return files
end

function indexops_index_digest(root)
    path = git(root, "rev-parse", "--path-format=absolute", "--git-path", "index")
    islink(path) && invalid("Linked Git index at $path")
    ispath(path) || return ""
    isfile(path) || invalid("Invalid Git index at $path")
    return bytes2hex(sha256(read(path)))
end

# Flatten every field instead of hashing Dict or NamedTuple string syntax.
function indexops_digest(root, args, action, rows, steps, external, payload)
    parts = Any["ramure-indexops", INDEXOPS_SCHEMA, root, string(action), external]
    function put_vector(values)
        push!(parts, length(values))
        for value in values
            push!(parts, value)
        end
    end
    put_vector(args)
    put_vector(steps)
    push!(parts, length(rows))
    for row in rows
        names = sort!(collect(keys(row)))
        push!(parts, length(names))
        for name in names
            push!(parts, name, row[name])
        end
    end
    for value in (payload.common, payload.branch, payload.head, payload.index_digest)
        push!(parts, value)
    end
    put_vector(payload.requests)
    put_vector(payload.paths)
    push!(parts, length(payload.index))
    for entry in payload.index
        push!(parts, entry.path, entry.mode, entry.oid)
    end
    push!(parts, length(payload.head_entries))
    for entry in payload.head_entries
        push!(parts, entry.path, entry.mode, entry.oid)
    end
    push!(parts, length(payload.status))
    for status in payload.status
        push!(parts, status.path, status.x, status.y)
    end
    push!(parts, length(payload.files))
    for file in payload.files
        push!(parts, file.path, file.kind, file.mode, file.digest)
    end
    return intent_digest(parts...)
end

"""
    indexops_plan(root::String, args::Vector{String})

Review a local `add` or `unstage` operation without writing the index or files.
`args` is `["add" | "unstage", paths...]`; `.` means the repository root and
all other paths are literal, root-relative pathspecs. The returned NamedTuple
has `pin`, `root`, `args`, `action`, sanitized `rows`, `steps`, `external=false`
and a private `payload` binding HEAD, the exact index and selected file bytes.
"""
function indexops_plan(root::String, args::Vector{String})
    public_args = String[args...]
    top = indexops_root(root)
    action, requests = indexops_request(top, public_args)
    indexops_check(top)
    common = common_dir(top)
    head = indexops_head(top)
    branch = git(top, "branch", "--show-current")
    index_entries = indexops_index_entries(top)
    selected, statuses, head_entries = indexops_selection(top, head, requests)

    # Do not return a mixed snapshot if a cooperating writer changed Git state
    # while the read-only review was in progress.
    indexops_check(top)
    indexops_head(top) == head || invalid("HEAD changed during index review")
    git(top, "branch", "--show-current") == branch || invalid("Branch changed during index review")
    common_dir(top) == common || invalid("Repository changed during index review")
    index_entries == indexops_index_entries(top) || invalid("Index changed during index review")
    index_digest = indexops_index_digest(top)
    files = indexops_file_states(top, selected, index_entries, head_entries)

    rows = Dict{String,String}[]
    for status in statuses
        affected = if action == "add"
            status.x != "!" && (status.y != " " || status.x == "?")
        else
            status.x != " " && status.x != "?" && status.x != "!"
        end
        affected && push!(rows, intent_row(path=status.path, action=action,
                                           index=status.x, worktree=status.y))
    end
    steps = if action == "add"
        ["Review the listed paths and worktree states",
         "Stage only the reviewed literal paths",
         "Verify files and unrelated index entries remain unchanged"]
    else
        ["Review the listed paths and index states",
         "Unstage only the reviewed literal paths",
         "Verify files and unrelated index entries remain unchanged"]
    end
    payload = (; common, branch, head, index_digest, index=index_entries,
               head_entries, requests, paths=selected, status=statuses, files)
    pin = indexops_digest(top, public_args, action, rows, steps, false, payload)
    return (; pin, root=top, args=public_args, action=Symbol(action), rows, steps, external=false, payload)
end

function indexops_validate_plan(plan)
    plan isa NamedTuple || invalid("Expected an index operation plan")
    all(key -> hasproperty(plan, key), (:pin, :root, :args, :action, :rows, :steps, :external, :payload)) ||
        invalid("Invalid index operation plan")
    plan.root isa String && plan.args isa Vector{String} && plan.action isa Symbol ||
        invalid("Invalid index operation plan")
    plan.rows isa Vector{Dict{String,String}} && plan.steps isa Vector{String} &&
        plan.external isa Bool && plan.pin isa String || invalid("Invalid index operation plan")
    length(plan.args) >= 2 && plan.args[1] == String(plan.action) && plan.action in (:add, :unstage) ||
        invalid("Invalid index operation arguments")
    plan.external == false || invalid("Index operations are local")
    occursin(r"^[0-9a-f]{64}$", plan.pin) || invalid("Invalid index review pin")
    plan.payload isa NamedTuple || invalid("Invalid index operation payload")
    all(key -> hasproperty(plan.payload, key),
        (:common, :branch, :head, :index_digest, :index, :head_entries,
         :requests, :paths, :status, :files)) || invalid("Invalid index operation payload")
    try
        indexops_digest(plan.root, plan.args, plan.action, plan.rows, plan.steps,
                        plan.external, plan.payload) == plan.pin || invalid("Invalid index operation plan")
    catch err
        err isa Union{ArgumentError,InterruptException} && rethrow()
        invalid("Invalid index operation plan")
    end
    return plan
end

# Mutating commands use the selected Git executable and never a shell. The
# pathspec separator and literal magic make every user path data, not an option.
function indexops_run(root, args)
    cmd = `$(git_cmd()) --no-optional-locks --no-replace-objects -c core.fsmonitor=false -c submodule.recurse=false -C $root $args`
    read(cmd, String)
    return nothing
end

function indexops_execute(plan)
    payload = plan.payload
    isempty(payload.paths) && return nothing
    specs = indexops_specs(payload.requests)
    args = plan.action === :add ? ["add", "--", specs...] :
           ["reset", "-q", "--no-refresh", "--no-recurse-submodules", "--", specs...]
    indexops_run(plan.root, args)
    return nothing
end

function indexops_verify(plan)
    root, payload = plan.root, plan.payload
    indexops_check(root)
    indexops_head(root) == payload.head || invalid("HEAD changed during index operation")
    git(root, "branch", "--show-current") == payload.branch || invalid("Branch changed during index operation")
    common_dir(root) == payload.common || invalid("Repository changed during index operation")
    after_entries = indexops_index_entries(root)
    before = Dict(entry.path => entry for entry in payload.index)
    after = Dict(entry.path => entry for entry in after_entries)
    selected = Set(payload.paths)
    all_paths = Set{String}()
    for path in keys(before)
        push!(all_paths, path)
    end
    for path in keys(after)
        push!(all_paths, path)
    end
    for path in all_paths
        path in selected && continue
        get(before, path, nothing) == get(after, path, nothing) ||
            invalid("Unrelated index entry changed: $path")
    end
    after_files = indexops_file_states(root, payload.paths, after_entries, payload.head_entries)
    after_files == payload.files || invalid("Worktree files changed during index operation")

    if plan.action === :unstage
        head_rows = Dict(entry.path => entry for entry in payload.head_entries)
        for path in payload.paths
            expected = get(head_rows, path, nothing)
            actual = get(after, path, nothing)
            if isnothing(expected)
                isnothing(actual) || invalid("Unstage left an index entry at $path")
            else
                !isnothing(actual) && actual.mode == expected.mode && actual.oid == expected.oid ||
                    invalid("Unstage did not restore $path")
            end
        end
    else
        if !isempty(payload.paths)
            specs = indexops_specs(payload.requests)
            changed = git(root, "diff", "--name-only", "-z", "--no-renames", "--no-ext-diff",
                          "--no-textconv", "--ignore-submodules=all", "--", specs...)
            isempty(changed) || invalid("Worktree differs from the index after add")
        end
        for file in payload.files
            entry = get(after, file.path, nothing)
            if file.kind == "missing"
                isnothing(entry) || invalid("Deletion was not staged at $(file.path)")
            elseif file.kind in ("file", "symlink", "gitlink")
                !isnothing(entry) || invalid("Path was not staged: $(file.path)")
                if file.kind == "gitlink" && !isempty(file.digest)
                    entry.mode == "160000" && entry.oid == file.digest ||
                        invalid("Nested repository changed at $(file.path)")
                end
            end
        end
    end
    return nothing
end

"""
    indexops_apply!(plan)

Rebuild and compare the reviewed pin while holding the ordinary Ramure repository
lock, then apply only the reviewed path-limited index operation. `add` never
uses force and `unstage` is a path-limited mixed reset, never a worktree reset.
The worktree, HEAD, unrelated index entries and selected file digests are checked
afterward. Returns the freshly validated plan; a stale or tampered plan throws
`ArgumentError` before the mutating command.
"""
function indexops_apply!(plan)
    indexops_validate_plan(plan)
    root = plan.root
    return with_locks([root => ""]) do
        current = indexops_plan(root, plan.args)
        current.pin == plan.pin || invalid("Index operation plan changed. Review again.")
        indexops_execute(current)
        indexops_verify(current)
        return merge(current, (; state=:complete))
    end
end

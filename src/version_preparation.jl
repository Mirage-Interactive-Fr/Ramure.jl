"""
Review and apply explicit version and compatibility edits on the checked-out
worktrees of a declared feature group. Planning and application are offline:
only local Git object/ref inspection and Project.toml writes are used.
"""

# This is deliberately separate from release_matrix: preparation happens on a
# feature worktree, before the integration and publication refs describe a
# release. The exact input and output bytes are retained in the plan so applying
# a review never requires reformatting a TOML document.
mutable struct _VersionProject
    root::String
    member::String
    relative::String
    file::String
    original::String
    data::Dict{String,Any}
    name::String
    uuid::String
    kind::Symbol
    current::Union{Nothing,VersionNumber}
    prepared::Union{Nothing,VersionNumber}
    proposed::Union{Nothing,VersionNumber}
    choice::String
    head::String
    branch::String
    dev::String
    dev_head::Union{Nothing,String}
end

_vp_newline(c::UInt8) = c == 0x0a || c == 0x0d
_vp_space(c::UInt8) = c == 0x20 || c == 0x09

_vp_slice(bytes, first::Int, last::Int) = first > last ? "" : String(bytes[first:last])

function _vp_line_start(bytes, i::Int)
    while i > 1 && !_vp_newline(bytes[i - 1])
        i -= 1
    end
    return i
end

function _vp_skip_newline(bytes, i::Int)
    if i < length(bytes) && bytes[i] == 0x0d && bytes[i + 1] == 0x0a
        return i + 2
    end
    return i + 1
end

function _vp_skip_comment(bytes, i::Int)
    while i <= length(bytes) && !_vp_newline(bytes[i])
        i += 1
    end
    return i
end

function _vp_skip_line(bytes, i::Int)
    return _vp_skip_comment(bytes, i)
end

# Parse a single TOML key, rejecting dotted keys. Using the parser here keeps
# quoted keys and escapes consistent with the document parser.
function _vp_key(raw::AbstractString)
    text = strip(raw)
    isempty(text) && return nothing
    parsed = try
        TOML.parse(string(text, " = 0\n"))
    catch err
        (err isa TOML.ParserError || err isa ArgumentError) || rethrow()
        return nothing
    end
    length(parsed) == 1 || return nothing
    key = first(keys(parsed))
    value = parsed[key]
    value isa Integer && value == 0 || return nothing
    return String(key)
end

function _vp_header_close(bytes, i::Int)
    quote_byte = 0x00
    while i <= length(bytes)
        c = bytes[i]
        if quote_byte != 0x00
            if quote_byte == 0x22 && c == 0x5c
                i += 2
                continue
            elseif c == quote_byte
                quote_byte = 0x00
            end
        elseif c == 0x22 || c == 0x27
            quote_byte = c
        elseif c == 0x5d
            return i
        elseif _vp_newline(c)
            return 0
        end
        i += 1
    end
    return 0
end

function _vp_find_equal(bytes, i::Int)
    quote_byte = 0x00
    while i <= length(bytes)
        c = bytes[i]
        if quote_byte != 0x00
            if quote_byte == 0x22 && c == 0x5c
                i += 2
                continue
            elseif c == quote_byte
                quote_byte = 0x00
            end
        elseif c == 0x22 || c == 0x27
            quote_byte = c
        elseif c == 0x3d
            return i
        elseif c == 0x23 || _vp_newline(c)
            return 0
        end
        i += 1
    end
    return 0
end

# Return the exclusive end of a TOML value. Strings, multiline strings,
# arrays, inline tables, comments and embedded newlines are skipped rather than
# mistaken for subsequent Project.toml entries.
function _vp_value_end(bytes, start::Int)
    n = length(bytes)
    i = start
    depth = 0
    quote_byte = 0x00
    triple = false
    last_nonspace = start - 1
    while i <= n
        c = bytes[i]
        if quote_byte != 0x00
            if triple
                if c == quote_byte && i + 2 <= n && bytes[i + 1] == quote_byte && bytes[i + 2] == quote_byte
                    i += 3
                    quote_byte = 0x00
                    triple = false
                    last_nonspace = i - 1
                    depth == 0 && return i
                    continue
                elseif quote_byte == 0x22 && c == 0x5c
                    i += 2
                    continue
                end
                i += 1
                continue
            else
                if c == quote_byte
                    i += 1
                    quote_byte = 0x00
                    last_nonspace = i - 1
                    depth == 0 && return i
                    continue
                elseif quote_byte == 0x22 && c == 0x5c
                    i += 2
                    continue
                end
                i += 1
                continue
            end
        end
        if c == 0x22 || c == 0x27
            quote_byte = c
            triple = i + 2 <= n && bytes[i + 1] == c && bytes[i + 2] == c
            i += triple ? 3 : 1
            last_nonspace = i - 1
        elseif c == 0x5b || c == 0x7b
            depth += 1
            i += 1
            last_nonspace = i - 1
        elseif c == 0x5d || c == 0x7d
            depth -= 1
            depth < 0 && return i
            i += 1
            last_nonspace = i - 1
            depth == 0 && return i
        elseif c == 0x23
            depth == 0 && return last_nonspace + 1
            i = _vp_skip_comment(bytes, i)
        elseif _vp_newline(c)
            depth == 0 && return last_nonspace + 1
            i = _vp_skip_newline(bytes, i)
        else
            !_vp_space(c) && (last_nonspace = i)
            i += 1
        end
    end
    return last_nonspace + 1
end

# A small, lossless TOML locator. It does not serialize the document; it only
# locates values and table boundaries for targeted byte-splice edits.
function _vp_toml_document(text::AbstractString)
    bytes = collect(codeunits(text))
    n = length(bytes)
    assignments = NamedTuple[]
    headers = NamedTuple[]
    table = :root
    root_end = n + 1
    i = 1
    while i <= n
        while i <= n && _vp_space(bytes[i])
            i += 1
        end
        i <= n || break
        if _vp_newline(bytes[i])
            i = _vp_skip_newline(bytes, i)
            continue
        elseif bytes[i] == 0x23
            i = _vp_skip_comment(bytes, i)
            continue
        end
        line_start = _vp_line_start(bytes, i)
        if bytes[i] == 0x5b
            if root_end == n + 1
                root_end = line_start
            end
            double = i + 1 <= n && bytes[i + 1] == 0x5d
            content_start = i + (double ? 2 : 1)
            close = _vp_header_close(bytes, content_start)
            close == 0 && invalid("Invalid TOML table header")
            if double
                close + 1 <= n && bytes[close + 1] == 0x5d || invalid("Invalid TOML array table")
            end
            raw = _vp_slice(bytes, content_start, close - 1)
            key = _vp_key(raw)
            table = (double || isnothing(key)) ? :other : key
            last = close + (double ? 2 : 1)
            push!(headers, (; table, key, first=i, last, line_start))
            i = last
            continue
        end
        equal = _vp_find_equal(bytes, i)
        if equal == 0
            i = _vp_skip_line(bytes, i)
            continue
        end
        key = _vp_key(_vp_slice(bytes, i, equal - 1))
        value_start = equal + 1
        while value_start <= n && _vp_space(bytes[value_start])
            value_start += 1
        end
        value_stop = _vp_value_end(bytes, value_start)
        if !isnothing(key)
            push!(assignments, (; table, key, first=value_start, last=value_stop, line_start))
        end
        i = max(value_stop, value_start, equal + 1)
    end
    newline = occursin("\r\n", text) ? "\r\n" : "\n"
    return (; bytes, assignments, headers, root_end, newline)
end

function _vp_quote(value::AbstractString)
    io = IOBuffer()
    print(io, '"')
    for c in value
        code = UInt32(c)
        if c == '\\'
            print(io, "\\\\")
        elseif c == '"'
            print(io, "\\\"")
        elseif c == '\n'
            print(io, "\\n")
        elseif c == '\r'
            print(io, "\\r")
        elseif c == '\t'
            print(io, "\\t")
        elseif code < 0x20 || code == 0x7f
            print(io, "\\u", lpad(string(code, base=16), 4, '0'))
        else
            print(io, c)
        end
    end
    print(io, '"')
    return String(take!(io))
end

function _vp_value_replacement(raw::AbstractString, value::AbstractString)
    text = strip(raw)
    if startswith(text, "'") && endswith(text, "'") && !occursin("'", value)
        return string("'", value, "'")
    end
    return _vp_quote(value)
end

_vp_key_text(name::AbstractString) = occursin(r"^[A-Za-z0-9_-]+$", name) ? String(name) : _vp_quote(name)

function _vp_apply_edits(text::AbstractString, edits)
    isempty(edits) && return String(text)
    bytes = collect(codeunits(text))
    n = length(bytes)
    ordered = sort(collect(edits), by=edit -> (edit.first, edit.order))
    io = IOBuffer()
    cursor = 1
    for edit in ordered
        edit.first >= 1 && edit.last >= edit.first && edit.last <= n + 1 ||
            invalid("Invalid TOML edit span")
        edit.first >= cursor || invalid("Overlapping TOML edits")
        if cursor <= edit.first - 1
            write(io, bytes[cursor:edit.first - 1])
        end
        write(io, collect(codeunits(edit.replacement)))
        cursor = edit.last
    end
    if cursor <= n
        write(io, bytes[cursor:n])
    end
    return String(take!(io))
end

function _vp_insertion(bytes, position::Int, block::AbstractString, newline::AbstractString)
    prefix = position > 1 && !_vp_newline(bytes[position - 1]) ? newline : ""
    return prefix * block
end

function _vp_optional_version(data, file)
    return haskey(data, "version") ? version_number(data["version"]) : nothing
end

function _vp_identity(data, file, default_name)
    name = get(data, "name", default_name)
    name isa String || invalid("Expected a project name at $file")
    id = get(data, "uuid", "")
    id isa String || invalid("Expected a project UUID at $file")
    if !isempty(id)
        parsed = tryparse(Base.UUID, id)
        isnothing(parsed) && invalid("Invalid project UUID at $file")
        id = string(parsed)
    end
    return name, id
end

function _vp_kind(data, file, default)
    cfg = get(data, "ramure", Dict{String,Any}())
    cfg isa AbstractDict || invalid("Invalid Ramure settings at $file")
    value = get(cfg, "kind", haskey(data, "etendu") ? "application" : string(default))
    value isa String && value in ("application", "package") || invalid("Unknown project kind at $file")
    return Symbol(value)
end

function _vp_git_raw(root, args...)
    cmd = git_command(vcat(String["--no-optional-locks", "--no-replace-objects", "-c", "core.fsmonitor=false", "-C", root], String[args...]))
    return read(cmd, String)
end

function _vp_optional_ref(root, ref)
    try
        return git(root, "rev-parse", "--verify", "--quiet", ref)
    catch err
        err isa ProcessFailedException || rethrow()
        return nothing
    end
end

function _vp_git_project(root, oid, relative; required=false)
    item = git(root, "ls-tree", oid, "--", ":(literal)" * relative)
    if isempty(item)
        required && invalid("Missing committed Project.toml at $relative")
        return nothing
    end
    occursin(r"^100(644|755) blob ", item) || invalid("Linked or invalid committed Project.toml at $relative")
    return TOML.parse(_vp_git_raw(root, "show", oid * ":" * relative))
end

function _vp_check_regular(root, file)
    isabspath(file) || invalid("Expected an absolute project path")
    relative = relpath(file, root)
    (isabspath(relative) || first(splitpath(relative)) == "..") &&
        invalid("Project outside repository: $file")
    islink(root) && invalid("Linked repository root: $root")
    current = root
    for part in splitpath(relative)
        current = joinpath(current, part)
        islink(current) && invalid("Linked project path: $current")
    end
    isfile(file) && !islink(file) || invalid("Expected a regular Project.toml at $file")
    realpath(file) == file || invalid("Linked project path: $file")
    return relative
end

function _vp_status(root)
    output = git(root, "status", "--porcelain=v1", "-z", "--untracked-files=all")
    rows = NamedTuple[]
    for record in split(output, '\0'; keepempty=false)
        length(record) >= 4 || invalid("Unexpected Git status at $root")
        push!(rows, (; xy=record[1:2], path=record[4:end]))
    end
    return rows
end

function _vp_relative_path(path)
    return replace(path, "\\" => "/")
end

function _vp_project(root, member, relative, original, data, repo, dev, dev_head; default_name="", default_kind=:package)
    file = member == "." ? joinpath(root, "Project.toml") : joinpath(root, member, "Project.toml")
    _vp_check_regular(root, file)
    name, id = _vp_identity(data, file, default_name)
    kind = _vp_kind(data, file, default_kind)
    current = _vp_optional_version(data, file)
    head_data = _vp_git_project(root, repo.head, relative; required=true)
    head_data == data || invalid("Working project differs from HEAD at $file")
    dev_data = isnothing(dev_head) ? nothing : _vp_git_project(root, dev_head, relative)
    prepared = isnothing(dev_data) ? nothing : _vp_optional_version(dev_data, file)
    if dev_data !== nothing
        dev_name, dev_id = _vp_identity(dev_data, file, default_name)
        dev_name == name && dev_id == id || invalid("Project identity changed at $file")
    end
    return _VersionProject(root, member, relative, file, original, data, name, id, kind,
                           current, prepared, nothing, "prepared", repo.head, repo.branch, dev, dev_head)
end

function _vp_collect_project(root, member, relative, original, data, repo, dev, dev_head,
                             projects, seen; default_name="", default_kind=:package)
    haskey(seen, relative) && invalid("Duplicate workspace project: $relative")
    project = _vp_project(root, member, relative, original, data, repo, dev, dev_head;
                          default_name, default_kind)
    seen[relative] = true
    push!(projects, project)
    paths = get(table(data, "workspace"), "projects", String[])
    paths isa AbstractVector || invalid("Expected workspace projects at $(project.file)")
    for path in paths
        path isa String && !isempty(path) && !isabspath(path) && !occursin(r"[:\\]", path) &&
            !occursin(r"[\x00-\x1f]", path) || invalid("Invalid workspace member at $(project.file)")
        child_member = normpath(joinpath(member, path))
        child_member = _vp_relative_path(child_member)
        (child_member == "." || isabspath(child_member) || first(splitpath(child_member)) == "..") &&
            invalid("External or duplicate workspace member: $path")
        child_relative = child_member == "." ? "Project.toml" : child_member * "/Project.toml"
        child_file = joinpath(root, child_member, "Project.toml")
        _vp_check_regular(root, child_file)
        isdir(dirname(child_file)) && !islink(dirname(child_file)) || invalid("Linked workspace member: $path")
        child_original = read(child_file, String)
        child_data = TOML.parse(child_original)
        _vp_collect_project(root, child_member, child_relative, child_original, child_data,
                            repo, dev, dev_head, projects, seen)
    end
    return projects
end

function _vp_choice(value)
    text = if value isa Symbol
        String(value)
    elseif value isa VersionNumber
        string(value)
    elseif value isa AbstractString
        String(value)
    else
        invalid("Expected a version choice")
    end
    text in ("prepared", "none", "major", "minor", "patch", "feature", "fix", "breaking") ||
        version_number(text)
    return text
end

_vp_max_version(a, b) = isnothing(a) ? b : isnothing(b) ? a : max(a, b)

function _vp_assign_choices(projects, choices)
    choices isa AbstractDict || invalid("Version choices must be a dictionary")
    aliases = Dict{String,Any}()
    for project in projects
        for alias in (project.name, project.member, project.relative, project.file)
            isempty(alias) && continue
            if haskey(aliases, alias) && aliases[alias] !== project
                aliases[alias] = nothing
            else
                aliases[alias] = project
            end
        end
    end
    selected = Dict{String,String}()
    for (key, value) in choices
        key isa Union{AbstractString,Symbol} || invalid("Version choices are keyed by project name")
        alias = String(key)
        haskey(aliases, alias) && aliases[alias] !== nothing ||
            invalid("Unknown or ambiguous version choice: $alias")
        project = aliases[alias]
        haskey(selected, project.file) && invalid("Repeated version choice: $alias")
        selected[project.file] = _vp_choice(value)
    end
    for project in projects
        action = get(selected, project.file, "prepared")
        project.choice = action
        base = _vp_max_version(project.current, project.prepared)
        if action == "none"
            if !isnothing(base) && (isnothing(project.current) || project.current < base)
                invalid("Version would regress from prepared dev at $(project.file)")
            end
            project.proposed = project.current
        elseif action == "prepared"
            project.proposed = base
        elseif action in ("major", "minor", "patch", "feature", "fix", "breaking")
            isnothing(base) && invalid("Missing version for $(project.name); choose an explicit version")
            project.proposed = next_version(base, Symbol(action); kind=project.kind)
        else
            proposed = version_number(action)
            !isnothing(base) && proposed < base &&
                invalid("Version must not regress from current HEAD or prepared dev at $(project.file)")
            project.proposed = proposed
        end
    end
    return projects
end

function _vp_compat_spec(version::VersionNumber)
    # A full three-part caret bound is the smallest standard bound which does
    # not silently admit earlier patch releases. Pkg also validates 0.0.x.
    spec = string(version)
    try
        version in Pkg.Types.semver_spec(spec) || invalid("Invalid compatibility bound: $spec")
    catch err
        err isa ArgumentError && rethrow()
        invalid("Invalid compatibility bound: $spec")
    end
    return spec
end

function _vp_compat_contains(spec, version::VersionNumber, file, dependency)
    spec isa String || invalid("Expected a compat string for $dependency at $file")
    try
        return version in Pkg.Types.semver_spec(spec)
    catch err
        invalid("Invalid compat for $dependency at $file")
    end
end

function _vp_internal_target(project, dependency, id, by_name, by_uuid)
    parsed = tryparse(Base.UUID, id)
    isnothing(parsed) && invalid("Invalid dependency UUID for $dependency at $(project.file)")
    uuid = string(parsed)
    named = get(by_name, dependency, nothing)
    identified = get(by_uuid, uuid, nothing)
    if named !== nothing
        (isempty(named.uuid) || named.uuid != uuid) &&
            invalid("UUID mismatch for internal dependency $dependency at $(project.file)")
        identified !== nothing && identified !== named &&
            invalid("Ambiguous internal dependency $dependency at $(project.file)")
        return named
    elseif identified !== nothing
        invalid("Dependency name/UUID mismatch for $dependency at $(project.file)")
    end
    return nothing
end

function _vp_compat_changes(projects)
    by_name = Dict{String,_VersionProject}()
    by_uuid = Dict{String,_VersionProject}()
    for project in projects
        if !isempty(project.name)
            haskey(by_name, project.name) && invalid("Duplicate deliverable $(project.name)")
            by_name[project.name] = project
        end
        if !isempty(project.uuid)
            haskey(by_uuid, project.uuid) && invalid("Duplicate project UUID $(project.uuid)")
            by_uuid[project.uuid] = project
        end
    end
    result = Dict{String,Vector{NamedTuple}}()
    for project in projects
        changes = Dict{String,NamedTuple}()
        compat = table(project.data, "compat")
        for section in ("deps", "weakdeps")
            dependencies = table(project.data, section)
            for dependency in sort!(collect(keys(dependencies)))
                id = dependencies[dependency]
                id isa String || invalid("Expected a dependency UUID at $(project.file)")
                target = _vp_internal_target(project, dependency, id, by_name, by_uuid)
                isnothing(target) && continue
                isnothing(target.proposed) &&
                    invalid("Missing proposed version for internal dependency $dependency")
                previous = get(compat, dependency, nothing)
                if isnothing(previous)
                    proposed = _vp_compat_spec(target.proposed)
                    action = :add
                elseif !_vp_compat_contains(previous, target.proposed, project.file, dependency)
                    # Pkg compat commas are unions. Retain the reviewed old
                    # range and add only the new full-version lower bound.
                    proposed = string(previous, ", ", _vp_compat_spec(target.proposed))
                    _vp_compat_contains(proposed, target.proposed, project.file, dependency) ||
                        invalid("Cannot widen compat for $dependency at $(project.file)")
                    action = :widen
                else
                    continue
                end
                if haskey(changes, dependency)
                    old = changes[dependency]
                    old.previous == previous && old.proposed == proposed && old.action == action ||
                        invalid("Conflicting compat changes for $dependency at $(project.file)")
                    sections = unique(vcat(old.sections, [section]))
                    changes[dependency] = (; name=dependency, previous, proposed, action, sections)
                else
                    changes[dependency] = (; name=dependency, previous, proposed, action, sections=[section])
                end
            end
        end
        ordered = NamedTuple[]
        for name in sort!(collect(keys(changes)))
            push!(ordered, changes[name])
        end
        result[project.file] = ordered
    end
    return result
end

function _vp_render_project(project, changes)
    document = _vp_toml_document(project.original)
    expected = deepcopy(project.data)
    edits = NamedTuple[]
    order = 0
    if !isnothing(project.proposed) && project.proposed != project.current
        value = string(project.proposed)
        matches = filter(row -> row.table === :root && row.key == "version", document.assignments)
        if !isempty(matches)
            length(matches) == 1 || invalid("Duplicate version at $(project.file)")
            row = only(matches)
            order += 1
            raw = _vp_slice(document.bytes, row.first, row.last - 1)
            push!(edits, (; first=row.first, last=row.last,
                          replacement=_vp_value_replacement(raw, value), order))
        elseif haskey(project.data, "version")
            invalid("Unsupported version layout at $(project.file)")
        else
            order += 1
            block = "version = " * _vp_quote(value) * document.newline
            replacement = _vp_insertion(document.bytes, document.root_end, block, document.newline)
            push!(edits, (; first=document.root_end, last=document.root_end, replacement, order))
        end
        expected["version"] = value
    end
    additions = NamedTuple[]
    compat_headers = filter(row -> row.table == "compat", document.headers)
    length(compat_headers) <= 1 || invalid("Duplicate compat table at $(project.file)")
    for change in changes
        matches = filter(row -> row.table == "compat" && row.key == change.name, document.assignments)
        if isnothing(change.previous)
            isempty(matches) || invalid("Conflicting compat layout at $(project.file)")
            push!(additions, change)
        else
            length(matches) == 1 || invalid("Cannot locate compat for $(change.name) at $(project.file)")
            row = only(matches)
            order += 1
            raw = _vp_slice(document.bytes, row.first, row.last - 1)
            push!(edits, (; first=row.first, last=row.last,
                          replacement=_vp_value_replacement(raw, change.proposed), order))
        end
        compat_expected = get!(expected, "compat", Dict{String,Any}())
        compat_expected isa Dict{String,Any} || invalid("Invalid compat table at $(project.file)")
        compat_expected[change.name] = change.proposed
    end
    if !isempty(additions)
        lines = [_vp_key_text(change.name) * " = " * _vp_quote(change.proposed) for change in additions]
        if !isempty(compat_headers)
            header = only(compat_headers)
            following = filter(row -> row.line_start > header.line_start, document.headers)
            position = isempty(following) ? length(document.bytes) + 1 :
                       minimum(row.line_start for row in following)
            block = join(lines, document.newline) * document.newline
            replacement = _vp_insertion(document.bytes, position, block, document.newline)
            order += 1
            push!(edits, (; first=position, last=position, replacement, order))
        else
            haskey(project.data, "compat") &&
                invalid("Inline or dotted compat tables are not supported at $(project.file)")
            separator = isempty(project.original) ? "" :
                        endswith(project.original, "\n") || endswith(project.original, "\r") ?
                        document.newline : document.newline^2
            block = separator * "[compat]" * document.newline *
                    join(lines, document.newline) * document.newline
            order += 1
            position = length(document.bytes) + 1
            push!(edits, (; first=position, last=position, replacement=block, order))
        end
    end
    updated = _vp_apply_edits(project.original, edits)
    TOML.parse(updated) == expected || invalid("Cannot safely edit Project.toml at $(project.file)")
    return updated
end

function _vp_hash(text)
    return bytes2hex(sha256(text))
end

function _vp_put(io, value)
    text = string(value)
    print(io, ncodeunits(text), ':', text)
end

function _vp_plan_pin(plan)
    io = IOBuffer()
    _vp_put(io, "ramure-version-preparation-v1")
    _vp_put(io, plan.name)
    _vp_put(io, plan.root)
    for member in plan.members
        _vp_put(io, first(member))
        _vp_put(io, last(member))
    end
    for row in plan.rows
        for key in (:root, :path, :member, :name, :uuid, :kind, :branch, :head, :dev, :dev_head,
                    :previous, :current, :prepared, :proposed, :choice, :changed,
                    :before_sha256, :after_sha256)
            _vp_put(io, getproperty(row, key))
        end
        _vp_put(io, length(row.compat))
        for change in row.compat
            for key in (:name, :previous, :proposed, :action)
                _vp_put(io, getproperty(change, key))
            end
            _vp_put(io, length(change.sections))
            foreach(section -> _vp_put(io, section), change.sections)
        end
    end
    for file in plan.files
        for key in (:root, :path, :member, :relative, :head, :branch, :dev, :dev_head,
                    :before_sha256, :after_sha256, :mode)
            _vp_put(io, getproperty(file, key))
        end
        _vp_put(io, file.before)
        _vp_put(io, file.after)
    end
    return bytes2hex(sha256(take!(io)))
end

function _vp_members(name, root)
    file = joinpath(root, "Project.toml")
    if isfile(file)
        cfg = definitions(root)
        if isempty(table(cfg, "features")) && isempty(table(cfg, "repositories"))
            dir = realpath(root)
            origin = "origin" in split(git(dir, "remote"), '\n'; keepempty=false) ?
                     git(dir, "remote", "get-url", "origin") : ""
            return Pair{String,String}[dir => origin]
        end
    end
    return collect(feature_members(name, root))
end

"""
    prepare_versions(name; root=pwd(), choices=Dict())

Return `(; rows, pin, ...)` for explicit edits on the current worktrees of the
 declared group `name`. Choices are keyed by project name (workspace member
names and relative project paths are also accepted) and accept `prepared`,
`none`, `major`, `minor`, `patch`, `feature`, `fix`, `breaking`, or a stable
three-part version. The default `prepared` preserves the newer of the current
HEAD and integration-branch versions; explicit increments start from that same
lower bound. No files or Git refs are changed by this function.

Each row exposes `root`, `path`, `member`, `name`, `uuid`, `kind`, `branch`,
`head`, `dev`, `dev_head`, `previous`/`current`, `prepared`, `proposed`,
`choice`, `compat`, `changed`, `before_sha256`, and `after_sha256`. Compat
changes contain `name`, `previous`, `proposed`, `action` (`:add` or `:widen`),
and `sections`. The returned plan also contains the exact file records needed
by `apply_versions!`.
"""
function prepare_versions(name; root=pwd(), choices=Dict())
    name isa AbstractString && !isempty(strip(name)) || invalid("Missing feature name")
    root = realpath(root)
    members = _vp_members(String(name), root)
    isempty(members) && invalid("No repositories requested")
    projects = _VersionProject[]
    seen_repositories = Set{String}()
    for (dir, origin) in members
        directory = realpath(dir)
        repo = inspect_repo(directory)
        repo.root == directory || invalid("Version preparation requires repository roots: $directory")
        common = common_dir(directory)
        common in seen_repositories && invalid("Duplicate repository: $directory")
        push!(seen_repositories, common)
        check_idle(directory)
        isempty(_vp_status(directory)) || invalid("Dirty checkout at $directory")
        project_info = read_project(directory)
        dev = project_info.integration
        check_branch(directory, dev)
        dev_head = _vp_optional_ref(directory, "refs/heads/" * dev)
        root_file = joinpath(directory, "Project.toml")
        _vp_check_regular(directory, root_file)
        original = read(root_file, String)
        data = TOML.parse(original)
        repo_projects = _VersionProject[]
        seen = Dict{String,Bool}()
        _vp_collect_project(directory, ".", "Project.toml", original, data, repo, dev, dev_head,
                            repo_projects, seen; default_name=project_info.name,
                            default_kind=project_info.kind)
        append!(projects, repo_projects)
    end
    _vp_assign_choices(projects, choices)
    changes = _vp_compat_changes(projects)
    rows = NamedTuple[]
    files = NamedTuple[]
    for project in projects
        updated = _vp_render_project(project, changes[project.file])
        before_hash = _vp_hash(project.original)
        after_hash = _vp_hash(updated)
        compat = changes[project.file]
        uuid = isempty(project.uuid) ? nothing : project.uuid
        push!(rows, (; root=project.root, path=project.file, member=project.member,
                      name=project.name, uuid, kind=project.kind, branch=project.branch,
                      head=project.head, dev=project.dev, dev_head=project.dev_head,
                      previous=project.current, current=project.current, prepared=project.prepared,
                      proposed=project.proposed, choice=project.choice, compat,
                      compat_changes=compat, changed=updated != project.original,
                      before_sha256=before_hash, after_sha256=after_hash))
        push!(files, (; root=project.root, path=project.file, member=project.member,
                       relative=project.relative, head=project.head, branch=project.branch,
                       dev=project.dev, dev_head=project.dev_head, before=project.original,
                       after=updated, before_sha256=before_hash, after_sha256=after_hash,
                       mode=filemode(project.file)))
    end
    plan = (; name=String(name), root, members, rows, files, pin="")
    pin = _vp_plan_pin(plan)
    return merge(plan, (; pin))
end

function _vp_validate_plan(plan)
    plan isa NamedTuple || invalid("Expected a version preparation plan")
    for key in (:name, :root, :members, :rows, :files, :pin)
        hasproperty(plan, key) || invalid("Invalid version preparation plan")
    end
    plan.name isa AbstractString && plan.root isa AbstractString && plan.pin isa String ||
        invalid("Invalid version preparation plan")
    plan.members isa AbstractVector && plan.rows isa AbstractVector && plan.files isa AbstractVector ||
        invalid("Invalid version preparation plan")
    _vp_plan_pin(plan) == plan.pin || invalid("Version preparation review changed")
    return plan
end

function _vp_file_state(file)
    _vp_check_regular(file.root, file.path)
    filemode(file.path) == file.mode || invalid("Project file mode changed at $(file.path)")
    current = read(file.path, String)
    if file.before == file.after
        current == file.before || invalid("Project changed at $(file.path)")
        return :unchanged
    elseif current == file.before
        return :before
    elseif current == file.after
        return :after
    end
    invalid("Project changed after review at $(file.path)")
end

function _vp_check_repository(root, files; initial=false, allow_untracked=())
    repo = inspect_repo(root)
    repo.root == root || invalid("Repository root changed at $root")
    check_idle(root)
    states = Dict{String,Symbol}()
    for file in files
        file.root == root || invalid("Version group membership changed")
        repo.head == file.head || invalid("HEAD changed after review at $root")
        repo.branch == file.branch || invalid("Checked-out branch changed after review at $root")
        current_dev = _vp_optional_ref(root, "refs/heads/" * file.dev)
        current_dev == file.dev_head || invalid("Integration ref changed after review at $root")
        states[file.relative] = _vp_file_state(file)
    end
    status = _vp_status(root)
    initial && !isempty(status) && invalid("Dirty checkout at $root")
    allowed = Dict{String,Bool}()
    for file in files
        allowed[file.relative] = file.before != file.after && states[file.relative] == :after
    end
    ignored = Set{String}()
    for path in allow_untracked
        push!(ignored, _vp_relative_path(path))
    end
    for item in status
        path = _vp_relative_path(item.path)
        item.xy == "??" && path in ignored && continue
        item.xy == " M" && get(allowed, path, false) ||
            invalid("Dirty or staged checkout at $root: $path")
    end
    return states
end

function _vp_write_file(file, expected, root_files)
    _vp_check_regular(file.root, file.path)
    read(file.path, String) == expected || invalid("Project changed during application at $(file.path)")
    mktemp(dirname(file.path)) do staged, io
        write(io, file.after)
        close(io)
        chmod(staged, file.mode & 0o777)
        # The staged copy is the single expected untracked path while it exists.
        staged_relative = _vp_relative_path(relpath(staged, file.root))
        states = _vp_check_repository(file.root, root_files; allow_untracked=(staged_relative,))
        states[file.relative] == :before || invalid("Project changed during application at $(file.path)")
        _vp_check_regular(file.root, file.path)
        read(file.path, String) == expected || invalid("Project changed during application at $(file.path)")
        Base.Filesystem.rename(staged, file.path)
    end
    _vp_check_regular(file.root, file.path)
    read(file.path, String) == file.after || invalid("Could not verify Project.toml at $(file.path)")
    return nothing
end

"""
    apply_versions!(plan)

Apply exactly the reviewed Project.toml byte changes. Every repository HEAD,
integration ref, branch, file mode and input hash is checked again under the
local group locks. No index, ref, remote, or other working file is written.

A retry of the same plan is safe after an interruption: files already equal to
their reviewed output are recognized and skipped, but only when Git reports no
other dirty, staged, or untracked paths. Any other change makes the plan stale.
The reviewed plan is returned after final verification.
"""
function apply_versions!(plan)
    _vp_validate_plan(plan)
    members = _vp_members(plan.name, plan.root)
    members == plan.members || invalid("Version group membership changed")
    return with_locks(plan.members) do
        members == _vp_members(plan.name, plan.root) ||
            invalid("Version group membership changed")
        by_root = Dict{String,Vector{NamedTuple}}()
        for file in plan.files
            push!(get!(by_root, file.root, NamedTuple[]), file)
        end
        length(by_root) == length(plan.members) || invalid("Version group membership changed")
        for (root, _) in plan.members
            haskey(by_root, root) || invalid("Version group membership changed")
            _vp_check_repository(root, by_root[root])
        end
        for file in plan.files
            file.before == file.after && continue
            root_files = by_root[file.root]
            states = _vp_check_repository(file.root, root_files)
            states[file.relative] == :before || continue
            _vp_write_file(file, file.before, root_files)
        end
        for (root, _) in plan.members
            states = _vp_check_repository(root, by_root[root])
            for file in by_root[root]
                file.before == file.after && continue
                states[file.relative] == :after || invalid("Incomplete version application at $(file.path)")
            end
        end
        return plan
    end
end

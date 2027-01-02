# Propagate the tree delta of an explicitly integrated hotfix without making
# the hotfix part of the target's ancestry. All patch construction uses a
# disposable index; only the final compare-and-swap ref transaction writes refs.

function _propagation_command(root, args...; index=nothing)
    cmd = git_command(vcat(String["--no-pager", "--no-optional-locks", "--no-replace-objects",
                         "-c", "core.fsmonitor=false", "-c", "commit.gpgsign=false",
                         "-C", String(root)], String[args...]))
    return isnothing(index) ? cmd : addenv(cmd, "GIT_INDEX_FILE"=>String(index))
end

function _propagation_read(root, args...; index=nothing, input=nothing)
    cmd = _propagation_command(root, args...; index=index)
    return isnothing(input) ? read(cmd, String) :
           read(pipeline(cmd; stdin=IOBuffer(input)), String)
end

function _propagation_run(root, args...; index=nothing, input=nothing)
    cmd = _propagation_command(root, args...; index=index)
    if isnothing(input)
        run(pipeline(cmd; stdout=devnull, stderr=devnull))
    else
        run(pipeline(cmd; stdin=IOBuffer(input), stdout=devnull, stderr=devnull))
    end
    return nothing
end

function _propagation_success(root, args...; index=nothing, input=nothing)
    cmd = _propagation_command(root, args...; index=index)
    if isnothing(input)
        return success(pipeline(cmd; stdout=devnull, stderr=devnull))
    end
    return success(pipeline(cmd; stdin=IOBuffer(input), stdout=devnull, stderr=devnull))
end

function _propagation_oid(root, rev, kind)
    local oid
    try
        oid = chomp(_propagation_read(root, "rev-parse", "--verify", rev * "^{$kind}"))
    catch e
        e isa ProcessFailedException && invalid("Unknown Git $kind: $rev")
        rethrow()
    end
    occursin(r"^(?:[0-9a-f]{40}|[0-9a-f]{64})\z", oid) || invalid("Invalid Git object ID")
    return oid
end

_propagation_commit(root, rev) = _propagation_oid(root, rev, "commit")
_propagation_tree(root, rev) = _propagation_oid(root, rev, "tree")

function _propagation_ref(root, branch)
    check_branch(root, branch)
    return _propagation_commit(root, "refs/heads/" * branch)
end

function _propagation_root(root)
    root isa AbstractString || invalid("Repository root must be a path")
    try
        return realpath(chomp(_propagation_read(root, "rev-parse", "--show-toplevel")))
    catch e
        e isa ProcessFailedException && invalid("Not a Git checkout: $root")
        rethrow()
    end
end

function _propagation_parents(root, commit)
    output = chomp(_propagation_read(root, "show", "-s", "--format=%P", commit))
    return String[String(parent) for parent in split(output, ' '; keepempty=false)]
end

function _propagation_paths(root, base, commit)
    output = _propagation_read(root, "diff", "--name-only", "-z", "--no-renames",
                               "--no-ext-diff", "--no-textconv", "--no-color",
                               base, commit, "--")
    return String[String(path) for path in split(output, '\0'; keepempty=false)]
end

function _propagation_fix(root, fix)
    fix isa AbstractString || invalid("Fix name must be a string")
    name = String(fix)
    isempty(name) && invalid("Missing fix name")
    startswith(name, "hotfix/") && invalid("Pass the fix name without hotfix/")
    startswith(name, "-") && invalid("Fix names cannot start with a dash")
    branch = "hotfix/" * name
    check_branch(root, branch)
    return name, branch
end

function _propagation_target(root, target)
    target isa AbstractString || invalid("Propagation targets must be strings")
    label = String(target)
    if label == "dev"
        branch = "dev"
    elseif occursin(r"^[0-9]+\.[0-9]+$", label)
        branch = "v" * label * "/dev"
    else
        invalid("Unknown propagation target: $label")
    end
    check_branch(root, branch)
    return (; label=label, branch=branch)
end

function _propagation_targets(root, targets)
    targets === nothing && invalid("No propagation targets")
    items = targets isa AbstractString ? (targets,) : collect(targets)
    isempty(items) && invalid("No propagation targets")
    result = NamedTuple[]
    seen = Set{String}()
    for item in items
        target = _propagation_target(root, item)
        target.branch in seen && invalid("Duplicate propagation target: $(target.branch)")
        push!(seen, target.branch)
        push!(result, target)
    end
    return result
end

# Read only Ramure's own trailer namespace. Duplicate trailers are rejected
# rather than allowing the last value to silently select a different source.
function _propagation_trailers(message)
    result = Dict{String,String}()
    for line in split(message, '\n')
        matched = match(r"^Ramure-([A-Za-z0-9-]+):[ \t]*(.*)$", line)
        matched === nothing && continue
        key = String(matched.captures[1])
        value = strip(String(matched.captures[2]))
        haskey(result, key) && invalid("Duplicate Ramure-$key trailer")
        result[key] = value
    end
    return result
end

function _propagation_message(fix, branch, target, source, source_base, source_tip, patch)
    return join(["Propagate " * fix * " to " * target,
                 "",
                 "Ramure-Propagation: " * fix,
                 "Ramure-Work: " * branch,
                 "Ramure-Target: " * target,
                 "Ramure-Source: " * source,
                 "Ramure-Source-Base: " * source_base,
                 "Ramure-Source-Tip: " * source_tip,
                 "Ramure-Patch: " * patch], "\n")
end

function _propagation_expected_trailers(row)
    return Dict{String,String}(
        "Propagation"=>row["fix"],
        "Work"=>row["branch"],
        "Target"=>row["target"],
        "Source"=>row["source"],
        "Source-Base"=>row["source_base"],
        "Source-Tip"=>row["source_tip"],
        "Patch"=>row["patch"])
end

function _propagation_check_provenance(root, commit, row)
    message = _propagation_read(root, "show", "-s", "--format=%B", commit)
    trailers = _propagation_trailers(message)
    expected = _propagation_expected_trailers(row)
    for (key, value) in expected
        get(trailers, key, "") == value || invalid("Unexpected propagation provenance")
    end
    lines = split(message, '\n'; keepempty=false)
    !isempty(lines) && first(lines) == "Propagate " * row["fix"] * " to " * row["target"] ||
        invalid("Unexpected propagation subject")
    return nothing
end

function _propagation_branch_hint(root, commit, recorded, trailers)
    hint = recorded
    hint isa AbstractString || invalid("Invalid recorded source branch")
    from_record = !isempty(hint)
    isempty(hint) && (hint = get(trailers, "Target", ""))
    output = _propagation_read(root, "for-each-ref", "--contains", commit,
                               "--format=%(refname:short)", "refs/heads")
    containing = String[String(line) for line in split(output, '\n'; keepempty=false)]
    if isempty(hint)
        current = chomp(_propagation_read(root, "branch", "--show-current"))
        if current in containing
            hint = current
        elseif length(containing) == 1
            hint = first(containing)
        end
    elseif !from_record && !isempty(containing) && !(hint in containing)
        invalid("Hotfix integration trailer names an unrelated target branch")
    end
    isempty(hint) || check_branch(root, hint)
    return String(hint)
end

function _propagation_source(root, commit, base, tip, branch)
    commit, base, tip, branch = String(commit), String(base), String(tip), String(branch)
    head = ""
    if !isempty(branch) && _propagation_success(root, "show-ref", "--verify", "--hash",
                                                 "refs/heads/" * branch)
        head = _propagation_ref(root, branch)
    end
    return (; commit=commit, base=base, tip=tip, branch=branch, head=head)
end

# A second parent equal to the current hotfix tip is the required topological
# evidence. The same commit reachable from several refs is one source, not
# several; distinct merges are left for the ambiguity check below.
function _propagation_scanned_sources(root, fix, branch, tip)
    found = Dict{String,Any}()
    output = _propagation_read(root, "rev-list", "--all", "--parents", "HEAD", "--")
    for line in split(output, '\n'; keepempty=false)
        parts = split(line)
        length(parts) >= 3 || continue
        parts[3] == tip || continue
        length(parts) == 3 || invalid("Octopus hotfix integrations are ambiguous")
        commit, base, second = String(parts[1]), String(parts[2]), String(parts[3])
        commit == tip && continue
        base == second && invalid("Degenerate hotfix integration")
        message = _propagation_read(root, "show", "-s", "--format=%B", commit)
        trailers = _propagation_trailers(message)
        work = get(trailers, "Work", "")
        (!isempty(work) && work != branch && work != fix) && continue
        haskey(trailers, "Propagation") && continue
        hint = _propagation_branch_hint(root, commit, "", trailers)
        source = _propagation_source(root, commit, base, second, hint)
        if haskey(found, commit)
            previous = found[commit]
            previous.base == base && previous.tip == second ||
                invalid("Conflicting hotfix source records")
            if isempty(previous.branch) && !isempty(source.branch)
                found[commit] = source
            elseif previous.head != commit && source.head == commit
                found[commit] = source
            end
        else
            found[commit] = source
        end
    end
    return collect(values(found))
end

# A completed integration journal can preserve the source when its branch has
# since been removed. It never overrides a conflicting topological source.
function _propagation_recorded_sources(root, fix, branch, tip)
    file = joinpath(common_dir(root), "ramure-operation.toml")
    isfile(file) || return (sources=Any[], stale=false)
    islink(file) && invalid("Linked operation journal at $file")
    data = TOML.parsefile(file)
    get(data, "complete", false) === true || return (sources=Any[], stale=false)
    records = get(data, "rows", Any[])
    records isa AbstractVector || invalid("Invalid operation journal rows")
    sources = Any[]
    stale = false
    for row in records
        row isa AbstractDict || continue
        recorded_root = get(row, "root", "")
        recorded_root isa AbstractString || invalid("Invalid recorded root")
        if !isempty(recorded_root)
            (ispath(recorded_root) && realpath(recorded_root) == root) || continue
        end
        recorded_branch = get(row, "branch", get(row, "work", ""))
        recorded_fix = get(row, "fix", "")
        recorded_branch isa AbstractString && recorded_fix isa AbstractString ||
            invalid("Invalid recorded hotfix identity")
        matches = recorded_branch == branch ||
                  (isempty(recorded_branch) && recorded_fix == fix)
        matches || continue
        commit = get(row, "candidate", get(row, "merge", ""))
        commit isa AbstractString && occursin(r"^(?:[0-9a-f]{40}|[0-9a-f]{64})\z", commit) ||
            invalid("Invalid recorded hotfix source")
        parents = _propagation_parents(root, String(commit))
        # One-parent propagation records are not hotfix integration sources.
        length(parents) == 2 || continue
        recorded_tip = get(row, "tip", get(row, "source_tip", parents[2]))
        recorded_tip isa AbstractString || invalid("Invalid recorded hotfix tip")
        if recorded_tip != tip || parents[2] != tip
            stale = true
            continue
        end
        recorded_base = get(row, "base", get(row, "source_base", parents[1]))
        recorded_base isa AbstractString || invalid("Invalid recorded hotfix base")
        recorded_base == parents[1] || invalid("Recorded hotfix base does not match its parent")
        trailers = _propagation_trailers(_propagation_read(root, "show", "-s", "--format=%B", commit))
        work = get(trailers, "Work", "")
        (!isempty(work) && work != branch && work != fix) && continue
        hint = get(row, "dev", get(row, "source_branch", get(trailers, "Target", "")))
        hint = _propagation_branch_hint(root, String(commit), hint, trailers)
        push!(sources, _propagation_source(root, String(commit), parents[1], tip, hint))
    end
    return (sources=sources, stale=stale)
end

function _propagation_find_source(root, fix, branch, tip)
    scanned = _propagation_scanned_sources(root, fix, branch, tip)
    recorded = _propagation_recorded_sources(root, fix, branch, tip)
    found = Dict{String,Any}()
    for source in vcat(scanned, recorded.sources)
        if haskey(found, source.commit)
            previous = found[source.commit]
            previous.base == source.base && previous.tip == source.tip ||
                invalid("Conflicting hotfix source records")
            if isempty(previous.branch) && !isempty(source.branch)
                found[source.commit] = source
            elseif previous.head != source.commit && source.head == source.commit
                found[source.commit] = source
            end
        else
            found[source.commit] = source
        end
    end
    isempty(found) && recorded.stale && invalid("Hotfix advanced after its recorded integration")
    isempty(found) && invalid("No explicitly integrated hotfix source for $branch")
    length(found) == 1 || invalid("Ambiguous hotfix integrations for $branch")
    return first(values(found))
end

function _propagation_protected_path(path)
    name = last(split(path, '/'))
    return occursin(r"^(?:Julia)?Project\.toml$", name) ||
           occursin(r"^(?:Julia)?Manifest[^/]*\.toml$", name)
end

# The first parent is the base of the exact net tree delta. In particular, do
# not substitute a merge-base with the target or the hotfix tip's own parent:
# either can reintroduce release metadata or omit merge conflict resolutions.
function _propagation_patch(root, source)
    _propagation_parents(root, source.commit) == [source.base, source.tip] ||
        invalid("Hotfix source is not the recorded two-parent integration")
    paths = _propagation_paths(root, source.base, source.commit)
    for path in paths
        _propagation_protected_path(path) &&
            invalid("Project or manifest changes require a separate explicit operation: $path")
    end
    text = _propagation_read(root, "diff", "--binary", "--full-index", "--no-renames",
                             "--no-ext-diff", "--no-textconv", "--no-color",
                             source.base, source.commit, "--")
    isempty(text) && invalid("The integrated hotfix has an empty net patch")
    isempty(paths) && invalid("The integrated hotfix has no changed paths")
    return (; text=text, paths=paths, hash=bytes2hex(sha256(text)))
end

# Return the tree obtained by applying the patch to base. A reverse-check is
# used only for idempotence when matching provenance exists; an unrecorded
# already-applied or partially applied patch is refused as ambiguous.
function _propagation_assess(root, base, patch, prior)
    return mktempdir() do directory
        index = joinpath(directory, "index")
        _propagation_run(root, "read-tree", base; index=index)
        forward = _propagation_success(root, "apply", "--cached", "--check",
                                       "--whitespace=nowarn", "-"; index=index, input=patch.text)
        backward = false
        if forward
            backward = _propagation_success(root, "apply", "--cached", "--reverse", "--check",
                                            "--whitespace=nowarn", "-"; index=index, input=patch.text)
        else
            _propagation_run(root, "read-tree", base; index=index)
            backward = _propagation_success(root, "apply", "--cached", "--reverse", "--check",
                                            "--whitespace=nowarn", "-"; index=index, input=patch.text)
        end
        forward && backward && invalid("Ambiguous propagation patch at $root")
        if !forward
            if backward
                isempty(prior) && invalid("Patch is already present without propagation provenance at $root")
                return (; state=:done, tree=_propagation_tree(root, base))
            end
            invalid("Propagation patch conflicts with target at $root")
        end
        isempty(prior) || invalid("An earlier propagation is not present at $root; review the target")
        _propagation_success(root, "apply", "--cached", "--whitespace=nowarn", "-";
                             index=index, input=patch.text) ||
            invalid("Propagation patch failed its index preflight at $root")
        isempty(_propagation_read(root, "ls-files", "--unmerged"; index=index)) ||
            invalid("Unmerged index entries after propagation preflight")
        tree = chomp(_propagation_read(root, "write-tree"; index=index))
        occursin(r"^(?:[0-9a-f]{40}|[0-9a-f]{64})\z", tree) || invalid("Invalid candidate tree")
        tree == _propagation_tree(root, base) && invalid("Propagation produced an empty target tree")
        actual = _propagation_paths(root, base, tree)
        sort!(actual)
        expected = sort(copy(patch.paths))
        actual == expected || invalid("Propagation changed paths outside the reviewed patch")
        return (; state=:pending, tree=tree)
    end
end

function _propagation_commit_tree(root, tree, base, message)
    commit = chomp(_propagation_read(root, "commit-tree", tree, "-p", base, "-m", message))
    occursin(r"^(?:[0-9a-f]{40}|[0-9a-f]{64})\z", commit) || invalid("Invalid candidate commit")
    return commit
end

function _propagation_prior(root, target, fix, branch, source, patch)
    output = _propagation_read(root, "log", "--format=%H", "--fixed-strings",
                               "--grep=Ramure-Propagation:", target, "--")
    matches = String[]
    for commit in split(output, '\n'; keepempty=false)
        message = _propagation_read(root, "show", "-s", "--format=%B", commit)
        trailers = _propagation_trailers(message)
        haskey(trailers, "Propagation") || invalid("Malformed propagation provenance at $root")
        marker = trailers["Propagation"]
        work = get(trailers, "Work", "")
        (marker == fix || marker == branch || work == branch) || continue
        (marker == fix || marker == branch) && work == branch &&
            get(trailers, "Target", "") == target ||
            invalid("Ambiguous propagation provenance at $root")
        expected = Dict{String,String}(
            "Source"=>source.commit, "Source-Base"=>source.base,
            "Source-Tip"=>source.tip, "Patch"=>patch.hash)
        for (key, value) in expected
            get(trailers, key, "") == value ||
                invalid("Conflicting propagation provenance at $root")
        end
        push!(matches, String(commit))
    end
    length(matches) > 1 && invalid("Duplicate propagation provenance at $root")
    return isempty(matches) ? "" : first(matches)
end

function _propagation_occupied(root, branch)
    output = _propagation_read(root, "worktree", "list", "--porcelain", "-z")
    return "branch refs/heads/" * branch in split(output, '\0'; keepempty=false)
end

# Commit timestamps and completion markers are not part of the logical review
# identity. The candidate OID itself is checked against the pinned tree,
# parent, patch and provenance before every use.
function _propagation_pin(rows)
    io = IOBuffer()
    function put(value)
        value isa AbstractString || invalid("Propagation pin values must be strings")
        text = String(value)
        print(io, ncodeunits(text), ':', text)
    end
    put("ramure-propagation-v1")
    put(string(length(rows)))
    for row in rows
        row isa AbstractDict || invalid("Propagation rows must be dictionaries")
        rowkeys = collect(keys(row))
        all(key -> key isa String, rowkeys) || invalid("Propagation row keys must be strings")
        sort!(rowkeys)
        put("row")
        for key in rowkeys
            (key == "candidate" || key == "state" || key == "status") && continue
            put(key)
            put(row[key])
        end
    end
    return bytes2hex(sha256(take!(io)))
end

function _propagation_make_row(root, repo, fix, branch, target, source, patch,
                               base, prior, assessment, candidate)
    done = assessment.state === :done
    return Dict{String,String}(
        "root"=>root,
        "fix"=>fix,
        "branch"=>branch,
        "target"=>target.branch,
        "target_label"=>target.label,
        "dev"=>target.branch,
        "base"=>base,
        "tip"=>source.tip,
        "source"=>source.commit,
        "source_base"=>source.base,
        "source_tip"=>source.tip,
        "source_branch"=>source.branch,
        "source_head"=>source.head,
        "patch"=>patch.hash,
        "tree"=>assessment.tree,
        "candidate"=>candidate,
        "applied"=>done ? prior : "",
        "previous"=>repo.branch,
        "previous_oid"=>repo.head,
        "action"=>done ? "done" : "propagate",
        "state"=>done ? "done" : "pending",
        "status"=>done ? "applied" : "ready")
end

"""
    propagation_plan(root, fix, targets)

Build one-parent candidate commits which reapply the exact net tree delta of
the unique explicit integration of `hotfix/<fix>`. `fix` is a logical name such
as `"overflow"`; targets are `"dev"` or a minor version such as `"1.3"`
(mapped to `v1.3/dev`). The returned named tuple has `rows` and `pin` fields.
No target ref or worktree is changed by planning.
"""
function propagation_plan(root, fix, targets)
    root = _propagation_root(root)
    fix, branch = _propagation_fix(root, fix)
    targets = _propagation_targets(root, targets)
    repo = inspect_repo(root)
    repo.root == root || invalid("Expected repository root: $root")
    isempty(repo.branch) && invalid("Detached checkout at $root")
    repo.dirty && invalid("Dirty checkout at $root")
    check_idle(root)
    tip = _propagation_ref(root, branch)
    source = _propagation_find_source(root, fix, branch, tip)
    patch = _propagation_patch(root, source)
    rows = Dict{String,String}[]
    for target in targets
        target.branch == branch && invalid("The hotfix branch cannot be a propagation target")
        base = _propagation_ref(root, target.branch)
        prior = _propagation_prior(root, target.branch, fix, branch, source, patch)
        if isempty(prior) && _propagation_success(root, "merge-base", "--is-ancestor",
                                                   source.commit, target.branch)
            # An already integrated source is evidence of idempotence, but a
            # later revert still fails the forward/preflight check below.
            prior = source.commit
        end
        assessment = _propagation_assess(root, base, patch, prior)
        if assessment.state === :pending
            _propagation_occupied(root, target.branch) &&
                invalid("Propagation target is in use at $root: $(target.branch)")
            message = _propagation_message(fix, branch, target.branch, source.commit,
                                           source.base, source.tip, patch.hash)
            candidate = _propagation_commit_tree(root, assessment.tree, base, message)
        else
            candidate = base
        end
        push!(rows, _propagation_make_row(root, repo, fix, branch, target, source, patch,
                                          base, prior, assessment, candidate))
    end
    return (; rows=rows, pin=_propagation_pin(rows))
end

function _propagation_plan_rows(plan)
    hasproperty(plan, :rows) && hasproperty(plan, :pin) || invalid("Invalid propagation plan")
    rows = plan.rows
    rows isa AbstractVector && !isempty(rows) || invalid("Empty propagation plan")
    plan.pin isa AbstractString || invalid("Invalid propagation pin")
    _propagation_pin(rows) == plan.pin || invalid("Propagation plan changed")
    for row in rows
        row isa AbstractDict && haskey(row, "root") && row["root"] isa AbstractString ||
            invalid("Invalid propagation row root")
    end
    return rows
end

function _propagation_verify_worktree(row)
    root = row["root"]
    repo = inspect_repo(root)
    repo.root == root || invalid("Repository root changed at $root")
    repo.dirty && invalid("Dirty checkout at $root")
    check_idle(root)
    repo.branch == row["previous"] && repo.head == row["previous_oid"] ||
        invalid("Working copy changed at $root")
    return repo
end

function _propagation_verify_row(row)
    row isa AbstractDict || invalid("Propagation rows must be dictionaries")
    required = ("root", "fix", "branch", "target", "target_label", "dev", "base", "tip",
                "source", "source_base", "source_tip", "source_branch", "source_head",
                "patch", "tree", "candidate", "applied", "previous", "previous_oid",
                "action", "state", "status")
    all(key -> haskey(row, key), required) || invalid("Incomplete propagation row")
    all(value -> value isa AbstractString, values(row)) || invalid("Propagation row values must be strings")
    root = _propagation_root(row["root"])
    root == row["root"] || invalid("Non-canonical propagation root")
    fix, branch = _propagation_fix(root, row["fix"])
    branch == row["branch"] || invalid("Hotfix branch changed")
    target = _propagation_target(root, row["target_label"])
    target.branch == row["target"] && target.branch == row["dev"] ||
        invalid("Propagation target changed")
    occursin(r"^[0-9a-f]{64}\z", row["patch"]) || invalid("Invalid propagation patch pin")
    tip = _propagation_ref(root, branch)
    tip == row["tip"] && tip == row["source_tip"] || invalid("Hotfix advanced after planning")
    source = (; commit=row["source"], base=row["source_base"], tip=row["source_tip"],
              branch=row["source_branch"], head=row["source_head"])
    fresh = _propagation_find_source(root, fix, branch, tip)
    fresh.commit == source.commit || invalid("Hotfix source changed or became ambiguous")
    _propagation_commit(root, source.commit) == source.commit || invalid("Invalid source commit")
    _propagation_commit(root, source.base) == source.base || invalid("Invalid source base")
    _propagation_parents(root, source.commit) == [source.base, source.tip] ||
        invalid("Hotfix source parents changed")
    if !isempty(source.head)
        isempty(source.branch) && invalid("Source head without a source branch")
        _propagation_ref(root, source.branch) == source.head || invalid("Source branch moved")
    end
    patch = _propagation_patch(root, source)
    patch.hash == row["patch"] || invalid("Hotfix patch changed")
    base = _propagation_commit(root, row["base"])
    base == row["base"] || invalid("Invalid target base")
    current = _propagation_ref(root, target.branch)
    candidate = _propagation_commit(root, row["candidate"])
    candidate == row["candidate"] || invalid("Invalid candidate commit")
    _propagation_tree(root, row["tree"]) == row["tree"] || invalid("Invalid candidate tree")
    row["state"] in ("pending", "done") && row["status"] in ("ready", "applied") &&
        ((row["state"] == "done") == (row["status"] == "applied")) ||
        invalid("Invalid propagation progress state")
    if row["action"] == "done"
        row["state"] == "done" && candidate == base && !isempty(row["applied"]) ||
            invalid("Invalid completed propagation row")
        current == base || invalid("Propagation target moved at $root")
        prior = _propagation_prior(root, target.branch, fix, branch, source, patch)
        if isempty(prior) && _propagation_success(root, "merge-base", "--is-ancestor",
                                                   source.commit, target.branch)
            prior = source.commit
        end
        prior == row["applied"] || invalid("Propagation provenance changed")
        assessment = _propagation_assess(root, base, patch, prior)
        assessment.state === :done && assessment.tree == row["tree"] ||
            invalid("Completed propagation no longer matches its patch")
        if prior != source.commit
            _propagation_check_provenance(root, prior, row)
        end
    elseif row["action"] == "propagate"
        row["state"] in ("pending", "done") && isempty(row["applied"]) && candidate != base ||
            invalid("Invalid pending propagation row")
        current == base || current == candidate || invalid("Propagation target moved at $root")
        # Recreate the tree from the immutable original base, without using
        # the real index. This also checks a retry whose ref is already done.
        assessment = _propagation_assess(root, base, patch, "")
        assessment.state === :pending && assessment.tree == row["tree"] ||
            invalid("Candidate tree does not match the reviewed patch")
        _propagation_parents(root, candidate) == [base] ||
            invalid("Propagation candidate must have exactly one target parent")
        _propagation_tree(root, candidate) == row["tree"] || invalid("Candidate tree changed")
        _propagation_check_provenance(root, candidate, row)
    else
        invalid("Unknown propagation action")
    end
    return current
end

function _propagation_verify_rows(rows; worktrees=false)
    for row in rows
        current = _propagation_verify_row(row)
        if worktrees
            _propagation_verify_worktree(row)
            if row["action"] == "propagate" && current == row["base"]
                _propagation_occupied(row["root"], row["target"]) &&
                    invalid("Propagation target is in use at $(row["root"]): $(row["target"])")
            end
        end
    end
    return nothing
end

function _propagation_update(root, rows)
    input = IOBuffer()
    updates = 0
    for row in rows
        row["root"] == root || continue
        current = _propagation_ref(root, row["target"])
        ref = "refs/heads/" * row["target"]
        if row["action"] == "propagate" && current == row["base"]
            print(input, "update ", ref, " ", row["candidate"], " ", row["base"], "\n")
            updates += 1
        elseif row["action"] == "propagate" && current == row["candidate"]
            # Include retries in a mixed transaction without moving their ref.
            print(input, "verify ", ref, " ", row["candidate"], "\n")
        elseif row["action"] == "done" && current == row["base"]
            # The reviewed patch was already present when planned.
            print(input, "verify ", ref, " ", row["base"], "\n")
        else
            invalid("Propagation target changed before the ref transaction at $root")
        end
    end
    if updates > 0
        cmd = _propagation_command(root, "update-ref", "--no-deref", "--stdin",
                                   "-m", "Ramure propagation")
        success(pipeline(cmd; stdin=IOBuffer(String(take!(input))), stdout=devnull, stderr=devnull)) ||
            invalid("Propagation ref transaction failed at $root; inspect refs before retrying")
    end
    for row in rows
        row["root"] == root || continue
        expected = row["action"] == "propagate" ? row["candidate"] : row["base"]
        _propagation_ref(root, row["target"]) == expected ||
            invalid("Unconfirmed propagation ref at $root")
    end
    return nothing
end

"""
    propagate!(plan; validate)

Verify every row and candidate, call `validate` once with a deep copy of the
row dictionaries, then update each repository's target refs in one atomic
compare-and-swap transaction. No force update, remote access, checkout, merge,
or worktree patch application is performed. The callback must return `true`.
The result has `rows`, `pin`, and `complete=true` fields.
"""
function propagate!(plan; validate)
    rows = _propagation_plan_rows(plan)
    roots = String[]
    for row in rows
        root = row["root"]
        root in roots || push!(roots, root)
    end
    members = [root => "" for root in roots]
    return with_locks(members) do
        working = deepcopy(rows)
        _propagation_pin(working) == plan.pin || invalid("Propagation plan changed")
        _propagation_verify_rows(working; worktrees=true)
        validate(deepcopy(working)) === true || invalid("Candidate qualification failed")
        # Validation is allowed to run arbitrary tests. Recheck every ref and
        # checkout afterwards so a test cannot silently change the plan.
        _propagation_verify_rows(working; worktrees=true)
        for root in roots
            group = filter(row -> row["root"] == root, working)
            _propagation_verify_rows(group; worktrees=true)
            _propagation_update(root, group)
            _propagation_verify_rows(working; worktrees=true)
        end
        for row in working
            row["state"] = "done"
            row["status"] = "applied"
        end
        return (; rows=working, pin=plan.pin, complete=true)
    end
end

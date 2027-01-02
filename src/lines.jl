# Line branches give each repository native maintenance, hotfix, fix, bugfix
# and work lines. Plans are read-only. apply_line! creates the branch ref
# under the repository lock after revalidating the plan pin and records the
# branch's target in the common Git directory, as a ref when possible and as
# a file otherwise; with select=true it also selects a work line in a clean
# checkout, while maintenance lines are never selected. integrate_line_plan
# and integrate_line! merge a recorded work branch into its target line
# through a reviewed candidate commit. No operation rewrites history, resets
# a worktree, moves an existing branch or contacts a remote. Versioned patch
# publication is handled separately.

const LINE_KINDS = (:maintenance, :hotfix, :fix, :bugfix, :work)
const LINE_METADATA_PREFIX = "refs/ramure/line/"

# Resolve a full ref name to its object id, or "" when the ref does not exist.
function line_oid(root, ref)
    try
        return git(root, "rev-parse", "--verify", "--quiet", ref)
    catch err
        err isa ProcessFailedException || rethrow()
        return ""
    end
end

function line_ancestor(root, ancestor, descendant)
    cmd = `$(git_cmd()) --no-optional-locks --no-replace-objects -c core.fsmonitor=false -C $root merge-base --is-ancestor $ancestor $descendant`
    return success(pipeline(cmd; stdout=devnull, stderr=devnull))
end

# Families are MAJOR.MINOR with an optional leading v, normalized without it.
function line_family(text)
    text isa AbstractString || invalid("Expected a version family")
    family = String(text)
    startswith(family, "v") && (family = family[2:end])
    occursin(r"^[0-9]+\.[0-9]+$", family) || invalid("Invalid version family: $text")
    return family
end

function line_work_name(name, prefixes)
    name isa AbstractString || invalid("Expected a work name")
    text = String(name)
    isempty(text) && invalid("Missing work name")
    startswith(text, "-") && invalid("Work names cannot start with a dash")
    (startswith(text, "/") || endswith(text, "/") || occursin("//", text) ||
        occursin("..", text) || occursin("@{", text) || text == "@") &&
        invalid("Invalid work name: $text")
    any(c -> c <= ' ' || c == '\x7f' || c in ('~', '^', ':', '?', '*', '[', '\\'), text) &&
        invalid("Invalid work name: $text")
    for prefix in prefixes
        startswith(text, prefix) && invalid("Pass the work name without $prefix")
    end
    return text
end

function line_tag_commit(root, tag)
    try
        return git(root, "rev-parse", "--verify", "--quiet", "refs/tags/" * tag * "^{commit}")
    catch err
        err isa ProcessFailedException || rethrow()
        invalid("Tag $tag does not point to a commit")
    end
end

# Resolve the functional tags of a maintenance family. The baseline is the
# family's first patch tag (v1.2.0) or the functional tag (v1.2); when both
# exist they are aliases and must point to the same commit. Returns nothing
# when the family has no tags at all.
function line_tags(root, family)
    pattern = Regex("^v" * replace(family, "." => "\\.") * "(?:\\.([0-9]+))?\\z")
    functional = Pair{String,String}[]
    patches = Dict{Int,Pair{String,String}}()
    for tag in split(git(root, "tag", "--list", "v" * family * "*"), '\n'; keepempty=false)
        matched = match(pattern, tag)
        isnothing(matched) && continue
        digits = matched.captures[1]
        commit = line_tag_commit(root, tag)
        if isnothing(digits)
            push!(functional, tag => commit)
        else
            number = tryparse(Int, digits)
            isnothing(number) && continue
            string(number) == digits || continue
            haskey(patches, number) && invalid("Ambiguous patch tags for family v$family")
            patches[number] = tag => commit
        end
    end
    isempty(functional) && isempty(patches) && return nothing
    if haskey(patches, 0)
        baseline = patches[0]
        if !isempty(functional)
            only(functional).second == baseline.second ||
                invalid("Functional tags v$family and v$family.0 point to different commits")
        end
    elseif !isempty(functional)
        baseline = only(functional)
    else
        invalid("Missing functional tag v$family.0 or v$family")
    end
    latest = isempty(patches) ? baseline : patches[maximum(keys(patches))]
    return (; baseline_tag=baseline.first, base=baseline.second,
        latest_tag=latest.first, latest=latest.second)
end

# Metadata refs encode the target and the branch in the ref name and point at
# the base commit, so the binding lives in the common Git directory and is
# shared by every worktree. Components are percent-encoded to keep ref names
# valid and unambiguous.
function line_escape(text)
    io = IOBuffer()
    for byte in codeunits(text)
        if (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5a) ||
           (byte >= 0x61 && byte <= 0x7a) || byte == 0x2d || byte == 0x5f
            print(io, Char(byte))
        else
            print(io, '%', uppercase(string(byte, base=16, pad=2)))
        end
    end
    return String(take!(io))
end

function line_unescape(text)
    data = codeunits(text)
    out = UInt8[]
    i = 1
    while i <= length(data)
        byte = Int(data[i])
        if byte == 37  # '%'
            i + 2 <= length(data) || invalid("Invalid line metadata ref")
            value = 0
            for j in (i + 1, i + 2)
                digit = Int(data[j])
                nibble = digit >= 48 && digit <= 57 ? digit - 48 :
                    digit >= 65 && digit <= 70 ? digit - 65 + 10 :
                    digit >= 97 && digit <= 102 ? digit - 97 + 10 :
                    invalid("Invalid line metadata ref")
                value = value * 16 + nibble
            end
            push!(out, value)
            i += 3
        elseif (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 90) ||
               (byte >= 97 && byte <= 122) || byte == 45 || byte == 95
            push!(out, byte)
            i += 1
        else
            invalid("Invalid line metadata ref")
        end
    end
    return String(out)
end

line_metadata_ref(target, branch) =
    LINE_METADATA_PREFIX * line_escape(target) * "/" * line_escape(branch)

line_metadata_file(root, branch) =
    joinpath(common_dir(root), "ramure-line-" * bytes2hex(sha256(String(branch))) * ".toml")

function line_metadata_refs(root)
    rows = Tuple{String,String}[]
    output = git(root, "for-each-ref", "--format=%(refname) %(objectname)", "refs/ramure/line")
    for line in split(output, '\n'; keepempty=false)
        ref, oid = split(line, ' '; limit=2)
        push!(rows, (ref, oid))
    end
    return rows
end

function line_parse_metadata_ref(ref)
    rest = chopprefix(ref, LINE_METADATA_PREFIX)
    rest == ref && return nothing
    parts = split(rest, '/')
    length(parts) == 2 || return nothing
    return (line_unescape(parts[1]), line_unescape(parts[2]))
end

# Return the recorded (target, oid) of a branch, or nothing. Refs win over the
# file fallback; several distinct targets for one branch are refused.
function line_metadata(root, branch)
    found = Tuple{String,String}[]
    for (ref, oid) in line_metadata_refs(root)
        parsed = line_parse_metadata_ref(ref)
        isnothing(parsed) && continue
        parsed[2] == branch && push!(found, (parsed[1], oid))
    end
    if !isempty(found)
        length(unique(first.(found))) == 1 || invalid("Ambiguous line metadata for $branch")
        return (; target=found[1][1], oid=found[1][2])
    end
    file = line_metadata_file(root, branch)
    if isfile(file) && !islink(file)
        data = TOML.parsefile(file)
        target = get(data, "target", nothing)
        target isa String && !isempty(target) || invalid("Invalid line metadata at $file")
        base = get(data, "base", "")
        base isa String || invalid("Invalid line metadata at $file")
        return (; target, oid=base)
    end
    return nothing
end

function line_pin(kind, name, family, root, branch, target, base)
    io = IOBuffer()
    for value in ("line-v1", string(kind), name, something(family, ""), root, branch, target, base)
        print(io, ncodeunits(value), ':', value)
    end
    return bytes2hex(sha256(take!(io)))
end

# Revalidate a reviewed plan against the current repository state. A planned
# creation stays valid when the branch now exists exactly at the planned base
# (the plan's own effect); a reviewed existing branch must keep its tip.
function line_revalidate(plan)
    fresh = line_plan(plan.root, plan.kind, plan.name; family=plan.family)
    fresh.pin == plan.pin || invalid("Line plan changed. Review again.")
    if plan.action == :existing
        fresh.action == :existing && fresh.tip == plan.tip ||
            invalid("Line plan changed. Review again.")
    elseif fresh.action == :existing
        fresh.tip == plan.base || invalid("Line plan changed. Review again.")
    end
    return fresh
end

function line_integration_pin(root, branch, target, base, tip)
    io = IOBuffer()
    for value in ("integrate-line-v1", root, branch, target, base, tip)
        print(io, ncodeunits(value), ':', value)
    end
    return bytes2hex(sha256(take!(io)))
end

# The ref whose current value the creation transaction verifies, with its oid.
function line_target_ref(root, plan)
    if plan.kind == :maintenance
        ref = "refs/tags/" * plan.target
        oid = line_oid(root, ref)
        isempty(oid) && invalid("Missing functional tag $(plan.target)")
        return ref, oid
    end
    return "refs/heads/" * plan.target, plan.base
end

function line_refname_ok(root, ref)
    try
        git(root, "check-ref-format", ref)
        return true
    catch err
        err isa ProcessFailedException || rethrow()
        return false
    end
end

"""
    line_plan(root, kind, name; family=nothing)

Plan one repository line without writing anything. `kind` is `:maintenance`
(`name` is the version family, for example "1.2"), `:hotfix` (`name` is the
work name and `family` selects the maintenance line), or `:fix`, `:bugfix`
and `:work` (`name` is the work name on the integration line). Families
accept an optional leading `v`.

The returned named tuple has fields `pin`, `root`, `branch`, `target`, `base`,
`kind`, `name`, `family`, `tip` and `action`. `branch` is the line branch,
`target` is the line it builds on (the integration branch, the maintenance
branch, or the functional tag of a maintenance family) and `base` is the
commit that target currently points to. `tip` is the existing branch tip, or
empty when the branch would be created, and `action` is `:create` or
`:existing`.

Planning refuses dirty or busy checkouts, branches occupied in another
worktree, namespace collisions, remote-only names, divergence from the target
and ambiguous family tags. A maintenance line starts from the family's
functional tag `v1.2.0` or `v1.2`; when both exist they are aliases and must
point to the same commit. An existing maintenance line must contain the
latest patch tag of its family, and a new one may not skip released patches.
"""
function line_plan(root, kind::Symbol, name; family=nothing)
    kind in LINE_KINDS || invalid("Unknown line kind: $kind")
    repo = inspect_repo(root)
    project = read_project(repo.root)
    repo.dirty && invalid("Uncommitted changes in $(repo.root)")
    check_idle(repo.root)
    tags = nothing
    if kind == :maintenance
        family === nothing || invalid("Pass the maintenance family as the name")
        fam = line_family(name)
        name = fam
        branch = "v" * fam * "/" * project.maintenance_suffix
        tags = line_tags(repo.root, fam)
        isnothing(tags) && invalid("Missing functional tag v$fam.0 or v$fam")
        target, base = tags.baseline_tag, tags.base
    elseif kind == :hotfix
        family === nothing && invalid("Hotfix lines require a family")
        fam = line_family(family)
        family = fam
        "hotfix/" in project.work_prefixes ||
            invalid("Hotfix lines are disabled in $(project.root)")
        name = line_work_name(name, project.work_prefixes)
        target = "v" * fam * "/" * project.maintenance_suffix
        base = line_oid(repo.root, "refs/heads/" * target)
        isempty(base) && invalid("Missing maintenance line $target")
        tags = line_tags(repo.root, fam)
        if !isnothing(tags)
            line_ancestor(repo.root, tags.latest, base) ||
                invalid("Maintenance line $target misses latest patch $(tags.latest_tag)")
        end
        branch = "hotfix/" * name
    else
        family === nothing || invalid("A family only applies to hotfix lines")
        prefix = string(kind) * "/"
        prefix in project.work_prefixes ||
            invalid("Line kind $kind is disabled in $(project.root)")
        name = line_work_name(name, project.work_prefixes)
        target = project.integration
        base = line_oid(repo.root, "refs/heads/" * target)
        isempty(base) && invalid("Missing integration line $target")
        branch = prefix * name
    end
    check_branch(repo.root, branch)
    tip = line_oid(repo.root, "refs/heads/" * branch)
    for item in split(git(repo.root, "worktree", "list", "--porcelain", "-z"), '\0')
        item == "branch refs/heads/$branch" && repo.branch != branch &&
            invalid("Line branch $branch is checked out in another worktree")
    end
    if isempty(tip)
        for ref in split(git(repo.root, "for-each-ref", "--format=%(refname)",
                            "refs/heads", "refs/remotes/origin"), '\n'; keepempty=false)
            other = startswith(ref, "refs/heads/") ? chopprefix(ref, "refs/heads/") :
                chopprefix(ref, "refs/remotes/origin/")
            (startswith(other, branch * "/") || startswith(branch, other * "/")) &&
                invalid("Branch namespace collision: $ref")
        end
        isempty(line_oid(repo.root, "refs/remotes/origin/" * branch)) ||
            invalid("Remote-only line $branch requires explicit adoption")
        if kind == :maintenance
            tags.latest == tags.base ||
                invalid("Maintenance line $branch would miss patch $(tags.latest_tag); branch from it explicitly")
        end
    else
        line_ancestor(repo.root, base, tip) ||
            invalid("Line branch $branch diverged from $target")
        if kind == :maintenance
            line_ancestor(repo.root, tags.latest, tip) ||
                invalid("Maintenance line $branch misses latest patch $(tags.latest_tag)")
        end
        meta = line_metadata(repo.root, branch)
        !isnothing(meta) && meta.target != target &&
            invalid("Line target changed for $branch")
    end
    action = isempty(tip) ? :create : :existing
    pin = line_pin(kind, name, family, repo.root, branch, target, base)
    return (; pin, root=repo.root, branch, target, base, kind, name, family, tip, action)
end

"""
    apply_line!(plan; select=false)

Create the planned line branch under the repository lock after revalidating
the plan pin. An existing branch is verified but never moved. The branch's
target is recorded in the common Git directory, as a `refs/ramure/line/...`
ref when the ref name is valid and as a TOML file otherwise. With
`select=true`, a hotfix, fix, bugfix or work line is also checked out after a
final cleanliness recheck, using Git's non-overwriting switch options; a
maintenance line refuses the option and is never selected. Returns the
revalidated plan.
"""
function apply_line!(plan; select=false)
    select && plan.kind == :maintenance &&
        invalid("Maintenance lines are never selected automatically")
    line_revalidate(plan)
    root = plan.root
    return with_locks([root => ""]) do
        current = line_revalidate(plan)
        branch, base, target = current.branch, current.base, current.target
        commands = IOBuffer()
        if current.action == :create
            tref, toid = line_target_ref(root, current)
            print(commands, "verify $tref $toid\n")
            print(commands, "create refs/heads/$branch $base\n")
        else
            print(commands, "verify refs/heads/$branch $(current.tip)\n")
        end
        fallback = false
        metaref = line_metadata_ref(target, branch)
        if line_refname_ok(root, metaref)
            for (ref, oid) in line_metadata_refs(root)
                parsed = line_parse_metadata_ref(ref)
                (isnothing(parsed) || parsed[2] != branch) && continue
                ref == metaref && continue
                print(commands, "delete $ref $oid\n")
            end
            existing = line_oid(root, metaref)
            if isempty(existing)
                print(commands, "create $metaref $base\n")
            elseif existing != base
                print(commands, "update $metaref $base $existing\n")
            end
        else
            fallback = true
        end
        text = String(take!(commands))
        isempty(text) || run(pipeline(`$(git_cmd()) -C $root update-ref --no-deref --stdin -m "Ramure line"`;
            stdin=IOBuffer(text)))
        if fallback
            write_journal(line_metadata_file(root, branch),
                Dict{String,String}("target"=>target, "base"=>base,
                    "branch"=>branch, "kind"=>string(current.kind)))
        end
        expected = current.action == :create ? base : current.tip
        headref(root, branch) == expected || invalid("Unexpected revision for $branch")
        work_target(root, branch) == target || invalid("Could not record the target of $branch")
        if select
            # The ref transaction can run hooks that touch the checkout, so
            # recheck cleanliness before moving it without overwriting work.
            repo = inspect_repo(root)
            repo.dirty && invalid("Uncommitted changes in $(repo.root)")
            check_idle(root)
            if repo.branch != branch
                git(root, "-c", "submodule.recurse=false", "-c", "merge.autoStash=false",
                    "switch", "--quiet", "--no-overwrite-ignore", "--no-guess", branch)
            end
            after = inspect_repo(root)
            after.branch == branch && after.head == expected && !after.dirty ||
                invalid("Could not select $branch at $root")
        end
        return current
    end
end

"""
    work_target(root, branch)

Return the recorded target line of a line branch as a string, or throw when
the branch has no recorded target. The record lives in the common Git
directory and is shared by every worktree of the repository.
"""
function work_target(root, branch)
    branch isa AbstractString || invalid("Expected a branch name")
    top = realpath(git(root, "rev-parse", "--show-toplevel"))
    meta = line_metadata(top, String(branch))
    isnothing(meta) && invalid("No recorded target for line $branch")
    return meta.target
end

"""
    integrate_line_plan(root, branch)

Review the integration of a recorded line branch into its target line without
writing anything. Returns a named tuple with fields `pin`, `root`, `branch`,
`target`, `base` and `tip`. The target must be a local branch that is not
checked out in any worktree, and the branch must contain the current target
tip. Maintenance lines target a functional tag and are published separately.
"""
function integrate_line_plan(root, branch)
    branch isa AbstractString || invalid("Expected a branch name")
    branch = String(branch)
    repo = inspect_repo(root)
    repo.dirty && invalid("Uncommitted changes in $(repo.root)")
    check_idle(repo.root)
    check_branch(repo.root, branch)
    tip = line_oid(repo.root, "refs/heads/" * branch)
    isempty(tip) && invalid("Missing line branch $branch")
    meta = line_metadata(repo.root, branch)
    isnothing(meta) && invalid("No recorded target for line $branch")
    target = meta.target
    target == branch && invalid("Line branch $branch equals its target")
    base = line_oid(repo.root, "refs/heads/" * target)
    isempty(base) && invalid("Target line $target is not a local branch")
    occupied(repo.root, target) && invalid("Target line $target is in use at $(repo.root)")
    tip == base && invalid("No changes to integrate on $branch")
    line_ancestor(repo.root, base, tip) ||
        invalid("Line branch $branch diverged from $target")
    pin = line_integration_pin(repo.root, branch, target, base, tip)
    return (; pin, root=repo.root, branch, target, base, tip)
end

"""
    integrate_line!(plan; validate)

Integrate a reviewed line branch into its target line. The candidate merge
commit is built with `git merge-tree` and `git commit-tree` without touching
any worktree, then passed to `validate` as a one-element vector of
dictionaries with `root`, `branch`, `target`, `base`, `tip` and `candidate`
keys. The target ref moves from `base` to the candidate only when the
validator returns `true` and the plan still matches, in one compare-and-swap
ref transaction. The branch ref is never moved and no history is rewritten.
Returns the plan with the `candidate` field added.
"""
function integrate_line!(plan; validate)
    root = plan.root
    fresh = integrate_line_plan(root, plan.branch)
    fresh.pin == plan.pin || invalid("Integration plan changed")
    return with_locks([root => ""]) do
        current = integrate_line_plan(root, plan.branch)
        current.pin == plan.pin || invalid("Integration plan changed")
        base, tip = current.base, current.tip
        branch, target = current.branch, current.target
        tree = git(root, "merge-tree", "--write-tree", base, tip)
        message = "Integrate " * branch * " into " * target *
            "\n\nRamure-Work: " * branch * "\nRamure-Target: " * target
        candidate = git(root, "commit-tree", tree, "-p", base, "-p", tip, "-m", message)
        git(root, "rev-parse", "$candidate^{tree}") == git(root, "rev-parse", "$tip^{tree}") ||
            invalid("Unexpected integration tree")
        row = Dict{String,String}("root"=>current.root, "branch"=>branch, "target"=>target,
            "base"=>base, "tip"=>tip, "candidate"=>candidate)
        rows = [row]
        validate(deepcopy(rows)) === true || invalid("Candidate qualification failed")
        integrate_line_plan(root, branch).pin == plan.pin || invalid("Integration plan changed")
        input = "verify refs/heads/$branch $tip\nupdate refs/heads/$target $candidate $base\n"
        run(pipeline(`$(git_cmd()) -C $root update-ref --no-deref --stdin -m "Ramure line integration"`;
            stdin=IOBuffer(input)))
        headref(root, target) == candidate || invalid("Unexpected target revision at $root")
        headref(root, branch) == tip || invalid("Line branch moved at $root")
        return merge(current, (; candidate))
    end
end

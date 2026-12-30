# A Julia package declares a version before its first publication. Registry-mode
# releases may not have a local tag, so also check the publication history.
function first_package_version(root, kind, base, applied_tag=nothing)
    kind == :package || return false
    git(root,"rev-parse","--is-shallow-repository") == "false" || return false
    for tag in split(git(root,"tag","--list","v*"), '\n'; keepempty=false)
        tag == applied_tag && continue
        isnothing(tryparse(VersionNumber,chopprefix(tag,"v"))) || return false
    end
    return isempty(git(root,"log","-1","--format=%H","--first-parent",
        "--extended-regexp","--grep=^Release v[0-9]+[.][0-9]+[.][0-9]+\$",base))
end

"""Recommend a stable version. A compatible feature before 1.0 can use a patch."""
function next_version(v::VersionNumber, change::Symbol; kind::Symbol=:package)
    kind in (:application, :package) || invalid("Unknown kind: $kind")
    version_number(string(v))
    step = if change == :feature
        kind == :package && v.major == 0 ? :patch : :minor
    elseif change == :breaking
        kind == :package && v.major == 0 ? :minor : :major
    elseif change == :fix
        :patch
    else
        change
    end
    inc(x) = Base.Checked.checked_add(x, one(x))
    step == :major && return VersionNumber(inc(v.major))
    step == :minor && return VersionNumber(v.major, inc(v.minor))
    step == :patch && return VersionNumber(v.major, v.minor, inc(v.patch))
    invalid("Unknown version change: $change")
end

struct Release
    name::String
    previous::VersionNumber
    proposed::VersionNumber
    kind::Symbol
end

"""
    plan_release(requests)

Plan independent version increments from the current Project.toml versions.
Each request pairs a project directory with a change symbol or a stable version
string. Reject duplicate projects, existing local tags and version regressions. An untagged package may retain its initial version.
No tags, commits or registry operations are performed.
"""
function plan_release(requests)
    result = Release[]
    seen = Set{String}()
    for (dir, change) in requests
        p = read_project(dir)
        p.root in seen && invalid("Repeated project: $(p.root)")
        push!(seen, p.root)
        old = p.version
        isnothing(old) && invalid("Missing version for $(p.name)")
        new = change isa Symbol ? next_version(old, change; kind=p.kind) : version_number(change)
        if new == old
            base = git(p.root,"for-each-ref","--format=%(objectname)","refs/heads/" * p.publication)
            first_package_version(p.root,p.kind,isempty(base) ? "HEAD" : base) ||
                invalid("Version must increase for $(p.name)")
        elseif new < old
            invalid("Version must increase for $(p.name)")
        end
        top = git(p.root, "rev-parse", "--show-toplevel")
        realpath(top) == p.root || invalid("Release planning requires one project per repository root")
        for tag in split(git(p.root, "tag", "--list", "v*"), '\n')
            startswith(tag, "v") || continue
            v = tryparse(VersionNumber, tag[2:end])
            isnothing(v) || new > v || invalid("$(p.name): $new does not exceed tag $tag")
        end
        push!(result, Release(p.name, old, new, p.kind))
    end
    isempty(result) && invalid("No releases requested")
    return result
end

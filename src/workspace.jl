# A feature is an explicit set. Edges affect order only, never membership.
function toposort(members, edges)
    members isa AbstractVector && !isempty(members) &&
        all(x -> x isa String && !isempty(strip(x)), members) && allunique(members) ||
        invalid("Expected distinct member names")
    all(k -> k in members, keys(edges)) || invalid("Unexpected dependency owner")
    order, stack = String[], String[]
    function visit(k)
        k in order && return
        k in stack && invalid("Dependency cycle: " * join([stack; k], " -> "))
        k in members || invalid("Dependency outside feature: $k")
        push!(stack, k)
        parents = get(edges, k, String[])
        parents isa AbstractVector && all(x -> x isa String, parents) ||
            invalid("Expected dependency names for $k")
        foreach(visit, parents)
        pop!(stack)
        push!(order, k)
    end
    foreach(visit, members)
    return order
end

function definitions(root)
    table(TOML.parsefile(joinpath(root, "Project.toml")), "ramure")
end

"""Read the explicit members of a feature in dependency order. Paths are relative to the workspace."""
function feature_members(name, root=get(ENV, "RAMURE_WORKSPACE", pwd()))
    dir = realpath(root)
    cfg = definitions(dir)
    features = table(cfg, "features")
    if !haskey(features, name)
        isempty(features) && isempty(table(cfg, "repositories")) ||
            invalid("Undeclared feature: $name")
        return [dir => git(dir, "remote", "get-url", "origin")]
    end
    feature = table(features, name)
    checkkeys(feature, ("members", "depends_on", "releases", "build_before_test", "copy_stacks", "local_sources"), "feature $name")
    names = toposort(get(feature, "members", nothing), table(feature, "depends_on"))
    for option in ("build_before_test", "copy_stacks")
        values = get(feature, option, String[])
        values isa AbstractVector && all(v -> v isa String && v in names, values) &&
            allunique(values) || invalid("Expected distinct feature members for $option")
    end
    repos = table(cfg, "repositories")
    local_names = get(feature,"local_sources",String[])
    local_names isa AbstractVector && allunique(local_names) &&
        all(k -> k isa String && k ∉ names && haskey(repos,k),local_names) ||
        invalid("Expected distinct local_sources outside the feature members for $name")
    for k in local_names
        row = table(repos,k)
        checkkeys(row, ("path","origin"), "repository $k")
        field(row,"path","")
        field(row,"origin","")
    end
    members = Pair{String,String}[]
    for key in names
        row = table(repos, key)
        checkkeys(row, ("path", "origin"), "repository $key")
        path = expanduser(field(row, "path", ""))
        push!(members, realpath(joinpath(dir, path)) => field(row, "origin", ""))
    end
    return members
end

function validate_workspace(root)
    cfg = definitions(root)
    for name in keys(table(cfg, "features"))
        feature_members(name, root)
    end
end

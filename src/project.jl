struct Project
    root::String
    name::String
    version::Union{Nothing,VersionNumber}
    kind::Symbol
    integration::String
    publication::String
    maintenance_suffix::String
    work_prefixes::Vector{String}
    targets::Dict{String,String}
end

invalid(message) = throw(ArgumentError(message))

function table(data, name)
    value = get(data, name, Dict{String,Any}())
    value isa Dict{String,Any} || invalid("$name must be a table")
    return value::Dict{String,Any}
end

function field(data, name, default)
    value = get(data, name, default)
    value isa String && !isempty(strip(value)) || invalid("$name must be a nonempty string")
    return value::String
end

function checkkeys(data, allowed, context)
    for k in keys(data)
        k in allowed || invalid("Unknown $context key: $k")
    end
end

function version_number(s)
    s isa String || invalid("Expected a version string")
    v = tryparse(VersionNumber, s)
    isnothing(v) && invalid("Invalid version: $s")
    isempty(v.prerelease) && isempty(v.build) && string(v) == s ||
        invalid("Expected a stable version MAJOR.MINOR.PATCH: $s")
    return v
end

function local_script(root, path)
    isabspath(path) && invalid("Script path must be relative: $path")
    file = joinpath(root, path)
    isfile(file) || invalid("Script not found: $path")
    resolved = realpath(file)
    relative = relpath(resolved, root)
    (isabspath(relative) || first(splitpath(relative)) == "..") &&
        invalid("Script outside project: $path")
    return resolved
end

"""Read and validate a project's Ramure settings without importing or executing it."""
function read_project(dir::AbstractString=pwd())
    root = realpath(dir)
    data = TOML.parsefile(joinpath(root, "Project.toml"))
    cfg = table(data, "ramure")
    checkkeys(cfg, ("schema", "kind", "integration_line", "publication_line", "maintenance_suffix", "work_prefixes", "targets", "repositories", "features", "member_tags", "ci", "registration"), "ramure")
    get(cfg, "schema", 1) === 1 || invalid("Unsupported Ramure schema")
    member_prefixes(data)
    ci_policy(cfg)
    registration_policy(cfg)
    kind = field(cfg, "kind", haskey(data, "etendu") ? "application" : "package")
    kind in ("application", "package") || invalid("Unknown kind: $kind")
    dev = field(cfg, "integration_line", "dev")
    mainline = field(cfg, "publication_line", "main")
    dev == mainline && invalid("Integration and publication lines must differ")
    suffix = field(cfg, "maintenance_suffix", "dev")
    valid_role(s) = occursin(r"^[A-Za-z0-9][A-Za-z0-9_-]*$", s)
    valid_role(suffix) || invalid("Invalid maintenance suffix")
    prefixes = get(cfg, "work_prefixes", ["feature/", "fix/", "bugfix/", "hotfix/", "work/"])
    prefixes isa AbstractVector && all(x -> x isa String && endswith(x, "/") &&
        valid_role(chop(x)), prefixes) && allunique(prefixes) && "feature/" in prefixes ||
        invalid("Expected distinct work prefixes including feature/")
    targets = Dict{String,String}()
    rows = table(cfg, "targets")
    for name in keys(rows)
        isempty(strip(name)) && invalid("Empty target name")
        row = table(rows, name)
        checkkeys(row, ("script", "extras"), "target $name")
        target_extras(data, row)
        targets[name] = local_script(root, field(row, "script", ""))
    end
    v = haskey(data, "version") ? version_number(data["version"]) : nothing
    return Project(root, field(data, "name", basename(root)), v, Symbol(kind), dev, mainline, suffix, String[prefixes...], targets)
end

function member_prefixes(data)
    prefixes = table(table(data,"ramure"),"member_tags")
    isempty(prefixes) && return prefixes
    projects = get(table(data,"workspace"),"projects",String[])
    projects isa AbstractVector || invalid("Expected workspace projects")
    for (path,prefix) in prefixes
        path in projects && occursin(r"^[A-Za-z0-9_][A-Za-z0-9_.-]*(/[A-Za-z0-9_][A-Za-z0-9_.-]*)*\z",path) ||
            invalid("Tag path must name a workspace member: $path")
        prefix isa String && occursin(r"^[A-Za-z0-9][A-Za-z0-9_-]*-v\z",prefix) ||
            invalid("Expected a member tag prefix ending in -v")
    end
    allunique(lowercase.(collect(values(prefixes)))) || invalid("Duplicate member tag prefix")
    return prefixes
end

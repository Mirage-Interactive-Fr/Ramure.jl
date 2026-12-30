"""Compare a whole manifest to a caller-trusted catalogue of qualification runs.
This does not authenticate the catalogue. Never obtain it from the project being tested.
"""
function qualification_status(bytes::AbstractVector{UInt8}, catalogue;
        profile, platform=Sys.MACHINE, julia=VERSION)
    data = TOML.parse(String(copy(bytes)))
    startswith(get(data,"manifest_format",""),"2.") || invalid("Expected Julia v2 manifest")
    isempty(strip(profile)) && invalid("Missing qualification profile")
    digest = bytes2hex(sha256(bytes))
    result(state, evidence=nothing) = (;state,digest,evidence)
    for rows in values(table(data,"deps")), entry in rows
        haskey(entry,"path") && return result(:local_sources)
        haskey(entry,"repo-url") && !haskey(entry,"git-tree-sha1") && return result(:mutable_source)
    end
    get(data,"julia_version",nothing) == string(julia) || return result(:runtime_mismatch)
    isnothing(catalogue) && return result(:no_catalogue)
    get(catalogue,"schema",nothing) === 1 || invalid("Unsupported qualification catalogue")
    runs = get(catalogue,"runs",nothing)
    runs isa Vector || invalid("Expected an array of qualification runs")
    for run in runs
        run isa Dict || invalid("Invalid qualification entry")
        get(run,"manifest_sha256",nothing) == digest || continue
        get(run,"julia",nothing) == string(julia) || continue
        get(run,"platform",nothing) == platform || continue
        get(run,"profile",nothing) == profile || continue
        get(run,"passed",nothing) === true || continue
        evidence = field(run,"evidence","")
        occursin(r"\A[A-Za-z0-9._/-]+\z",evidence) || invalid("Invalid evidence identifier")
        return result(:matched,evidence)
    end
    return result(:unverified)
end

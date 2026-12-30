"""Compare a whole manifest to a caller-trusted catalogue of qualification runs.
This does not authenticate the catalogue. Never obtain it from the project being tested.
"""
function qualification_status(bytes::AbstractVector{UInt8}, catalogue;
        profile, platform=Sys.MACHINE, julia=VERSION, project=nothing)
    data = TOML.parse(String(copy(bytes)))
    startswith(get(data,"manifest_format",""),"2.") || invalid("Expected Julia v2 manifest")
    isempty(strip(profile)) && invalid("Missing qualification profile")
    digest = bytes2hex(sha256(bytes))
    result(state, evidence=nothing) = (;state,digest,evidence)
    owner = isnothing(project) ? nothing : TOML.parse(String(copy(project)))
    project_digest = isnothing(project) ? nothing : bytes2hex(sha256(project))
    self = false
    for (name,rows) in table(data,"deps"), entry in rows
        if haskey(entry,"path")
            # Only the owning application may be mutable. A receipt covers its dependencies.
            !self && owner !== nothing && entry["path"] == "." &&
                get(owner,"name",nothing) == name && get(owner,"uuid",nothing) == get(entry,"uuid","") &&
                get(owner,"version",nothing) == get(entry,"version",nothing) &&
                !haskey(entry,"repo-url") && !haskey(entry,"git-tree-sha1") || return result(:local_sources)
            self = true
        end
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
        if self || haskey(run,"project_sha256")
            project_digest !== nothing && get(run,"project_sha256",nothing) == project_digest || continue
        end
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

"""Run a trusted project's test entry in a fresh Julia and emit one dependency receipt."""
function qualify!(profile,evidence,output;root=pwd())
    root = realpath(root)
    dest = abspath(output)
    isdir(dirname(dest)) && !ispath(dest) && !islink(dest) || invalid("Choose a new catalogue file")
    occursin(r"\A[A-Za-z0-9._/-]+\z",evidence) || invalid("Invalid evidence identifier")
    project = joinpath(root,"Project.toml")
    test = joinpath(root,"test","runtests.jl")
    manifest = check_julia(root).manifest
    !isnothing(manifest) && dirname(manifest) == root || invalid("Select the project owning the manifest")
    files = (project,manifest,test)
    all(p -> isfile(p) && realpath(p) == p,files) || invalid("Expected regular project, manifest and test files")
    originals = read.(files)
    owner,lock,suite = originals
    isempty(strip(String(copy(suite)))) && invalid("Empty test entry")
    baseline = qualification_status(lock,nothing;profile,project=owner)
    baseline.state === :no_catalogue || invalid("Ineligible manifest: $(baseline.state)")
    data = TOML.parse(String(copy(lock)))
    for rows in values(table(data,"deps")), entry in rows
        url = get(entry,"repo-url",nothing)
        isnothing(url) && continue
        occursin(r"^https://[^/@?#\s]+/[^?#\s]+$",url) ||
            occursin(r"^git@[^:/\s]+:[^?#\s]+$",url) || invalid("Review repository URL before distribution")
    end
    mktempdir(dirname(dest)) do stage
        marker = joinpath(stage,"completed")
        code = raw"""
        using Pkg
        test,marker,version,platform,manifest = ARGS
        empty!(ARGS)
        string(VERSION) == version && Sys.MACHINE == platform || error("Unexpected Julia runtime")
        ctx = Pkg.Types.Context()
        ctx.env.manifest_file == manifest && Pkg.is_manifest_current(ctx) === true ||
            error("Stale or unexpected manifest")
        include(test)
        write(marker,"passed")
        """
        cmd = julia_command(root,["-e",code,"--",test,marker,string(VERSION),Sys.MACHINE,manifest])
        run(addenv(Cmd(cmd;dir=root),"RAMURE_PROFILE"=>profile))
        isfile(marker) && read(marker,String) == "passed" || invalid("Test entry did not complete")
        all(p -> isfile(p) && realpath(p) == p,files) && read.(files) == originals &&
            Base.project_file_manifest_path(project) == manifest || invalid("Qualification inputs changed")
        row = Dict("profile"=>profile,"platform"=>Sys.MACHINE,"julia"=>string(VERSION),
            "project_sha256"=>bytes2hex(sha256(owner)),"manifest_sha256"=>baseline.digest,
            "test_sha256"=>bytes2hex(sha256(suite)),"manifest"=>String(copy(lock)),"passed"=>true,
            "evidence"=>evidence)
        staged = joinpath(stage,"qualification.toml")
        open(io->TOML.print(io,Dict("schema"=>1,"runs"=>[row]);sorted=true),staged,"w")
        qualification_status(lock,TOML.parsefile(staged);
            profile,project=owner).state === :matched || invalid("Cannot verify generated catalogue")
        hardlink(staged,dest)
    end
    return dest
end

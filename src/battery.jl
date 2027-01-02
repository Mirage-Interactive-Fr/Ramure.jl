"""Inspect a feature without executing project code. Only committed snapshots are eligible."""
function battery_plan(name; root=pwd(), instances=["default"], committed=false)
    !isempty(instances) && allunique(instances) &&
        all(x -> x in ("default","bounds"), instances) || invalid("Choose distinct instances: default, bounds")
    cfg = definitions(root)
    feature = table(table(cfg,"features"),name)
    names = toposort(get(feature,"members",nothing), table(feature,"depends_on"))
    members = feature_members(name, root)
    allunique(first.(members)) || invalid("Multiple members share a repository")
    data = TOML.parsefile(joinpath(root,"Project.toml"))
    paths = get(table(data,"workspace"),"projects",String[])
    workspace = Set(realpath(joinpath(root,path)) for path in paths)
    selected = intersect(workspace,first.(members))
    isempty(selected) || selected == workspace || invalid("Include the full Julia workspace in this test group")
    rows = NamedTuple[]
    for (key,(dir,origin)) in zip(names,members)
        repo = inspect_repo(dir)
        repo.root == dir || invalid("Expected repository root for $key")
        git(dir,"remote","get-url","origin") == origin || invalid("Origin mismatch for $key")
        files = split(git(dir,"ls-tree","-r","--name-only",repo.head,"--","Project.toml","test/runtests.jl"),'\n')
        state = repo.dirty && !committed ? :dirty : "test/runtests.jl" ∉ files ? :no_suite :
            "Project.toml" ∉ files ? :missing_project : :ready
        for instance in instances
            push!(rows,(;member=key,dir,head=repo.head,instance,state,dirty=repo.dirty,workspace=dir in workspace,
                build_before_test=key in get(feature,"build_before_test",String[]),
                copy_stacks=key in get(feature,"copy_stacks",String[])))
        end
    end
    return rows
end

function battery_snapshot(row,dir)
    # A local clone retains export-ignore files and has a private writable index.
    run(`$(git_cmd()) clone -q --shared --no-checkout -- $(row.dir) $dir`)
    git(dir,"switch","--quiet","--detach",row.head)
    git(dir,"rev-parse","HEAD") == row.head || invalid("Unexpected test revision")
    return dir
end

const WORKSPACE_TEST = raw"""
using Pkg, TOML
name,bounds,build = ARGS
Pkg.resolve()
project = TOML.parsefile(Base.active_project())
resolved = Pkg.dependencies()
for path in project["workspace"]["projects"]
    file = TOML.parsefile(joinpath(path,"Project.toml"))
    dep = resolved[Base.UUID(file["uuid"])]
    dep.is_tracking_path && realpath(dep.source) == realpath(path) ||
        error("Unexpected dependency source for ",file["name"])
end
build == "true" && Pkg.build(name)
Pkg.test(name; allow_reresolve=false, julia_args=["--check-bounds="*bounds])
"""

function battery_command(row,rows,tmp,bounds)
    if !row.workspace
        src = battery_snapshot(row,joinpath(tmp,"source"))
        prepare = row.build_before_test ? "Pkg.instantiate(); Pkg.build(); " : ""
        code = "using Pkg; $(prepare)Pkg.test(;julia_args=[\"--check-bounds=$bounds\"])"
        return Cmd(`$(child_julia()) --startup-file=no --history-file=no --project=$src -e $code`;dir=src)
    end
    deps = Dict{String,String}()
    paths = String[]
    target = ""
    for member in rows
        member.workspace && member.instance == row.instance || continue
        member.state in (:ready,:no_suite) || invalid("Blocked workspace member: $(member.member)")
        path = string(length(paths)+1)
        dir = battery_snapshot(member,joinpath(tmp,path))
        data = TOML.parsefile(joinpath(dir,"Project.toml"))
        name,id = field(data,"name",""),field(data,"uuid","")
        (haskey(deps,name) || id in values(deps)) && invalid("Duplicate workspace identity")
        deps[name] = id
        push!(paths,path)
        member.dir == row.dir && (target = name)
    end
    open(joinpath(tmp,"Project.toml"),"w") do io
        TOML.print(io,Dict("workspace"=>Dict("projects"=>paths),"deps"=>deps))
    end
    return Cmd(`$(child_julia()) --startup-file=no --history-file=no --project=$tmp -e $WORKSPACE_TEST -- $target $bounds $(row.build_before_test)`;dir=tmp)
end

# Keep the first failure visible even when Pkg appends a long stack trace.
# Byte offsets remain valid for binary output and split UTF-8 characters.
function battery_detail(io,passed)
    size = position(seekend(io))
    tail = max(0,size-8192)
    clean(bytes) = join(c for c in String(bytes) if isvalid(c) && c != '\0')
    if !passed && tail > 0
        markers = ("ERROR:", "Test Failed", "Error During Test", "AssertionError", "LoadError:")
        # Overlap adjacent blocks by more than the longest marker.
        for offset in 0:65536:tail-1
            chunk = String(read(seek(io,offset),65536+32))
            limit = ncodeunits(chunk)+1
            hit = minimum(first(something(findfirst(m,chunk),limit:limit)) for m in markers)
            hit > ncodeunits(chunk) && continue
            failure = offset+hit-1
            failure >= tail && break
            start = max(0,failure-256)
            excerpt = clean(read(seek(io,start),4096))
            ending = clean(read(seek(io,size-4032),4032))
            return excerpt*"\n… [output omitted] …\n"*ending
        end
    end
    return clean(read(seek(io,tail)))
end

function battery_timer(seconds)
    seconds isa Int && 0 <= seconds <= 86400 || invalid("Expected 0–86400 seconds per test instance")
    seconds == 0 && return nothing
    for name in ("gtimeout","timeout")
        path = Sys.which(name)
        path === nothing && continue
        version = read(pipeline(ignorestatus(`$path --version`),stderr=devnull),String)
        occursin("GNU coreutils",version) && return (path,seconds)
    end
    invalid("Per-instance time limits require GNU timeout or gtimeout")
end

function battery_run(cmd,log,timer)
    if timer !== nothing
        path,seconds = timer
        cmd = Cmd(Cmd([path,"--kill-after=5s",string(seconds,"s"),cmd.exec...]);dir=cmd.dir,env=cmd.env)
    end
    start = time_ns()
    child = run(pipeline(ignorestatus(cmd),stdout=log,stderr=log))
    elapsed_ms = Int((time_ns()-start) ÷ 1_000_000)
    ok = success(child)
    detail = battery_detail(log,ok)
    timed_out = timer !== nothing && child.exitcode == 124 && elapsed_ms >= last(timer)*1000
    if timed_out
        prefix = "Time limit $(last(timer))s · timeout exit $(child.exitcode)\n"
        detail = prefix*detail
    end
    return (;state=ok ? :passed : :failed, detail, elapsed_ms, timed_out)
end

function battery_cell(row, threads, rows,timer=nothing)
    mktempdir() do tmp
        separator = Sys.iswindows() ? ";" : ":"
        depot = join([mkdir(joinpath(tmp,"depot")); DEPOT_PATH],separator)
        bounds = row.instance == "bounds" ? "yes" : "auto"
        cmd = battery_command(row,rows,tmp,bounds)
        cmd = addenv(cmd, "JULIA_DEPOT_PATH"=>depot, "JULIA_LOAD_PATH"=>"@"*separator*"@stdlib",
            "JULIA_NUM_THREADS"=>string(threads), "OPENBLAS_NUM_THREADS"=>"1",
            "JULIA_NUM_PRECOMPILE_TASKS"=>"1", "JULIA_PKG_PRECOMPILE_AUTO"=>"0",
            "RAMURE_INSTANCE"=>row.instance, "TMPDIR"=>tmp, "TEMP"=>tmp, "TMP"=>tmp)
        row.copy_stacks && (cmd = addenv(cmd, "JULIA_COPY_STACKS" => (Sys.iswindows() ? "0" : "1")))
        open(joinpath(tmp,"output"),"w+") do log
            return battery_run(cmd,log,timer)
        end
    end
end

function battery_selection(rows,cells)
    cells === nothing && return rows
    cells isa AbstractVector && !isempty(cells) && allunique(cells) ||
        invalid("Select distinct member:instance pairs")
    requested = Set(cells)
    selected = filter(r -> string(r.member,":",r.instance) in requested,rows)
    length(selected) == length(requested) || invalid("Unknown test member or instance")
    return selected
end

"""
    run_battery(name; root=pwd(), instances=["default"], jobs=1, threads=1, interactive_threads=0, timeout=0, committed=false, expected=nothing, cells=nothing)

Run trusted packages only. Each cell has its own source snapshot and writable depot.
Use cells=["Member:bounds"] to run a subset with the full workspace graph.
Results include elapsed_ms for the child process (nothing if not launched) and timed_out.
The started callback receives each ready row before snapshot preparation.
The progress callback receives each final result, including rows without suites.
This is not a security sandbox. Supply the reviewed plan as expected to detect changes.
"""
function run_battery(name; root=pwd(), instances=["default"], jobs=1, threads=1, interactive_threads=0, timeout=0, committed=false, expected=nothing, started=identity, progress=identity, cells=nothing)
    jobs isa Int && threads isa Int && interactive_threads isa Int &&
        1 <= jobs <= 32 && 1 <= threads <= 64 && 0 <= interactive_threads <= 64-threads ||
        invalid("Expected 1–32 jobs and 1–64 total Julia threads per job")
    pools = interactive_threads == 0 ? string(threads) : string(threads,",",interactive_threads)
    timer = battery_timer(timeout)
    rows = battery_plan(name; root, instances, committed)
    isnothing(expected) || expected == rows || invalid("Test plan changed. Refresh before running.")
    selected = battery_selection(rows,cells)
    isnothing(expected) && any(r -> r.build_before_test,selected) && invalid("Review the build plan first")
    results = Vector{NamedTuple}(undef,length(selected))
    pending = Channel{Int}(length(selected))
    foreach(i -> put!(pending,i),eachindex(selected))
    close(pending)
    @sync for _ in 1:min(jobs,length(selected))
        @async for i in pending
            row = selected[i]
            row.state == :ready && started(row)
            outcome = try
                row.state == :ready ? battery_cell(row,pools,rows,timer) : (state=row.state,detail="")
            catch e
                e isa InterruptException && rethrow()
                (state=:failed,detail=cli_diagnostic(e))
            end
            results[i] = merge(row,(;elapsed_ms=nothing,timed_out=false),outcome)
            progress(results[i])
        end
    end
    return results
end

function battery_cli(args,io)
    plan = first(args) == "plan"
    index = plan ? 3 : 2
    length(args) >= index || invalid(USAGE)
    name = args[index]
    instances, requested = String[], String[]
    committed = false
    jobs = pin = pools = timeout = nothing
    i = index+1
    while i <= length(args)
        arg = args[i]
        if arg == "--committed" && !committed
            committed = true
        elseif arg == "--only" && i < length(args)
            i += 1
            push!(requested,args[i])
        elseif !plan && arg == "--jobs" && jobs === nothing && i < length(args)
            i += 1
            jobs = parse(Int,args[i])
        elseif !plan && arg == "--timeout" && timeout === nothing && i < length(args)
            i += 1
            timeout = parse(Int,args[i])
        elseif !plan && arg == "--threads" && pools === nothing && i < length(args)
            i += 1
            occursin(r"^[0-9]{1,2}(,[0-9]{1,2})?$",args[i]) || invalid(USAGE)
            pools = parse.(Int,split(args[i],','))
        elseif !plan && arg == "--expect" && pin === nothing && i < length(args)
            i += 1
            pin = args[i]
        elseif startswith(arg,"--")
            invalid(USAGE)
        else
            push!(instances,arg)
        end
        i += 1
    end
    isempty(instances) && push!(instances,"default")
    cells = isempty(requested) ? nothing : requested
    expected = battery_plan(name;instances,committed)
    selected = battery_selection(expected,cells)
    digest = battery_pin(expected)
    pin === nothing || pin == digest || invalid("Test plan changed. Refresh before running.")
    !plan && isnothing(pin) && any(r -> r.build_before_test,selected) && invalid("Review plan test and pass --expect before Pkg.build")
    cells === nothing || println(io,"Selected ",length(selected)," of ",length(expected)," cells")
    println(io,"Workspace pin ",digest)
    threads = something(pools,[1])
    function report(row)
        duration = isnothing(get(row,:elapsed_ms,nothing)) ? "" : " · $(row.elapsed_ms) ms"
        println(io,row.member," ",row.instance," ",row.head," ",row.state,committed && row.dirty ? " (local edits excluded)" : "",
            row.build_before_test ? " Pkg.build" : "", row.copy_stacks ? " JULIA_COPY_STACKS" : "",duration)
        row.state == :failed && println(io,row.detail)
        flush(io)
    end
    if plan
        foreach(report,selected)
        return 0
    end
    started = row -> report(merge(row,(;state=:running)))
    rows = run_battery(name;instances,jobs=something(jobs,1),committed,expected,cells,started,
        threads=first(threads),interactive_threads=get(threads,2,0),timeout=something(timeout,0),progress=report)
    return (any(r -> r.state == :passed,rows) &&
        all(r -> r.state in (:passed,:no_suite),rows)) ? 0 : 1
end

"""Digest an ordered test review including revisions, instance names and local edit policy."""
function battery_pin(rows)
    io = IOBuffer()
    for row in rows
        get(row,:build_before_test,false) && print(io,"B")
        get(row,:copy_stacks,false) && print(io,"C")
        for field in (row.member,row.dir,row.head,row.instance,row.state,row.dirty,row.workspace)
            value = string(field)
            print(io,ncodeunits(value),':',value)
        end
    end
    return bytes2hex(sha256(take!(io)))
end

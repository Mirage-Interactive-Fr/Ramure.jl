"""Inspect a feature without executing project code. Only committed snapshots are eligible."""
function battery_plan(name; root=pwd(), instances=["default"], committed=false)
    !isempty(instances) && allunique(instances) &&
        all(x -> x in ("default","bounds"), instances) || invalid("Choose distinct instances: default, bounds")
    cfg = definitions(root)
    feature = table(table(cfg,"features"),name)
    names = toposort(get(feature,"members",nothing), table(feature,"depends_on"))
    members = feature_members(name, root)
    allunique(first.(members)) || invalid("Multiple members share a repository")
    rows = NamedTuple[]
    for (key,(dir,origin)) in zip(names,members)
        repo = inspect_repo(dir)
        repo.root == dir || invalid("Expected repository root for $key")
        git(dir,"remote","get-url","origin") == origin || invalid("Origin mismatch for $key")
        files = split(git(dir,"ls-tree","-r","--name-only",repo.head,"--","Project.toml","test/runtests.jl"),'\n')
        state = repo.dirty && !committed ? :dirty : "test/runtests.jl" ∉ files ? :no_suite :
            "Project.toml" ∉ files ? :missing_project : :ready
        for instance in instances
            push!(rows,(;member=key,dir,head=repo.head,instance,state,dirty=repo.dirty))
        end
    end
    return rows
end

function battery_cell(row, threads)
    mktempdir() do tmp
        src = mkdir(joinpath(tmp,"source"))
        archive = joinpath(tmp,"source.tar")
        run(`git --no-replace-objects -C $(row.dir) archive --format=tar --output=$archive $(row.head)`)
        run(`tar -xf $archive -C $src`)
        rm(archive)
        separator = Sys.iswindows() ? ";" : ":"
        depot = join([mkdir(joinpath(tmp,"depot")); DEPOT_PATH],separator)
        bounds = row.instance == "bounds" ? "yes" : "auto"
        code = "using Pkg; Pkg.test(;julia_args=[\"--check-bounds=$bounds\"])"
        cmd = Cmd(`$(child_julia()) --startup-file=no --history-file=no --project=$src -e $code`; dir=src)
        cmd = addenv(cmd, "JULIA_DEPOT_PATH"=>depot, "JULIA_LOAD_PATH"=>"@"*separator*"@stdlib",
            "JULIA_NUM_THREADS"=>string(threads), "OPENBLAS_NUM_THREADS"=>"1",
            "JULIA_NUM_PRECOMPILE_TASKS"=>"1", "JULIA_PKG_PRECOMPILE_AUTO"=>"0",
            "RAMURE_INSTANCE"=>row.instance, "TMPDIR"=>tmp, "TEMP"=>tmp, "TMP"=>tmp)
        open(joinpath(tmp,"output"),"w+") do log
            ok = success(pipeline(cmd,stdout=log,stderr=log))
            seekend(log)
            seek(log,max(0,position(log)-8192))
            return (state=ok ? :passed : :failed, detail=read(log,String))
        end
    end
end

"""
    run_battery(name; root=pwd(), instances=["default"], jobs=1, threads=1, committed=false, expected=nothing)

Run trusted packages only. Each cell has its own source snapshot and writable depot.
This is not a security sandbox. Supply the reviewed plan as expected to detect changes.
"""
function run_battery(name; root=pwd(), instances=["default"], jobs=1, threads=1, committed=false, expected=nothing, progress=identity)
    jobs isa Int && threads isa Int && 1 <= jobs <= 32 && 1 <= threads <= 64 ||
        invalid("Expected 1–32 jobs and 1–64 Julia threads")
    rows = battery_plan(name; root, instances, committed)
    isnothing(expected) || expected == rows || invalid("Test plan changed. Refresh before running.")
    results = Vector{NamedTuple}(undef,length(rows))
    pending = Channel{Int}(length(rows))
    foreach(i -> put!(pending,i),eachindex(rows))
    close(pending)
    @sync for _ in 1:min(jobs,length(rows))
        @async for i in pending
            row = rows[i]
            outcome = try
                row.state == :ready ? battery_cell(row,threads) : (state=row.state,detail="")
            catch e
                e isa InterruptException && rethrow()
                (state=:failed,detail=cli_diagnostic(e))
            end
            results[i] = merge(row,outcome)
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
    instances = args[index+1:end]
    committed = "--committed" in instances
    filter!(!=("--committed"),instances)
    jobs = 1
    if !plan && length(instances) >= 2 && instances[end-1] == "--jobs"
        jobs = parse(Int,pop!(instances))
        pop!(instances)
    end
    isempty(instances) && push!(instances,"default")
    rows = plan ? battery_plan(name;instances,committed) : run_battery(name;instances,jobs,committed)
    for row in rows
        println(io,row.member," ",row.instance," ",row.head," ",row.state,committed && row.dirty ? " (local edits excluded)" : "")
        row.state == :failed && println(io,row.detail)
    end
    return plan || (any(r -> r.state == :passed,rows) &&
        all(r -> r.state in (:passed,:no_suite),rows)) ? 0 : 1
end

"""Digest an ordered test review including revisions, instance names and local edit policy."""
function battery_pin(rows)
    io = IOBuffer()
    for row in rows
        for field in (row.member,row.dir,row.head,row.instance,row.state,row.dirty)
            value = string(field)
            print(io,ncodeunits(value),':',value)
        end
    end
    return bytes2hex(sha256(take!(io)))
end

using Test, Ramure, TOML

@testset "Ordered test matrix across committed snapshots" begin
    mktempdir() do root
        repos = Dict{String,Any}()
        for name in ("Sample","Docs")
            dir = mkdir(joinpath(root,name))
            run(`git init -q $dir`)
            run(`git -C $dir remote add origin $dir`)
            repos[name] = Dict("origin"=>dir,"path"=>name)
            write(joinpath(dir,"Project.toml"),"""
            name = "$name"
            uuid = "00000000-0000-4000-8000-000000000001"
            version = "0.1.0"
            """)
            if name == "Sample"
                write(joinpath(mkdir(joinpath(dir,"deps")),"build.jl"),"""write("built","ok")
""")
                write(joinpath(mkdir(joinpath(dir,"src")),"Sample.jl"),"module Sample end")
                write(joinpath(mkdir(joinpath(dir,"test")),"runtests.jl"),"""
                using Sample
                if get(ENV,"RAMURE_TEST_REQUIRE_BUILD","") == "yes"
                    @assert read(joinpath(@__DIR__,"..","deps","built"),String) == "ok"
                    @assert ENV["JULIA_COPY_STACKS"] == (Sys.iswindows() ? "0" : "1")
                end
                @assert !isfile("marker")
                write("marker","private")
                ENV["RAMURE_INSTANCE"] == "bounds" && error("deliberate failure")
                """)
            end
            run(`git -C $dir add .`)
            run(`git -C $dir -c user.name=Tester -c user.email=test@example.invalid commit -qm initial`)
        end
        open(joinpath(root,"Project.toml"),"w") do io
            TOML.print(io,Dict("ramure"=>Dict("repositories"=>repos,
                "features"=>Dict("unit"=>Dict("members"=>["Sample","Docs"])))))
        end
        instances = ["bounds","default"]
        plan = battery_plan("unit";root,instances)
        @test getproperty.(plan,:state) == [:ready,:ready,:no_suite,:no_suite]
        @test_throws ArgumentError battery_plan("unit";root,instances=["bad"])
        @test_throws ArgumentError run_battery("unit";root,jobs=0)
        cd(root) do
            output = IOBuffer()
            @test Ramure.cli(["plan","test","unit","bounds"],output) == 0
            @test occursin("Docs bounds",String(take!(output)))
        end
        finished = NamedTuple[]
        active = NamedTuple[]
        rows = run_battery("unit";root,instances,jobs=2,expected=plan,started=r->push!(active,r),progress=r->push!(finished,r))
        @test active == plan[1:2]
        @test length(finished) == length(rows)
        @test battery_pin(plan) != battery_pin(reverse(plan))
        @test battery_pin(plan) == battery_pin(battery_plan("unit";root,instances))
        rows[2].state == :passed || println(rows[2].detail)
        @test getproperty.(rows,:state) == [:failed,:passed,:no_suite,:no_suite]
        @test occursin("deliberate failure",rows[1].detail)
        @test !inspect_repo(joinpath(root,"Sample")).dirty
        config = joinpath(root,"Project.toml")
        initial = read(config,String)
        configure(text) = write(config,replace(initial,"[ramure.features.unit]" => "[ramure.features.unit]\n"*text*"\n"))
        for option in ("build_before_test","copy_stacks"), bad in ("42","[\"Unknown\"]","[\"Sample\",\"Sample\"]")
            configure("\n$option = $bad\n")
            @test_throws ArgumentError battery_plan("unit";root)
        end
        configure("\nbuild_before_test = [\"Sample\"]\ncopy_stacks = [\"Sample\"]\n")
        prepared = battery_plan("unit";root)
        @test prepared[1].build_before_test && prepared[1].copy_stacks && !prepared[2].build_before_test
        @test battery_pin(prepared) != battery_pin(plan[[2,4]])
        @test_throws ArgumentError run_battery("unit";root)
        cd(root) do
            output = IOBuffer()
            @test Ramure.cli(["plan","test","unit"],output) == 0
            summary = String(take!(output))
            @test occursin("Pkg.build",summary) && occursin("JULIA_COPY_STACKS",summary)
            @test occursin(battery_pin(prepared),summary)
            @test_throws ArgumentError Ramure.cli(["test","unit"],output)
            @test_throws ArgumentError Ramure.cli(["test","unit","--expect",battery_pin(plan[[2,4]])],output)
        end
        withenv("RAMURE_TEST_REQUIRE_BUILD"=>"yes") do
            cd(root) do
                @test Ramure.cli(["test","unit","--expect",battery_pin(prepared)],IOBuffer()) == 0
            end
        end
        @test !isfile(joinpath(root,"Sample","deps","built"))
        write(config,initial)
        write(joinpath(root,"Sample","untracked"),"keep")
        @test first(battery_plan("unit";root)).state == :dirty
        snapshot = first(battery_plan("unit";root,committed=true))
        @test snapshot.dirty && snapshot.state == :ready && snapshot.head == plan[1].head
        @test read(joinpath(root,"Sample","untracked"),String) == "keep"
        @test_throws ArgumentError run_battery("unit";root,instances,expected=plan)
    end
end

@testset "Workspace test resolves an unregistered sibling at its reviewed revision" begin
    mktempdir() do root
        repos = Dict{String,Any}()
        for name in ("Sibling","Consumer")
            dir = mkdir(joinpath(root,name))
            run(`git init -q $dir`)
            run(`git -C $dir remote add origin $dir`)
            repos[name] = Dict("origin"=>dir,"path"=>name)
            uuid = name=="Sibling" ? "00000000-0000-4000-8000-000000000001" : "00000000-0000-4000-8000-000000000002"
            write(joinpath(dir,"Project.toml"),"""
            name = "$name"
            uuid = "$uuid"
            version = "0.1.0"
            """)
            src = mkdir(joinpath(dir,"src"))
            if name == "Consumer"
                open(joinpath(dir,"Project.toml"),"a") do io
                    println(io,"[deps]\nSibling = \"00000000-0000-4000-8000-000000000001\"")
                end
                write(joinpath(src,"Consumer.jl"),"module Consumer; import Sibling; result() = Sibling.answer(); end")
                write(joinpath(mkdir(joinpath(dir,"test")),"runtests.jl"),"using Consumer; @assert Consumer.result()==42")
                write(joinpath(dir,".gitattributes"),"test/runtests.jl export-ignore\n")
            else
                write(joinpath(src,"Sibling.jl"),"module Sibling; answer() = 42; end")
            end
            run(`git -C $dir add .`)
            run(`git -C $dir -c user.name=Tester -c user.email=test@example.invalid commit -qm initial`)
        end
        names = ["Sibling","Consumer"]
        open(joinpath(root,"Project.toml"),"w") do io
            TOML.print(io,Dict("workspace"=>Dict("projects"=>names),
                "ramure"=>Dict("repositories"=>repos,"features"=>Dict("unit"=>Dict("members"=>names)))))
        end
        write(joinpath(root,"Sibling","src","Sibling.jl"),"error(\"uncommitted\")")
        rows = run_battery("unit";root,committed=true)
        rows[2].state == :passed || println(rows[2].detail)
        @test getproperty.(rows,:state)==[:no_suite,:passed]
        @test all(r->r.workspace,rows)
        plan = battery_plan("unit";root,committed=true)
        retry = run_battery("unit";root,committed=true,expected=plan,cells=["Consumer:default"])
        @test only(retry).state == :passed
        @test only(retry).member == "Consumer"
        @test_throws ArgumentError run_battery("unit";root,cells=String[])
        @test_throws ArgumentError run_battery("unit";root,cells=["Consumer:bounds"])
        @test_throws ArgumentError run_battery("unit";root,cells=fill("Consumer:default",2))
        cd(root) do
            output = IOBuffer()
            args = ["test","unit","--only","Consumer:default","--committed"]
            @test Ramure.cli(["plan";args],output) == 0
            text = String(take!(output))
            @test occursin("Selected 1 of 2 cells",text) && occursin(battery_pin(plan),text)
            @test !occursin("Sibling default",text)
            @test_throws ArgumentError Ramure.cli([args;"--expect";"stale"],output)
            @test_throws ArgumentError Ramure.cli([args;"--threads";"64,1"],output)
            @test_throws ArgumentError Ramure.cli([args;"--threads";"1,-1"],output)
            @test Ramure.cli([args;"--threads";"1,1"],output) == 0
        end
        @test !isfile(joinpath(root,"Manifest.toml"))
    end
end

@testset "Bounded diagnostics keep the first failure and final summary" begin
    detail(s,ok=false) = Ramure.battery_detail(IOBuffer(s),ok)
    @test detail("short") == "short"
    @test detail("a\0b") == "ab"
    log = "α"^32767 * "ERROR: première erreur\n" * "🌿"^5000 * "last line"
    excerpt = detail(log)
    @test occursin("ERROR: première erreur",excerpt)
    @test endswith(excerpt,"last line")
    @test isvalid(excerpt) && ncodeunits(excerpt) <= 8192
    @test !occursin("ERROR:",detail(log,true))
    @test detail("x"^12000 * "Test Failed") == "x"^(8192-11) * "Test Failed"
    @test occursin("LoadError:",detail("a"^81 * "\xffLoadError:" * "b"^9000))
end

@testset "Per-instance deadlines preserve diagnostics" begin
    @test Ramure.battery_timer(0) === nothing
    @test_throws ArgumentError Ramure.battery_timer(-1)
    @test_throws ArgumentError Ramure.battery_timer(86401)
    if Sys.isunix() && any(n -> Sys.which(n) !== nothing &&
        occursin("GNU coreutils",read(pipeline(ignorestatus(`$n --version`),stderr=devnull),String)), ("gtimeout","timeout"))
        timer = Ramure.battery_timer(1)
        mktemp() do file,io
            result = Ramure.battery_run(`sh -c "echo started; sleep 30"`,io,timer)
            @test result.state === :failed
            @test occursin("Time limit 1s",result.detail)
            @test result.timed_out && result.elapsed_ms >= 1000
            @test occursin("started",result.detail)
        end
        for code in (124,137)
            mktemp() do file,io
                result = Ramure.battery_run(`sh -c $("exit $code")`,io,timer)
                @test result.state === :failed && !result.timed_out
            end
        end
        mktemp() do file,io
            result = Ramure.battery_run(`echo finished`,io,timer)
            @test !result.timed_out && result.elapsed_ms >= 0
            @test result.state === :passed
            @test occursin("finished",result.detail)
        end
    end
end

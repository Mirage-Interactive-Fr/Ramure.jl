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
                write(joinpath(mkdir(joinpath(dir,"src")),"Sample.jl"),"module Sample end")
                write(joinpath(mkdir(joinpath(dir,"test")),"runtests.jl"),"""
                using Sample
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
        rows = run_battery("unit";root,instances,jobs=2,expected=plan,progress=r->push!(finished,r))
        @test length(finished) == length(rows)
        @test battery_pin(plan) != battery_pin(reverse(plan))
        @test battery_pin(plan) == battery_pin(battery_plan("unit";root,instances))
        rows[2].state == :passed || println(rows[2].detail)
        @test getproperty.(rows,:state) == [:failed,:passed,:no_suite,:no_suite]
        @test occursin("deliberate failure",rows[1].detail)
        @test !inspect_repo(joinpath(root,"Sample")).dirty
        write(joinpath(root,"Sample","untracked"),"keep")
        @test first(battery_plan("unit";root)).state == :dirty
        snapshot = first(battery_plan("unit";root,committed=true))
        @test snapshot.dirty && snapshot.state == :ready && snapshot.head == plan[1].head
        @test read(joinpath(root,"Sample","untracked"),String) == "keep"
        @test_throws ArgumentError run_battery("unit";root,instances,expected=plan)
    end
end

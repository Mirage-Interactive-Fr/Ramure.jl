@testset "First commit with the private backend and no global identity" begin
    mktempdir() do parent
        root = realpath(mkdir(joinpath(parent,"Fresh")))
        withenv("PATH"=>"","GIT_CONFIG_NOSYSTEM"=>"1","GIT_CONFIG_GLOBAL"=>joinpath(parent,"absent"),
                "GIT_AUTHOR_NAME"=>nothing,"GIT_AUTHOR_EMAIL"=>nothing,
                "GIT_COMMITTER_NAME"=>nothing,"GIT_COMMITTER_EMAIL"=>nothing) do
            @test isempty(Ramure.system_git())
            @test isfile(first(Ramure.git_cmd().exec))
            @test startswith(read(`$(Ramure.git_cmd()) --version`,String),"git version")
            function apply(action,args...;kwargs...)
                p = intent_plan(action;root,arguments=String[args...],kwargs...)
                @test execute_intent!(p;expected=p.pin).state === :complete
            end
            apply(:init)
            @test_throws ArgumentError intent_plan(:identity;root,arguments=["Bad\nName","invalid"])
            apply(:identity,"Example User","dev@example.invalid")
            @test only(intent_plan(:identity;root).rows)["local_author"] == "Example User"
            write(joinpath(root,"data.txt"),"new\n")
            apply(:add,".")
            apply(:unstage,"data.txt")
            apply(:add,".")
            apply(:commit;message="Initial revision")
            @test Ramure.git(root,"log","-1","--format=%an <%ae>") == "Example User <dev@example.invalid>"
            @test Ramure.git(root,"branch","--show-current") == "dev"
            @test isempty(Ramure.git(root,"status","--porcelain"))
            @test isempty(ENV["PATH"])
        end
    end
end

@testset "Documented maintenance workflow through reviewed actions" begin
    mktempdir() do parent
        root = realpath(repo(parent,"Library"))
        file = joinpath(root,"Project.toml")
        write(file,replace(read(file,String),"0.5.2"=>"1.2.0"))
        run(`git -C $root commit -qam baseline`)
        run(`git -C $root tag v1.2.0`)
        run(`git -C $root tag v1.3.0`)
        remote = root * ".git"
        run(`git clone -q --bare $root $remote`)
        run(`git -C $root remote set-url origin $remote`)
        function apply(action;kwargs...)
            p = intent_plan(action;root,kwargs...)
            @test execute_intent!(p;expected=p.pin,validate=Returns(true)).state === :complete
        end
        apply(:maintenance;name="1.2")
        apply(:maintenance;name="1.3")
        apply(:hotfix;name="overflow",family="1.2")
        @test Ramure.git(root,"branch","--show-current") == "hotfix/overflow"
        write(joinpath(root,"limits.jl"),"limit = 100\n")
        apply(:add;arguments=["limits.jl"])
        apply(:commit;message="Correct overflow")
        apply(:integrate;name="overflow")
        apply(:propagate;name="overflow",targets=["dev","1.3"])
        apply(:switch;arguments=["v1.2/dev"])
        write(file,replace(read(file,String),"1.2.0"=>"1.2.1"))
        apply(:add;arguments=["Project.toml"])
        apply(:commit;message="Prepare v1.2.1")
        apply(:publish;family="1.2")
        @test Ramure.git(remote,"rev-parse","v1.2.1") == Ramure.git(root,"rev-parse","v1.2/dev")
        for target in ("dev","v1.3/dev")
            @test Ramure.git(root,"show",target*":limits.jl") == "limit = 100"
            @test occursin("1.2.0",Ramure.git(root,"show",target*":Project.toml"))
        end
    end
end

@testset "New repositories and adoption" begin
    mktempdir() do parent
        root = mkdir(joinpath(parent,"repo"))
        file = joinpath(root,"Project.toml")
        p = intent_plan(:init;root)
        @test isempty(readdir(root))
        write(file,"[deps]\n")
        @test_throws ArgumentError execute_intent!(p;expected=p.pin)
        @test !isdir(joinpath(root,".git"))
        p = intent_plan(:init;root)
        @test execute_intent!(p;expected=p.pin).state === :complete
        @test Ramure.TOML.parsefile(file)["ramure"]["schema"] == 1
        @test_throws ArgumentError intent_plan(:init;root)
        @test_throws ArgumentError intent_plan(:uninit;root)
        Ramure.init_repo!(root;shared=false)
        contents = read(file)
        p = intent_plan(:uninit;root)
        execute_intent!(p;expected=p.pin)
        @test Ramure.local_schema(root) == "absent"
        @test read(file) == contents
    end
end

@testset "Clone never replaces an existing checkout" begin
    mktempdir() do parent
        src = repo(parent,"Source")
        root = realpath(parent)
        dest = joinpath(root,"new directory")
        args = [src,dest]
        p = intent_plan(:clone;root,arguments=args)
        @test p.external && !ispath(dest)
        @test_throws ArgumentError intent_plan(:clone;root,arguments=["ext::unsafe",dest])
        @test_throws ArgumentError intent_plan(:clone;root,arguments=["https://user:pass@example.org",dest])
        @test execute_intent!(p;expected=p.pin).state === :complete
        @test Ramure.git(dest,"rev-parse","HEAD") == Ramure.git(src,"rev-parse","HEAD")
        @test_throws ArgumentError execute_intent!(p;expected=p.pin)
    end
end

@testset "Local initialization without checkout or remote" begin
    mktempdir() do parent
        root = joinpath(parent,"repo")
        run(`git init -q -b trunk $root`)
        git(args...) = Ramure.git(root,args...)
        git("config","user.name","Fixture")
        git("config","core.autocrlf","false")
        git("config","user.email","fixture@example.invalid")
        git("config","commit.gpgsign","false")
        file = joinpath(root,"Project.toml")
        cd(root) do
            config = joinpath(root,".git","config")
            before = read(config)
            @test Ramure.cli(["init","--dry-run"],IOBuffer()) == 0
            @test read(config) == before
            @test Ramure.cli(["init","--local"],IOBuffer()) == 0
            @test !ispath(file)
            @test init_repo!(;shared=false).action == :unchanged
            @test isempty(git("for-each-ref","--format=%(refname)"))
            out = IOBuffer()
            @test Ramure.cli(["status"],out) == 0
            @test occursin("trunk (unborn) clean",String(take!(out)))
            @test init_repo!(;shared=true,dry_run=true).action == :create
            @test !isfile(file)
            @test init_repo!().action == :create
            @test isempty(git("ls-files"))
            @test read_project().integration == "dev"
            @test init_repo!(;shared=true).action == :unchanged
            @test Ramure.cli(["checkout","--help"],IOBuffer()) == 0
            @test isempty(git("branch","--list"))
        end
        write(file,"name = \"Demo\"\n")
        git("add",".")
        git("commit","-qm","first")
        git("switch","--detach","-q")
        git("config","--local","--unset","ramure.schema")
        write(file,"name = \"Staged\"\n")
        git("add","Project.toml")
        write(file,"name = \"Working\"\r\n# keep\r\n")
        original = read(file,String)
        write(joinpath(root,"untracked"),"untracked")
        snapshot() = (git("rev-parse","HEAD"),git("branch","--show-current"),
            git("ls-files","--stage"),read(file),read(joinpath(root,"untracked")))
        before = snapshot()
        child = mkdir(joinpath(root,"sub"))
        @test init_repo!(child;shared=false).action == :enable
        @test snapshot() == before
        @test init_repo!(child;shared=true).action == :append
        @test read(file,String) == original*"\r\n[ramure]\r\nschema = 1\r\n"
        @test git("ls-files","--stage") == before[3]
        @test isempty(git("branch","--show-current"))
        git("add","Project.toml")
        git("commit","-qm","detached")
        git("rm","-q","Project.toml")
        @test_throws ArgumentError init_repo!(root;shared=true)
        @test !ispath(file)
        bare = joinpath(parent,"bare.git")
        run(`git init -q --bare $bare`)
        @test init_repo!(bare).action == :enable
        @test_throws ArgumentError init_repo!(bare;shared=true)
        @test !ispath(joinpath(bare,"Project.toml"))
    end
end

@testset "Registration during unresolved merge and across worktrees" begin
    mktempdir() do parent
        root = repo(parent,"Conflict")
        git(args...) = Ramure.git(root,args...)
        file = joinpath(root,"Project.toml")
        git("switch","-qc","side")
        write(file,"name = \"Side\"\n")
        git("commit","-qam","side")
        git("switch","-q","dev")
        write(file,"name = \"Dev\"\n")
        git("commit","-qam","dev")
        @test !success(pipeline(`git -C $root merge side`;stdout=devnull,stderr=devnull))
        snapshot() = (read(file),git("ls-files","--unmerged"),git("rev-parse","MERGE_HEAD"))
        before = snapshot()
        @test !isempty(before[2])
        result = init_repo!(root)
        @test result.action == :enable
        @test occursin("Resolve",result.reason)
        @test_throws ArgumentError init_repo!(root;shared=true)
        @test snapshot() == before
        linked = joinpath(parent,"linked")
        git("worktree","add","-q",linked,"main")
        @test init_repo!(linked;shared=false).action == :unchanged
        @test !ispath(joinpath(linked,".git","config"))
        @test init_repo!(linked;shared=true).action == :unchanged
        @test snapshot() == before
    end
end

@testset "Default initialization defers and retries shared settings" begin
    mktempdir() do parent
        root = repo(parent,"Example")
        path = joinpath(root,"Project.toml")
        write(path,"[unfinished")
        @test init_repo!(root;dry_run=true).reason == "Invalid Project.toml"
        @test Ramure.local_schema(root) == "absent"
        @test init_repo!(root).action == :enable
        @test read(path,String) == "[unfinished"
        write(path,"name = \"Demo\"\n")
        @test init_repo!(root).action == :append
        @test init_repo!(root).action == :unchanged
        @test count("[ramure]",read(path,String)) == 1
        cd(root) do
            @test_throws ArgumentError Ramure.cli(["init","--shared","--local"],IOBuffer())
        end
    end
end

@testset "Reviewed initialization cannot switch target or overwrite edits" begin
    mktempdir() do root
        run(`git init -q -b main $root`)
        file = joinpath(root,"Project.toml")
        write(file,"[deps]\n")
        plan = init_repo!(root;dry_run=true)
        @test plan.action == :append
        write(file,"[deps]\n# edit\n")
        @test_throws ArgumentError init_repo!(root;expected=plan.pin)
        @test read(file,String) == "[deps]\n# edit\n"
        @test Ramure.local_schema(root) == "absent"
        write(file,"[")
        localplan = init_repo!(root;dry_run=true)
        @test localplan.action == :enable
        @test_throws ArgumentError init_repo!(root;expected=plan.pin)
        @test Ramure.local_schema(root) == "absent"
        @test init_repo!(root;shared=false,expected=localplan.pin).action == :enable
        @test read(file,String) == "["
        write(file,"[deps]\n")
        cd(root) do
            @test Ramure.cli(["init","--expect",plan.pin],IOBuffer()) == 0
            @test init_repo!(root;dry_run=true).action == :unchanged
        end
    end
end

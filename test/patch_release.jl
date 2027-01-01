function _patch_test_repo(root, name; prepared="1.2.1")
    # Canonicalize disposable paths so macOS /var and /private/var aliases
    # cannot change the reviewed root or origin between planning and retry.
    dir = realpath(repo(root,name))
    git(args...) = run(`git -C $dir $args`)
    file = joinpath(dir,"Project.toml")
    write(file,replace(read(file,String),"0.5.2"=>"1.2.0"))
    git("commit","-qam","functional base")
    git("tag","v1.2.0","HEAD")
    git("branch","-f","main","HEAD")
    git("branch","v1.2/dev","HEAD")
    base = Ramure.headref(dir,"dev")
    origin = dir*".git"
    git("clone","-q","--bare",dir,origin)
    origin = realpath(origin)
    git("remote","set-url","origin",origin)
    git("switch","-q","v1.2/dev")
    write(file,replace(read(file,String),"1.2.0"=>prepared))
    write(joinpath(dir,"patch.txt"),"patch $prepared\n")
    git("add",".")
    git("commit","-qm","prepared patch")
    tip = Ramure.headref(dir,"v1.2/dev")
    return (;dir,origin,file,base,tip,git)
end

@testset "Patch plans bind aliases, the functional base and the next patch" begin
    mktempdir() do root
        f = _patch_test_repo(root,"Library")
        local_refs = Ramure.git(f.dir,"show-ref","--heads","--tags")
        remote_refs = Ramure.git(f.origin,"show-ref")
        plan = patch_plan(f.dir,"v1.2";local_only=true)
        @test plan.root == realpath(f.dir)
        @test plan.family == "v1.2"
        @test plan.branch == "v1.2/dev"
        @test plan.version == v"1.2.1"
        @test plan.previous == v"1.2.0"
        @test plan.tag == "v1.2.1"
        @test plan.tip == plan.candidate == f.tip
        @test plan.base == plan.functional_base == f.base
        @test plan.previous_tag == plan.functional_tag == "v1.2.0"
        @test plan.local_tag == ""
        @test isempty(plan.remote_base) && isempty(plan.remote_history)
        @test occursin(r"^[0-9a-f]{64}$",plan.pin)
        @test patch_plan(f.dir,"v1.2/dev";local_only=true) == plan
        @test patch_plan(f.dir,"v1.2.0";local_only=true) == plan
        @test patch_plan(f.dir,"1.2";local_only=true) == plan
        @test_throws "base alias" patch_plan(f.dir,"v1.2.1";local_only=true)
        @test_throws ArgumentError patch_plan(f.dir,"v1.2/main";local_only=true)
        @test_throws ArgumentError patch_plan(f.dir,"release-1.2";local_only=true)
        @test Ramure.git(f.dir,"show-ref","--heads","--tags") == local_refs
        @test Ramure.git(f.origin,"show-ref") == remote_refs
    end
    mktempdir() do root
        mismatch = _patch_test_repo(root,"Mismatch";prepared="1.2.2")
        @test_throws "next patch" patch_plan(mismatch.dir,"v1.2";local_only=true)
        missing = _patch_test_repo(root,"Missing")
        missing.git("tag","-d","v1.2.0")
        @test_throws "Missing functional tag" patch_plan(missing.dir,"v1.2";local_only=true)
        unrelated = _patch_test_repo(root,"Unrelated")
        tree = Ramure.git(unrelated.dir,"rev-parse","HEAD^{tree}")
        candidate = Ramure.git(unrelated.dir,"commit-tree",tree,"-m","unrelated")
        unrelated.git("update-ref","refs/heads/v1.2/dev",candidate)
        @test_throws "ancestor" patch_plan(unrelated.dir,"v1.2";local_only=true)
        occupied = _patch_test_repo(root,"Occupied")
        occupied.git("tag","v1.2.1","HEAD")
        @test_throws "already exists" patch_plan(occupied.dir,"v1.2";local_only=true)
        higher = _patch_test_repo(root,"Higher")
        higher.git("tag","v1.2.2",higher.base)
        @test_throws "does not exceed local tag" patch_plan(higher.dir,"v1.2";local_only=true)
        remote = _patch_test_repo(root,"RemoteOccupied")
        run(`git -C $(remote.origin) tag v1.2.1 refs/heads/v1.2/dev`)
        @test_throws "Remote patch tag already exists" patch_plan(remote.dir,"v1.2")
        alias = _patch_test_repo(root,"Alias")
        alias.git("tag","v1.2",alias.base)
        @test patch_plan(alias.dir,"v1.2";local_only=true).functional_tag == "v1.2.0"
        alias.git("tag","-f","v1.2",alias.tip)
        @test_throws "different commits" patch_plan(alias.dir,"v1.2";local_only=true)
        functional = _patch_test_repo(root,"Functional")
        functional.git("tag","v1.2",functional.base)
        functional.git("tag","-d","v1.2.0")
        baseline = patch_plan(functional.dir,"v1.2";local_only=true)
        @test baseline.previous == v"1.2.0" && baseline.version == v"1.2.1"
        @test baseline.previous_tag == baseline.functional_tag == "v1.2"
        @test baseline.base == baseline.functional_base == functional.base
        @test publish_patch!(baseline;validate=Returns(true))["complete"]
        @test Ramure.git(functional.dir,"cat-file","-t","refs/tags/v1.2.1") == "commit"
    end
end

@testset "Patch qualification is exact and has no side effects on failure" begin
    mktempdir() do root
        f = _patch_test_repo(root,"Rejected")
        plan = patch_plan(f.dir,"v1.2")
        remote_refs = Ramure.git(f.origin,"show-ref")
        @test_throws "qualification" publish_patch!(plan;validate=Returns(false))
        @test isempty(Ramure.git(f.dir,"tag","--list","v1.2.1"))
        @test !isfile(Ramure.journal(f.dir))
        @test Ramure.git(f.origin,"show-ref") == remote_refs
        @test_throws "Local patch refs changed" publish_patch!(plan;validate=rows->begin
            @test rows == [Dict{String,String}("root"=>plan.root,"candidate"=>plan.tip)]
            f.git("update-ref","refs/heads/dev",f.tip)
            true
        end)
        @test isempty(Ramure.git(f.dir,"tag","--list","v1.2.1"))
        @test !isfile(Ramure.journal(f.dir))
        @test Ramure.git(f.origin,"show-ref") == remote_refs
    end
    mktempdir() do root
        f = _patch_test_repo(root,"LateJournal")
        plan = patch_plan(f.dir,"v1.2")
        @test_throws "journal changed" publish_patch!(plan;validate=rows->begin
            Ramure.write_journal(Ramure.journal(f.dir),Dict{String,Any}("complete"=>true))
            true
        end)
        @test isempty(Ramure.git(f.dir,"tag","--list","v1.2.1"))
        @test Ramure.TOML.parsefile(Ramure.journal(f.dir))["complete"]
    end
    mktempdir() do root
        f = _patch_test_repo(root,"LateTag")
        plan = patch_plan(f.dir,"v1.2";local_only=true)
        @test_throws "appeared after review" publish_patch!(plan;validate=rows->begin
            f.git("tag",plan.tag,plan.tip)
            true
        end)
        @test Ramure.git(f.dir,"rev-parse","refs/tags/v1.2.1") == f.tip
        @test !isfile(Ramure.journal(f.dir))
    end
end

@testset "Local patch publication defers an atomic verified push" begin
    mktempdir() do root
        f = _patch_test_repo(root,"Deferred")
        remote_refs = Ramure.git(f.origin,"show-ref")
        dev, main = Ramure.headref(f.dir,"dev"),Ramure.headref(f.dir,"main")
        missing = joinpath(root,"missing-origin.git")
        f.git("remote","set-url","origin",missing)
        plan = patch_plan(f.dir,"v1.2";local_only=true)
        result = publish_patch!(plan;validate=rows->begin
            @test rows == [Dict{String,String}("root"=>plan.root,"candidate"=>f.tip)]
            true
        end)
        @test result["complete"] && result["state"] == "local-only"
        @test result["name"] == plan.tag && result["package"] == "Deferred"
        @test Ramure.git(f.dir,"rev-parse","refs/tags/v1.2.1") == f.tip
        @test Ramure.git(f.dir,"cat-file","-t","refs/tags/v1.2.1") == "commit"
        @test Ramure.git(f.origin,"show-ref") == remote_refs
        @test Ramure.headref(f.dir,"dev") == dev && Ramure.headref(f.dir,"main") == main
        @test patch_plan(f.dir,"v1.2/dev";local_only=true).pin == plan.pin
        @test publish_patch!(plan;validate=Returns(true))["complete"]
        @test Ramure.git(f.origin,"show-ref") == remote_refs

        f.git("remote","set-url","origin",f.origin)
        deferred = patch_plan(f.dir,"v1.2.0";local_only=false)
        @test deferred.version == plan.version && deferred.tag == plan.tag
        @test deferred.local_tag == f.tip && deferred.remote_base == f.base
        @test deferred.pin != plan.pin
        sent = publish_patch!(deferred;validate=Returns(true))
        @test sent["complete"] && sent["state"] == "sent" && sent["remote_verified"]
        @test Ramure.headref(f.origin,"v1.2/dev") == f.tip
        @test Ramure.git(f.origin,"rev-parse","refs/tags/v1.2.1") == f.tip
        @test Ramure.git(f.origin,"cat-file","-t","refs/tags/v1.2.1") == "commit"
        @test Ramure.headref(f.origin,"dev") == dev && Ramure.headref(f.origin,"main") == main
        @test Ramure.headref(f.dir,"dev") == dev && Ramure.headref(f.dir,"main") == main

        write(f.file,replace(read(f.file,String),"1.2.1"=>"1.2.2"))
        f.git("commit","-qam","next patch")
        next_tip = Ramure.headref(f.dir,"v1.2/dev")
        @test_throws "base alias" patch_plan(f.dir,"v1.2.0";local_only=true)
        next = patch_plan(f.dir,"v1.2.1";local_only=true)
        @test next.version == v"1.2.2" && next.previous == v"1.2.1"
        @test next.base == f.tip && next.tip == next_tip
        @test next.functional_base == f.base
        @test patch_plan(f.dir,"v1.2";local_only=true) == next
    end
end

@testset "Interrupted atomic patch pushes retain a retryable journal" begin
    mktempdir() do root
        f = _patch_test_repo(root,"Retry")
        plan = patch_plan(f.dir,"v1.2")
        lock = joinpath(f.origin,"refs","tags","v1.2.1.lock")
        write(lock,"busy")
        try
            @test_throws "Patch push failed" publish_patch!(plan;validate=Returns(true))
        finally
            rm(lock)
        end
        @test Ramure.git(f.dir,"rev-parse","refs/tags/v1.2.1") == f.tip
        @test Ramure.headref(f.origin,"v1.2/dev") == f.base
        @test isempty(Ramure.git(f.origin,"tag","--list","v1.2.1"))
        data = Ramure.TOML.parsefile(Ramure.journal(f.dir))
        @test !data["complete"] && data["local"] && data["push_attempted"]
        @test !data["remote_verified"]
        @test data["pin"] == plan.pin && data["root"] == realpath(f.dir)
        @test data["state"] == "pushing"
        @test patch_plan(f.dir,"v1.2";local_only=false).pin == plan.pin
        result = publish_patch!(plan;validate=Returns(true))
        @test result["complete"] && result["remote_verified"]
        @test result["pin"] == plan.pin
        @test Ramure.headref(f.origin,"v1.2/dev") == f.tip
        @test Ramure.git(f.origin,"rev-parse","refs/tags/v1.2.1") == f.tip
        @test Ramure.git(f.dir,"cat-file","-t","refs/tags/v1.2.1") == "commit"
        @test Ramure.git(f.origin,"cat-file","-t","refs/tags/v1.2.1") == "commit"

        data = Ramure.TOML.parsefile(Ramure.journal(f.dir))
        data["complete"] = false
        data["state"] = "verified"
        Ramure.write_journal(Ramure.journal(f.dir),data)
        @test patch_plan(f.dir,"v1.2.0";local_only=false).pin == plan.pin
        @test publish_patch!(plan;validate=Returns(true))["complete"]
        @test Ramure.git(f.origin,"rev-parse","refs/tags/v1.2.1") == f.tip

        data["complete"] = false
        data["tag"] = "v9.9.9"
        Ramure.write_journal(Ramure.journal(f.dir),data)
        @test_throws "journal review changed" patch_plan(f.dir,"v1.2";local_only=false)
    end
end

@testset "Patch retry verifies an ambiguous atomic delivery without repushing" begin
    mktempdir() do root
        f = _patch_test_repo(root,"Ambiguous")
        plan = patch_plan(f.dir,"v1.2")
        lock = joinpath(f.origin,"refs","tags","v1.2.1.lock")
        write(lock,"busy")
        try
            @test_throws "Patch push failed" publish_patch!(plan;validate=Returns(true))
        finally
            rm(lock)
        end
        pending = Ramure.TOML.parsefile(Ramure.journal(f.dir))
        @test !pending["complete"] && pending["local"] && pending["push_attempted"]

        # Simulate a push whose refs reached origin before the client reported
        # failure. The retry must recognize this exact pair, not send it again.
        specs = [f.tip*":refs/heads/v1.2/dev",f.tip*":refs/tags/v1.2.1"]
        f.git("push","-q","--atomic","origin",specs...)
        retry = patch_plan(f.dir,"v1.2";local_only=false)
        @test retry.pin == plan.pin
        locks = [joinpath(f.origin,"refs","heads","v1.2","dev.lock"),lock]
        for path in locks
            mkpath(dirname(path))
            write(path,"busy")
        end
        try
            result = publish_patch!(retry;validate=Returns(true))
            @test result["complete"] && result["remote_verified"]
            @test result["pin"] == plan.pin
        finally
            foreach(rm,locks)
        end
        @test Ramure.headref(f.origin,"v1.2/dev") == f.tip
        @test Ramure.git(f.origin,"rev-parse","refs/tags/v1.2.1") == f.tip
    end
end

@testset "Patch tag delivery accepts an already remote candidate" begin
    mktempdir() do root
        f = _patch_test_repo(root,"Candidate")
        f.git("push","-q","origin",f.tip*":refs/heads/v1.2/dev")
        plan = patch_plan(f.dir,"v1.2")
        @test plan.remote_base == f.tip && plan.remote_tag == ""
        result = publish_patch!(plan;validate=Returns(true))
        @test result["complete"] && result["remote_verified"]
        @test result["pin"] == plan.pin
        @test Ramure.headref(f.origin,"v1.2/dev") == f.tip
        @test Ramure.git(f.origin,"rev-parse","refs/tags/v1.2.1") == f.tip
        @test Ramure.git(f.dir,"cat-file","-t","refs/tags/v1.2.1") == "commit"
        @test Ramure.git(f.origin,"cat-file","-t","refs/tags/v1.2.1") == "commit"
    end
end

@testset "Patch CI uses the maintenance candidate and remote lines stay pinned" begin
    mktempdir() do root
        f = _patch_test_repo(root,"CI")
        write(f.file,read(f.file,String)*"""
        [ramure.ci]
        provider = "github"
        workflow = "CI.yml"
        required_jobs = ["Linux"]
        """)
        f.git("commit","-qam","CI policy")
        tip = Ramure.headref(f.dir,"v1.2/dev")
        plan = patch_plan(f.dir,"v1.2")
        local_refs = Ramure.git(f.dir,"show-ref","--heads","--tags")
        remote_dev = Ramure.headref(f.origin,"dev")
        remote_main = Ramure.headref(f.origin,"main")
        @test_throws "github.com origin" publish_patch!(plan;validate=Returns(true))
        @test Ramure.git(f.dir,"show-ref","--heads","--tags") == local_refs
        @test isempty(Ramure.git(f.dir,"tag","--list","v1.2.1"))
        @test Ramure.headref(f.origin,"v1.2/dev") == tip
        @test isempty(Ramure.git(f.origin,"tag","--list","v1.2.1"))
        @test Ramure.headref(f.origin,"dev") == remote_dev
        @test Ramure.headref(f.origin,"main") == remote_main
        pending = Ramure.TOML.parsefile(Ramure.journal(f.dir))
        @test !pending["complete"] && !pending["local"]
        @test pending["ci_pending"] && !pending["ci_verified"]
        @test patch_plan(f.dir,"v1.2";local_only=false).pin == plan.pin
        @test_throws "github.com origin" publish_patch!(plan;validate=Returns(true))
        @test Ramure.TOML.parsefile(Ramure.journal(f.dir)) == pending
        @test Ramure.headref(f.origin,"v1.2/dev") == tip
        @test isempty(Ramure.git(f.origin,"tag","--list","v1.2.1"))
        github = merge(plan,(origin="https://github.com/example/CI.git",))
        function query(endpoint, jq, fields...)
            if endswith(endpoint,"/runs")
                @test endpoint == "repos/example/CI/actions/workflows/CI.yml/runs"
                @test "branch=v1.2/dev" in fields
                @test "head_sha=$tip" in fields
                @test "event=push" in fields
                return ["42\t$tip\tcompleted\tsuccess"]
            end
            @test endpoint == "repos/example/CI/actions/runs/42/jobs"
            return ["Linux\tcompleted\tsuccess"]
        end
        @test Ramure._patch_ci(github;query=query)
        @test_throws "No matching" Ramure._patch_ci(github;query=(args...)->String[])
        @test Ramure.git(f.dir,"show-ref","--heads","--tags") == local_refs
        @test Ramure.headref(f.origin,"v1.2/dev") == tip
        @test isempty(Ramure.git(f.origin,"tag","--list","v1.2.1"))
    end
    mktempdir() do root
        f = _patch_test_repo(root,"RemoteMain")
        plan = patch_plan(f.dir,"v1.2")
        previous = Ramure.git(f.dir,"rev-parse","main^")
        run(`git -C $(f.origin) update-ref refs/heads/main $previous`)
        @test_throws "Remote dev or main changed" publish_patch!(plan;validate=Returns(true))
        @test isempty(Ramure.git(f.dir,"tag","--list","v1.2.1"))
        @test !isfile(Ramure.journal(f.dir))
    end
end

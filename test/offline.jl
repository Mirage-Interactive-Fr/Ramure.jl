function offline_test_hook(f, repository, hook, target)
    mktempdir() do hooks
        path = joinpath(hooks, hook)
        write(path, "#!/bin/sh\nprintf concurrent > \"\$RAMURE_TEST_MARKER\"\n")
        chmod(path, 0o755)
        run(`git -C $repository config core.hooksPath $hooks`)
        try
            withenv(f, "RAMURE_TEST_MARKER"=>target)
        finally
            run(`git -C $repository config --unset core.hooksPath`)
        end
    end
    @test isfile(target) && read(target, String) == "concurrent"
    rm(target; force=true)
end

@testset "Offline single root seeds dev and integrates without an origin" begin
    mktempdir() do parent
        root = repo(parent, "Local")
        git(args...) = Ramure.git(root, args...)
        git("switch", "-q", "main")
        git("branch", "-D", "dev")
        git("remote", "remove", "origin")
        main = Ramure.headref(root, "main")
        @test isempty(git("remote"))
        @test_throws ArgumentError Ramure.offline_plan(root, "local", :integrate)

        refs = git("show-ref")
        plan = Ramure.offline_plan(root, "local", :checkout)
        @test plan.members == [realpath(root)]
        @test plan.mode === :checkout
        @test only(plan.rows)["base"] == main
        @test only(plan.rows)["tip"] == main
        @test only(plan.rows)["seed"] == "dev"
        @test only(plan.rows)["action"] == "create"
        @test plan.pin == Ramure.offline_plan(root, "local", :checkout).pin
        @test git("show-ref") == refs
        @test isempty(git("branch", "--list", "dev"))
        @test isempty(git("branch", "--list", "feature/local"))

        result = Ramure.offline_apply!(plan)
        @test result["complete"]
        @test Ramure.headref(root, "dev") == main
        @test Ramure.headref(root, "feature/local") == main
        @test Ramure.inspect_repo(root).branch == "feature/local"
        @test isempty(git("remote"))
        @test Ramure.operation_status(root)["offline"] === true

        write(joinpath(root, "keep"), "user file")
        @test_throws ArgumentError Ramure.offline_plan(root, "other", :checkout)
        @test read(joinpath(root, "keep"), String) == "user file"
        rm(joinpath(root, "keep"))

        write(joinpath(root, "play.jl"), "42")
        git("add", "play.jl")
        git("commit", "-qm", "feature change")
        tip = Ramure.headref(root, "feature/local")
        integration = Ramure.offline_plan(root, "local", :integrate)
        @test only(integration.rows)["base"] == main
        @test only(integration.rows)["tip"] == tip
        @test_throws ArgumentError Ramure.offline_apply!(integration)
        @test Ramure.headref(root, "dev") == main

        calls = Ref(0)
        applied = Ramure.offline_apply!(integration; validate=rows -> begin
            calls[] = calls[] + 1
            row = only(rows)
            @test row["root"] == realpath(root)
            @test row["base"] == main
            @test row["tip"] == tip
            @test rows isa Vector{Dict{String,String}}
            @test haskey(row, "candidate")
            @test occursin(r"^[0-9a-f]{40}$|^[0-9a-f]{64}$", row["candidate"])
            # The callback receives a copy, not the rows used for the update.
            rows[1]["tip"] = "callback mutation"
            true
        end)
        @test calls[] == 1
        candidate = only(applied["rows"])["candidate"]
        @test Ramure.headref(root, "dev") == candidate
        @test Ramure.headref(root, "main") == main
        @test Ramure.headref(root, "feature/local") == tip
        @test git("show", "-s", "--format=%P", "dev") == "$main $tip"
        @test Ramure.inspect_repo(root).branch == "feature/local"
        @test Ramure.offline_apply!(integration; validate=Returns(true))["complete"]
        @test calls[] == 1
        @test Ramure.offline_plan(root, "local", :integrate).pin == integration.pin

        # A completed review does not prevent a later, newly reviewed operation.
        next_checkout = Ramure.offline_plan(root, "next", :checkout)
        Ramure.offline_apply!(next_checkout)
        write(joinpath(root, "play.jl"), "43")
        git("commit", "-qam", "another change")
        next_tip = Ramure.headref(root, "feature/next")
        next_plan = Ramure.offline_plan(root, "next", :integrate)
        @test next_plan.pin != integration.pin
        next_result = Ramure.offline_apply!(next_plan; validate=Returns(true))
        candidate = only(next_result["rows"])["candidate"]
        next_base = only(next_result["rows"])["base"]
        @test Ramure.headref(root, "dev") == candidate
        @test Ramure.headref(root, "feature/next") == next_tip
        @test git("show", "-s", "--format=%P", "dev") == "$next_base $next_tip"

        # The offline operation leaves an ordinary local dev branch that can be
        # pushed later, explicitly and independently, to a local bare repository.
        origin = joinpath(parent, "origin.git")
        run(`git clone -q --bare $root $origin`)
        git("remote", "add", "origin", origin)
        run(`git -C $root push -q origin dev`)
        @test Ramure.headref(origin, "dev") == candidate
        @test Ramure.headref(origin, "main") == main
    end
end

@testset "Offline configured groups are ordered and recover stored progress" begin
    mktempdir() do root
        a = repo(root, "A")
        b = repo(root, "B")
        paths = [a, b]
        for path in paths
            run(`git -C $path remote remove origin`)
        end
        config = joinpath(root, "Project.toml")
        original = """
        [ramure.repositories.A]
        path = "A"
        [ramure.repositories.B]
        path = "B"
        [ramure.features.nav]
        members = ["B", "A"]
        [ramure.features.nav.depends_on]
        B = ["A"]
        """
        write(config, original)
        before = [Ramure.git(path, "show-ref") for path in paths]
        checkout = Ramure.offline_plan(root, "nav", :checkout)
        @test checkout.members == realpath.(paths)
        @test [row["root"] for row in checkout.rows] == realpath.(paths)
        @test checkout.pin == Ramure.offline_plan(root, "nav", :checkout).pin
        @test [Ramure.git(path, "show-ref") for path in paths] == before
        @test_throws ArgumentError Ramure.offline_plan(root, "nav", :publish)
        @test_throws ArgumentError Ramure.offline_plan(root, "feature/nav", :checkout)

        # Changing a configured path invalidates the whole plan before applying it.
        write(config, replace(original, "path = \"B\""=>"path = \"A\""))
        @test_throws ArgumentError Ramure.offline_apply!(checkout)
        @test [Ramure.git(path, "show-ref") for path in paths] == before
        write(config, original)

        Ramure.offline_apply!(checkout)
        bases = [Ramure.headref(path, "dev") for path in paths]
        mains = [Ramure.headref(path, "main") for path in paths]
        for path in paths
            @test Ramure.inspect_repo(path).branch == "feature/nav"
            @test Ramure.headref(path, "feature/nav") == Ramure.headref(path, "dev")
            @test isempty(Ramure.git(path, "remote"))
            write(joinpath(path, "play.jl"), "42")
            run(`git -C $path add play.jl`)
            run(`git -C $path commit -qm change`)
        end
        tips = [Ramure.headref(path, "feature/nav") for path in paths]
        integration = Ramure.offline_plan(root, "nav", :integrate)
        @test [row["base"] for row in integration.rows] == bases
        @test [row["tip"] for row in integration.rows] == tips
        @test_throws ArgumentError Ramure.offline_apply!(integration; validate=Returns(false))
        @test [Ramure.headref(path, "dev") for path in paths] == bases
        @test Ramure.operation_status(a)["mode"] == "offline-checkout"

        # The second repository's ref hook dirties the first after both local
        # updates. The journal remains pending; removing only the test marker
        # and repeating the public call must finish without rerunning validation.
        marker = joinpath(a, "concurrent")
        offline_test_hook(b, "reference-transaction", marker) do
            @test_throws "Dirty checkout" Ramure.offline_apply!(integration; validate=Returns(true))
            @test !Ramure.operation_status(a)["complete"]
        end
        recovered = Ramure.offline_plan(root, "nav", :integrate)
        @test recovered.pin == integration.pin
        result = Ramure.offline_apply!(recovered)
        @test result["complete"]
        @test Ramure.operation_status(a)["complete"]
        @test !ispath(Ramure.participant_file(Ramure.common_dir(b)))
        for (i, path) in enumerate(paths)
            row = result["rows"][i]
            @test Ramure.headref(path, "dev") == row["candidate"]
            @test Ramure.headref(path, "feature/nav") == tips[i]
            @test Ramure.headref(path, "main") == mains[i]
            @test Ramure.git(path, "show", "-s", "--format=%P", "dev") == "$(bases[i]) $(tips[i])"
            @test isempty(Ramure.git(path, "remote"))
        end
        @test Ramure.offline_apply!(recovered)["complete"]
    end
end

@testset "Offline safety checks never reset stale or occupied paths" begin
    mktempdir() do parent
        root = repo(parent, "Safe")
        git(args...) = Ramure.git(root, args...)
        git("remote", "remove", "origin")
        plan = Ramure.offline_plan(root, "safe", :checkout)
        base = Ramure.headref(root, "dev")
        write(joinpath(root, "keep"), "preserve")
        @test_throws ArgumentError Ramure.offline_apply!(plan)
        @test read(joinpath(root, "keep"), String) == "preserve"
        @test Ramure.headref(root, "dev") == base
        @test isempty(git("branch", "--list", "feature/safe"))
        rm(joinpath(root, "keep"))

        git("commit", "--allow-empty", "-qm", "independent move")
        moved = Ramure.headref(root, "dev")
        @test_throws ArgumentError Ramure.offline_apply!(plan)
        @test Ramure.headref(root, "dev") == moved
        @test isempty(git("branch", "--list", "feature/safe"))

        git("branch", "feature/safe", "dev")
        other = joinpath(parent, "occupied")
        git("worktree", "add", "-q", other, "feature/safe")
        @test_throws ArgumentError Ramure.offline_plan(root, "safe", :checkout)
        git("worktree", "remove", other)
        write(joinpath(root, "untracked"), "still preserve")
        @test_throws ArgumentError Ramure.offline_plan(root, "safe", :checkout)
        @test read(joinpath(root, "untracked"), String) == "still preserve"
        rm(joinpath(root, "untracked"))
    end
end

@testset "Offline integration refuses a stale integration base" begin
    mktempdir() do parent
        root = repo(parent, "Stale")
        git(args...) = Ramure.git(root, args...)
        git("remote", "remove", "origin")
        git("switch", "-qc", "feature/stale")
        write(joinpath(root, "play.jl"), "42")
        git("commit", "-qam", "first change")
        write(joinpath(root, "play.jl"), "43")
        git("commit", "-qam", "second change")
        tip = Ramure.headref(root, "feature/stale")
        plan = Ramure.offline_plan(root, "stale", :integrate)
        base = only(plan.rows)["base"]
        @test base == Ramure.headref(root, "dev")
        @test only(plan.rows)["tip"] == tip
        @test only(plan.rows)["action"] == "current"

        # Move dev onto the first feature commit, behind the reviewed plan's back.
        git("update-ref", "refs/heads/dev", "feature/stale~1")
        moved = Ramure.headref(root, "dev")
        @test moved != base
        @test_throws ArgumentError Ramure.offline_apply!(plan; validate=Returns(true))
        @test Ramure.headref(root, "dev") == moved
        @test Ramure.headref(root, "feature/stale") == tip
        @test Ramure.inspect_repo(root).branch == "feature/stale"
        @test !isfile(Ramure.journal(root))
    end
end

@testset "Offline seed refuses to replace an appearing dev ref" begin
    mktempdir() do parent
        root = repo(parent, "SeedRace")
        git(args...) = Ramure.git(root, args...)
        git("switch", "-q", "main")
        git("branch", "-D", "dev")
        git("remote", "remove", "origin")
        plan = Ramure.offline_plan(root, "seed", :checkout)
        git("commit", "--allow-empty", "-qm", "independent main")
        git("branch", "dev", "main")
        moved = Ramure.headref(root, "main")
        @test_throws ArgumentError Ramure.offline_apply!(plan)
        @test Ramure.headref(root, "dev") == moved
        @test Ramure.headref(root, "main") == moved
        @test isempty(git("branch", "--list", "feature/seed"))
    end
end

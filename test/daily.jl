using Test, Ramure

@testset "Local members select features or the current repository" begin
    mktempdir() do root
        a = repo(root, "A")
        b = repo(root, "B")
        @test Ramure.local_members(a, nothing) == [realpath(a) => "https://example.invalid/A"]
        @test Ramure.local_members(a) == Ramure.local_members(a, nothing)
        c = repo(root, "C")
        run(`git -C $c remote remove origin`)
        @test Ramure.local_members(c, nothing) == [realpath(c) => ""]
        @test_throws ArgumentError Ramure.local_members(root, nothing)
        @test_throws ArgumentError Ramure.local_members(root, 42)
        write(joinpath(root, "Project.toml"), """
        [ramure.repositories.A]
        path = "A"
        [ramure.repositories.B]
        path = "B"
        origin = "https://example.invalid/B"
        [ramure.features.nav]
        members = ["B", "A"]
        [ramure.features.nav.depends_on]
        B = ["A"]
        """)
        @test Ramure.local_members(root, "nav") ==
            [realpath(a) => "", realpath(b) => "https://example.invalid/B"]
        @test_throws ArgumentError Ramure.local_members(root, "other")
    end
end

@testset "Workspace status is local and offline" begin
    mktempdir() do root
        a = repo(root, "A")
        row = only(Ramure.workspace_status(a))
        @test row.path == realpath(a)
        @test row.branch == "dev"
        @test !row.dirty
        @test row.ahead == 0 && row.behind == 0
        @test row.origin == "https://example.invalid/A"
        @test isempty(row.staged)
        @test row.head == Ramure.headref(a, "dev")

        write(joinpath(a, "play.jl"), "42")
        run(`git -C $a add play.jl`)
        write(joinpath(a, "notes"), "keep")
        row = only(Ramure.workspace_status(a))
        @test row.dirty
        @test row.staged == ["play.jl"]

        run(`git -C $a commit -qm change`)
        row = only(Ramure.workspace_status(a))
        @test row.ahead == 1 && row.behind == 0
        @test row.head == Ramure.headref(a, "dev")

        b = repo(root, "B")
        base = Ramure.headref(b, "dev")
        run(`git -C $b commit --allow-empty -qm incoming`)
        tip = Ramure.headref(b, "dev")
        run(`git -C $b update-ref refs/remotes/origin/dev $tip`)
        run(`git -C $b update-ref refs/heads/dev $base`)
        row = only(Ramure.workspace_status(b))
        @test row.ahead == 0 && row.behind == 1
        run(`git -C $b commit --allow-empty -qm local`)
        row = only(Ramure.workspace_status(b))
        @test row.ahead == 1 && row.behind == 1

        c = repo(root, "C")
        run(`git -C $c remote remove origin`)
        row = only(Ramure.workspace_status(c))
        @test row.origin == ""
        @test row.ahead == 0 && row.behind == 0

        unborn = mkdir(joinpath(root, "U"))
        run(`git init -q -b dev $unborn`)
        write(joinpath(unborn, "file.jl"), "1")
        row = only(Ramure.workspace_status(unborn))
        @test row.head == ""
        @test row.branch == "dev"
        @test row.dirty
        @test isempty(row.staged)
        @test row.origin == ""
        @test row.ahead == 0 && row.behind == 0
        run(`git -C $unborn add file.jl`)
        @test only(Ramure.workspace_status(unborn)).staged == ["file.jl"]

        run(`git -C $a switch -q --detach`)
        @test only(Ramure.workspace_status(a)).branch == ""
        run(`git -C $a switch -q dev`)

        write(joinpath(root, "Project.toml"), """
        [ramure.repositories.A]
        path = "A"
        origin = "https://example.invalid/A"
        [ramure.repositories.B]
        path = "B"
        origin = "https://example.invalid/B"
        [ramure.features.nav]
        members = ["A", "B"]
        """)
        rows = Ramure.workspace_status(root, "nav")
        @test [r.path for r in rows] == [realpath(a), realpath(b)]
    end
end

@testset "Commit plans list staged paths and skip empty repositories" begin
    mktempdir() do root
        a = repo(root, "A")
        b = repo(root, "B")
        write(joinpath(root, "Project.toml"), """
        [ramure.repositories.A]
        path = "A"
        origin = "https://example.invalid/A"
        [ramure.repositories.B]
        path = "B"
        origin = "https://example.invalid/B"
        [ramure.features.nav]
        members = ["A", "B"]
        """)
        refs = Ramure.git(a, "show-ref")
        plan = Ramure.commit_plan(root, "nav", "daily work")
        @test length(plan.rows) == 2
        @test all(row -> row.state === :empty, plan.rows)
        @test all(row -> isempty(row.staged) && isempty(row.files), plan.rows)
        @test plan.pin == Ramure.commit_plan(root, "nav", "daily work").pin
        @test plan.pin != Ramure.commit_plan(root, "nav", "other message").pin
        @test Ramure.git(a, "show-ref") == refs

        write(joinpath(a, "play.jl"), "42")
        run(`git -C $a add play.jl`)
        plan = Ramure.commit_plan(root, "nav", "daily work")
        @test [row.state for row in plan.rows] == [:staged, :empty]
        row = plan.rows[1]
        @test row.path == realpath(a)
        @test row.root == realpath(a)
        @test row.branch == "dev"
        @test row.head == Ramure.headref(a, "dev")
        @test row.staged == ["play.jl"]
        @test row.files == ["play.jl"]
        @test row.origin == "https://example.invalid/A"
        @test row.commit === nothing
        @test plan.rows[2].path == realpath(b)

        single = Ramure.commit_plan(a, nothing, "solo")
        @test length(single.rows) == 1
        @test only(single.rows).staged == ["play.jl"]
        @test only(single.rows).origin == "https://example.invalid/A"

        @test_throws ArgumentError Ramure.commit_plan(root, "nav", "")
        @test_throws ArgumentError Ramure.commit_plan(root, "nav", "   ")
        @test_throws ArgumentError Ramure.commit_plan(root, "missing", "msg")

        write(joinpath(a, "extra.jl"), "x")
        run(`git -C $a add extra.jl`)
        @test Ramure.commit_plan(root, "nav", "daily work").pin != plan.pin
    end
end

@testset "Commit plans refuse conflicts and partially staged paths" begin
    mktempdir() do root
        a = repo(root, "A")
        write(joinpath(a, "play.jl"), "42")
        run(`git -C $a add play.jl`)
        write(joinpath(a, "play.jl"), "43")
        @test_throws ArgumentError Ramure.commit_plan(a, nothing, "msg")
        run(`git -C $a reset -q`)
        run(`git -C $a checkout -- play.jl`)
        @test !Ramure.inspect_repo(a).dirty

        base = Ramure.headref(a, "dev")
        run(`git -C $a switch -qc feature/conflict`)
        write(joinpath(a, "play.jl"), "theirs")
        run(`git -C $a commit -qam theirs`)
        run(`git -C $a switch -q dev`)
        write(joinpath(a, "play.jl"), "ours")
        run(`git -C $a commit -qam ours`)
        run(pipeline(ignorestatus(`git -C $a merge --no-edit feature/conflict`);
                     stdout=devnull, stderr=devnull))
        @test !isempty(Ramure.git(a, "ls-files", "-u"))
        @test_throws ArgumentError Ramure.commit_plan(a, nothing, "msg")
        row = only(Ramure.workspace_status(a))
        @test row.dirty
        @test row.staged == ["play.jl"]

        rm(joinpath(Ramure.common_dir(a), "MERGE_HEAD"))
        @test_throws ArgumentError Ramure.commit_plan(a, nothing, "msg")
        run(`git -C $a reset -q --hard HEAD`)
        @test !Ramure.inspect_repo(a).dirty
        @test Ramure.headref(a, "dev") != base
    end
end

@testset "Commit groups commit staged paths only and keep durable receipts" begin
    mktempdir() do root
        a = repo(root, "A")
        b = repo(root, "B")
        c = repo(root, "C")
        write(joinpath(root, "Project.toml"), """
        [ramure.repositories.A]
        path = "A"
        origin = "https://example.invalid/A"
        [ramure.repositories.B]
        path = "B"
        origin = "https://example.invalid/B"
        [ramure.repositories.C]
        path = "C"
        origin = "https://example.invalid/C"
        [ramure.features.nav]
        members = ["A", "B", "C"]
        """)
        write(joinpath(a, "play.jl"), "42")
        run(`git -C $a add play.jl`)
        write(joinpath(a, "notes"), "keep")
        original = read(joinpath(b, "Project.toml"), String)
        write(joinpath(b, "Project.toml"), original * "# local edit\n")
        write(joinpath(b, "extra.jl"), "x")
        run(`git -C $b add extra.jl`)
        before_a = Ramure.headref(a, "dev")
        before_b = Ramure.headref(b, "dev")
        before_c = Ramure.headref(c, "dev")
        plan = Ramure.commit_plan(root, "nav", "daily work")
        @test [row.state for row in plan.rows] == [:staged, :staged, :empty]

        result = Ramure.commit_group!(plan)
        @test result.pin == plan.pin
        @test [row.state for row in result.rows] == [:committed, :committed, :empty]
        @test result.rows[1].commit == Ramure.headref(a, "dev")
        @test result.rows[2].commit == Ramure.headref(b, "dev")
        @test Ramure.headref(c, "dev") == before_c
        @test Ramure.git(a, "rev-list", "--count", "$before_a..HEAD") == "1"
        @test Ramure.git(a, "show", "-s", "--format=%P", "HEAD") == before_a
        @test Ramure.git(a, "show", "-s", "--format=%s", "HEAD") == "daily work"
        @test Ramure.git(b, "rev-list", "--count", "$before_b..HEAD") == "1"

        @test read(joinpath(a, "notes"), String) == "keep"
        @test read(joinpath(a, "play.jl"), String) == "42"
        @test isempty(Ramure.git(a, "diff", "--name-only"))
        @test read(joinpath(b, "Project.toml"), String) == original * "# local edit\n"
        @test Ramure.git(b, "diff", "--name-only") == "Project.toml"
        @test Ramure.inspect_repo(b).dirty
        @test isempty(Ramure.git(a, "diff", "--cached", "--name-only"))

        receipt = joinpath(Ramure.common_dir(a), "ramure-commit.toml")
        @test isfile(receipt)
        data = Ramure.TOML.parsefile(receipt)
        @test data["pin"] == plan.pin
        @test data["complete"] == true
        @test data["commit"] == Ramure.headref(a, "dev")
        @test data["head"] == before_a
        @test data["path"] == realpath(a)
        @test data["branch"] == "dev"
        @test data["staged"] == ["play.jl"]
        @test !isfile(joinpath(Ramure.common_dir(c), "ramure-commit.toml"))

        again = Ramure.commit_group!(plan)
        @test [row.state for row in again.rows] == [:existing, :existing, :empty]
        @test Ramure.git(a, "rev-list", "--count", "$before_a..HEAD") == "1"
        @test Ramure.git(b, "rev-list", "--count", "$before_b..HEAD") == "1"

        fresh = Ramure.commit_plan(root, "nav", "daily work")
        @test all(row -> row.state === :empty, fresh.rows)
        @test all(row -> row.state === :empty, Ramure.commit_group!(fresh).rows)
    end
end

@testset "Commit groups recheck the index, HEAD and branch before committing" begin
    mktempdir() do root
        a = repo(root, "A")
        write(joinpath(a, "play.jl"), "42")
        run(`git -C $a add play.jl`)
        plan = Ramure.commit_plan(a, nothing, "msg")
        head = Ramure.headref(a, "dev")

        write(joinpath(a, "extra.jl"), "x")
        run(`git -C $a add extra.jl`)
        @test_throws ArgumentError Ramure.commit_group!(plan)
        @test Ramure.headref(a, "dev") == head
        run(`git -C $a reset -q`)

        write(joinpath(a, "play.jl"), "manual")
        run(`git -C $a commit -qam manual`)
        @test_throws ArgumentError Ramure.commit_group!(plan)
        run(`git -C $a reset -q --hard "HEAD~1"`)

        run(`git -C $a switch -qc other`)
        @test_throws ArgumentError Ramure.commit_group!(plan)
        run(`git -C $a switch -q dev`)
        @test Ramure.headref(a, "dev") == head

        @test_throws ArgumentError Ramure.commit_group!((; root=realpath(a), pin="0"))
    end
end

@testset "Commit groups refuse changed membership" begin
    mktempdir() do root
        a = repo(root, "A")
        b = repo(root, "B")
        write(joinpath(root, "Project.toml"), """
        [ramure.repositories.A]
        path = "A"
        origin = "https://example.invalid/A"
        [ramure.features.nav]
        members = ["A"]
        """)
        write(joinpath(a, "play.jl"), "42")
        run(`git -C $a add play.jl`)
        plan = Ramure.commit_plan(root, "nav", "msg")
        write(joinpath(root, "Project.toml"), """
        [ramure.repositories.A]
        path = "A"
        origin = "https://example.invalid/A"
        [ramure.repositories.B]
        path = "B"
        origin = "https://example.invalid/B"
        [ramure.features.nav]
        members = ["A", "B"]
        """)
        @test_throws ArgumentError Ramure.commit_group!(plan)
        @test Ramure.headref(a, "dev") == plan.rows[1].head
        @test Ramure.headref(b, "dev") == Ramure.headref(b, "main")
    end
end

@testset "Hook failures propagate and retries resume from receipts" begin
    mktempdir() do root
        a = repo(root, "A")
        b = repo(root, "B")
        write(joinpath(root, "Project.toml"), """
        [ramure.repositories.A]
        path = "A"
        origin = "https://example.invalid/A"
        [ramure.repositories.B]
        path = "B"
        origin = "https://example.invalid/B"
        [ramure.features.nav]
        members = ["A", "B"]
        """)
        for path in (a, b)
            write(joinpath(path, "play.jl"), "42")
            run(`git -C $path add play.jl`)
        end
        plan = Ramure.commit_plan(root, "nav", "daily work")
        before_a = Ramure.headref(a, "dev")
        before_b = Ramure.headref(b, "dev")
        mktempdir() do hooks
            hook = joinpath(hooks, "pre-commit")
            write(hook, "#!/bin/sh\nexit 1\n")
            chmod(hook, 0o755)
            run(`git -C $b config core.hooksPath $hooks`)
            try
                @test_throws ProcessFailedException Ramure.commit_group!(plan)
                @test Ramure.headref(a, "dev") != before_a
                @test Ramure.headref(b, "dev") == before_b
                @test isfile(joinpath(Ramure.common_dir(a), "ramure-commit.toml"))
                @test !isfile(joinpath(Ramure.common_dir(b), "ramure-commit.toml"))

                write(hook, "#!/bin/sh\nexit 0\n")
                result = Ramure.commit_group!(plan)
                @test [row.state for row in result.rows] == [:existing, :committed]
                @test Ramure.git(a, "rev-list", "--count", "$before_a..HEAD") == "1"
                @test Ramure.git(b, "rev-list", "--count", "$before_b..HEAD") == "1"
                @test Ramure.headref(b, "dev") == result.rows[2].commit
                @test Ramure.git(b, "show", "-s", "--format=%s", "HEAD") == "daily work"
            finally
                run(`git -C $b config --unset core.hooksPath`)
            end
        end
    end
end

@testset "A commit that landed before a failure is reconciled on retry" begin
    mktempdir() do root
        a = repo(root, "A")
        write(joinpath(a, "play.jl"), "42")
        run(`git -C $a add play.jl`)
        plan = Ramure.commit_plan(a, nothing, "daily work")
        before = Ramure.headref(a, "dev")
        run(`git -C $a commit -q -m "daily work"`)
        landed = Ramure.headref(a, "dev")
        @test landed != before
        @test !isfile(joinpath(Ramure.common_dir(a), "ramure-commit.toml"))

        result = Ramure.commit_group!(plan)
        @test only(result.rows).state === :existing
        @test only(result.rows).commit == landed
        @test Ramure.headref(a, "dev") == landed
        @test Ramure.git(a, "rev-list", "--count", "$before..HEAD") == "1"
        data = Ramure.TOML.parsefile(joinpath(Ramure.common_dir(a), "ramure-commit.toml"))
        @test data["commit"] == landed
        @test only(Ramure.commit_group!(plan).rows).state === :existing
    end
end

@testset "Receipts refuse rewritten history and yield to newer plans" begin
    mktempdir() do root
        a = repo(root, "A")
        write(joinpath(a, "play.jl"), "42")
        run(`git -C $a add play.jl`)
        plan = Ramure.commit_plan(a, nothing, "first")
        before = Ramure.headref(a, "dev")
        Ramure.commit_group!(plan)
        landed = Ramure.headref(a, "dev")
        receipt = joinpath(Ramure.common_dir(a), "ramure-commit.toml")
        @test isfile(receipt)

        run(`git -C $a reset -q --hard "HEAD~1"`)
        @test Ramure.headref(a, "dev") == before
        @test_throws ArgumentError Ramure.commit_group!(plan)
        run(`git -C $a reset -q --hard $landed`)

        write(joinpath(a, "play.jl"), "43")
        run(`git -C $a add play.jl`)
        second = Ramure.commit_plan(a, nothing, "second")
        @test second.pin != plan.pin
        result = Ramure.commit_group!(second)
        @test only(result.rows).state === :committed
        data = Ramure.TOML.parsefile(receipt)
        @test data["pin"] == second.pin
        @test data["message"] == "second"
    end
end

@testset "First commit on an unborn branch" begin
    mktempdir() do root
        dir = mkdir(joinpath(root, "U"))
        run(`git init -q -b dev $dir`)
        run(`git -C $dir config user.name "Ramure Tests"`)
        run(`git -C $dir config user.email "test@example.invalid"`)
        run(`git -C $dir config commit.gpgsign false`)
        write(joinpath(dir, "file.jl"), "1")
        run(`git -C $dir add file.jl`)
        plan = Ramure.commit_plan(dir, nothing, "initial")
        row = only(plan.rows)
        @test row.head == ""
        @test row.branch == "dev"
        @test row.origin == ""
        @test row.staged == ["file.jl"]
        @test row.state === :staged

        result = Ramure.commit_group!(plan)
        @test only(result.rows).state === :committed
        head = Ramure.headref(dir, "dev")
        @test only(result.rows).commit == head
        @test Ramure.git(dir, "show", "-s", "--format=%P", head) == ""
        @test Ramure.git(dir, "show", "-s", "--format=%s", head) == "initial"
        @test read(joinpath(dir, "file.jl"), String) == "1"
        @test only(Ramure.workspace_status(dir)).head == head
    end
end

@testset "Commit plans refuse duplicate and non-root members" begin
    mktempdir() do root
        a = repo(root, "A")
        mkdir(joinpath(a, "sub"))
        write(joinpath(root, "Project.toml"), """
        [ramure.repositories.A]
        path = "A"
        origin = "https://example.invalid/A"
        [ramure.repositories.Again]
        path = "A"
        origin = "https://example.invalid/A"
        [ramure.repositories.Sub]
        path = "A/sub"
        origin = "https://example.invalid/A"
        [ramure.features.dup]
        members = ["A", "Again"]
        [ramure.features.nested]
        members = ["Sub"]
        """)
        @test_throws ArgumentError Ramure.commit_plan(root, "dup", "msg")
        @test_throws ArgumentError Ramure.commit_plan(root, "nested", "msg")
        @test_throws ArgumentError Ramure.workspace_status(root, "nested")
    end
end

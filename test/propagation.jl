function _prop_test_git(root, args...)
    run(`git -C $root $args`)
end

function _prop_test_output(root, args...)
    chomp(read(`git -C $root $args`, String))
end

function _prop_test_success(root, args...)
    success(pipeline(`git -C $root $args`; stdout=devnull, stderr=devnull))
end

function _prop_test_file(root, rev, path)
    read(`git -C $root show $(rev * ":" * path)`, String)
end

function _prop_test_commit(root, message)
    _prop_test_git(root, "add", ".")
    _prop_test_git(root, "commit", "-qm", message)
    _prop_test_output(root, "rev-parse", "HEAD")
end

function _prop_test_fixture(parent, name="Library"; project_change=false)
    root = repo(parent, name)
    initial = _prop_test_output(root, "rev-parse", "HEAD")
    project = read(joinpath(root, "Project.toml"), String)
    for branch in ("v1.2/dev", "v1.3/dev")
        _prop_test_git(root, "branch", branch, initial)
    end

    _prop_test_git(root, "switch", "-q", "v1.3/dev")
    write(joinpath(root, "target.txt"), "target\n")
    target_base = _prop_test_commit(root, "target baseline")

    _prop_test_git(root, "switch", "-q", "v1.2/dev")
    write(joinpath(root, "source.txt"), "source\n")
    source_base = _prop_test_commit(root, "source baseline")

    _prop_test_git(root, "switch", "-qc", "hotfix/overflow")
    write(joinpath(root, "play.jl"), "answer() = 42\n")
    write(joinpath(root, "fix.txt"), "logical correction\n")
    _prop_test_commit(root, "correct overflow")
    if project_change
        write(joinpath(root, "Project.toml"), replace(project, "0.5.2"=>"9.9.9"))
        _prop_test_commit(root, "release metadata")
    end
    hotfix = _prop_test_output(root, "rev-parse", "HEAD")

    _prop_test_git(root, "switch", "-q", "v1.2/dev")
    message = "Integrate hotfix/overflow into v1.2/dev\n\n" *
              "Ramure-Work: hotfix/overflow\nRamure-Target: v1.2/dev"
    _prop_test_git(root, "merge", "--no-ff", "-qm", message, "hotfix/overflow")
    source_merge = _prop_test_output(root, "rev-parse", "HEAD")
    return (; root=root, initial=initial, project=project, target_base=target_base,
            source_base=source_base, hotfix=hotfix, source_merge=source_merge)
end

@testset "propagation applies exact candidates without merging hotfix history" begin
    mktempdir() do parent
        fixture = _prop_test_fixture(parent)
        root = fixture.root
        # Reachability through a second ref must not make one merge ambiguous.
        _prop_test_git(root, "branch", "source-copy", fixture.source_merge)
        branches = ("v1.2/dev", "v1.3/dev", "dev", "hotfix/overflow", "source-copy")
        before_refs = Dict(branch=>Ramure.headref(root, branch) for branch in branches)
        before_repo = Ramure.inspect_repo(root)
        plan = Ramure.propagation_plan(root, "overflow", ["1.3", "dev"])
        @test length(plan.rows) == 2
        @test [row["target"] for row in plan.rows] == ["v1.3/dev", "dev"]
        @test [row["target_label"] for row in plan.rows] == ["1.3", "dev"]
        @test all(row->row["root"] == realpath(root), plan.rows)
        @test all(row->row["source"] == fixture.source_merge, plan.rows)
        @test all(row->row["source_base"] == fixture.source_base, plan.rows)
        @test all(row->row["tip"] == fixture.hotfix, plan.rows)
        @test all(row->row["action"] == "propagate", plan.rows)
        @test all(row->row["status"] == "ready", plan.rows)
        @test Dict(branch=>Ramure.headref(root, branch) for branch in branches) == before_refs
        @test Ramure.inspect_repo(root) == before_repo

        for row in plan.rows
            @test _prop_test_output(root, "show", "-s", "--format=%P", row["candidate"]) == row["base"]
            @test _prop_test_output(root, "rev-parse", row["candidate"] * "^{tree}") == row["tree"]
            @test _prop_test_file(root, row["candidate"], "play.jl") == "answer() = 42\n"
            @test _prop_test_file(root, row["candidate"], "fix.txt") == "logical correction\n"
            @test _prop_test_file(root, row["candidate"], "Project.toml") == fixture.project
            # The source-only baseline file is not part of the net hotfix delta.
            @test !_prop_test_success(root, "cat-file", "-e", row["candidate"] * ":source.txt")
            @test !_prop_test_success(root, "merge-base", "--is-ancestor",
                                      fixture.hotfix, row["candidate"])
            message = _prop_test_output(root, "show", "-s", "--format=%B", row["candidate"])
            @test occursin("Ramure-Propagation: overflow", message)
            @test occursin("Ramure-Source: $(fixture.source_merge)", message)
            @test occursin("Ramure-Target: $(row["target"])", message)
        end
        @test _prop_test_file(root, first(plan.rows)["candidate"], "target.txt") == "target\n"

        seen = Ref{Any}(nothing)
        result = Ramure.propagate!(plan; validate=rows->begin
            seen[] = deepcopy(rows)
            length(rows) == 2 && all(row->haskey(row, "root") && haskey(row, "candidate"), rows)
        end)
        @test result.complete === true
        @test result.pin == plan.pin
        @test seen[] !== nothing
        @test all(row->row["state"] == "done", result.rows)
        @test all(row->row["status"] == "applied", result.rows)
        for row in plan.rows
            @test Ramure.headref(root, row["target"]) == row["candidate"]
            @test _prop_test_output(root, "show", "-s", "--format=%P", row["candidate"]) == row["base"]
        end
        @test Ramure.headref(root, "hotfix/overflow") == fixture.hotfix
        @test Ramure.headref(root, "v1.2/dev") == fixture.source_merge
        @test Ramure.inspect_repo(root) == before_repo

        # Both the original plan and a freshly planned completed row are no-ops.
        @test Ramure.propagate!(plan; validate=Returns(true)).complete
        again = Ramure.propagation_plan(root, "overflow", ["1.3", "dev"])
        @test all(row->row["action"] == "done", again.rows)
        @test all(row->row["candidate"] == Ramure.headref(root, row["target"]), again.rows)
        @test Ramure.propagate!(again; validate=Returns(true)).complete
        @test Ramure.inspect_repo(root) == before_repo
    end
end

@testset "propagation uses the integrated merge resolution as its patch" begin
    mktempdir() do parent
        root = repo(parent, "Resolved")
        base = _prop_test_output(root, "rev-parse", "HEAD")
        for branch in ("v1.2/dev", "v1.3/dev")
            _prop_test_git(root, "branch", branch, base)
        end
        _prop_test_git(root, "switch", "-qc", "hotfix/overflow")
        write(joinpath(root, "play.jl"), "hotfix\n")
        write(joinpath(root, "hotfix.txt"), "from hotfix\n")
        hotfix = _prop_test_commit(root, "hotfix change")

        _prop_test_git(root, "switch", "-q", "v1.2/dev")
        write(joinpath(root, "play.jl"), "source\n")
        write(joinpath(root, "source.txt"), "from source\n")
        source_base = _prop_test_commit(root, "divergent source")
        _prop_test_git(root, "update-ref", "refs/heads/v1.3/dev", source_base, base)
        @test !_prop_test_success(root, "merge", "--no-ff", "--no-commit", "hotfix/overflow")
        write(joinpath(root, "play.jl"), "resolved\n")
        _prop_test_git(root, "add", "play.jl", "hotfix.txt")
        message = "Integrate hotfix/overflow into v1.2/dev\n\n" *
                  "Ramure-Work: hotfix/overflow\nRamure-Target: v1.2/dev"
        _prop_test_git(root, "commit", "-qm", message)
        source_merge = _prop_test_output(root, "rev-parse", "HEAD")
        @test _prop_test_output(root, "show", "-s", "--format=%P", source_merge) ==
              source_base * " " * hotfix

        before_repo = Ramure.inspect_repo(root)
        plan = Ramure.propagation_plan(root, "overflow", ["1.3"])
        row = only(plan.rows)
        @test row["base"] == source_base
        @test row["tree"] == _prop_test_output(root, "rev-parse", source_merge * "^{tree}")
        @test _prop_test_file(root, row["candidate"], "play.jl") == "resolved\n"
        @test _prop_test_file(root, row["candidate"], "source.txt") == "from source\n"
        @test _prop_test_file(root, row["candidate"], "hotfix.txt") == "from hotfix\n"
        Ramure.propagate!(plan; validate=Returns(true))
        @test Ramure.headref(root, "v1.3/dev") == row["candidate"]
        @test !_prop_test_success(root, "merge-base", "--is-ancestor", hotfix, row["candidate"])
        @test Ramure.inspect_repo(root) == before_repo
    end
end

@testset "propagation validation and stale refs are atomic" begin
    mktempdir() do parent
        fixture = _prop_test_fixture(parent, "Atomic")
        root = fixture.root
        plan = Ramure.propagation_plan(root, "overflow", ["1.3", "dev"])
        before = Dict(row["target"]=>row["base"] for row in plan.rows)
        @test_throws ArgumentError Ramure.propagate!(plan; validate=Returns(false))
        @test all(row->Ramure.headref(root, row["target"]) == before[row["target"]], plan.rows)

        # A callback can run arbitrary tests; its filesystem changes are checked
        # before any target ref is moved.
        @test_throws ArgumentError Ramure.propagate!(plan; validate=rows->begin
            write(joinpath(root, "late-test-file"), "preserve")
            true
        end)
        @test read(joinpath(root, "late-test-file"), String) == "preserve"
        @test all(row->Ramure.headref(root, row["target"]) == before[row["target"]], plan.rows)
        rm(joinpath(root, "late-test-file"))

        moved = _prop_test_output(root, "commit-tree", fixture.target_base * "^{tree}",
                                  "-p", fixture.target_base, "-m", "concurrent target")
        _prop_test_git(root, "update-ref", "refs/heads/v1.3/dev", moved, fixture.target_base)
        @test_throws ArgumentError Ramure.propagate!(plan; validate=Returns(true))
        @test Ramure.headref(root, "v1.3/dev") == moved
        @test Ramure.headref(root, "dev") == before["dev"]
    end
end

@testset "propagation conflicts and dirty checkouts preserve the worktree" begin
    mktempdir() do parent
        fixture = _prop_test_fixture(parent, "Conflict")
        root = fixture.root
        _prop_test_git(root, "switch", "-q", "v1.3/dev")
        write(joinpath(root, "play.jl"), "target conflict\n")
        _prop_test_git(root, "commit", "-qam", "conflicting target")
        conflict_head = _prop_test_output(root, "rev-parse", "HEAD")
        _prop_test_git(root, "switch", "-q", "v1.2/dev")
        before_repo = Ramure.inspect_repo(root)
        before_index = _prop_test_output(root, "diff", "--cached", "--binary")
        @test_throws ArgumentError Ramure.propagation_plan(root, "overflow", ["1.3"])
        @test Ramure.headref(root, "v1.3/dev") == conflict_head
        @test Ramure.inspect_repo(root) == before_repo
        @test _prop_test_output(root, "diff", "--cached", "--binary") == before_index
        @test _prop_test_file(root, "v1.3/dev", "play.jl") == "target conflict\n"

        write(joinpath(root, "untracked"), "keep")
        @test_throws ArgumentError Ramure.propagation_plan(root, "overflow", ["dev"])
        @test read(joinpath(root, "untracked"), String) == "keep"
        @test Ramure.headref(root, "dev") == fixture.initial
        rm(joinpath(root, "untracked"))
    end
end

@testset "propagation refuses implicit project metadata transfers" begin
    mktempdir() do parent
        fixture = _prop_test_fixture(parent, "Metadata"; project_change=true)
        root = fixture.root
        before = Ramure.headref(root, "dev")
        @test_throws ArgumentError Ramure.propagation_plan(root, "overflow", ["dev"])
        @test Ramure.headref(root, "dev") == before
        @test _prop_test_file(root, "dev", "Project.toml") == fixture.project
        @test !Ramure.inspect_repo(root).dirty
    end
end

@testset "propagation rejects duplicate targets and ambiguous sources" begin
    mktempdir() do parent
        fixture = _prop_test_fixture(parent, "Ambiguous")
        root = fixture.root
        @test_throws ArgumentError Ramure.propagation_plan(root, "overflow", ["dev", "dev"])
        @test_throws ArgumentError Ramure.propagation_plan(root, "hotfix/overflow", ["dev"])
        @test_throws ArgumentError Ramure.propagation_plan(root, "overflow", ["v1.3/dev"])
        @test_throws ArgumentError Ramure.propagation_plan(root, "overflow", String[])

        _prop_test_git(root, "branch", "v1.1/dev", fixture.source_base)
        _prop_test_git(root, "switch", "-q", "v1.1/dev")
        message = "Integrate hotfix/overflow into v1.1/dev\n\n" *
                  "Ramure-Work: hotfix/overflow\nRamure-Target: v1.1/dev"
        _prop_test_git(root, "merge", "--no-ff", "-qm", message, "hotfix/overflow")
        _prop_test_git(root, "switch", "-q", "v1.2/dev")
        @test_throws ArgumentError Ramure.propagation_plan(root, "overflow", ["dev"])
        @test Ramure.headref(root, "dev") == fixture.initial
    end
end

@testset "propagation can use a completed recorded source" begin
    mktempdir() do parent
        fixture = _prop_test_fixture(parent, "Recorded")
        root = fixture.root
        _prop_test_git(root, "switch", "-q", "dev")
        _prop_test_git(root, "branch", "-D", "v1.2/dev")
        row = Dict{String,Any}(
            "root"=>realpath(root), "branch"=>"hotfix/overflow", "dev"=>"v1.2/dev",
            "base"=>fixture.source_base, "tip"=>fixture.hotfix,
            "candidate"=>fixture.source_merge)
        data = Dict{String,Any}("name"=>"overflow", "mode"=>"integrate",
                                "complete"=>true, "rows"=>[row])
        Ramure.write_journal(Ramure.journal(root), data)
        plan = Ramure.propagation_plan(root, "overflow", ["1.3"])
        @test only(plan.rows)["source"] == fixture.source_merge
        @test isempty(only(plan.rows)["source_head"])
        Ramure.propagate!(plan; validate=Returns(true))
        @test Ramure.headref(root, "v1.3/dev") == only(plan.rows)["candidate"]
        @test Ramure.headref(root, "dev") == fixture.initial
    end
end

@testset "propagation rejects advanced hotfixes and duplicate provenance" begin
    mktempdir() do parent
        fixture = _prop_test_fixture(parent, "Advanced")
        root = fixture.root
        plan = Ramure.propagation_plan(root, "overflow", ["dev"])
        advanced = _prop_test_output(root, "commit-tree", fixture.hotfix * "^{tree}",
                                     "-p", fixture.hotfix, "-m", "advanced hotfix")
        _prop_test_git(root, "update-ref", "refs/heads/hotfix/overflow", advanced, fixture.hotfix)
        @test_throws ArgumentError Ramure.propagate!(plan; validate=Returns(true))
        @test Ramure.headref(root, "dev") == fixture.initial
    end
    mktempdir() do parent
        fixture = _prop_test_fixture(parent, "Duplicate")
        root = fixture.root
        plan = Ramure.propagation_plan(root, "overflow", ["dev"])
        Ramure.propagate!(plan; validate=Returns(true))
        candidate = only(plan.rows)["candidate"]
        message = _prop_test_output(root, "show", "-s", "--format=%B", candidate)
        tree = _prop_test_output(root, "rev-parse", candidate * "^{tree}")
        duplicate = _prop_test_output(root, "commit-tree", tree, "-p", candidate, "-m", message)
        _prop_test_git(root, "update-ref", "refs/heads/dev", duplicate, candidate)
        @test_throws ArgumentError Ramure.propagation_plan(root, "overflow", ["dev"])
        @test Ramure.headref(root, "dev") == duplicate
    end
end

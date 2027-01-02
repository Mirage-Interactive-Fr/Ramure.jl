using Test, Ramure

indexops_test_paths(raw) = Set(String[value for value in split(raw, '\0'; keepempty=false)])
indexops_test_index(root) = Ramure.git(root, "rev-parse", "--path-format=absolute", "--git-path", "index")
indexops_test_cached(root) = indexops_test_paths(Ramure.git(root, "diff", "--cached", "--name-only", "-z"))

@testset "Index review is deterministic, sanitized and read only" begin
    mktempdir() do root
        r = repo(root, "Review")
        write(joinpath(r, "tracked.txt"), "base\n")
        run(`git -C $r add tracked.txt`)
        run(`git -C $r commit -qm tracked`)
        write(joinpath(r, "tracked.txt"), "changed\n")
        write(joinpath(r, "new file.txt"), "private-index-token\n")
        write(joinpath(r, "literal[1].txt"), "literal\n")
        write(joinpath(r, "literal1.txt"), "decoy\n")
        write(joinpath(r, "other.txt"), "leave untracked\n")
        index = indexops_test_index(r)
        before_index = read(index)
        before_status = Ramure.git(r, "status", "--porcelain=v1", "-z", "--untracked-files=all")
        args = ["add", "tracked.txt", "new file.txt", "literal[1].txt"]
        plan = Ramure.indexops_plan(r, args)
        @test plan.root == realpath(r)
        @test plan.args == args
        @test plan.action === :add
        @test plan.external == false
        @test plan.pin isa String && occursin(r"^[0-9a-f]{64}$", plan.pin)
        @test plan.rows isa Vector{Dict{String,String}}
        @test plan.steps isa Vector{String}
        @test Set(row["path"] for row in plan.rows) == Set(["tracked.txt", "new file.txt", "literal[1].txt"])
        @test all(row -> row["action"] == "add", plan.rows)
        @test !occursin("private-index-token", repr(plan))
        @test Ramure.indexops_plan(r, args).pin == plan.pin
        @test read(index) == before_index
        @test Ramure.git(r, "status", "--porcelain=v1", "-z", "--untracked-files=all") == before_status
        @test isempty(indexops_test_cached(r))

        result = Ramure.indexops_apply!(plan)
        @test result.state === :complete
        @test result.pin == plan.pin
        @test indexops_test_cached(r) == Set(["tracked.txt", "new file.txt", "literal[1].txt"])
        @test !("other.txt" in indexops_test_cached(r))
        @test !("literal1.txt" in indexops_test_cached(r))
        @test read(joinpath(r, "tracked.txt"), String) == "changed\n"
        @test read(joinpath(r, "new file.txt"), String) == "private-index-token\n"
        @test read(joinpath(r, "other.txt"), String) == "leave untracked\n"
        @test isempty(Ramure.git(r, "diff", "--name-only", "--", "tracked.txt", "new file.txt", "literal[1].txt"))
        @test_throws ArgumentError Ramure.indexops_apply!(plan)

        unstage = Ramure.indexops_plan(r, ["unstage", "tracked.txt", "new file.txt"])
        @test Set(row["path"] for row in unstage.rows) == Set(["tracked.txt", "new file.txt"])
        Ramure.indexops_apply!(unstage)
        @test indexops_test_cached(r) == Set(["literal[1].txt"])
        @test read(joinpath(r, "tracked.txt"), String) == "changed\n"
        @test read(joinpath(r, "new file.txt"), String) == "private-index-token\n"
        @test "new file.txt" in indexops_test_paths(Ramure.git(r, "ls-files", "--others", "--exclude-standard", "-z"))

        Ramure.indexops_apply!(Ramure.indexops_plan(r, ["unstage", "."]))
        @test isempty(indexops_test_cached(r))
        @test read(joinpath(r, "literal[1].txt"), String) == "literal\n"
        @test read(joinpath(r, "literal1.txt"), String) == "decoy\n"
        @test read(joinpath(r, "other.txt"), String) == "leave untracked\n"
    end
end

@testset "Index add and unstage preserve deletions and literal pathspecs" begin
    mktempdir() do root
        r = repo(root, "Deletes")
        write(joinpath(r, "delete.txt"), "delete me\n")
        write(joinpath(r, "--all"), "option-like data\n")
        run(`git -C $r add -- delete.txt --all`)
        run(`git -C $r commit -qm deletion-fixture`)
        rm(joinpath(r, "delete.txt"))
        write(joinpath(r, "--all"), "changed option-like data\n")

        deletion = Ramure.indexops_plan(r, ["add", "delete.txt"])
        @test [row["path"] for row in deletion.rows] == ["delete.txt"]
        Ramure.indexops_apply!(deletion)
        @test "delete.txt" in indexops_test_cached(r)
        @test !ispath(joinpath(r, "delete.txt"))
        @test startswith(Ramure.git(r, "diff", "--cached", "--name-status", "--", "delete.txt"), "D\t")

        restore = Ramure.indexops_plan(r, ["unstage", "delete.txt"])
        Ramure.indexops_apply!(restore)
        @test !("delete.txt" in indexops_test_cached(r))
        @test !ispath(joinpath(r, "delete.txt"))
        @test !isempty(Ramure.git(r, "ls-files", "--stage", "--", "delete.txt"))

        literal = Ramure.indexops_plan(r, ["add", "--all"])
        @test [row["path"] for row in literal.rows] == ["--all"]
        Ramure.indexops_apply!(literal)
        @test indexops_test_cached(r) == Set(["--all"])
        @test read(joinpath(r, "--all"), String) == "changed option-like data\n"

        @test_throws ArgumentError Ramure.indexops_plan(r, ["add"])
        @test_throws ArgumentError Ramure.indexops_plan(r, ["remove", "."])
        @test_throws ArgumentError Ramure.indexops_plan(r, ["add", "../outside"])
        @test_throws ArgumentError Ramure.indexops_plan(r, ["add", joinpath(root, "outside")])
        @test_throws ArgumentError Ramure.indexops_plan(r, ["add", "missing"])
    end
end

@testset "Index plans bind file bytes and the complete index" begin
    mktempdir() do root
        r = repo(root, "Stale")
        file = joinpath(r, "play.jl")
        original = read(file, String)
        write(file, "planned\n")
        plan = Ramure.indexops_plan(r, ["add", "play.jl"])
        write(file, "changed after review\n")
        @test_throws ArgumentError Ramure.indexops_apply!(plan)
        @test isempty(indexops_test_cached(r))
        @test read(file, String) == "changed after review\n"
        write(file, "planned\n")
        Ramure.indexops_apply!(plan)
        @test indexops_test_cached(r) == Set(["play.jl"])

        Ramure.indexops_apply!(Ramure.indexops_plan(r, ["unstage", "play.jl"]))
        write(file, original)
        write(joinpath(r, "play.jl"), "second plan\n")
        second = Ramure.indexops_plan(r, ["add", "play.jl"])
        write(joinpath(r, "unrelated.txt"), "stage this separately\n")
        run(`git -C $r add unrelated.txt`)
        @test_throws ArgumentError Ramure.indexops_apply!(second)
        @test indexops_test_cached(r) == Set(["unrelated.txt"])
        @test read(joinpath(r, "play.jl"), String) == "second plan\n"

        rows = deepcopy(second.rows)
        rows[1]["path"] = "forged"
        @test_throws ArgumentError Ramure.indexops_apply!(merge(second, (; rows)))
        @test indexops_test_cached(r) == Set(["unrelated.txt"])
    end
end

@testset "Index operations support unborn branches and ignored files" begin
    mktempdir() do root
        unborn = mkdir(joinpath(root, "Unborn"))
        run(`git init -q -b dev $unborn`)
        write(joinpath(unborn, "file.txt"), "first\n")
        plan = Ramure.indexops_plan(unborn, ["add", "."])
        @test plan.action === :add
        @test [row["path"] for row in plan.rows] == ["file.txt"]
        Ramure.indexops_apply!(plan)
        @test indexops_test_paths(Ramure.git(unborn, "ls-files", "-z")) == Set(["file.txt"])
        @test read(joinpath(unborn, "file.txt"), String) == "first\n"

        unstage = Ramure.indexops_plan(unborn, ["unstage", "."])
        @test [row["path"] for row in unstage.rows] == ["file.txt"]
        Ramure.indexops_apply!(unstage)
        @test isempty(Ramure.git(unborn, "ls-files", "-z"))
        @test read(joinpath(unborn, "file.txt"), String) == "first\n"

        r = repo(root, "Ignored")
        write(joinpath(r, ".gitignore"), "ignored.txt\n")
        run(`git -C $r add .gitignore`)
        run(`git -C $r commit -qm ignore`)
        write(joinpath(r, "ignored.txt"), "do not stage\n")
        plan = Ramure.indexops_plan(r, ["add", "."])
        @test all(row -> row["path"] != "ignored.txt", plan.rows)
        Ramure.indexops_apply!(plan)
        @test !("ignored.txt" in indexops_test_cached(r))
        @test read(joinpath(r, "ignored.txt"), String) == "do not stage\n"
        @test_throws ArgumentError Ramure.indexops_plan(r, ["add", "ignored.txt"])
    end
end

if Sys.iswindows()
    @testset "Index paths accept Windows separators" begin
        mktempdir() do root
            r = repo(root, "Windows")
            mkdir(joinpath(r, "dir"))
            write(joinpath(r, "dir", "file.txt"), "windows\n")
            plan = Ramure.indexops_plan(r, ["add", "dir\\file.txt"])
            @test [row["path"] for row in plan.rows] == ["dir/file.txt"]
            Ramure.indexops_apply!(plan)
            @test indexops_test_cached(r) == Set(["dir/file.txt"])
        end
    end
end

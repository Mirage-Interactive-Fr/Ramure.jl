using Ramure, Test

function repo(root, name; app=false)
    dir = mkdir(joinpath(root, name))
    run(`git init -q -b dev $dir`)
    git(args...) = run(`git -C $dir $args`)
    git("config", "user.name", "Ramure Tests")
    git("config", "user.email", "test@example.invalid")
    git("config", "commit.gpgsign", "false")
    write(joinpath(dir, "Project.toml"), """
    name = "$name"
    version = "0.5.2"
    $(app ? "[etendu]" : "")
    [ramure.targets.play]
    script = "play.jl"
    """)
    write(joinpath(dir, "play.jl"), "error(\"must never execute\")")
    git("add", ".")
    git("commit", "-qm", "base")
    git("branch", "main")
    git("remote", "add", "origin", "https://example.invalid/$name")
    git("update-ref", "refs/remotes/origin/dev", "HEAD")
    return dir
end

@testset "version policy" begin
    @test next_version(v"0.4.2", :feature) == v"0.4.3"
    @test next_version(v"0.4.2", :breaking) == v"0.5"
    @test next_version(v"1.4.2", :feature) == v"1.5"
    @test next_version(v"1.4.2", :breaking) == v"2"
    @test next_version(v"0.4.2", :major; kind=:application) == v"1"
    @test_throws ArgumentError next_version(v"1", :unknown)
    @test_throws ArgumentError next_version(v"1.0.0-rc1", :patch)
end

@testset "independent releases and coordinated inspections" begin
    mktempdir() do root
        a = repo(root, "A")
        b = repo(root, "B"; app=true)
        members = [a => "https://example.invalid/A", b => "https://example.invalid/B"]
        @test read_project(b).kind == :application
        @test read_project(a).kind == :package
        @test inspect_repo(a).branch == "dev"
        @test all(r -> r.action == :create, plan_checkout("nav", members))
        @test !inspect_repo(a).dirty
        @test_throws ArgumentError plan_checkout("nav", [a => "wrong"])
        @test_throws ArgumentError plan_checkout("nav", [members[1], members[1]])
        versions = plan_release([a => :feature, b => "2.0.0"])
        @test getfield.(versions, :proposed) == [v"0.5.3", v"2"]
        @test_throws ArgumentError plan_release([a => "0.5.1"])
        @test_throws ArgumentError plan_release([a => "2.0"])
        run(`git -C $a tag v0.6.0`)
        @test_throws ArgumentError plan_release([a => :minor])
        run(`git -C $a branch feature/nav`)
        @test first(plan_checkout("nav", members)).action == :select
        other = joinpath(root, "other")
        run(`git -C $a worktree add -q $other feature/nav`)
        @test_throws ArgumentError plan_checkout("nav", members)
        @test inspect_repo(other).branch == "feature/nav"
        @test !inspect_repo(a).dirty
        run(`git -C $a worktree remove $other`)
        write(joinpath(b, "untracked"), "preserve")
        @test_throws ArgumentError plan_checkout("nav", members)
        @test read(joinpath(b, "untracked"), String) == "preserve"
        @test inspect_repo(a).branch == "dev"
        cd(a) do
            @test Ramure.main(["check", "--ci"]) == 0
            @test Ramure.main(["plan", "publish", ".", "major"]) == 0
            @test Ramure.main(["status"]) == 0
        end
        run(`git -C $a update-ref -d refs/remotes/origin/dev`)
        @test_throws ArgumentError plan_checkout("nav", members[1:1])
    end
end

@testset "settings are data" begin
    mktempdir() do root
        d = mkdir(joinpath(root, "sub"))
        write(joinpath(root, "outside.jl"), "error()")
        for text in ("[ramure]\nschema = 2", "[ramure]\nkind = \"game\"",
                     "[ramure.targets.x]\nscript = \"../outside.jl\"",
                     "[ramure.targets.x]\nscript = \"absent.jl\"",
                     "[ramure]\nintegration_line = \"main\"")
            write(joinpath(d, "Project.toml"), text)
            @test_throws ArgumentError read_project(d)
        end
    end
end

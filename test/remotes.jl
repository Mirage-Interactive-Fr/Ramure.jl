@testset "Remote inspection is deterministic, offline and sanitized" begin
    mktempdir() do parent
        root = repo(parent, "Inspect")
        git(args...) = Ramure.git(root, args...)
        git("remote", "add", "upstream",
            "https://user:token@example.invalid/upstream.git?key=secret")
        git("update-ref", "refs/remotes/upstream/dev", "HEAD")
        refs = git("show-ref")
        config = git("config", "--local", "--list")
        plan = Ramure.remotes_plan(root, String[])
        @test plan isa NamedTuple
        @test plan.root == realpath(root)
        @test plan.args == String[]
        @test plan.action === :inspect
        @test !plan.external
        @test plan.rows isa Vector{Dict{String,String}}
        @test plan.steps isa Vector{String}
        @test length(plan.pin) == 64
        @test plan.pin == Ramure.remotes_plan(root, String[]).pin
        @test length(plan.rows) == 2
        origin = only(filter(row -> row["name"] == "origin", plan.rows))
        upstream = only(filter(row -> row["name"] == "upstream", plan.rows))
        @test origin["origin"] == "true"
        @test upstream["origin"] == "false"
        @test upstream["url"] == "example.invalid/upstream.git"
        @test upstream["push_url"] == upstream["url"]
        @test occursin("refs/remotes/upstream/dev=", upstream["tracking"])
        @test !occursin("token", repr(plan))
        @test !occursin("secret", repr(plan))
        @test git("show-ref") == refs
        @test git("config", "--local", "--list") == config
        result = Ramure.remotes_apply!(plan)
        @test result.state === :complete
        @test result.pin == plan.pin
        @test git("show-ref") == refs
        @test git("config", "--local", "--list") == config
        git("update-ref", "-d", "refs/remotes/upstream/dev")
        removal = Ramure.remotes_plan(root, ["remove", "upstream"])
        @test only(removal.rows)["url"] == "example.invalid/upstream.git"
        @test !occursin("token", repr(removal))
        @test !occursin("secret", repr(removal))
    end
end

@testset "Remote requests reject unsafe names, URLs and argument shapes" begin
    mktempdir() do parent
        root = repo(parent, "Validate")
        git(args...) = Ramure.git(root, args...)
        git("update-ref", "-d", "refs/remotes/origin/dev")
        before = git("config", "--local", "--list")
        for args in (["inspect"], ["unknown"], ["add"], ["add", "name"],
                     ["add", "name", "url", "extra"], ["set-url", "origin"],
                     ["remove"], ["remove", "origin", "extra"], ["push-branch"])
            @test_throws ArgumentError Ramure.remotes_plan(root, args)
        end
        for name in ("", "-origin", "bad/name", "bad name", "../origin",
                     "origin..backup", "origin.", "origin.lock")
            @test_throws ArgumentError Ramure.remotes_plan(root,
                ["add", name, "https://example.invalid/new"])
        end
        for url in ("", "-q", " https://example.invalid/repo",
                    "https://user:token@example.invalid/repo",
                    "https://example.invalid/repo?token=secret",
                    "https://example.invalid/repo#fragment", "ext::sh",
                    "ftp://example.invalid/repo")
            @test_throws ArgumentError Ramure.remotes_plan(root, ["add", "newremote", url])
        end
        @test_throws ArgumentError Ramure.remotes_plan(root,
            ["add", "origin", "https://example.invalid/other"])
        @test_throws ArgumentError Ramure.remotes_plan(root, ["remove", "missing"])
        @test_throws ArgumentError Ramure.remotes_plan(root,
            ["set-url", "missing", "https://example.invalid/new"])
        scp = Ramure.remotes_plan(root, ["add", "scp", "git@example.invalid:repo.git"])
        @test only(scp.rows)["url"] == "example.invalid:repo.git"
        windows = Ramure.remotes_plan(root, ["add", "windows", "C:\\work\\origin.git"])
        @test only(windows.rows)["url"] == "C:\\work\\origin.git"
        spaced = Ramure.remotes_plan(root,
            ["add", "local", joinpath(parent, "bare remote.git")])
        @test only(spaced.rows)["url"] == joinpath(parent, "bare remote.git")
        @test git("config", "--local", "--list") == before

        git("config", "remote.origin.pushurl", "https://example.invalid/push")
        @test_throws ArgumentError Ramure.remotes_plan(root,
            ["set-url", "origin", "https://example.invalid/new"])
        git("config", "--unset", "remote.origin.pushurl")
        git("remote", "set-url", "--add", "origin", "https://example.invalid/second")
        @test_throws ArgumentError Ramure.remotes_plan(root,
            ["set-url", "origin", "https://example.invalid/new"])
    end
end

@testset "Remote configuration applies reviewed pins without moving refs" begin
    mktempdir() do parent
        root = repo(parent, "Configure")
        git(args...) = Ramure.git(root, args...)
        first = joinpath(parent, "first.git")
        second = joinpath(parent, "second.git")
        run(`git clone -q --bare $root $first`)
        run(`git clone -q --bare $root $second`)
        refs = git("show-ref")
        config = git("config", "--local", "--list")
        add = Ramure.remotes_plan(root, ["add", "upstream", first])
        @test add.action === :add
        @test !add.external
        @test add.pin == Ramure.remotes_plan(root, ["add", "upstream", first]).pin
        @test only(add.rows)["url"] == first
        @test git("show-ref") == refs
        @test git("config", "--local", "--list") == config
        @test Ramure.remotes_apply!(add).state === :complete
        @test git("config", "--get-all", "remote.upstream.url") == first
        @test git("show-ref") == refs
        @test isempty(git("for-each-ref", "--format=%(refname)", "refs/remotes/upstream"))
        @test_throws ArgumentError Ramure.remotes_plan(root, ["add", "upstream", second])

        git("update-ref", "refs/remotes/upstream/dev", "HEAD")
        @test_throws ArgumentError Ramure.remotes_plan(root, ["set-url", "upstream", second])
        @test_throws ArgumentError Ramure.remotes_plan(root, ["remove", "upstream"])
        @test git("config", "--get-all", "remote.upstream.url") == first
        git("update-ref", "-d", "refs/remotes/upstream/dev")

        competing = joinpath(parent, "competing.git")
        stale = Ramure.remotes_plan(root, ["set-url", "upstream", second])
        git("remote", "set-url", "upstream", competing)
        @test_throws ArgumentError Ramure.remotes_apply!(stale)
        @test git("config", "--get-all", "remote.upstream.url") == competing
        change = Ramure.remotes_plan(root, ["set-url", "upstream", second])
        @test only(change.rows)["previous_url"] == competing
        @test only(change.rows)["url"] == second
        @test Ramure.remotes_apply!(change).state === :complete
        @test git("config", "--get-all", "remote.upstream.url") == second
        @test git("show-ref") == refs

        race = Ramure.remotes_plan(root, ["add", "race", first])
        git("remote", "add", "race", competing)
        @test_throws ArgumentError Ramure.remotes_apply!(race)
        @test git("config", "--get-all", "remote.race.url") == competing
        git("remote", "remove", "race")
        git("update-ref", "refs/remotes/race/dev", "HEAD")
        @test_throws ArgumentError Ramure.remotes_plan(root, ["add", "race", first])
        git("update-ref", "-d", "refs/remotes/race/dev")

        git("update-ref", "refs/remotes/upstream/dev", "HEAD")
        @test_throws ArgumentError Ramure.remotes_plan(root, ["remove", "upstream"])
        git("update-ref", "-d", "refs/remotes/upstream/dev")
        remove = Ramure.remotes_plan(root, ["remove", "upstream"])
        before_remove = git("show-ref")
        @test Ramure.remotes_apply!(remove).state === :complete
        @test !("upstream" in split(git("remote"), '\n'))
        @test git("show-ref") == before_remove

        locked = Ramure.remotes_plan(root, ["add", "upstream", first])
        journal = Ramure.journal(root)
        Ramure.write_journal(journal, Dict{String,Any}("complete"=>false))
        @test_throws "Pending group operation" Ramure.remotes_apply!(locked)
        @test !("upstream" in split(git("remote"), '\n'))
        rm(journal)
        @test Ramure.remotes_apply!(locked).state === :complete
    end
end

@testset "Branch push sends new and fast-forward commits without tags or force" begin
    mktempdir() do parent
        root = repo(parent, "Push")
        git(args...) = Ramure.git(root, args...)
        origin = joinpath(parent, "origin.git")
        run(`git clone -q --bare $root $origin`)
        git("update-ref", "-d", "refs/remotes/origin/dev")
        Ramure.remotes_apply!(Ramure.remotes_plan(root, ["set-url", "origin", origin]))
        base = Ramure.headref(root, "dev")
        git("switch", "-qc", "feature/nav")
        write(joinpath(root, "play.jl"), "42")
        git("add", "play.jl")
        git("commit", "-qm", "nav")
        tip = Ramure.headref(root, "feature/nav")
        git("tag", "-a", "-m", "reviewed", "reviewed-tag")
        git("config", "push.followTags", "true")
        local_refs = git("show-ref")
        remote_refs = Ramure.git(origin, "show-ref")
        plan = Ramure.remotes_plan(root, ["push-branch", "feature/nav"])
        @test plan.action === Symbol("push-branch")
        @test plan.external
        @test plan.branch == "feature/nav"
        @test plan.tip == tip
        @test plan.remote_oid == ""
        @test plan.push_state === :pending
        @test plan.pin == Ramure.remotes_plan(root, ["push-branch", "feature/nav"]).pin
        row = only(plan.rows)
        @test row["destination"] == origin
        @test row["remote"] == ""
        @test row["state"] == "pending"
        @test row["tip"] == tip
        @test git("show-ref") == local_refs
        @test Ramure.git(origin, "show-ref") == remote_refs
        @test Ramure.remotes_apply!(plan).state === :complete
        @test Ramure.headref(origin, "feature/nav") == tip
        @test Ramure.headref(root, "feature/nav") == tip
        @test Ramure.headref(origin, "dev") == base
        @test Ramure.headref(origin, "main") == base
        @test isempty(Ramure.git(origin, "tag", "--list"))

        write(joinpath(root, "play.jl"), "43")
        git("commit", "-qam", "more nav")
        next = Ramure.headref(root, "feature/nav")
        fast_forward = Ramure.remotes_plan(root, ["push-branch", "feature/nav"])
        @test fast_forward.remote_oid == tip
        @test fast_forward.push_state === :pending
        Ramure.remotes_apply!(fast_forward)
        @test Ramure.headref(origin, "feature/nav") == next
        git("update-ref", "-d", "refs/remotes/origin/feature/nav")
        sent = Ramure.remotes_plan(root, ["push-branch", "feature/nav"])
        @test sent.push_state === :sent
        @test Ramure.remotes_apply!(sent).state === :complete
        @test Ramure.headref(origin, "feature/nav") == next
        @test isempty(Ramure.git(origin, "tag", "--list"))
    end
end

@testset "Branch push refuses protected, stale and non-fast-forward refs" begin
    mktempdir() do parent
        root = repo(parent, "Refuse")
        git(args...) = Ramure.git(root, args...)
        origin = joinpath(parent, "origin.git")
        run(`git clone -q --bare $root $origin`)
        git("update-ref", "-d", "refs/remotes/origin/dev")
        git("remote", "set-url", "origin", origin)
        base = Ramure.headref(root, "dev")
        for branch in ("work/nav", "fix/nav", "bugfix/nav", "hotfix/nav")
            git("branch", branch, "dev")
            @test Ramure.remotes_plan(root, ["push-branch", branch]).push_state === :pending
        end
        git("switch", "-qc", "feature/nav")
        write(joinpath(root, "play.jl"), "42")
        git("commit", "-qam", "nav")
        tip = Ramure.headref(root, "feature/nav")
        @test Ramure.remotes_plan(root, ["push-branch", "feature/nav"]).push_state === :pending
        for branch in ("dev", "main", "unsupported/nav", "v1.2/dev", "feature/",
                       "feature/missing", "-bad", "refs/heads/feature/nav")
            @test_throws ArgumentError Ramure.remotes_plan(root, ["push-branch", branch])
        end
        write(joinpath(root, "untracked"), "keep")
        @test_throws ArgumentError Ramure.remotes_plan(root, ["push-branch", "feature/nav"])
        @test read(joinpath(root, "untracked"), String) == "keep"
        rm(joinpath(root, "untracked"))

        git("update-ref", "refs/remotes/origin/feature/nav", base)
        @test_throws ArgumentError Ramure.remotes_plan(root, ["push-branch", "feature/nav"])
        git("update-ref", "-d", "refs/remotes/origin/feature/nav")
        git("remote", "set-url", "origin", "https://user:token@example.invalid/repo")
        @test_throws ArgumentError Ramure.remotes_plan(root, ["push-branch", "feature/nav"])
        git("remote", "set-url", "origin", origin)

        review = Ramure.remotes_plan(root, ["push-branch", "feature/nav"])
        git("switch", "-qc", "feature/other", "dev")
        write(joinpath(root, "play.jl"), "other")
        git("commit", "-qam", "other")
        other = Ramure.headref(root, "feature/other")
        git("push", "-q", "origin", "feature/other")
        git("switch", "-q", "feature/nav")
        Ramure.git(origin, "update-ref", "refs/heads/feature/nav", other)
        @test_throws ArgumentError Ramure.remotes_apply!(review)
        @test Ramure.headref(origin, "feature/nav") == other
        @test Ramure.headref(root, "feature/nav") == tip
        @test_throws ArgumentError Ramure.remotes_plan(root, ["push-branch", "feature/nav"])
        @test Ramure.headref(origin, "dev") == base
        @test Ramure.headref(origin, "main") == base

        project = joinpath(root, "Project.toml")
        write(project, replace(read(project, String), "[ramure.targets.play]" =>
            "[ramure]\nwork_prefixes = [\"feature/\", \"fix/\"]\n[ramure.targets.play]"))
        git("commit", "-qam", "limit work prefixes")
        @test_throws ArgumentError Ramure.remotes_plan(root, ["push-branch", "work/nav"])
        @test_throws ArgumentError Ramure.remotes_plan(root, ["push-branch", "hotfix/nav"])
        @test Ramure.remotes_plan(root, ["push-branch", "fix/nav"]).branch == "fix/nav"
    end
end

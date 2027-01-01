@testset "Work lines plan, apply, record and integrate" begin
    mktempdir() do root
        r = repo(root, "Alpha")
        git(args...) = Ramure.git(r, args...)
        base = Ramure.headref(r, "dev")
        @test base == Ramure.headref(r, "main")
        before = git("show-ref")
        plan = Ramure.line_plan(r, :fix, "nav")
        @test plan.root == realpath(r)
        @test plan.branch == "fix/nav"
        @test plan.target == "dev"
        @test plan.base == base
        @test plan.kind === :fix
        @test plan.name == "nav"
        @test plan.family === nothing
        @test plan.tip == ""
        @test plan.action === :create
        @test length(plan.pin) == 64
        @test git("show-ref") == before
        @test_throws ArgumentError Ramure.work_target(r, "fix/nav")
        @test_throws ArgumentError Ramure.work_target(r, "dev")
        applied = Ramure.apply_line!(plan)
        @test applied.action === :create
        @test Ramure.headref(r, "fix/nav") == base
        @test Ramure.headref(r, "dev") == base
        @test Ramure.work_target(r, "fix/nav") == "dev"
        @test !isempty(git("for-each-ref", "--format=%(refname)", "refs/ramure/line"))
        # Reapplying an unchanged plan is idempotent and never moves the branch.
        @test Ramure.apply_line!(plan).action === :existing
        @test Ramure.headref(r, "fix/nav") == base
        @test_throws ArgumentError Ramure.apply_line!(merge(plan, (pin=repeat("0", 64),)))
        # A dirty checkout blocks planning and preserves the files.
        write(joinpath(r, "untracked"), "keep")
        @test_throws ArgumentError Ramure.line_plan(r, :fix, "other")
        @test read(joinpath(r, "untracked"), String) == "keep"
        rm(joinpath(r, "untracked"))
        # Occupation in another worktree blocks planning.
        other = joinpath(root, "other")
        run(`git -C $r worktree add -q $other fix/nav`)
        @test_throws ArgumentError Ramure.line_plan(r, :fix, "nav")
        run(`git -C $r worktree remove $other`)
        # Work on the branch, then review and run the integration.
        run(`git -C $r switch -q fix/nav`)
        write(joinpath(r, "nav.jl"), "42")
        run(`git -C $r add nav.jl`)
        run(`git -C $r commit -qm nav`)
        tip = Ramure.headref(r, "fix/nav")
        @test tip != base
        review = Ramure.integrate_line_plan(r, "fix/nav")
        @test review.root == realpath(r)
        @test review.branch == "fix/nav"
        @test review.target == "dev"
        @test review.base == base
        @test review.tip == tip
        @test length(review.pin) == 64
        seen = Ref{Any}(nothing)
        result = Ramure.integrate_line!(review; validate=rows -> begin
            seen[] = rows
            true
        end)
        rows = seen[]
        @test rows isa Vector
        @test length(rows) == 1
        row = only(rows)
        @test row["root"] == realpath(r)
        @test row["base"] == base
        @test row["tip"] == tip
        @test row["candidate"] == result.candidate
        @test result.base == base && result.tip == tip && result.target == "dev"
        @test Ramure.headref(r, "dev") == result.candidate
        @test git("show", "-s", "--format=%P", "dev") == "$base $tip"
        @test git("rev-parse", "dev^{tree}") == git("rev-parse", "$tip^{tree}")
        @test Ramure.headref(r, "fix/nav") == tip
        @test Ramure.work_target(r, "fix/nav") == "dev"
        @test success(`git -C $r merge-base --is-ancestor $base dev`)
        # A second integration requires the branch to contain the moved target.
        run(`git -C $r commit --allow-empty -qm more`)
        @test_throws ArgumentError Ramure.integrate_line_plan(r, "fix/nav")
        run(`git -C $r merge -q --no-edit dev`)
        tip3 = Ramure.headref(r, "fix/nav")
        review2 = Ramure.integrate_line_plan(r, "fix/nav")
        @test review2.base == result.candidate
        @test review2.tip == tip3
        result2 = Ramure.integrate_line!(review2; validate=Returns(true))
        @test Ramure.headref(r, "dev") == result2.candidate
        @test git("show", "-s", "--format=%P", "dev") == "$(result.candidate) $tip3"
        # Validation can block, and a stale pin is refused before any ref moves.
        plan2 = Ramure.line_plan(r, :fix, "second")
        Ramure.apply_line!(plan2)
        run(`git -C $r switch -q fix/second`)
        run(`git -C $r commit --allow-empty -qm second`)
        review3 = Ramure.integrate_line_plan(r, "fix/second")
        devbefore = Ramure.headref(r, "dev")
        @test_throws ArgumentError Ramure.integrate_line!(review3; validate=Returns(false))
        @test Ramure.headref(r, "dev") == devbefore
        @test_throws ArgumentError Ramure.integrate_line!(
            merge(review3, (pin=repeat("0", 64),)); validate=Returns(true))
        result3 = Ramure.integrate_line!(review3; validate=Returns(true))
        @test Ramure.headref(r, "dev") == result3.candidate
        # A validator that changes the repository invalidates the reviewed plan.
        plan3 = Ramure.line_plan(r, :fix, "third")
        Ramure.apply_line!(plan3)
        run(`git -C $r switch -q fix/third`)
        run(`git -C $r commit --allow-empty -qm third`)
        review4 = Ramure.integrate_line_plan(r, "fix/third")
        devbefore2 = Ramure.headref(r, "dev")
        @test_throws ArgumentError Ramure.integrate_line!(review4; validate=rows -> begin
            run(`git -C $r commit --allow-empty -qm sneaky`)
            true
        end)
        @test Ramure.headref(r, "dev") == devbefore2
        @test Ramure.headref(r, "fix/third") != review4.tip
        # A plan goes stale when its target moves, and nothing is created.
        stale = Ramure.line_plan(r, :fix, "fourth")
        run(`git -C $r switch -q dev`)
        run(`git -C $r commit --allow-empty -qm advance`)
        @test_throws ArgumentError Ramure.apply_line!(stale)
        @test isempty(git("branch", "--list", "fix/fourth"))
        # An incomplete group journal blocks line application under the lock.
        journal = Ramure.journal(r)
        Ramure.write_journal(journal, Dict{String,Any}("complete"=>false))
        @test_throws ArgumentError Ramure.apply_line!(Ramure.line_plan(r, :fix, "fifth"))
        @test isempty(git("branch", "--list", "fix/fifth"))
        rm(journal)
    end
end

@testset "Line plans reject invalid requests" begin
    mktempdir() do root
        r = repo(root, "Beta")
        @test_throws ArgumentError Ramure.line_plan(r, :feature, "x")
        @test_throws ArgumentError Ramure.line_plan(r, :fix, "")
        @test_throws ArgumentError Ramure.line_plan(r, :fix, "-x")
        @test_throws ArgumentError Ramure.line_plan(r, :fix, "fix/y")
        @test_throws ArgumentError Ramure.line_plan(r, :fix, "a b")
        @test_throws ArgumentError Ramure.line_plan(r, :fix, "x"; family="1.2")
        @test_throws ArgumentError Ramure.line_plan(r, :hotfix, "x")
        @test_throws ArgumentError Ramure.line_plan(r, :maintenance, "1.2"; family="1.2")
        @test_throws ArgumentError Ramure.line_plan(r, :maintenance, "1.2.3")
        @test_throws ArgumentError Ramure.line_plan(r, :maintenance, "abc")
        @test_throws ArgumentError Ramure.line_plan(r, :maintenance, "1.2")
        @test_throws ArgumentError Ramure.integrate_line_plan(r, "dev")
        @test_throws ArgumentError Ramure.integrate_line_plan(r, "fix/absent")
        @test Ramure.line_plan(r, :bugfix, "b").branch == "bugfix/b"
        @test Ramure.line_plan(r, :work, "w").branch == "work/w"
        Ramure.apply_line!(Ramure.line_plan(r, :bugfix, "b"))
        @test Ramure.work_target(r, "bugfix/b") == "dev"
        Ramure.apply_line!(Ramure.line_plan(r, :work, "w"))
        @test Ramure.work_target(r, "work/w") == "dev"
        # Disabled prefixes are honored from the committed project file.
        file = joinpath(r, "Project.toml")
        write(file, replace(read(file, String), "[ramure.targets.play]" =>
            "[ramure]\nwork_prefixes = [\"feature/\", \"fix/\"]\n[ramure.targets.play]"))
        run(`git -C $r commit -qam config`)
        @test_throws ArgumentError Ramure.line_plan(r, :bugfix, "c")
        @test_throws ArgumentError Ramure.line_plan(r, :work, "c")
        @test_throws ArgumentError Ramure.line_plan(r, :hotfix, "c"; family="1.2")
        @test Ramure.line_plan(r, :fix, "c").branch == "fix/c"
    end
end

@testset "Line metadata records live in the common Git directory" begin
    mktempdir() do root
        r = repo(root, "Meta")
        base = Ramure.headref(r, "dev")
        # A TOML record in the common directory is honored when no ref exists.
        run(`git -C $r branch fix/legacy dev`)
        Ramure.write_journal(Ramure.line_metadata_file(r, "fix/legacy"),
            Dict{String,String}("target"=>"dev", "base"=>base))
        @test Ramure.work_target(r, "fix/legacy") == "dev"
        @test_throws ArgumentError Ramure.work_target(r, "fix/unknown")
        # Ref records are shared with linked worktrees of the same repository.
        Ramure.apply_line!(Ramure.line_plan(r, :fix, "nav"))
        @test Ramure.work_target(r, "fix/nav") == "dev"
        @test !isempty(Ramure.git(r, "for-each-ref", "--format=%(refname)", "refs/ramure/line"))
        linked = joinpath(root, "linked")
        run(`git -C $r worktree add -q --detach $linked HEAD`)
        @test Ramure.work_target(linked, "fix/nav") == "dev"
        run(`git -C $r worktree remove $linked`)
        @test Ramure.line_plan(r, :fix, "nav").action === :existing
    end
end

@testset "Maintenance lines start from functional tags and keep patch ancestry" begin
    mktempdir() do root
        r = repo(root, "Delta")
        git(args...) = Ramure.git(r, args...)
        base = Ramure.headref(r, "dev")
        run(`git -C $r tag v1.2.0`)
        plan = Ramure.line_plan(r, :maintenance, "1.2")
        @test plan.branch == "v1.2/dev"
        @test plan.target == "v1.2.0"
        @test plan.base == base
        @test plan.kind === :maintenance
        @test plan.name == "1.2"
        @test plan.family === nothing
        @test plan.action === :create
        # The v-prefixed family form normalizes to the same plan.
        @test Ramure.line_plan(r, :maintenance, "v1.2").pin == plan.pin
        Ramure.apply_line!(plan)
        @test Ramure.headref(r, "v1.2/dev") == base
        @test Ramure.work_target(r, "v1.2/dev") == "v1.2.0"
        # The functional alias must point to the same commit.
        run(`git -C $r tag v1.2`)
        @test Ramure.line_plan(r, :maintenance, "1.2").target == "v1.2.0"
        run(`git -C $r commit --allow-empty -qm other`)
        other = Ramure.headref(r, "dev")
        run(`git -C $r tag -f v1.2 $other`)
        @test_throws ArgumentError Ramure.line_plan(r, :maintenance, "1.2")
        run(`git -C $r tag -f v1.2 $base`)
        @test Ramure.line_plan(r, :maintenance, "1.2").action === :existing
        # An existing line must contain the latest patch tag of its family.
        run(`git -C $r switch -q v1.2/dev`)
        run(`git -C $r commit --allow-empty -qm patch`)
        patch = Ramure.headref(r, "v1.2/dev")
        run(`git -C $r tag v1.2.1`)
        @test Ramure.line_plan(r, :maintenance, "1.2").action === :existing
        run(`git -C $r switch -q dev`)
        run(`git -C $r commit --allow-empty -qm side`)
        side = Ramure.headref(r, "dev")
        run(`git -C $r tag v1.2.2 $side`)
        @test_throws ArgumentError Ramure.line_plan(r, :maintenance, "1.2")
        @test_throws ArgumentError Ramure.line_plan(r, :hotfix, "sec"; family="1.2")
        run(`git -C $r tag -d v1.2.2`)
        @test Ramure.line_plan(r, :maintenance, "1.2").action === :existing
        # Maintenance lines target a tag and are not work-integrable.
        @test_throws ArgumentError Ramure.integrate_line_plan(r, "v1.2/dev")
        # An annotated functional tag still resolves to its commit.
        run(`git -C $r tag -a -m annotated v1.3.0 $base`)
        aplan = Ramure.line_plan(r, :maintenance, "1.3")
        @test aplan.base == base
        @test aplan.target == "v1.3.0"
        Ramure.apply_line!(aplan)
        @test Ramure.headref(r, "v1.3/dev") == base
        @test Ramure.work_target(r, "v1.3/dev") == "v1.3.0"
    end
end

@testset "A new maintenance line may not skip released patches" begin
    mktempdir() do root
        r = repo(root, "Epsilon")
        base = Ramure.headref(r, "dev")
        run(`git -C $r tag v1.2.0`)
        run(`git -C $r commit --allow-empty -qm next`)
        next = Ramure.headref(r, "dev")
        run(`git -C $r tag v1.2.1`)
        @test_throws ArgumentError Ramure.line_plan(r, :maintenance, "1.2")
        run(`git -C $r branch v1.2/dev v1.2.1`)
        plan = Ramure.line_plan(r, :maintenance, "1.2")
        @test plan.action === :existing
        @test plan.base == base
        @test plan.tip == next
        Ramure.apply_line!(plan)
        @test Ramure.headref(r, "v1.2/dev") == next
        @test Ramure.work_target(r, "v1.2/dev") == "v1.2.0"
    end
end

@testset "Hotfix lines target their maintenance line" begin
    mktempdir() do root
        r = repo(root, "Zeta")
        git(args...) = Ramure.git(r, args...)
        dev = Ramure.headref(r, "dev")
        run(`git -C $r tag v1.2.0`)
        Ramure.apply_line!(Ramure.line_plan(r, :maintenance, "1.2"))
        mb = Ramure.headref(r, "v1.2/dev")
        @test mb == dev
        @test_throws ArgumentError Ramure.line_plan(r, :hotfix, "sec")
        @test_throws ArgumentError Ramure.line_plan(r, :hotfix, "sec"; family="9.9")
        plan = Ramure.line_plan(r, :hotfix, "sec"; family="1.2")
        @test plan.branch == "hotfix/sec"
        @test plan.target == "v1.2/dev"
        @test plan.base == mb
        @test plan.kind === :hotfix
        @test plan.name == "sec"
        @test plan.family == "1.2"
        @test Ramure.line_plan(r, :hotfix, "sec"; family="v1.2").pin == plan.pin
        Ramure.apply_line!(plan)
        @test Ramure.headref(r, "hotfix/sec") == mb
        @test Ramure.work_target(r, "hotfix/sec") == "v1.2/dev"
        run(`git -C $r switch -q hotfix/sec`)
        write(joinpath(r, "sec.jl"), "42")
        run(`git -C $r add sec.jl`)
        run(`git -C $r commit -qm hotfix`)
        tip = Ramure.headref(r, "hotfix/sec")
        review = Ramure.integrate_line_plan(r, "hotfix/sec")
        @test review.target == "v1.2/dev"
        @test review.base == mb
        @test review.tip == tip
        result = Ramure.integrate_line!(review; validate=Returns(true))
        @test Ramure.headref(r, "v1.2/dev") == result.candidate
        @test git("show", "-s", "--format=%P", "v1.2/dev") == "$mb $tip"
        @test Ramure.headref(r, "hotfix/sec") == tip
        @test Ramure.headref(r, "dev") == dev
        @test Ramure.work_target(r, "hotfix/sec") == "v1.2/dev"
        # The integration commit carries the trailers propagation reads.
        message = git("show", "-s", "--format=%B", "v1.2/dev")
        @test occursin("Ramure-Work: hotfix/sec", message)
        @test occursin("Ramure-Target: v1.2/dev", message)
        # A recorded target cannot be silently retargeted to another family.
        run(`git -C $r tag v1.3.0 $dev`)
        Ramure.apply_line!(Ramure.line_plan(r, :maintenance, "1.3"))
        @test_throws ArgumentError Ramure.line_plan(r, :hotfix, "sec"; family="1.3")
    end
end

@testset "A custom maintenance suffix names the maintenance line" begin
    mktempdir() do root
        r = repo(root, "Eta")
        file = joinpath(r, "Project.toml")
        write(file, replace(read(file, String), "[ramure.targets.play]" =>
            "[ramure]\nmaintenance_suffix = \"maint\"\n[ramure.targets.play]"))
        run(`git -C $r commit -qam config`)
        run(`git -C $r tag v1.2.0`)
        plan = Ramure.line_plan(r, :maintenance, "1.2")
        @test plan.branch == "v1.2/maint"
        Ramure.apply_line!(plan)
        @test Ramure.work_target(r, "v1.2/maint") == "v1.2.0"
        hotfix = Ramure.line_plan(r, :hotfix, "x"; family="1.2")
        @test hotfix.target == "v1.2/maint"
        @test hotfix.branch == "hotfix/x"
    end
end

@testset "Line names refuse collisions and remote-only branches" begin
    mktempdir() do root
        r = repo(root, "Theta")
        run(`git -C $r branch fix dev`)
        @test_throws ArgumentError Ramure.line_plan(r, :fix, "nav")
        run(`git -C $r branch -D fix`)
        @test Ramure.line_plan(r, :fix, "nav").action === :create
        run(`git -C $r branch fix/nav/sub dev`)
        @test_throws ArgumentError Ramure.line_plan(r, :fix, "nav")
        run(`git -C $r branch -D fix/nav/sub`)
        @test Ramure.line_plan(r, :fix, "nav").action === :create
        run(`git -C $r update-ref refs/remotes/origin/fix/remote dev`)
        @test_throws ArgumentError Ramure.line_plan(r, :fix, "remote")
        run(`git -C $r update-ref -d refs/remotes/origin/fix/remote`)
        @test Ramure.line_plan(r, :fix, "remote").action === :create
    end
end

@testset "Integration review refuses busy or empty targets" begin
    mktempdir() do root
        r = repo(root, "Iota")
        Ramure.apply_line!(Ramure.line_plan(r, :fix, "nav"))
        run(`git -C $r switch -q fix/nav`)
        @test_throws ArgumentError Ramure.integrate_line_plan(r, "fix/nav")
        run(`git -C $r commit --allow-empty -qm work`)
        run(`git -C $r switch -q dev`)
        @test_throws ArgumentError Ramure.integrate_line_plan(r, "fix/nav")
        run(`git -C $r switch -q fix/nav`)
        review = Ramure.integrate_line_plan(r, "fix/nav")
        @test review.target == "dev"
        @test review.tip == Ramure.headref(r, "fix/nav")
    end
end

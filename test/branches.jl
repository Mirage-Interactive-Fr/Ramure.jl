@testset "Branch and worktree reviews are read-only and deterministic" begin
    mktempdir() do root
        r = repo(root, "Branches")
        git(args...) = Ramure.git(r, args...)
        before = git("show-ref")
        plan = Ramure.branches_plan(r, ["branch"])
        @test plan.root == realpath(r)
        @test plan.args == ["branch"]
        @test plan.action === :branch
        @test plan.external === false
        @test length(plan.pin) == 64
        @test plan.pin == Ramure.branches_plan(r, ["branch"]).pin
        @test plan.steps isa Vector{String}
        @test !isempty(plan.steps)
        @test plan.rows isa Vector{Dict{String,String}}
        @test all(row -> all(value -> value isa String, values(row)), plan.rows)
        @test sort([row["branch"] for row in plan.rows]) == ["dev", "main"]
        dev = only(filter(row -> row["branch"] == "dev", plan.rows))
        @test dev["tip"] == Ramure.headref(r, "dev")
        @test dev["current"] == "true"
        @test realpath(dev["worktree"]) == realpath(r)
        @test dev["upstream"] == ""
        main = only(filter(row -> row["branch"] == "main", plan.rows))
        @test main["current"] == "false"
        @test main["worktree"] == ""
        @test git("show-ref") == before
        @test !isfile(Ramure.journal(r))
        @test Ramure.inspect_repo(r).branch == "dev"
        # New refs change the review and the pin; removing them restores it.
        run(`git -C $r branch topic dev`)
        @test Ramure.branches_plan(r, ["branch"]).pin != plan.pin
        @test "topic" in [row["branch"] for row in Ramure.branches_plan(r, ["branch"]).rows]
        run(`git -C $r branch -D topic`)
        @test Ramure.branches_plan(r, ["branch"]).pin == plan.pin
        # A configured upstream is reported as a ref name, never as a URL.
        run(`git -C $r config branch.dev.remote origin`)
        run(`git -C $r config branch.dev.merge refs/heads/dev`)
        uplan = Ramure.branches_plan(r, ["branch"])
        @test only(filter(row -> row["branch"] == "dev", uplan.rows))["upstream"] == "origin/dev"
        @test uplan.pin != plan.pin
        run(`git -C $r config --unset branch.dev.remote`)
        run(`git -C $r config --unset branch.dev.merge`)
        @test Ramure.branches_plan(r, ["branch"]).pin == plan.pin
        run(`git -C $r remote set-url origin https://user:secret@example.invalid/Branches`)
        @test !any(row -> any(value -> occursin("secret", value), values(row)),
            Ramure.branches_plan(r, ["branch"]).rows)
        @test Ramure.branches_plan(r, ["branch"]).pin == plan.pin
        run(`git -C $r remote set-url origin https://example.invalid/Branches`)
        # Worktree review lists the main checkout.
        wplan = Ramure.branches_plan(r, ["worktree"])
        @test wplan.action === :worktree
        @test wplan.external === false
        @test length(wplan.rows) == 1
        row = only(wplan.rows)
        @test realpath(row["path"]) == realpath(r)
        @test row["branch"] == "dev"
        @test row["head"] == Ramure.headref(r, "dev")
        @test row["detached"] == "false"
        @test row["current"] == "true"
        @test wplan.pin == Ramure.branches_plan(r, ["worktree"]).pin
        @test git("show-ref") == before
        # A linked worktree appears with its branch and marks occupancy.
        other = joinpath(root, "other")
        run(`git -C $r worktree add -q $other main`)
        wplan2 = Ramure.branches_plan(r, ["worktree"])
        @test length(wplan2.rows) == 2
        @test wplan2.pin != wplan.pin
        linked = only(filter(row -> realpath(row["path"]) == realpath(other), wplan2.rows))
        @test linked["branch"] == "main"
        @test linked["current"] == "false"
        @test linked["detached"] == "false"
        bplan = Ramure.branches_plan(r, ["branch"])
        mainrow = only(filter(row -> row["branch"] == "main", bplan.rows))
        @test realpath(mainrow["worktree"]) == realpath(other)
        @test only(filter(row -> row["branch"] == "dev", bplan.rows))["current"] == "true"
        run(`git -C $r worktree remove $other`)
        @test Ramure.branches_plan(r, ["worktree"]).pin == wplan.pin
        @test Ramure.branches_plan(r, ["branch"]).pin == plan.pin
        # Detached worktrees are reported without a branch.
        detached = joinpath(root, "detached")
        run(`git -C $r worktree add -q --detach $detached HEAD`)
        drow = only(filter(row -> realpath(row["path"]) == realpath(detached),
            Ramure.branches_plan(r, ["worktree"]).rows))
        @test drow["branch"] == ""
        @test drow["detached"] == "true"
        @test drow["current"] == "false"
        run(`git -C $r worktree remove $detached`)
        @test Ramure.branches_plan(r, ["worktree"]).pin == wplan.pin
        # Detached checkouts still list, with no current branch.
        run(`git -C $r switch -q --detach HEAD`)
        dlist = Ramure.branches_plan(r, ["branch"])
        @test all(row -> row["current"] == "false", dlist.rows)
        @test dlist.pin != plan.pin
        wdetach = Ramure.branches_plan(r, ["worktree"])
        @test only(wdetach.rows)["detached"] == "true"
        @test only(wdetach.rows)["branch"] == ""
        @test only(wdetach.rows)["current"] == "true"
        run(`git -C $r switch -q dev`)
        @test Ramure.branches_plan(r, ["branch"]).pin == plan.pin
        @test Ramure.branches_plan(r, ["worktree"]).pin == wplan.pin
        # Invalid requests are refused without writing.
        @test_throws ArgumentError Ramure.branches_plan(r, String[])
        @test_throws ArgumentError Ramure.branches_plan(r, ["unknown"])
        @test_throws ArgumentError Ramure.branches_plan(r, ["branch", "extra"])
        @test_throws ArgumentError Ramure.branches_plan(r, ["worktree", "extra"])
        @test_throws ArgumentError Ramure.branches_plan(r, ["switch"])
        @test_throws ArgumentError Ramure.branches_plan(r, ["switch", "dev", "extra"])
        @test_throws ArgumentError Ramure.branches_plan(r, ["switch", "-x"])
        @test_throws ArgumentError Ramure.branches_plan(r, ["switch", "a b"])
        @test_throws ArgumentError Ramure.branches_plan(r, ["switch", "missing"])
        @test_throws ProcessFailedException Ramure.branches_plan(joinpath(root, "absent"), ["branch"])
        @test git("show-ref") == before
        @test Ramure.inspect_repo(r).branch == "dev"
        @test !isfile(Ramure.journal(r))
    end
end

@testset "Reviewed switches move only clean checkouts" begin
    mktempdir() do root
        r = repo(root, "Switch")
        git(args...) = Ramure.git(r, args...)
        base = Ramure.headref(r, "dev")
        run(`git -C $r branch fix/nav dev`)
        before = git("show-ref")
        plan = Ramure.branches_plan(r, ["switch", "fix/nav"])
        @test plan.action === :switch
        @test plan.branch == "fix/nav"
        @test plan.tip == base
        @test plan.from == "dev"
        @test plan.head == base
        @test plan.current === false
        @test plan.external === false
        @test plan.root == realpath(r)
        @test plan.args == ["switch", "fix/nav"]
        @test length(plan.pin) == 64
        @test plan.pin == Ramure.branches_plan(r, ["switch", "fix/nav"]).pin
        @test !isempty(plan.steps)
        @test only(plan.rows)["branch"] == "fix/nav"
        @test only(plan.rows)["from"] == "dev"
        @test only(plan.rows)["tip"] == base
        @test only(plan.rows)["current"] == "false"
        # Planning never writes.
        @test git("show-ref") == before
        @test Ramure.inspect_repo(r).branch == "dev"
        @test !isfile(Ramure.journal(r))
        # A stale pin is refused before anything moves.
        @test_throws ArgumentError Ramure.branches_apply!(merge(plan, (pin=repeat("0", 64),)))
        @test Ramure.inspect_repo(r).branch == "dev"
        # The reviewed switch applies under the lock and verifies the result.
        applied = Ramure.branches_apply!(plan)
        @test Ramure.inspect_repo(r).branch == "fix/nav"
        @test Ramure.inspect_repo(r).head == base
        @test !Ramure.inspect_repo(r).dirty
        @test applied.current === true
        @test applied.state === :complete
        @test applied.pin != plan.pin
        @test Ramure.headref(r, "dev") == base
        @test git("show-ref") == before
        # Reapplying the same review is accepted only as its own completed effect.
        again = Ramure.branches_apply!(plan)
        @test again.current === true
        @test again.state === :complete
        @test Ramure.inspect_repo(r).branch == "fix/nav"
        # A different stale review is not mistaken for the completed effect.
        stale2 = Ramure.branches_plan(r, ["switch", "main"])
        run(`git -C $r switch -q dev`)
        @test_throws ArgumentError Ramure.branches_apply!(stale2)
        @test Ramure.inspect_repo(r).branch == "dev"
        # Switching to the current branch is a verified no-op.
        here = Ramure.branches_plan(r, ["switch", "dev"])
        @test here.current === true
        hereapplied = Ramure.branches_apply!(here)
        @test hereapplied.current === true
        @test hereapplied.state === :complete
        @test Ramure.inspect_repo(r).branch == "dev"
        # A round trip through fresh reviews.
        forth = Ramure.branches_plan(r, ["switch", "fix/nav"])
        Ramure.branches_apply!(forth)
        @test Ramure.inspect_repo(r).branch == "fix/nav"
        back = Ramure.branches_plan(r, ["switch", "dev"])
        @test back.from == "fix/nav"
        Ramure.branches_apply!(back)
        @test Ramure.inspect_repo(r).branch == "dev"
        # A plan goes stale when the checkout moves underneath it.
        stale = Ramure.branches_plan(r, ["switch", "fix/nav"])
        run(`git -C $r switch -q main`)
        @test_throws ArgumentError Ramure.branches_apply!(stale)
        @test Ramure.inspect_repo(r).branch == "main"
        run(`git -C $r switch -q dev`)
        # A detached checkout can be attached to a reviewed branch.
        run(`git -C $r switch -q --detach HEAD`)
        dattach = Ramure.branches_plan(r, ["switch", "main"])
        @test dattach.from == "(detached)"
        @test dattach.current === false
        Ramure.branches_apply!(dattach)
        @test Ramure.inspect_repo(r).branch == "main"
        Ramure.branches_apply!(Ramure.branches_plan(r, ["switch", "dev"]))
        @test Ramure.inspect_repo(r).branch == "dev"
        # Dirty checkouts are refused and preserved.
        write(joinpath(r, "untracked"), "keep")
        @test_throws ArgumentError Ramure.branches_plan(r, ["switch", "fix/nav"])
        @test read(joinpath(r, "untracked"), String) == "keep"
        rm(joinpath(r, "untracked"))
        write(joinpath(r, "play.jl"), "dirty")
        @test_throws ArgumentError Ramure.branches_plan(r, ["switch", "main"])
        @test read(joinpath(r, "play.jl"), String) == "dirty"
        run(`git -C $r checkout -q -- play.jl`)
        # A branch occupied in another worktree is refused.
        other = joinpath(root, "other")
        run(`git -C $r worktree add -q $other fix/nav`)
        @test_throws ArgumentError Ramure.branches_plan(r, ["switch", "fix/nav"])
        run(`git -C $r worktree remove $other`)
        @test Ramure.branches_plan(r, ["switch", "fix/nav"]).action === :switch
        # An incomplete group journal blocks the apply under the lock.
        journal = Ramure.journal(r)
        Ramure.write_journal(journal, Dict{String,Any}("complete"=>false))
        @test_throws ArgumentError Ramure.branches_apply!(Ramure.branches_plan(r, ["switch", "fix/nav"]))
        @test Ramure.inspect_repo(r).branch == "dev"
        rm(journal)
        # List plans revalidate without writing and refuse stale pins.
        list = Ramure.branches_plan(r, ["branch"])
        listed = Ramure.branches_apply!(list)
        @test listed.pin == list.pin
        @test listed.state === :complete
        @test Ramure.branches_apply!(Ramure.branches_plan(r, ["worktree"])).action === :worktree
        @test_throws ArgumentError Ramure.branches_apply!(merge(list, (pin=repeat("0", 64),)))
        @test Ramure.inspect_repo(r).branch == "dev"
        @test git("show-ref") == before
    end
end

@testset "Line application optionally selects work branches" begin
    mktempdir() do root
        r = repo(root, "Select")
        git(args...) = Ramure.git(r, args...)
        base = Ramure.headref(r, "dev")
        # The default never moves the checkout.
        plan = Ramure.line_plan(r, :fix, "nav")
        @test Ramure.apply_line!(plan).action === :create
        @test Ramure.inspect_repo(r).branch == "dev"
        @test Ramure.headref(r, "fix/nav") == base
        # select=true creates the work branch and switches to it.
        applied = Ramure.apply_line!(Ramure.line_plan(r, :work, "draft"); select=true)
        @test applied.action === :create
        @test Ramure.inspect_repo(r).branch == "work/draft"
        @test Ramure.inspect_repo(r).head == base
        @test !Ramure.inspect_repo(r).dirty
        @test Ramure.work_target(r, "work/draft") == "dev"
        # An existing work branch is selected without moving its tip.
        run(`git -C $r switch -q dev`)
        @test Ramure.apply_line!(Ramure.line_plan(r, :work, "draft"); select=true).action === :existing
        @test Ramure.inspect_repo(r).branch == "work/draft"
        @test Ramure.headref(r, "work/draft") == base
        # Selecting the current branch is a verified no-op.
        @test Ramure.apply_line!(Ramure.line_plan(r, :work, "draft"); select=true).action === :existing
        @test Ramure.inspect_repo(r).branch == "work/draft"
        # fix and bugfix lines select as well.
        run(`git -C $r switch -q dev`)
        Ramure.apply_line!(Ramure.line_plan(r, :bugfix, "b"); select=true)
        @test Ramure.inspect_repo(r).branch == "bugfix/b"
        run(`git -C $r switch -q dev`)
        Ramure.apply_line!(Ramure.line_plan(r, :fix, "f"); select=true)
        @test Ramure.inspect_repo(r).branch == "fix/f"
        # Maintenance lines refuse selection before anything is written.
        run(`git -C $r switch -q dev`)
        run(`git -C $r tag v1.2.0`)
        before = git("show-ref")
        mplan = Ramure.line_plan(r, :maintenance, "1.2")
        @test mplan.action === :create
        @test_throws ArgumentError Ramure.apply_line!(mplan; select=true)
        @test git("show-ref") == before
        @test Ramure.inspect_repo(r).branch == "dev"
        # Maintenance still applies without selection and never switches.
        Ramure.apply_line!(Ramure.line_plan(r, :maintenance, "1.2"))
        @test Ramure.headref(r, "v1.2/dev") == base
        @test Ramure.inspect_repo(r).branch == "dev"
        # Hotfix lines select onto their maintenance line.
        hot = Ramure.line_plan(r, :hotfix, "sec"; family="1.2")
        Ramure.apply_line!(hot; select=true)
        @test Ramure.inspect_repo(r).branch == "hotfix/sec"
        @test Ramure.headref(r, "hotfix/sec") == Ramure.headref(r, "v1.2/dev")
        run(`git -C $r switch -q dev`)
        # A checkout dirtied after planning blocks selection and is preserved.
        plan3 = Ramure.line_plan(r, :fix, "dirty")
        write(joinpath(r, "untracked"), "keep")
        @test_throws ArgumentError Ramure.apply_line!(plan3; select=true)
        @test read(joinpath(r, "untracked"), String) == "keep"
        @test isempty(git("branch", "--list", "fix/dirty"))
        rm(joinpath(r, "untracked"))
        # Without selection the same plan applies and stays put.
        Ramure.apply_line!(plan3)
        @test Ramure.inspect_repo(r).branch == "dev"
        @test Ramure.headref(r, "fix/dirty") == base
        # A branch occupied in another worktree after planning blocks selection.
        other = joinpath(root, "other")
        plan5 = Ramure.line_plan(r, :fix, "dirty")
        run(`git -C $r worktree add -q $other fix/dirty`)
        @test_throws ArgumentError Ramure.apply_line!(plan5; select=true)
        @test Ramure.inspect_repo(r).branch == "dev"
        run(`git -C $r worktree remove $other`)
        Ramure.apply_line!(plan5; select=true)
        @test Ramure.inspect_repo(r).branch == "fix/dirty"
        run(`git -C $r switch -q dev`)
        # Selection updates the working tree to the branch tip.
        write(joinpath(r, "nav.jl"), "42")
        run(`git -C $r add nav.jl`)
        run(`git -C $r commit -qm nav`)
        tip = Ramure.headref(r, "dev")
        Ramure.apply_line!(Ramure.line_plan(r, :fix, "files"); select=true)
        @test Ramure.inspect_repo(r).branch == "fix/files"
        write(joinpath(r, "extra.jl"), "1")
        run(`git -C $r add extra.jl`)
        run(`git -C $r commit -qm extra`)
        fip = Ramure.headref(r, "fix/files")
        run(`git -C $r switch -q dev`)
        @test !isfile(joinpath(r, "extra.jl"))
        Ramure.apply_line!(Ramure.line_plan(r, :fix, "files"); select=true)
        @test Ramure.inspect_repo(r).branch == "fix/files"
        @test Ramure.inspect_repo(r).head == fip
        @test read(joinpath(r, "extra.jl"), String) == "1"
        @test Ramure.headref(r, "dev") == tip
    end
end

@testset "Branch actions flow through the intent API" begin
    mktempdir() do root
        r = repo(root, "Intent")
        run(`git -C $r branch fix/nav dev`)
        base = Ramure.headref(r, "dev")
        review = intent_plan(:branch; root=r)
        @test review.kind === :read
        @test review.external === false
        @test any(row -> row["branch"] == "fix/nav", review.rows)
        @test execute_intent!(review; expected=review.pin).state === :complete
        @test Ramure.inspect_repo(r).branch == "dev"
        @test isempty(Ramure.git(r, "status", "--porcelain"))
        wreview = intent_plan(:worktree; root=r)
        @test wreview.kind === :read
        @test only(wreview.rows)["branch"] == "dev"
        @test execute_intent!(wreview; expected=wreview.pin).state === :complete
        switch = intent_plan(:switch; root=r, arguments=["fix/nav"])
        @test switch.kind === :branches
        @test switch.external === false
        @test execute_intent!(switch; expected=switch.pin).state === :complete
        @test Ramure.inspect_repo(r).branch == "fix/nav"
        @test Ramure.inspect_repo(r).head == base
        # A stale approval is refused before anything moves.
        @test_throws ArgumentError execute_intent!(switch; expected=switch.pin)
        @test Ramure.inspect_repo(r).branch == "fix/nav"
        back = intent_plan(:switch; root=r, arguments=["dev"])
        @test execute_intent!(back; expected=back.pin).state === :complete
        @test Ramure.inspect_repo(r).branch == "dev"
        # Dirty checkouts and missing branches are refused at review time.
        write(joinpath(r, "untracked"), "keep")
        @test_throws ArgumentError intent_plan(:switch; root=r, arguments=["main"])
        @test read(joinpath(r, "untracked"), String) == "keep"
        rm(joinpath(r, "untracked"))
        @test_throws ArgumentError intent_plan(:switch; root=r, arguments=["missing"])
        @test_throws ArgumentError intent_plan(:switch; root=r, arguments=String[])
        @test Ramure.inspect_repo(r).branch == "dev"
        @test isempty(Ramure.git(r, "status", "--porcelain"))
    end
end

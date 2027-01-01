@testset "shared intent commit reviews staged content and rejects stale plans" begin
    mktempdir() do parent
        root = repo(parent, "Commit")
        origin = joinpath(parent, "commit-origin.git")
        run(`git clone -q --bare $root $origin`)
        run(`git -C $root remote set-url origin $origin`)
        run(`git -C $root fetch -q origin`)
        run(`git -C $root switch -qc feature/nav`)

        write(joinpath(root, "play.jl"), "42\n")
        write(joinpath(root, "notes.txt"), "preserve\n")
        run(`git -C $root add play.jl`)
        base = Ramure.headref(root, "feature/nav")
        plan = Ramure.intent_plan(:commit; root=root, name="nav", message="staged work")
        apply(plan) = Ramure.execute_intent!(plan; expected=plan.pin, validate=Returns(true))

        @test plan.action === :commit
        @test only(plan.rows)["path"] == realpath(root)
        @test only(plan.rows)["staged"] == "play.jl"
        @test plan.pin == Ramure.intent_plan(
            :commit; root=root, name="nav", message="staged work").pin
        @test Ramure.headref(root, "feature/nav") == base
        @test_throws ArgumentError Ramure.execute_intent!(plan;
            expected=repeat("0", 64), validate=Returns(true))
        @test Ramure.headref(root, "feature/nav") == base

        # Changing the index after approval must not commit either version.
        write(joinpath(root, "extra.jl"), "extra\n")
        run(`git -C $root add extra.jl`)
        changed = Ramure.intent_plan(:commit; root=root, name="nav", message="staged work")
        @test changed.pin != plan.pin
        @test_throws ArgumentError apply(plan)
        @test Ramure.headref(root, "feature/nav") == base

        # Restore the exact reviewed index; untracked files remain untouched.
        run(`git -C $root reset -q`)
        run(`git -C $root add play.jl`)
        @test Ramure.intent_plan(
            :commit; root=root, name="nav", message="staged work").pin == plan.pin
        result = apply(plan)
        @test result.state === :complete
        committed = Ramure.headref(root, "feature/nav")
        @test committed != base
        @test Ramure.git(root, "show", "-s", "--format=%s", "HEAD") == "staged work"
        @test Ramure.git(root, "diff-tree", "--no-commit-id", "--name-only", "-r", "HEAD") == "play.jl"
        @test Ramure.git(root, "ls-tree", "--name-only", "HEAD", "--", "extra.jl") == ""
        @test read(joinpath(root, "notes.txt"), String) == "preserve\n"
        @test read(joinpath(root, "extra.jl"), String) == "extra\n"
        @test isempty(Ramure.git(root, "diff", "--cached", "--name-only"))

        # A fresh review of the already committed index is a no-op.
        retry = Ramure.intent_plan(:commit; root=root, name="nav", message="staged work")
        @test only(retry.rows)["state"] == "empty"
        refs = Ramure.git(root, "show-ref")
        result = apply(retry)
        @test result.state === :complete
        @test Ramure.headref(root, "feature/nav") == committed
        @test Ramure.git(root, "show-ref") == refs
        @test Ramure.git(root, "rev-list", "--count", "$base..HEAD") == "1"
    end
end

@testset "shared intent delivery separates local refs from delayed verified pushes" begin
    mktempdir() do parent
        root = repo(parent, "Delivery")
        origin = joinpath(parent, "delivery-origin.git")
        run(`git clone -q --bare $root $origin`)
        run(`git -C $root remote set-url origin $origin`)
        run(`git -C $root fetch -q origin`)
        run(`git -C $root switch -qc feature/nav`)
        apply(plan) = Ramure.execute_intent!(plan; expected=plan.pin, validate=Returns(true))

        project = joinpath(root, "Project.toml")
        write(project, replace(read(project, String), "0.5.2" => "0.5.3"))
        write(joinpath(root, "play.jl"), "42\n")
        run(`git -C $root add Project.toml play.jl`)
        commit = Ramure.intent_plan(:commit; root=root, name="nav", message="feature and version")
        @test apply(commit).state === :complete
        feature_tip = Ramure.headref(root, "feature/nav")
        base = Ramure.headref(root, "main")

        integration = Ramure.intent_plan(:integrate; root=root, name="nav")
        @test integration.action === :integrate
        @test only(integration.rows)["base"] == base
        @test only(integration.rows)["tip"] == feature_tip
        remote_refs = Ramure.git(origin, "show-ref")
        @test apply(integration).state === :complete
        integrated = Ramure.headref(root, "dev")
        @test integrated != feature_tip
        @test Ramure.git(root, "show", "-s", "--format=%P", "dev") == "$base $feature_tip"
        @test Ramure.git(origin, "show-ref") == remote_refs
        @test Ramure.headref(origin, "dev") == base

        # Publication requires the reviewed integration base on the origin.
        # Send that line explicitly, and verify that retrying is a no-op.
        integration_push = Ramure.intent_plan(:push; root=root, name="nav")
        @test integration_push.action === :push
        @test integration_push.external
        @test only(integration_push.rows)["state"] == "pending"
        @test apply(integration_push).state === :complete
        @test Ramure.headref(origin, "dev") == integrated
        @test Ramure.headref(origin, "main") == base
        integration_retry = Ramure.intent_plan(:push; root=root, name="nav")
        @test only(integration_retry.rows)["state"] == "sent"
        remote_refs = Ramure.git(origin, "show-ref")
        local_refs = Ramure.git(root, "show-ref")
        @test apply(integration_retry).state === :complete
        @test Ramure.git(origin, "show-ref") == remote_refs
        @test Ramure.git(root, "show-ref") == local_refs

        # Local-only publication advances local refs and creates the local tag,
        # but leaves every ref on the disposable bare origin unchanged.
        publication = Ramure.intent_plan(:publish; root=root, name="nav",
            local_only=true, tag_mode=:local)
        @test publication.action === :publish
        @test !publication.external
        @test only(publication.rows)["version"] == "0.5.3"
        remote_refs = Ramure.git(origin, "show-ref")
        @test apply(publication).state === :complete
        release = Ramure.headref(root, "main")
        @test release != integrated
        @test Ramure.headref(root, "dev") == release
        @test Ramure.git(root, "rev-parse", "refs/tags/v0.5.3") == release
        @test Ramure.git(origin, "show-ref") == remote_refs
        @test Ramure.headref(origin, "dev") == integrated
        @test Ramure.headref(origin, "main") == base
        @test isempty(Ramure.git(origin, "tag", "--list", "v0.5.3"))

        # Replanning an already completed local publication is also inert.
        local_retry = Ramure.intent_plan(:publish; root=root, name="nav",
            local_only=true, tag_mode=:local)
        local_refs = Ramure.git(root, "show-ref")
        @test apply(local_retry).state === :complete
        @test Ramure.git(root, "show-ref") == local_refs
        @test Ramure.git(origin, "show-ref") == remote_refs

        # The later shared push delivers the reviewed publication and tag.
        delivery = Ramure.intent_plan(:push; root=root, name="nav")
        @test delivery.action === :push
        @test delivery.external
        @test only(delivery.rows)["state"] == "pending"
        @test apply(delivery).state === :complete
        @test Ramure.headref(origin, "dev") == release
        @test Ramure.headref(origin, "main") == release
        @test Ramure.git(origin, "rev-parse", "refs/tags/v0.5.3") == release

        delivery_retry = Ramure.intent_plan(:push; root=root, name="nav")
        @test only(delivery_retry.rows)["state"] == "sent"
        remote_refs = Ramure.git(origin, "show-ref")
        local_refs = Ramure.git(root, "show-ref")
        @test apply(delivery_retry).state === :complete
        @test Ramure.git(origin, "show-ref") == remote_refs
        @test Ramure.git(root, "show-ref") == local_refs
    end
end

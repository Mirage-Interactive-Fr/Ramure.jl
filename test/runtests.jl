using Ramure, Test

@testset "CLI reports the package version independently of the current project" begin
    mktempdir() do dir
        write(joinpath(dir, "Project.toml"), "version = \"99.1.0\"\n")
        cd(dir) do
            output = IOBuffer()
            @test Ramure.cli(["--version"],output) == 0
            @test String(take!(output)) == "ramure $(Base.pkgversion(Ramure))\n"
        end
    end
end

@testset "Child diagnostics omit process environments and command arguments" begin
    cmd = `$(Base.julia_cmd()) --startup-file=no -e "exit(7)" -- private-argument`
    err = try
        run(addenv(cmd,"RAMURE_PRIVATE_TEST"=>"private-value"))
        nothing
    catch e
        e
    end
    @test err isa ProcessFailedException
    message = Ramure.cli_diagnostic(err)
    @test occursin("exit 7",message)
    @test !occursin("private",message)
    @test !occursin("RAMURE_PRIVATE_TEST",message)
end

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

@testset "Adopt an existing integration without recreating the merge" begin
    mktempdir() do parent
        root = repo(parent,"Existing")
        remote = root * ".git"
        run(`git clone -q --bare $root $remote`)
        run(`git -C $root remote set-url origin $remote`)
        base = Ramure.headref(root,"dev")
        run(`git -C $root switch -qc feature/nav`)
        write(joinpath(root,"play.jl"),"42")
        run(`git -C $root commit -qam change`)
        run(`git -C $root switch -q dev`)
        cd(root) do
            @test_throws ArgumentError adoption_review("nav")
            run(`git merge --no-ff -qm integrated feature/nav`)
            merged = Ramure.headref(root,"dev")
            review = adoption_review("nav")
            @test only(review.rows)["candidate"] == merged
            io = IOBuffer()
            @test Ramure.cli(["plan","adopt","nav"],io) == 0
            @test endswith(String(take!(io)), "Review $(review.pin)\n")
            @test_throws ArgumentError adopt_integration!("nav";expected="old",validate=Returns(true))
            @test_throws ArgumentError adopt_integration!("nav";expected=review.pin,validate=Returns(false))
            @test_throws ArgumentError adopt_integration!("nav";expected=review.pin,validate=rows->begin
                write("late","preserve")
                true
            end)
            @test read("late",String) == "preserve"
            rm("late")
            @test !isfile(Ramure.journal(root))
            @test adopt_integration!("nav";expected=review.pin,validate=Returns(true))["complete"]
            @test Ramure.headref(remote,"dev") == base
            @test Ramure.headref(root,"dev") == merged
            plan = push_review("nav",:integrate)
            @test only(push_group!("nav",:integrate;expected=plan.pin).rows).state == :sent
            @test Ramure.headref(remote,"dev") == merged
            @test Ramure.headref(remote,"main") == base
            @test_throws ArgumentError adoption_review("nav")
        end
    end
end

@testset "Candidate tests import the other unregistered candidate" begin
    mktempdir() do root
        rows = Dict{String,String}[]
        id = "80ca112e-dd08-461a-9446-401df516dc16"
        for (i,name) in enumerate(("Copper","Wire"))
            p = repo(root,name)
            body = i == 1 ? "value()=41" : "import Copper; value()=Copper.value()+1"
            uuid = i == 1 ? id : "09da3a49-c1ca-4fdc-b20c-5d11f826608e"
            write(joinpath(p,"Project.toml"), "name='$name'\nuuid='$uuid'\nversion='1.1.0'\n" *
                (i == 1 ? "" : "[deps]\nCopper='$id'\n[compat]\nCopper='1.1'\n"))
            write(joinpath(mkdir(joinpath(p,"src")),name*".jl"),"module $name; $body; end")
            check = i == 1 ? "" : "@assert realpath(pkgdir(Wire.Copper)) == realpath(joinpath(@__DIR__,\"..\",\"..\",\"1\"))"
            write(joinpath(mkdir(joinpath(p,"test")),"runtests.jl"),
                "using $name; @assert $name.value() == $(40+i); $check")
            run(`git -C $p add .`)
            run(`git -C $p commit -qm candidate`)
            push!(rows,Dict("root"=>p,"candidate"=>inspect_repo(p).head))
        end
        write(joinpath(root,"Copper","src","Copper.jl"),"error(\"live checkout\")")
        @test Ramure.test_candidates(rows)
        @test !isfile(joinpath(root,"Wire","Manifest.toml"))
        @test inspect_repo(first(rows)["root"]).dirty
        @test !inspect_repo(last(rows)["root"]).dirty
    end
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

# Simulate another writer while the last member is changing. Only the
# disposable repository runs the hook, and the marker is never tracked.
function concurrent_edit(f, repo, hook, target)
    mktempdir() do hooks
        path = joinpath(hooks,hook)
        write(path, "#!/bin/sh\nprintf concurrent > \"\$RAMURE_TEST_MARKER\"\n")
        chmod(path,0o755)
        run(`git -C $repo config core.hooksPath $hooks`)
        try
            withenv(f,"RAMURE_TEST_MARKER"=>target)
        finally
            run(`git -C $repo config --unset core.hooksPath`)
        end
    end
    @test read(target,String) == "concurrent"
    rm(target)
end

@testset "coordinated work and recovery" begin
    mktempdir() do root
        paths = [repo(root, name) for name in ("X", "Y", "Z")]
        x, y, z = paths
        for p in paths
            remote = p * ".git"
            run(`git clone -q --bare $p $remote`)
            run(`git -C $p remote set-url origin $remote`)
        end
        write(joinpath(root, "Project.toml"), """
        [ramure.repositories.X]
        path = "X"
        origin = $(repr(x * ".git"))
        [ramure.repositories.Y]
        path = "Y"
        origin = $(repr(y * ".git"))
        [ramure.features.nav]
        members = ["Y", "X"]
        [ramure.features.nav.depends_on]
        Y = ["X"]
        """)
        group = feature_members("nav", root)
        @test first.(group) == realpath.([x, y])
        @test_throws ArgumentError feature_members("other", root)
        @test_throws ArgumentError Ramure.toposort(["A"], Dict("A"=>["A"]))
        write(joinpath(y, "untracked"), "important")
        @test_throws ArgumentError checkout!("nav", group)
        @test inspect_repo(x).branch == "dev"
        rm(joinpath(y, "untracked"))
        concurrent_edit(y,"post-checkout",joinpath(x,"concurrent")) do
            @test_throws "Dirty checkout" checkout!("nav",group)
            @test !operation_status(x)["complete"]
        end
        marker = Ramure.participant_file(Ramure.common_dir(y))
        @test Ramure.TOML.parsefile(marker)["journal"] == Ramure.journal(x)
        @test_throws "Pending group operation" checkout!("other",reverse(group))
        @test_throws "Pending group operation" checkout!("other",group[2:2])
        @test inspect_repo(y).branch == "feature/nav"
        @test resume!("nav",group)["complete"]
        @test !ispath(marker)
        @test checkout!("nav", group)["complete"]
        @test inspect_repo(z).branch == "dev"
        @test checkout!("nav", group)["complete"]
        @test inspect_repo(y).branch == "feature/nav"
        @test resume!("nav", group)["complete"]
        for p in [x, y]
            write(joinpath(p, "play.jl"), "42")
            run(`git -C $p commit -qam change`)
        end
        before = Ramure.headref(x, "dev")
        @test_throws ArgumentError integrate!("nav", group; validate=rows -> false)
        @test Ramure.headref(x, "dev") == before
        review = integration_review("nav",group)
        @test review.pin != integration_review("nav",reverse(group)).pin
        @test_throws "Integration plan changed" integrate!("nav",group;expected="old",validate=Returns(true))
        @test Ramure.headref(x,"dev") == before
        # Simulate interruption after the first local update and before recording it.
        rows = Ramure.prepare("nav", group, "integrate")
        Ramure.candidates!(rows)
        journal = Dict{String,Any}("name"=>"nav", "mode"=>"integrate", "complete"=>false, "rows"=>rows)
        journal["review"] = review.pin
        Ramure.write_journal(Ramure.journal(x), journal)
        Ramure.apply_record(rows[1], :current, "integrate")
        write(joinpath(y, "dirty"), "keep")
        @test_throws ArgumentError resume!("nav", group;expected=review.pin)
        @test Ramure.headref(y, "dev") == rows[2]["base"]
        rm(joinpath(y, "dirty"))
        @test_throws ArgumentError resume!("nav",group)
        @test_throws ArgumentError resume!("nav",group;expected="old")
        concurrent_edit(y,"reference-transaction",joinpath(x,"concurrent")) do
            @test_throws "Dirty checkout" resume!("nav",group;expected=review.pin)
            @test !operation_status(x)["complete"]
        end
        @test_throws "Pending group operation" Ramure.with_locks(Returns(true),group[2:2])
        @test resume!("nav", group;expected=review.pin)["complete"]
        @test !ispath(marker)
        @test operation_status(x)["complete"]
        for (i,p) in enumerate([x,y])
            @test Ramure.headref(p,"dev") == rows[i]["candidate"]
            @test Ramure.headref(p,"main") == rows[i]["base"]
            @test inspect_repo(p).branch == "feature/nav"
        end
    end
end

@testset "disposable environments" begin
    mktempdir() do root
        project = joinpath(root, "Project.toml")
        text = """
        [deps]
        Dates = "ade2ca70-3891-5945-98fb-dc099432e06a"
        [extras]
        Test = "8dfed614-e22c-5e08-85e1-65c5234f0b40"
        [compat]
        julia = "1.13"
        [ramure.targets.demo]
        script = "demo.jl"
        extras = ["Test"]
        """
        write(project, text)
        write(joinpath(root, "demo.jl"), """
        using Test, Dates
        @test ARGS == ["some text"]
        @test LOAD_PATH == ["@", "@stdlib"]
        @test realpath(pwd()) == realpath(@__DIR__)
        @test Date(2026,1,1) isa Date
        """)
        @test isnothing(run_target("demo"; root, args=["some text"]))
        mktempdir() do scratch
            target = prepare_target!(scratch, "demo"; root)
            @test target.environment == joinpath(realpath(scratch), "target")
            @test target.script == realpath(joinpath(root, "demo.jl"))
            @test haskey(Ramure.TOML.parsefile(joinpath(target.environment, "Project.toml"))["deps"], "Test")
            @test isfile(joinpath(target.environment, "Manifest.toml"))
            @test_throws ArgumentError prepare_target!(scratch, "demo"; root)
            @test isfile(joinpath(target.environment, "Manifest.toml"))
        end
        @test read(project, String) == text
        @test sort(readdir(root)) == ["Project.toml", "demo.jl"]
        write(project, replace(text, "[\"Test\"]"=>"[\"Absent\"]"))
        @test_throws ArgumentError read_project(root)
    end
    manifest(ver) = Ramure.TOML.parse("[[deps.A]]\nuuid = \"abc\"\nversion = \"$ver\"")
    @test_throws ArgumentError Ramure.check_shared(manifest("1.0.0"), manifest("1.0.1"))
end

@testset "Session dependencies remain outside the feature" begin
    mktempdir() do parent
        root = repo(parent,"Client")
        peer = repo(parent,"Peer")
        id = "daf172bc-20de-4040-835c-e5cd62c4c6ff"
        file = joinpath(peer,"Project.toml")
        write(file,"uuid = \"$id\"\n"*read(file,String))
        write(joinpath(mkdir(joinpath(peer,"src")),"Peer.jl"),"module Peer end")
        run(`git -C $peer add .`)
        run(`git -C $peer commit -qm package`)
        run(`git -C $peer switch -q -c personal`)
        write(joinpath(peer,"note"),"local edit")
        before = inspect_repo(peer)
        origin = root*".git"
        run(`git clone -q --bare $root $origin`)
        run(`git -C $root remote set-url origin $origin`)
        config = joinpath(parent,"Project.toml")
        text = """
        [ramure.repositories.Client]
        path = "Client"
        origin = $(repr(origin))
        [ramure.repositories.Peer]
        path = "Peer"
        origin = "https://example.invalid/Peer"
        [ramure.features.demo]
        members = ["Client"]
        local_sources = ["Peer"]
        """
        for bad in ("[\"Client\"]","[\"Peer\",\"Peer\"]","[\"Absent\"]")
            write(config,replace(text,"[\"Peer\"]"=>bad))
            @test_throws ArgumentError feature_members("demo",parent)
        end
        write(config,replace(text,"example.invalid"=>"changed.invalid"))
        @test_throws "Origin changed" Ramure.session_local_sources("demo",parent)
        write(config,text)
        group = feature_members("demo",parent)
        @test group == [realpath(root)=>origin]
        session = open_session!("demo",group;parent)
        @test length(session.members) == 1
        options = (;root,workspace=parent,parent)
        review = Ramure.session_local_sources("demo",parent)
        @test only(review).id == id
        original = read(file,String)
        write(file,original*"\n# changed")
        @test_throws "Local sources changed" resolve_session!("demo";options...,expected_sources=review)
        @test !isfile(joinpath(session.directory,"Project.toml"))
        write(file,original)
        manifest = resolve_session!("demo";options...,expected_sources=review)
        @test Ramure.identities(Ramure.manifest_data(manifest))[id][3] == realpath(peer)
        @test session_status(session).state === :matched
        @test session_context("demo";options...).session.members == session.members
        write(config,replace(text,"[\"Peer\"]"=>"[]"))
        @test_throws "source list changed" session_context("demo";options...)
        @test inspect_repo(peer) == before
        @test read(joinpath(peer,"note"),String) == "local edit"
        @test read(file,String) == original
    end
end

@testset "isolated sessions keep the primary checkouts" begin
    mktempdir() do parent
        root = repo(parent, "Library")
        uuid = "321eb832-fa6e-410b-8325-48567ab5ce5c"
        project = joinpath(root, "Project.toml")
        write(project, "uuid = \"$uuid\"\n" * read(project, String))
        mkdir(joinpath(root, "src"))
        write(joinpath(root, "src", "Library.jl"), "module Library\nanswer() = 0\nend")
        run(`git -C $root add .`)
        run(`git -C $root commit -qm package`)
        run(`git -C $root update-ref refs/remotes/origin/dev HEAD`)
        origin = root * ".git"
        run(`git clone -q --bare $root $origin`)
        run(`git -C $root remote set-url origin $origin`)
        original = inspect_repo(root)
        group = [root => origin]
        withenv("RAMURE_SESSION_PARENT"=>parent,"RAMURE_WORKSPACE"=>root) do
            cd(root) do
                @test_throws ArgumentError session_context("example")
                preview = IOBuffer()
                @test Ramure.cli(["checkout","example","--isolated","--dry-run"],preview) == 0
                @test occursin("session-",String(take!(preview)))
                @test !ispath(joinpath(parent,".ramure"))
            end
        end
        session = open_session!("example", group; parent)
        @test inspect_repo(root) == original
        dest = only(session.members).first
        @test inspect_repo(dest).branch == "feature/example"
        @test open_session!("example", group; parent).directory == session.directory
        @test session_sources(session)[uuid] == realpath(dest)
        write(joinpath(dest, "src", "Library.jl"), "module Library\nanswer() = 42\nend")
        projectroot = mkdir(joinpath(parent,"consumer"))
        write(joinpath(projectroot,"Project.toml"), """
        [deps]
        Library = "$uuid"
        [ramure.targets.test]
        script = "test.jl"
        """)
        write(joinpath(projectroot,"test.jl"), "using Library; @assert Library.answer() == 42")
        @test isnothing(run_target("test"; root=projectroot, session))
        @test inspect_repo(root) == original
        @test inspect_repo(dest).dirty
        write(joinpath(dest,"play.jl"), """
        using Library
        @assert realpath(pwd()) == realpath(@__DIR__)
        @assert realpath(pkgdir(Library)) == realpath(@__DIR__)
        @assert Library.answer() == 42
        @assert ARGS == ["--session","payload"]
        """)
        withenv("RAMURE_SESSION_PARENT"=>parent, "RAMURE_WORKSPACE"=>root) do
            cd(root) do
                @test session_context("example").root == realpath(dest)
                before = read(joinpath(dest, "Project.toml"))
                source = mkdir(joinpath(parent, "source"))
                write(joinpath(source, "Project.toml"), "")
                peer = mkdir(joinpath(source, "Peer"))
                peerid = "daf172bc-20de-4040-835c-e5cd62c4c6ff"
                write(joinpath(peer,"Project.toml"), "name='Peer'\nuuid='$peerid'\nversion='1.0.0'\n")
                write(joinpath(mkdir(joinpath(peer,"src")), "Peer.jl"), "module Peer end")
                seed = joinpath(source, "Manifest.toml")
                write(seed, """
                manifest_format = "2.0"
                [[deps.Library]]
                uuid = "$uuid"
                path = "old-library"
                [[deps.Peer]]
                uuid = "$peerid"
                path = "Peer"
                """)
                original_seed = read(seed)
                write(seed, replace(String(copy(original_seed)), "deps.Peer"=>"deps.Other"))
                @test_throws "identity changed" resolve_session!("example"; from=source)
                @test !isfile(joinpath(session.directory, "Project.toml"))
                write(seed, original_seed)
                @test Ramure.cli(["resolve","--session","example","--from",source], IOBuffer()) == 0
                lockfile = joinpath(session.directory, "Manifest.toml")
                @test julia_status(dest).manifest == lockfile
                locked = Ramure.identities(Ramure.manifest_data(lockfile))
                @test locked[peerid][3] == realpath(peer)
                @test locked[uuid][3] == realpath(dest)
                @test session_status(session).state === :matched
                saved = read(lockfile,String)
                # Pkg may normalize separators and TOML escapes Windows paths.
                function redirected_manifest(name, path)
                    manifest = Ramure.TOML.parse(saved)
                    only(manifest["deps"][name])["path"] = path
                    return sprint(Ramure.TOML.print, manifest)
                end
                redirected = redirected_manifest("Library", realpath(root))
                @test only(Ramure.TOML.parse(redirected)["deps"]["Library"])["path"] == realpath(root)
                write(lockfile,redirected)
                @test session_status(session).state === :mismatch
                @test_throws "expected" Ramure.cli(["status","julia","--session","example"],IOBuffer())
                @test_throws "expected" Ramure.checked_session_sources(session)
                @test read(lockfile,String) == redirected
                other = mkdir(joinpath(source,"PeerCopy"))
                cp(joinpath(peer,"Project.toml"),joinpath(other,"Project.toml"))
                write(lockfile,redirected_manifest("Peer", realpath(other)))
                @test any(occursin("Peer declared path differs",p) for p in session_status(session).problems)
                write(lockfile,redirected_manifest("Peer", joinpath(source,"missing")))
                @test any(occursin("Peer missing",p) for p in session_status(session).problems)
                write(lockfile,saved)
                @test read(seed) == original_seed
                @test read(joinpath(dest, "Project.toml")) == before
                @test_throws "already exists" resolve_session!("example")
                rm(lockfile)
                rm(joinpath(session.directory, "Project.toml"))
                @test session_status(session).state === :unresolved
                io = IOBuffer()
                @test Ramure.cli(["status","julia","--session","example"],io) == 0
                @test occursin(uuid * " " * realpath(dest),String(take!(io)))
                @test Ramure.cli(["run","--session","example","play","--session","payload"],io) == 0
                @test inspect_repo(root) == original
                @test_throws ArgumentError session_context("example";root=joinpath(root,"src"))
                # A nested package is only a dependency of Library, never of the consumer.
                inner = mkdir(joinpath(dest, "Inner"))
                innerid = "f31f82c2-5609-4ebe-9bc5-10c8a55673dd"
                write(joinpath(inner,"Project.toml"), "name='Inner'\nuuid='$innerid'\nversion='1.0.0'\n")
                write(joinpath(mkdir(joinpath(inner,"src")),"Inner.jl"), "module Inner\nanswer() = 73\nend")
                open(joinpath(dest,"Project.toml"),"a") do io
                    write(io,"\n[deps]\nInner='$innerid'\n[workspace]\nprojects=['Inner']\n")
                end
                write(joinpath(dest,"src","Library.jl"),"module Library\nimport Inner\nanswer() = Inner.answer()\nend")
                write(joinpath(projectroot,"test.jl"), "using Library; @assert Library.answer() == 73")
                with_target("test";root=projectroot,session) do env,script
                    @test !haskey(Ramure.TOML.parsefile(joinpath(env,"Project.toml"))["deps"],"Inner")
                    @test Ramure.identities(Ramure.manifest_data(joinpath(env,"Manifest.toml")))[innerid][3] == realpath(inner)
                    run(Ramure.julia_command(env,[script]))
                end
                run(`git -C $dest add .`)
                run(`git -C $dest commit -qm nested`)
                @test_throws "Integration branch is in use" integration_review("example",session.members)
                run(`git -C $root switch -qc independent`)
                out = IOBuffer()
                @test Ramure.cli(["plan","integrate","example","--isolated"],out) == 0
                pin = integration_review("example",session.members).pin
                @test endswith(String(take!(out)), "Review $pin\n")
                @test_throws "Integration plan changed" Ramure.cli(
                    ["integrate","example","--test","--isolated","--expect","stale"],out)
                @test integrate!("example",session.members;validate=Returns(true),expected=pin)["complete"]
                @test Ramure.cli(["resume","example","--isolated","--expect",pin],out) == 0
                review = push_review("example",:integrate;isolated=true)
                @test only(review.rows).state == :pending
                @test_throws ArgumentError push_review("example",:publish;isolated=true)
                pushed = push_group!("example",:integrate;isolated=true,expected=review.pin)
                @test only(pushed.rows).state == :sent
                @test Ramure.git(origin,"rev-parse","dev") == Ramure.headref(dest,"dev")
                run(`git -C $dest switch -q --detach`)
                @test_throws ArgumentError session_context("example")
            end
        end
    end
end

@testset "Local integration binds both bases and allows delayed push" begin
    mktempdir() do parent
        root = repo(parent,"Library")
        origin = root * ".git"
        run(`git clone -q --bare $root $origin`)
        run(`git -C $root remote set-url origin $origin`)
        group = [realpath(root) => origin]
        upstream = inspect_repo(root).head
        run(`git -C $root commit --allow-empty -qm local`)
        base = inspect_repo(root).head
        run(`git -C $root switch -qc feature/next`)
        run(`git -C $root commit --allow-empty -qm next`)
        tip = inspect_repo(root).head
        @test_throws ArgumentError integration_review("next",group)
        review = integration_review("next",group;local_ahead=true)
        @test only(review.rows)["remote_base"] == upstream
        @test only(review.rows)["base"] == base
        cd(root) do
            io = IOBuffer()
            @test Ramure.cli(["plan","integrate","next","--local-ahead"],io) == 0
            output = String(take!(io))
            @test all(s -> occursin(s,output),(upstream,base,review.pin))
        end
        apply(pin) = integrate!("next",group;local_ahead=true,validate=Returns(true),expected=pin)
        @test_throws ArgumentError apply(nothing)
        @test_throws ArgumentError apply("wrong")
        run(`git -C $origin fetch -q $root refs/heads/dev`)
        run(`git -C $origin update-ref refs/heads/dev $base $upstream`)
        @test_throws ArgumentError apply(review.pin)
        @test Ramure.headref(root,"dev") == base
        run(`git -C $origin update-ref refs/heads/dev $upstream $base`)
        apply(review.pin)
        @test Ramure.git(root,"show","-s","--format=%P","dev") == "$base $tip"
        @test Ramure.headref(origin,"dev") == upstream
        @test_throws ArgumentError resume!("next",group)
        @test resume!("next",group;expected=review.pin)["complete"]
        plan = push_review("next",:integrate;root)
        @test only(push_group!("next",:integrate;root,expected=plan.pin).rows).state == :sent
        @test Ramure.headref(origin,"dev") == Ramure.headref(root,"dev")
    end
end

@testset "reviewed local commits require explicit opt-in" begin
    mktempdir() do parent
        root = repo(parent, "Library")
        origin = root * ".git"
        run(`git clone -q --bare $root $origin`)
        run(`git -C $root remote set-url origin $origin`)
        group = [root => origin]
        upstream = inspect_repo(root).head
        run(`git -C $root commit --allow-empty -qm local`)
        local_tip = inspect_repo(root).head
        pins = Dict(origin => (upstream => local_tip))
        preview(pin) = open_session!("example",group; parent,reviewed_bases=pin,dry_run=true)
        @test_throws ArgumentError plan_checkout("example",group)
        @test_throws ArgumentError preview(Dict())
        @test_throws ArgumentError preview(Dict("other" => (upstream => local_tip)))
        @test_throws ArgumentError preview(Dict(origin => (upstream => upstream)))
        @test only(preview(pins)).base == local_tip
        @test !ispath(joinpath(parent,".ramure"))
        @test isempty(Ramure.git(root,"branch","--list","feature/example"))
        run(`git -C $root push -q origin HEAD:refs/heads/another`)
        run(`git -C $origin update-ref refs/heads/dev $local_tip $upstream`)
        @test_throws ArgumentError preview(pins)
        run(`git -C $origin update-ref refs/heads/dev $upstream $local_tip`)
        session = open_session!("example",group; parent,reviewed_bases=pins)
        @test inspect_repo(first(only(session.members))).head == local_tip
        @test only(preview(pins)).action == :current
        @test_throws ArgumentError plan_checkout("example",session.members)
        @test_throws ArgumentError integrate!("example",session.members;validate=Returns(true))
        @test inspect_repo(root).head == local_tip
        @test Ramure.git(origin,"rev-parse","dev") == upstream
        run(`git -C $root update-ref refs/remotes/origin/dev $local_tip`)
        @test_throws ArgumentError preview(pins)
        sibling = Ramure.git(root,"commit-tree","HEAD^{tree}","-p",upstream,"-m","peer")
        run(`git -C $root update-ref refs/remotes/origin/dev $sibling`)
        @test_throws ProcessFailedException preview(Dict(origin => (sibling => local_tip)))
    end
end

@testset "mixed product and package releases" for mode in (:local,:product)
    mktempdir() do root
        libs = repo(root, "Lib")
        game = repo(root, "Game"; app=true)
        run(`git init -q $root`)
        write(joinpath(root, "Project.toml"), """
        [ramure.repositories.Lib]
        path = "Lib"
        origin = $(repr(libs * ".git"))
        [ramure.repositories.Game]
        path = "Game"
        origin = $(repr(game * ".git"))
        [ramure.features.nav]
        members = ["Game", "Lib"]
        """)
        id = "13ae42b8-6e9a-471d-b42c-bb6d0276b65c"
        for p in (libs, game)
            file = joinpath(p,"Project.toml")
            if p == libs
                write(file, "uuid = \"$id\"\n" * read(file,String))
                run(`git -C $p commit -qam identity`)
                run(`git -C $p update-ref refs/heads/main HEAD`)
            end
            new = p == libs ? "0.5.3" : "2.0.0"
            write(file,replace(read(file,String),"0.5.2"=>new))
            if p == game
                open(file,"a") do io
                    println(io,"\n[deps]\nLib = \"$id\"\n[compat]\nLib = \"0.5\"")
                end
            end
            run(`git -C $p commit -qam version`)
            run(`git -C $p switch -qc feature/nav`)
            remote = p * ".git"
            run(`git clone -q --bare $p $remote`)
            run(`git -C $p remote set-url origin $remote`)
            run(`git -C $p fetch -q origin`)
        end
        plan = release_matrix("nav"; root)
        @test [r.name for r in plan] == ["Lib","Game"]
        @test [r.proposed for r in plan] == [v"0.5.3",v"2"]
        @test release_check(plan)
        @test_throws ArgumentError set_release!(root, "nav", "Lib", "0.5.2"; expected=plan)
        run(`git -C $libs tag v0.5.4`)
        @test_throws ArgumentError set_release!(root, "nav", "Lib", "0.5.4")
        @test_throws ArgumentError set_release!(root, "nav", "Lib", :major; expected=plan)
        run(`git -C $libs tag -d v0.5.4`)
        set_release!(root, "nav", "Lib", :major; expected=plan)
        @test_throws ArgumentError set_release!(root, "nav", "Game", :minor; expected=plan)
        @test [r.action for r in release_matrix("nav"; root)] == ["major","prepared"]
        @test_throws ArgumentError release_check(release_matrix("nav"; root))
        set_release!(root, "nav", "Lib", :patch)
        set_release!(root, "nav", "Game", "2.0.0")
        @test release_check(release_matrix("nav"; root))
        @test_throws ArgumentError publish!("nav"; root, validate=rows -> false)
        @test isempty(Ramure.git(game,"tag"))
        reviewed = release_pin("nav",release_matrix("nav";root);root,tag_mode=mode)
        remote = game * ".git"
        withenv("RAMURE_WORKSPACE"=>root) do
            out = IOBuffer()
            @test Ramure.cli(["release","check","nav"],out) == 0
            label = mode === :local ? "all-tags" : "product"
            @test occursin(label*" pin "*reviewed,String(take!(out)))
            other = mode === :local ? "--product-tags" : "--all-tags"
            @test_throws ArgumentError Ramure.cli(["publish","nav","--test",other,"--expect",reviewed],out)
            @test_throws ArgumentError Ramure.cli(["publish","nav","--test","--all-tags","--product-tags"],out)
        end
        run(`git -C $remote tag v2.1.0 main`)
        @test_throws ArgumentError publish!("nav";root,tag_mode=mode,expected=reviewed,validate=rows->true)
        run(`git -C $remote tag -d v2.1.0`)
        run(`git -C $remote branch -m main archived`)
        @test_throws ArgumentError publish!("nav";root,tag_mode=mode,expected=reviewed,validate=rows->true)
        run(`git -C $remote branch -m archived main`)
        @test_throws ArgumentError publish!("nav";root,expected=reviewed,validate=rows->true)
        before = Ramure.headref(game,"main")
        @test_throws ArgumentError publish!("nav";root,tag_mode=mode,expected=reviewed,
            validate=rows -> begin
                set_release!(root,"nav","Game","none")
                true
            end)
        @test Ramure.headref(game,"main") == before
        @test_throws ArgumentError publish!("nav";root,tag_mode=mode,expected=reviewed,validate=rows->true)
        set_release!(root,"nav","Game","2.0.0")
        @test isnothing(pending_publication("nav";root))
        # Hold a real Git lock only in the second disposable repository.
        lockfile = joinpath(Ramure.common_dir(game),"refs","heads","main.lock")
        write(lockfile,"busy")
        try
            @test_throws ProcessFailedException publish!("nav";root,tag_mode=mode,expected=reviewed,
                validate=rows -> length(rows)==2)
        finally
            rm(lockfile)
        end
        done = Ramure.headref(libs,"main")
        @test done == Ramure.headref(libs,"dev")
        @test Ramure.headref(game,"main") == before
        review = pending_publication("nav";root)
        @test review.completed == ["Lib"]
        other = last(feature_members("nav",root))
        @test_throws "Pending group operation" Ramure.with_locks(Returns(true),[other])
        @test review.pin == reviewed && review.tag_mode == mode
        @test_throws ArgumentError resume_publication!("nav";root,expected="another review")
        set_release!(root,"nav","Game","minor")
        @test_throws ArgumentError resume_publication!("nav";root,expected=reviewed)
        set_release!(root,"nav","Game","2.0.0")
        file = Ramure.journal(first(feature_members("nav",root)).first)
        data = Ramure.TOML.parsefile(file)
        modified = deepcopy(data)
        last(modified["rows"])["tag"] = "v9.0.0"
        Ramure.write_journal(file,modified)
        @test_throws ArgumentError resume_publication!("nav";root,expected=reviewed)
        @test Ramure.headref(game,"main") == before
        delete!(first(data["rows"]),"state")
        Ramure.write_journal(file,data)
        @test pending_publication("nav";root).completed == ["Lib"]
        concurrent_edit(game,"reference-transaction",joinpath(libs,"concurrent")) do
            @test_throws "Dirty checkout" resume_publication!("nav";root,expected=reviewed)
            @test !Ramure.TOML.parsefile(file)["complete"]
        end
        result = resume_publication!("nav";root,expected=reviewed)
        @test !ispath(Ramure.participant_file(Ramure.common_dir(first(other))))
        @test Ramure.headref(libs,"main") == done
        @test isnothing(pending_publication("nav";root))
        @test result["complete"] && result["pin"] == reviewed
        @test Ramure.git(game,"tag") == "v2.0.0"
        @test Ramure.git(libs,"tag") == (mode == :local ? "v0.5.3" : "")
        @test Ramure.headref(libs,"main") == Ramure.headref(libs,"dev")
        @test Ramure.destination_label("https://user:token@example.org/a.git?key=secret") == "example.org/a.git"
        @test Ramure.destination_label("git@example.org:a.git") == "example.org:a.git"
        # A stale review or a different push URL must block the whole group.
        preview = push_review("nav",:publish;root)
        @test all(r -> r.state == :pending, preview.rows)
        send(pin) = push_group!("nav",:publish;root,expected=pin)
        @test_throws ArgumentError send("wrong")
        remote_head(p,ref) = Ramure.git(p*".git","rev-parse",ref)
        run(`git -C $game remote set-url --push origin $libs`)
        @test_throws ArgumentError send(preview.pin)
        run(`git -C $game config --unset remote.origin.pushurl`)
        run(`git -C $game config remote.origin.mirror true`)
        @test_throws ArgumentError send(preview.pin)
        run(`git -C $game config --unset remote.origin.mirror`)
        @test remote_head(libs,"main") != done
        run(`git -C $remote tag v2.2.0 main`)
        @test_throws ArgumentError send(preview.pin)
        @test remote_head(libs,"main") != done
        run(`git -C $remote tag -d v2.2.0`)
        # Simulate interruption after the first repository.
        firstrow = first(preview.rows)
        @test firstrow.path == realpath(libs)
        specs = [done * ":" * first(u) for u in firstrow.updates]
        run(`git -C $libs push -q --atomic origin $specs`)
        partial = push_review("nav",:publish;root)
        @test partial.pin == preview.pin
        @test [r.state for r in partial.rows] == [:sent,:pending]
        @test remote_head(game,"main") == before
        withenv("RAMURE_WORKSPACE"=>root) do
            output = IOBuffer()
            @test Ramure.cli(["plan","push","publish","nav"],output) == 0
            @test occursin(preview.pin,String(take!(output)))
            @test Ramure.cli(["push","publish","nav","--expect",preview.pin],output) == 0
        end
        @test all(r -> r.state === :sent,send(preview.pin).rows)
        @test remote_head(game,"main") == remote_head(game,"dev") == remote_head(game,"v2.0.0")
        @test Ramure.git(libs*".git","tag") == (mode === :local ? "v0.5.3" : "")
        @test resume_publication!("nav";root)["complete"]
        withenv("RAMURE_WORKSPACE"=>root) do
            @test_throws ArgumentError Ramure.cli(["resume","publication","nav","--expect","wrong"],IOBuffer())
            @test Ramure.cli(["resume","publication","nav","--expect",reviewed],IOBuffer()) == 0
        end
    end
end

@testset "branch roles and Julia source provenance" begin
    mktempdir() do root
        dir = repo(root, "Consumer")
        project = joinpath(dir, "Project.toml")
        original = read(project, String)
        write(project, replace(original, "[ramure.targets.play]" => "[ramure]\nmaintenance_suffix=\"maint\"\nwork_prefixes=[\"feature/\",\"fix/\"]\n[ramure.targets.play]"))
        @test read_project(dir).maintenance_suffix == "maint"
        @test read_project(dir).work_prefixes == ["feature/", "fix/"]
        write(project, replace(read(project,String), "feature/" => "../"))
        @test_throws ArgumentError read_project(dir)
        write(project, original)
        @test isempty(julia_status(dir).entries)
        id = "3aaf2213-56a2-497e-b514-550494bce6d0"
        write(joinpath(dir,"Manifest.toml"), """
        manifest_format = "2.0"
        [[deps.Local]]
        path = "../Local"
        uuid = "$id"
        version = "1.0.0"
        [[deps.Remote]]
        uuid = "7f06430b-272d-4c8f-aad7-f05d826c8f77"
        repo-url = "https://example.invalid/redacted"
        """)
        status() = first(julia_status(dir).entries)
        @test status().state == :missing
        path = joinpath(mkdir(joinpath(root, "Local")), "Project.toml")
        write(path,"name = \"Local\"\nuuid = \"$id\"\nversion = \"1.1.0\"\n")
        @test status().state == :version_mismatch
        @test status().locked == "1.0.0"
        @test status().actual == "1.1.0"
        write(path, replace(read(path,String), "1.1.0"=>"1.0.0"))
        @test status().state == :matched
        write(path, replace(read(path,String), "Local"=>"Other"))
        @test status().state == :identity_mismatch
        cd(dir) do
            output = IOBuffer()
            @test Ramure.cli(["status","julia"],output) == 0
            text = String(take!(output))
            @test occursin("identity_mismatch", text)
            @test !occursin("redacted", text)
        end
    end
end

@testset "Workspace checks before the initial commit" begin
    mktempdir() do root
        run(`git init -q $root`)
        member = mkdir(joinpath(root,"Member"))
        write(joinpath(root,"Project.toml"),"[workspace]\nprojects=['Member']\n")
        write(joinpath(member,"Project.toml"),"[deps]\n")
        for dir in (root,member)
            cd(dir) do
                @test Ramure.cli(["check"],IOBuffer()) == 0
                @test Ramure.cli(["status","julia"],IOBuffer()) == 0
                @test_throws "Instantiate the Julia workspace" Ramure.cli(["check","--ci"],IOBuffer())
            end
        end
        @test !isfile(joinpath(root,"Manifest.toml"))
        run(Ramure.julia_command(root,["-e","using Pkg; Pkg.instantiate(;allow_autoprecomp=false)"]))
        for dir in (root,member)
            @test !isnothing(check_julia(dir).manifest)
        end
    end
end

@testset "CI checks the active lock without running Pkg" begin
    mktempdir() do root
        dir = repo(root, "Consumer")
        project = joinpath(dir, "Project.toml")
        id = "3aaf2213-56a2-497e-b514-550494bce6d0"
        text = read(project,String) * "\n[deps]\nLocal = \"$id\"\n"
        write(project,text)
        ci() = cd(() -> Ramure.cli(["check","--ci"], IOBuffer()), dir)
        @test ci() == 0
        file = joinpath(dir,"Manifest.toml")
        lock = """
        manifest_format = "2.0"
        [[deps.Local]]
        path = "../Local"
        uuid = "$id"
        version = "1.0.0"
        """
        write(file,lock)
        @test_throws ArgumentError ci()
        path = joinpath(mkdir(joinpath(root,"Local")), "Project.toml")
        metadata = "name=\"Local\"\nuuid=\"$id\"\nversion=\"1.0.0\"\n"
        write(path, replace(metadata,"1.0.0"=>"1.1.0"))
        @test_throws ArgumentError ci()
        write(path, replace(metadata,"Local"=>"Other"))
        @test_throws ArgumentError ci()
        write(path,metadata)
        @test ci() == 0
        write(file,"manifest_format = '2.0'\n")
        @test_throws ArgumentError ci()
        write(project,text * "[weakdeps]\nLocal='$id'\n")
        @test ci() == 0
        write(project,text)
        write(file,replace(lock,"deps.Local"=>"deps.Other"))
        @test_throws ArgumentError ci()
        write(file,lock * "[[deps.Other]]\nuuid='$id'\n")
        @test_throws ArgumentError ci()
        write(file,lock)
        write(project,text * "[compat]\nLocal='1.1'\n")
        @test_throws ArgumentError ci()
        write(project,text * "[compat]\nLocal='0.5, 1'\n")
        @test ci() == 0
        extra = "fc2ae25c-540a-42fd-9dc1-ae8a7ae58221"
        write(path,metadata * "[deps]\nHelper='$extra'\n")
        @test_throws ArgumentError ci()
        write(path,metadata * "[weakdeps]\nHelper='$extra'\n[compat]\nHelper='1'\n")
        @test ci() == 0
        helper = "[[deps.Helper]]\nuuid='$extra'\nversion='2.0.0'\n"
        write(file,lock * helper)
        @test_throws ArgumentError ci()
        write(file,lock * replace(helper,"2.0.0"=>"1.3.0"))
        @test ci() == 0
        write(path,metadata)
        write(file,lock)
        write(project,text * "[sources.Local]\nurl=\"https://example.invalid/local\"\n")
        @test_throws ArgumentError ci()
        write(project,text * "[sources.Local]\npath=\".\"\n")
        @test_throws ArgumentError ci()
        write(project,text * "[sources.Local]\npath=\"../Local\"\n")
        @test ci() == 0
        @test read(file,String) == lock
    end
end

@testset "Application workspace publication uses committed members and exact baseline tags" begin
    mktempdir() do root
        dir = repo(root,"Studio";app=true)
        git(args...) = run(`git -C $dir $args`)
        file = joinpath(dir,"Project.toml")
        baseline = "[workspace]\nprojects = ['app']\n"
        write(file,baseline)
        git("commit","-qam","workspace")
        git("update-ref","refs/heads/main","HEAD")
        mkdir(joinpath(dir,"app"))
        member = joinpath(dir,"app","Project.toml")
        id = "69753279-d31a-4694-86b7-738cdc14fe06"
        write(member,"name='Studio'\nuuid='$id'\nversion='1.1.0'\n")
        manifest = """
        version = "1.1.0"
        [ramure]
        kind = "application"
        [deps]
        Studio = "$id"
        [compat]
        Studio = "1.1"
        [sources.Studio]
        path = "app"
        $baseline
        """
        write(file,manifest)
        git("add",".")
        git("commit","-qm","application")
        matrix() = release_matrix("local";root=dir)
        @test_throws ArgumentError matrix()
        git("tag","v1.0.0","main")
        @test only(matrix()).previous == v"1.0.0"
        @test release_check(matrix())
        write(member,replace(read(member,String),"1.1.0"=>"2.0.0"))
        @test release_check(matrix()) # the draft is outside the proposed commit
        git("commit","-qam","incompatible member")
        @test_throws ArgumentError release_check(matrix())
        write(member,replace(read(member,String),"2.0.0"=>"1.1.0"))
        for path in ("../app","external/../app","other")
            write(file,replace(manifest,"path = \"app\""=>"path = \"$path\""))
            git("commit","-qam","invalid source")
            @test_throws ArgumentError release_check(matrix())
        end
        git("tag","v1.0.1","main")
        @test_throws ArgumentError matrix()
    end
end

@testset "First Julia project on a tagged application" begin
    mktempdir() do root
        dir = repo(root, "Studio"; app=true)
        git(args...) = run(`git -C $dir $args`)
        file = joinpath(dir, "Project.toml")
        git("rm", "-q", "Project.toml")
        git("commit", "-qm", "standalone application")
        git("update-ref", "refs/heads/main", "HEAD")
        write(file, "version='1.1.0'\n[ramure]\nkind='application'\n")
        git("add", "Project.toml")
        git("commit", "-qm", "declare application")
        matrix() = release_matrix("local"; root=dir)
        @test_throws ArgumentError matrix()
        git("tag", "v1.0.0", "main")
        @test only(matrix()).previous == v"1.0.0"
        @test release_check(matrix())
        git("tag", "v1.0.1", "main")
        @test_throws ArgumentError matrix()
        write(file, "[ramure]\nkind='application'\n")
        git("commit", "-qam", "missing version")
        git("tag", "v1.2.0", "HEAD")
        @test_throws ArgumentError Ramure.version_at(dir, "HEAD"; previous_application=true)
    end
end

@testset "Workspace environments consume their own root package" begin
    mktempdir() do root
        dir = repo(root, "Example"; app=true)
        git(args...) = run(`git -C $dir $args`)
        file = joinpath(dir, "Project.toml")
        id = "69753279-d31a-4694-86b7-738cdc14fe06"
        write(file, "name='Example'\nuuid='$id'\nversion='1.0.0'\n[etendu]\n")
        git("commit","-qam","base package")
        git("update-ref","refs/heads/main","HEAD")
        write(file, replace(read(file,String),"1.0.0"=>"1.1.0") * "[workspace]\nprojects=['dev']\n")
        child = joinpath(mkdir(joinpath(dir,"dev")), "Project.toml")
        function stage(uuid, compat; path="..", section="deps")
            write(child, "[$section]\nExample='$uuid'\n[compat]\nExample='$compat'\n[sources.Example]\npath='$path'\n")
            git("add",".")
            git("commit","-qm","environment")
            release_matrix("local";root=dir)
        end
        @test release_check(stage(id, "1.1"))
        @test release_check(stage(id, "1.1"; section="weakdeps"))
        @test_throws ArgumentError release_check(stage(id, "1.1"; path="../.."))
        @test_throws ArgumentError release_check(stage(id, "2"))
        @test_throws ArgumentError stage(replace(id, "06"=>"07"), "1")
        write(file, read(file,String) * "[deps]\nExample='$id'\n[compat]\nExample='1'\n")
        @test_throws ArgumentError stage(id, "1")
    end
end

@testset "Script authoring preserves user files and dependency ownership" begin
    mktempdir() do root
        file = joinpath(root, "Project.toml")
        original = "# Keep this comment\n[extras]\nTest = \"8dfed614-e22c-5e08-85e1-65c5234f0b40\""
        write(file, original)
        for name in ("../escape", "play.jl", "A\n", "aux", "LPT1", "a.b", "")
            @test_throws ArgumentError create_target!(name; root)
        end
        @test_throws ArgumentError create_target!("sample"; root, expected="")
        @test_throws ArgumentError create_target!("sample"; root, extras=["Missing"])
        @test readdir(root) == ["Project.toml"]
        path = create_target!("sample"; root, extras=["Test"], expected=original)
        @test read_project(root).targets["sample"] == realpath(path)
        @test startswith(read(file,String), original)
        @test readdir(dirname(path)) == ["sample.jl"]
        @test readchomp(`$(Base.julia_cmd()) --startup-file=no $path`) == "sample"
        write(path,"user content")
        saved = read(file,String)
        @test_throws ArgumentError create_target!("Sample"; root)
        @test read(path,String) == "user content"
        write(joinpath(root,"scripts","other.jl"),"existing")
        @test_throws ArgumentError create_target!("other"; root)
        @test read(file,String) == saved
        cd(root) do
            io = IOBuffer()
            Ramure.cli(["new","script","simulate"],io)
            @test chomp(String(take!(io))) == read_project().targets["simulate"]
        end
    end
    if Sys.isunix()
        mktempdir() do root
            write(joinpath(root,"Project.toml"),"[deps]\n")
            symlink(mkdir(joinpath(root,"external")),joinpath(root,"scripts"))
            @test_throws ArgumentError create_target!("example";root)
            @test isempty(readdir(joinpath(root,"external")))
        end
    end
end

@testset "Workspace members publish their own tags in the root transaction" begin
    mktempdir() do directory
        root = repo(directory,"Tool";app=true)
        remote = root*".git"
        git(args...) = run(`git -C $root $args`)
        config = joinpath(root,"Project.toml")
        initial = read(config,String)
        declared = initial*"\n[workspace]\nprojects = [\"runtime\"]\n[ramure.member_tags]\nruntime = \"runtime-v\"\n"
        write(config,replace(declared,"runtime-v"=>"unsafe/path-v"))
        @test_throws ArgumentError read_project(root)
        write(config,declared)
        package = joinpath(mkdir(joinpath(root,"runtime")),"Project.toml")
        id = "13ae42b8-6e9a-471d-b42c-bb6d0276b65c"
        write(package,"name = \"Runtime\"\nuuid = \"$id\"\nversion = \"1.1.0\"\n")
        git("add",".")
        git("commit","-qm","initial member")
        git("update-ref","refs/heads/main","HEAD")
        write(config,replace(declared,"0.5.2"=>"0.6.0"))
        git("commit","-qam","tool version")
        @test isempty(member_tags(only(release_matrix("local";root))))
        write(joinpath(root,"runtime","change.txt"),"updated")
        git("add",".")
        git("commit","-qm","change without bump")
        @test_throws ArgumentError release_matrix("local";root)
        write(package,replace(read(package,String),"1.1.0"=>"1.1.1"))
        git("commit","-qam","member version")
        git("switch","-qc","feature/local")
        git("clone","-q","--bare",root,remote)
        git("remote","set-url","origin",remote)
        git("fetch","-q","origin")
        plan = release_matrix("local";root)
        @test member_tags(only(plan)) == ["runtime-v1.1.1"]
        pin = release_pin("local",plan;root,tag_mode=:local)
        git("tag","runtime-v1.1.2")
        @test_throws ArgumentError release_check(release_matrix("local";root))
        git("tag","-d","runtime-v1.1.2")
        run(`git -C $remote tag runtime-v1.1.2 main`)
        publish() = publish!("local";root,tag_mode=:local,expected=pin,validate=Returns(true))
        @test_throws ArgumentError publish()
        run(`git -C $remote tag -d runtime-v1.1.2`)
        lockfile = joinpath(Ramure.common_dir(root),"refs","tags","runtime-v1.1.1.lock")
        before = Ramure.headref(root,"main")
        write(lockfile,"busy")
        try
            @test_throws ProcessFailedException publish()
        finally
            rm(lockfile)
        end
        @test Ramure.headref(root,"main")==before
        @test isempty(Ramure.git(root,"tag"))
        @test resume_publication!("local";root,expected=pin)["complete"]
        review = push_review("local",:publish;root)
        @test length(only(review.rows).updates)==4
        @test only(push_group!("local",:publish;root,expected=review.pin).rows).state === :sent
        for tag in ("runtime-v1.1.1","v0.6.0")
            @test Ramure.git(remote,"rev-parse","refs/tags/$tag")==Ramure.headref(root,"main")
        end
    end
end
include("battery.jl")
include("documentation.jl")

@testset "Initial package publication at its declared version" begin
    for (version,integrated,mode) in (("0.0.1",false,:local),("0.1.0",true,:local),("0.1.0",true,:registry))
        mktempdir() do parent
            root = repo(parent,"Example")
            git(args...) = Ramure.git(root,args...)
            file = joinpath(root,"Project.toml")
            write(file,replace(read(file,String),"0.5.2"=>version))
            git("commit","-qam","declare version")
            git("branch","-f","main","HEAD")
            integrated && git("commit","--allow-empty","-qm","integrated work")
            git("switch","-qc","feature/local")
            remote = joinpath(parent,"origin.git")
            git("clone","-q","--bare",root,remote)
            git("remote","set-url","origin",remote)
            git("fetch","-q","origin")
            @test only(plan_release([root=>version])).proposed == VersionNumber(version)
            integrated || @test only(release_matrix("local";root)).action == "none"
            set_release!(root,"local","Example",version)
            plan = release_matrix("local";root)
            @test release_check(plan)
            pin = release_pin("local",plan;root,tag_mode=mode)
            publish() = publish!("local";root,tag_mode=mode,expected=pin,validate=Returns(true))
            Ramure.git(remote,"tag","v$version","main")
            @test_throws ArgumentError publish()
            Ramure.git(remote,"tag","-d","v$version")
            publish()
            @test git("rev-parse","main") == git("rev-parse","dev")
            @test git("tag","--list") == (mode == :local ? "v$version" : "")
            @test_throws ArgumentError plan_release([root=>version])
            @test_throws ArgumentError release_check(release_matrix("local";root))
            @test push_review("local",:publish;root) !== nothing
        end
    end
end

include("initialization.jl")

@testset "Doctor separates local source edits from graph changes" begin
    mktempdir() do root
        child = mkdir(joinpath(root,"Local"))
        id = "36662cad-fc67-4276-9184-5874af99e11e"
        other = "e8cb6aec-a336-4130-b1c1-0ccb6e5dfabd"
        write(joinpath(root,"Project.toml"),"[deps]\nLocal = \"$id\"\n")
        file = joinpath(child,"Project.toml")
        initial = "name = \"Local\"\nuuid = \"$id\"\nversion = \"1.0.0\"\n"
        write(file,initial)
        @test doctor(root).state == :unlocked
        lock = joinpath(root,"Manifest.toml")
        original = """
        manifest_format = "2.0"
        [[deps.Local]]
        path = "Local"
        uuid = "$id"
        version = "1.0.0"
        [[deps.Ramure]]
        uuid = "$other"
        version = "0.2.8"
        """
        write(lock,original)
        write(joinpath(child,"code.jl"),"error(\"must not execute\")")
        @test doctor(root).state == :consistent
        write(file,initial*"[deps]\nRamure = \"$other\"\n")
        @test doctor(root).state == :repair
        cd(root) do
            @test Ramure.cli(["doctor"],IOBuffer()) == 1
        end
        write(file,replace(initial,id=>other))
        @test doctor(root).state == :review
        rm(file)
        @test doctor(root).state == :review
        @test read(lock,String) == original
    end
end

@testset "Reviewed team synchronization" begin
    mktempdir() do parent
        source = repo(parent,"Team")
        root = joinpath(parent,"member")
        git(args...) = Ramure.git(root,args...)
        team(args...) = Ramure.git(source,args...)
        @test sync_status(source).state == :untracked
        run(`git clone -q $source $root`)
        git("config","user.name","Test")
        git("config","user.email","member@example.invalid")
        git("config","commit.gpgsign","false")
        @test sync_status(root).state == :current
        write(joinpath(source,"code.jl"),"# updated")
        team("add",".")
        team("commit","-qm","source")
        plan = fetch_updates!(root)
        @test plan.state == :behind && plan.behind == 1 && !plan.environment
        @test !isfile(joinpath(root,"code.jl"))
        write(joinpath(source,"Manifest-v1.13.toml"),"# test")
        write(joinpath(mkdir(joinpath(source,"package A")),"JuliaProject.toml"),"[deps]")
        team("add",".")
        team("commit","-qm","environment")
        next = fetch_updates!(root)
        @test next.environment && next.behind == 2
        @test next.environment_files == ["Manifest-v1.13.toml","package A/JuliaProject.toml"]
        cd(root) do
            output = IOBuffer()
            @test Ramure.cli(["plan","sync"],output) == 0
            @test occursin("package A/JuliaProject.toml",String(take!(output)))
        end
        @test_throws ArgumentError sync_branch!(root;expected=plan.pin)
        write(joinpath(root,"untracked"),"keep")
        @test_throws ArgumentError sync_branch!(root;expected=next.pin)
        @test read(joinpath(root,"untracked"),String) == "keep"
        rm(joinpath(root,"untracked"))
        @test sync_branch!(root;expected=next.pin).state == :current
        @test git("rev-parse","HEAD") == team("rev-parse","HEAD")
        git("commit","--allow-empty","-qm","local")
        @test sync_status(root).state == :ahead
        team("commit","--allow-empty","-qm","team")
        divergent = fetch_updates!(root)
        @test divergent.state == :diverged
        @test_throws ArgumentError sync_branch!(root;expected=divergent.pin)
        git("switch","-q","--detach")
        @test sync_status(root).state == :detached
    end
end

@testset "Qualification matches a complete lock and execution context" begin
    bytes = collect(codeunits("manifest_format = \"2.0\"\njulia_version = \"$VERSION\"\n"))
    check(catalogue;kwargs...) = qualification_status(bytes,catalogue;profile="ci",kwargs...)
    baseline = check(nothing)
    @test baseline.state === :no_catalogue
    row = Dict{String,Any}("manifest_sha256"=>baseline.digest,"julia"=>string(VERSION),
        "platform"=>Sys.MACHINE,"profile"=>"ci","passed"=>true,"evidence"=>"run/123")
    catalog = Dict("schema"=>1,"runs"=>[row])
    @test check(catalog).evidence == "run/123"
    @test check(catalog;platform="other").state === :unverified
    @test check(catalog;julia=v"1.0.0").state === :runtime_mismatch
    @test qualification_status(bytes,catalog;profile="other").state === :unverified
    append!(bytes,codeunits("# changed"))
    @test check(catalog).state === :unverified
    append!(bytes,codeunits("\n[[deps.Local]]\npath = \"local\"\n"))
    @test check(catalog).state === :local_sources
end

@testset "CI qualification tests the actual root dependency environment" begin
    mktempdir() do directory
        root = realpath(directory)
        cd(root) do
            write("Project.toml","name = \"Demo\"\nuuid = \"daed31ca-d7b0-43d6-a9a2-ce1f01fc4233\"\nversion = \"1.0.0\"\n")
            write(joinpath(mkdir("src"),"Demo.jl"),"module Demo end")
            testfile = joinpath(mkdir("test"),"runtests.jl")
            write(testfile,"@assert ENV[\"RAMURE_PROFILE\"] == \"ci\"\n@assert isempty(ARGS)")
            run(Ramure.julia_command(root,["-e","using Pkg; Pkg.resolve(;io=devnull)"]))
            dest = joinpath(root,"catalogue.toml")
            @test Ramure.cli(["qualify","ci","build/42",dest],IOBuffer()) == 0
            @test Ramure.cli(["qualification","ci",dest],IOBuffer()) == 0
            @test Ramure.cli(["qualification","other",dest],IOBuffer()) == 1
            @test_throws ArgumentError qualify!("ci","run",dest)
            write("Project.toml",read("Project.toml",String)*"# changed\n")
            @test Ramure.cli(["qualification","ci",dest],IOBuffer()) == 1
            rm(dest)
            write(testfile,"exit(0)")
            @test_throws "did not complete" qualify!("ci","run",dest)
            @test !ispath(dest)
            write(testfile,"write(\"Project.toml\",\"[deps]\\n\")")
            @test_throws "inputs changed" qualify!("ci","run",dest)
            @test !ispath(dest)
        end
    end
end

@testset "Qualification binds workspace test and application projects" begin
    mktempdir() do directory
        root = realpath(directory)
        cd(root) do
            id = "daed31ca-d7b0-43d6-a9a2-ce1f01fc4233"
            write("Project.toml","name='Demo'\nuuid='$id'\nversion='1.0.0'\n[workspace]\nprojects=['test','app']\n")
            write(joinpath(mkdir("src"),"Demo.jl"),"module Demo end")
            write(joinpath(mkdir("app"),"Project.toml"),"name='Child'\nuuid='8ac55285-330e-46ff-955b-e6b85013cbb4'\nversion='1.0.0'\n")
            write(joinpath(mkdir("app/src"),"Child.jl"),"module Child end")
            write(joinpath(mkdir("test"),"Project.toml"),"[deps]\nDemo='$id'\n")
            write("test/runtests.jl","@assert basename(dirname(Base.active_project())) == \"test\"")
            run(Ramure.julia_command(root,["-e","using Pkg; Pkg.resolve(;io=devnull)"]))
            dest = joinpath(root,"receipt.toml")
            @test qualify!("ci","run/42",dest) == dest
            @test Ramure.cli(["qualification","ci",dest],IOBuffer()) == 0
            open(io->println(io,"# changed"),"test/Project.toml","a")
            @test Ramure.cli(["qualification","ci",dest],IOBuffer()) == 1
            @test_throws ArgumentError Ramure.qualification_members(root,Dict("workspace"=>Dict("projects"=>["../other"])))
        end
    end
end

@testset "Deferred dev push after multiple commits and partial delivery" begin
    mktempdir() do root
        cfg = Dict("features"=>Dict("batch"=>Dict("members"=>["A","B"])), "repositories"=>Dict{String,Any}())
        for name in ("A","B")
            dir = repo(root,name)
            remote = dir * ".git"
            run(`git clone -q --bare $dir $remote`)
            run(`git -C $dir remote set-url origin $remote`)
            for msg in ("first","second")
                run(`git -C $dir commit --allow-empty -qm $msg`)
            end
            cfg["repositories"][name] = Dict("path"=>dir,"origin"=>remote)
        end
        open(joinpath(root,"Project.toml"),"w") do io
            Ramure.TOML.print(io,Dict("ramure"=>cfg))
        end
        review() = push_review("batch",:dev;root)
        send(pin) = push_group!("batch",:dev;root,expected=pin)
        plan = review()
        @test all(r -> r.state == :pending,plan.rows)
        a,b = getproperty.(plan.rows,:path)
        run(`git -C $a push -q origin dev`)
        @test_throws ArgumentError send(plan.pin)
        partial = review()
        @test getproperty.(partial.rows,:state) == [:sent,:pending]
        @test all(r -> r.state == :sent,send(partial.pin).rows)
        @test all(d -> Ramure.headref(d*".git","dev") == Ramure.headref(d,"dev"),(a,b))
    end
end

@testset "Publication requires the configured CI matrix at the integrated commit" begin
    jobs = ["Windows", "Linux", "macOS"]
    policy(required) = Ramure.ci_policy(Dict("ci"=>Dict{String,Any}(
        "provider"=>"github","workflow"=>"CI.yml","required_jobs"=>required)))
    @test isnothing(Ramure.ci_policy(Dict()))
    @test_throws ArgumentError policy(String[])
    @test_throws ArgumentError policy(["Linux","Linux"])
    tip = repeat("a",40)
    green = ["$name\tcompleted\tsuccess" for name in jobs]
    run = "42\t$tip\tcompleted\tsuccess"
    function verify(runs, results)
        function query(endpoint, jq, fields...)
            if endswith(endpoint,"/runs")
                @test endpoint == "repos/team/example/actions/workflows/CI.yml/runs"
                @test "head_sha=$tip" in fields && "branch=next" in fields && "event=push" in fields
                return runs
            end
            @test endpoint == "repos/team/example/actions/runs/42/jobs"
            return results
        end
        Ramure.check_github_ci(policy(jobs),"git@github.com:team/example.git","next",tip;query)
    end
    @test endswith(verify([run],green),"/runs/42")
    @test_throws "No matching" verify(String[],green)
    @test_throws "Unexpected" verify([replace(run,tip=>repeat("b",40))],green)
    for result in ("queued\t","in_progress\t","completed\tfailure","completed\tcancelled")
        @test_throws ArgumentError verify(["42\t$tip\t$result"],green)
    end
    @test_throws "Windows" verify([run],green[2:end])
    @test_throws "Windows" verify([run],[green; green[1]])
    for conclusion in ("skipped","cancelled","failure","neutral")
        @test_throws "Windows" verify([run],["Windows\tcompleted\t$conclusion"; green[2:end]])
    end
end

@testset "CI is opt-in and publication reads policy from dev, not the checkout" begin
    mktempdir() do parent
        root = repo(parent,"Library")
        git(args...) = Ramure.git(root,args...)
        file = joinpath(root,"Project.toml")
        original = read(file,String)
        write(file,replace(original,"0.5.2"=>"0.5.3"),"""
        [ramure.ci]
        provider = "github"
        workflow = "CI.yml"
        required_jobs = ["Windows"]
        """)
        git("commit","-qam","require CI")
        git("switch","-qc","feature/local")
        remote = joinpath(parent,"origin.git")
        git("clone","-q","--bare",root,remote)
        git("remote","set-url","origin",remote)
        git("fetch","-q","origin")
        write(file,original)
        git("commit","-qam","other checkout")
        refs = git("show-ref")
        plan = release_matrix("local";root)
        @test release_check(plan)
        @test only(plan).proposed == v"0.5.3"
        @test_throws "github.com origin" publish!("local";root,tag_mode=:local,validate=Returns(true))
        @test git("show-ref") == refs
        @test isnothing(pending_publication("local";root))
        item = Dict("root"=>root,"tip"=>git("rev-parse","main"),"dev"=>"dev")
        @test isnothing(Ramure.check_publication_ci([item],Dict(root=>remote);
            query=(args...)->error("unexpected contact")))
    end
end
@testset "daily.jl" begin
    include("daily.jl")
end
@testset "forge_ci.jl" begin
    include("forge_ci.jl")
end
@testset "interactive.jl" begin
    include("interactive.jl")
end
@testset "ledger.jl" begin
    include("ledger.jl")
end
@testset "lines.jl" begin
    include("lines.jl")
end
@testset "offline.jl" begin
    include("offline.jl")
end
@testset "patch_release.jl" begin
    include("patch_release.jl")
end
@testset "propagation.jl" begin
    include("propagation.jl")
end
@testset "registration.jl" begin
    include("registration.jl")
end
@testset "version_preparation.jl" begin
    include("version_preparation.jl")
end

@testset "Intent delivery" begin
    include("intent_delivery.jl")
end

@testset "bootstrap" begin
    include("bootstrap.jl")
end

@testset "branches" begin
    include("branches.jl")
end

@testset "indexops" begin
    include("indexops.jl")
end

@testset "remotes" begin
    include("remotes.jl")
end

@testset "backend" begin
    include("backend.jl")
end

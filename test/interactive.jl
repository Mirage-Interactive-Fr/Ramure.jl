function _interactive_test_plan(action, pin; name="nav", root="/tmp", rows=nothing,
        steps=["Inspect"], external=false)
    if isnothing(rows)
        rows = [Dict{String,String}("path"=>"/tmp/repository", "state"=>"pending")]
    end
    return (;schema=1, action, name, root, pin, rows, steps, external,
        request=(token="raw-secret",), members=Pair{String,String}[],
        kind=:read, payload="raw-secret")
end

@testset "intent dispatch preserves exact legacy v0.2 forms" begin
    pin = repeat("a", 64)
    legacy = [
        ["publish", "nav", "--test"],
        ["publish", "nav", "--test", "--product-tags"],
        ["publish", "nav", "--test", "--all-tags", "--expect", pin],
        ["checkout", "nav"],
        ["checkout", "nav", "--isolated"],
        ["checkout", "nav", "--dry-run"],
        ["checkout", "nav", "--isolated", "--dry-run"],
        ["integrate", "nav", "--test"],
        ["integrate", "nav", "--test", "--expect", pin],
        ["integrate", "nav", "--test", "--isolated", "--local-ahead", "--expect", pin],
        ["plan", "push", "dev", "nav"],
        ["plan", "publish", "nav"],
        ["push", "dev", "nav", "--expect", pin],
        ["push", "integrate", "nav", "--isolated", "--expect", pin],
        ["resume", "nav"],
        ["resume", "nav", "--isolated", "--expect", pin],
        ["resume", "publication", "nav", "--expect", pin],
        ["release", "set", "nav", "Library", "patch"],
        ["release", "check", "nav"],
        ["status", "julia"],
        ["status", "julia", "--session", "nav"],
    ]
    for args in legacy
        @test !Ramure.is_intent_command(args)
    end
    current = [
        ["status"], ["diff", "--offline"], ["history", "--json"],
        ["commit", "-m", "message"], ["checkout", "nav", "--expect", pin],
        ["checkout", "--name", "nav"], ["integrate", "nav", "--json"], ["push", "nav"],
        ["pull", "nav", "--dry-run"], ["release", "nav"],
        ["prepare", "nav", "--dry-run"], ["publish", "nav", "--local"],
        ["publish", "--family", "v1.2", "--local"], ["resume", "nav", "--json"],
        ["resume", "--name", "nav"],
        ["maintenance", "1.2"], ["hotfix", "correction", "1.2"],
        ["fix", "correction"], ["bugfix", "correction"], ["work", "correction"],
        ["propagate", "correction", "dev"],
    ]
    for args in current
        @test Ramure.is_intent_command(args)
    end
    @test !Ramure.is_intent_command(nothing)
    @test !Ramure.is_intent_command([1])
    @test !Ramure.is_intent_command(String[])
    @test !Ramure.is_intent_command(["unknown"])
    @test occursin("ramure propagate SOURCE TARGET...", Ramure.INTENT_USAGE)
    @test occursin("--family PATCH_FAMILY", Ramure.INTENT_USAGE)
end

@testset "intent parser maps public contract fields and rejects ambiguity" begin
    req = Ramure._intent_cli_parse(["propagate", "source", "dev", "1.2",
        "--target", "2.3", "--offline", "--dry-run", "--json"])
    @test req.action === :propagate
    @test req.name == "source"
    @test req.targets == ["dev", "1.2", "2.3"]
    @test req.offline && req.dry_run && req.json

    req = Ramure._intent_cli_parse(["commit", "-m", "staged only", "--root", "/tmp/example",
        "--expect", "pin"])
    @test req.action === :commit
    @test req.message == "staged only"
    @test req.root == "/tmp/example"
    @test req.expected == "pin"

    req = Ramure._intent_cli_parse(["publish", "--family=v1.2", "--local", "--expect", "pin"])
    @test req.action === :publish
    @test req.family == "v1.2"
    @test req.local_only && !req.wait

    req = Ramure._intent_cli_parse(["release", "nav", "--set", "A=patch",
        "--choice", "B=1.2.3", "--tag-mode", "local"])
    @test req.choices == Dict("A"=>"patch", "B"=>"1.2.3")
    @test req.tag_mode === :local

    invalid = [
        ["status", "--dry-run", "--expect", "pin"],
        ["publish", "--family", "v1.2", "--wait"],
        ["status", "--target", "dev"],
        ["prepare", "nav", "--message", "bad"],
        ["fix", "nav", "--family", "1.2"],
        ["propagate", "nav", "dev", "dev"],
        ["release", "nav", "--set", "bad"],
        ["status", "--json", "--json"],
        ["status", "--expect="],
        ["commit", "--expect"],
    ]
    for args in invalid
        @test_throws ArgumentError Ramure._intent_cli_parse(args)
    end
    err = try
        Ramure._intent_cli_parse(["commit", "--token", "raw-secret"])
        nothing
    catch caught
        caught
    end
    @test err isa ArgumentError
    message = sprint(showerror, err)
    @test !occursin("raw-secret", message)
    @test !occursin("--token", message)

    req = Ramure._intent_cli_parse(["commit"])
    @test_throws ArgumentError Ramure._intent_cli_complete(req, IOBuffer(), IOBuffer(), false)
    req = Ramure._intent_cli_parse(["checkout"])
    @test_throws ArgumentError Ramure._intent_cli_complete(req, IOBuffer(), IOBuffer(), false)
    req = Ramure._intent_cli_parse(["hotfix", "correction"])
    @test_throws ArgumentError Ramure._intent_cli_complete(req, IOBuffer(), IOBuffer(), false)
    req = Ramure._intent_cli_parse(["propagate", "correction"])
    @test_throws ArgumentError Ramure._intent_cli_complete(req, IOBuffer(), IOBuffer(), false)
end

@testset "intent JSON is deterministic, escaped, and limited to public data" begin
    @test Ramure._intent_cli_json(Dict("b"=>2, "a"=>1)) == "{\"a\":1,\"b\":2}"
    @test Ramure._intent_cli_json("a\n\"\\") ==
        string(Char(0x22), 'a', '\\', 'n', '\\', '"', '\\', '\\', Char(0x22))
    @test Ramure._intent_cli_json(string('\0', '\x01', '\x7f')) ==
        string('"', "\\u0000\\u0001\\u007f", '"')
    @test Ramure._intent_cli_json("λ😀") == string('"', "λ😀", '"')
    invalid_utf8 = String(UInt8[0x61, 0xff, 0x62])
    @test Ramure._intent_cli_json(invalid_utf8) == string('"', "a\\ufffdb", '"')

    first = Dict{String,Any}("rows"=>[Dict("z"=>"last", "a"=>"first")], "external"=>false)
    second = Dict{String,Any}("external"=>false, "rows"=>[Dict("a"=>"first", "z"=>"last")])
    @test Ramure._intent_cli_json(first) == Ramure._intent_cli_json(second)
    @test_throws ArgumentError Ramure._intent_cli_json(Inf)
    @test_throws ArgumentError Ramure._intent_cli_json((state=:complete, summary="done"))
    @test_throws ArgumentError Ramure._intent_cli_json(Dict{Any,Any}(:same=>1, "same"=>2))

    plan = _interactive_test_plan(:status, "pin"; rows=[Dict{String,String}("path"=>"/tmp")])
    summary = Ramure._intent_cli_public_summary(plan)
    @test Set(keys(summary)) == Set(["schema", "action", "name", "root", "pin",
        "rows", "steps", "external"])
    text = Ramure._intent_cli_json(Dict{String,Any}("summary"=>summary, "result"=>nothing))
    @test occursin("\"result\":null", text)
    @test !occursin("raw-secret", text)
    @test !occursin("payload", text)
    @test_throws ArgumentError Ramure._intent_cli_json(plan)
end

@testset "interactive menus, required choices, and approval are explicit" begin
    req = Ramure._IntentCliRequest(action=:status, root="/tmp")
    output = IOBuffer()
    @test Ramure._intent_cli_menu(req, output, IOBuffer("2\n"), "Pick", ["alpha", "beta"]) == "beta"
    @test occursin("1) alpha", String(take!(output)))
    @test Ramure._intent_cli_menu(req, IOBuffer(), IOBuffer("beta\n"), "Pick", ["alpha", "beta"]) == "beta"
    @test Ramure._intent_cli_menu(req, IOBuffer(), IOBuffer("1\n"), "Pick", ["2", "x"]) == "2"
    @test isnothing(Ramure._intent_cli_menu(req, IOBuffer(), IOBuffer("\n"), "Pick", ["alpha"]))
    for answer in ("0\n", "3\n", "unknown\n")
        @test_throws ArgumentError Ramure._intent_cli_menu(req, IOBuffer(), IOBuffer(answer),
            "Pick", ["alpha", "beta"])
    end
    output = IOBuffer()
    Ramure._intent_cli_menu(req, output, IOBuffer("\n"), "bad\nlabel", ["keep"];
        empty_label="Choose (empty keeps current):")
    text = String(take!(output))
    @test occursin("bad\\nlabel", text)
    @test !occursin("bad\nlabel", text)
    @test occursin("empty keeps current", text)

    mktempdir() do parent
        root = repo(parent, "Workspace")
        write(joinpath(root, "Project.toml"), """
        [ramure.features.alpha]
        members = ["A"]
        [ramure.features.beta]
        members = ["B"]
        """)
        req = Ramure._IntentCliRequest(action=:status, root=root)
        output = IOBuffer()
        @test Ramure._intent_cli_complete(req, output, IOBuffer("2\n"), true)
        @test req.name == "beta"
        @test occursin("alpha", String(take!(output)))
        req = Ramure._IntentCliRequest(action=:status, root=root)
        @test !Ramure._intent_cli_complete(req, IOBuffer(), IOBuffer("\n"), true)

        req = Ramure._IntentCliRequest(action=:hotfix, root=root, name="correction")
        @test Ramure._intent_cli_complete(req, IOBuffer(), IOBuffer("1.2\n"), true)
        @test req.family == "1.2"
        req = Ramure._IntentCliRequest(action=:propagate, root=root, name="correction")
        @test Ramure._intent_cli_complete(req, IOBuffer(), IOBuffer("dev, 1.2\n"), true)
        @test req.targets == ["dev", "1.2"]
        req = Ramure._IntentCliRequest(action=:commit, root=root, name="nav")
        @test Ramure._intent_cli_complete(req, IOBuffer(), IOBuffer("staged message\n"), true)
        @test req.message == "staged message"
    end

    plan = _interactive_test_plan(:commit, "pin")
    req = Ramure._IntentCliRequest(action=:commit)
    @test Ramure._intent_cli_decision(req, plan, IOBuffer(), IOBuffer(), false).kind === :preview
    req.expected = "wrong"
    @test_throws ArgumentError Ramure._intent_cli_decision(req, plan, IOBuffer(), IOBuffer(), false)
    req.expected = "pin"
    @test Ramure._intent_cli_decision(req, plan, IOBuffer(), IOBuffer(), false).pin == "pin"
    req = Ramure._IntentCliRequest(action=:commit)
    @test Ramure._intent_cli_decision(req, plan, IOBuffer(), IOBuffer("y\n"), true).kind === :execute
    req = Ramure._IntentCliRequest(action=:commit)
    @test Ramure._intent_cli_decision(req, plan, IOBuffer(), IOBuffer("n\n"), true).kind === :cancel

    readonly = _interactive_test_plan(:status, "read-pin")
    req = Ramure._IntentCliRequest(action=:status)
    @test Ramure._intent_cli_decision(req, readonly, IOBuffer(), IOBuffer(), false).kind === :execute
    req.expected = "wrong"
    @test_throws ArgumentError Ramure._intent_cli_decision(req, readonly, IOBuffer(), IOBuffer(), false)
    external = _interactive_test_plan(:status, "external-pin"; external=true)
    req = Ramure._IntentCliRequest(action=:status)
    @test Ramure._intent_cli_decision(req, external, IOBuffer(), IOBuffer(), false).kind === :preview
    release = _interactive_test_plan(:release, "release-pin")
    req = Ramure._IntentCliRequest(action=:release)
    @test Ramure._intent_cli_decision(req, release, IOBuffer(), IOBuffer("e\n"), true).kind === :edit
end

@testset "publish wait uses fresh resumes and rejects changed targets" begin
    stable = Dict{String,String}("path"=>"/tmp/repository", "destination"=>"example.invalid/repository",
        "commit"=>"abc", "tag"=>"v1.2.3")
    publish_rows = [merge(stable, Dict("state"=>"pending", "integration_push"=>"pending"))]
    resume_rows = [merge(stable, Dict("state"=>"sent", "local"=>"complete"))]
    publish = _interactive_test_plan(:publish, "publish-pin"; root="/tmp", rows=publish_rows,
        steps=["Publish"], external=true)
    req = Ramure._IntentCliRequest(action=:publish, root="/tmp", name="nav", expected="publish-pin")
    requests = Any[]
    resumes = [
        _interactive_test_plan(:resume, "resume-1"; root="/tmp", rows=resume_rows,
            steps=["Resume local"], external=true),
        _interactive_test_plan(:resume, "resume-2"; root="/tmp", rows=resume_rows,
            steps=["Recheck remote"], external=true),
    ]
    function planner(request)
        push!(requests, request)
        @test request.action === :resume
        @test request.root == "/tmp"
        @test request.name == "nav"
        return resumes[length(requests)]
    end
    approved = String[]
    function executor(plan; expected)
        @test expected == plan.pin
        push!(approved, plan.pin)
        return length(approved) == 1 ? (;state=:pending, summary="again") :
            (;state=:complete, summary="done")
    end
    pauses = Ref(0)
    pause = () -> (pauses[] += 1)
    result = Ramure._intent_cli_wait(req, publish, (;state=:pending, summary="pending");
        planner, executor, pause)
    @test result.state === :complete
    @test approved == ["resume-1", "resume-2"]
    @test length(requests) == 2 && requests[1] !== requests[2]
    @test pauses[] == 2
    @test req.action === :publish

    changed_rows = [merge(stable, Dict("commit"=>"changed", "state"=>"pending"))]
    changed = _interactive_test_plan(:resume, "changed-pin"; root="/tmp", rows=changed_rows,
        external=true)
    calls = Ref(0)
    changed_planner = request -> changed
    changed_executor = function (plan; expected)
        calls[] += 1
        return (;state=:complete, summary="must not run")
    end
    @test_throws "explicit approval" Ramure._intent_cli_wait(req, publish,
        (;state=:pending, summary="pending"); planner=changed_planner,
        executor=changed_executor, pause=()->nothing)
    @test calls[] == 0

    wrong_action = _interactive_test_plan(:publish, "wrong-pin"; root="/tmp", rows=resume_rows,
        external=true)
    @test_throws "fresh resume" Ramure._intent_cli_wait(req, publish,
        (;state=:pending, summary="pending"); planner=request->wrong_action,
        executor=changed_executor, pause=()->nothing)
    @test calls[] == 0
end

@testset "offline diff, status, and history are deterministic read-only JSON" begin
    mktempdir() do parent
        root = repo(parent, "Library")
        write(joinpath(root, "play.jl"), "staged\n")
        run(`git -C $root add play.jl`)
        write(joinpath(root, "play.jl"), "staged\nunstaged\n")
        refs = Ramure.git(root, "show-ref")
        function invoke(args)
            output = IOBuffer()
            code = cd(root) do
                Ramure.interactive_cli(args, output; input=IOBuffer(), interactive=false)
            end
            return code, String(take!(output))
        end
        code, text = invoke(["diff", "--offline", "--json"])
        @test code == 0
        @test occursin("\"action\":\"diff\"", text)
        @test occursin("\"scope\":\"staged\"", text)
        @test occursin("\"scope\":\"unstaged\"", text)
        @test occursin("\"state\":\"complete\"", text)
        @test count(char -> char == '\n', text) == 1
        @test invoke(["diff", "--offline", "--json"]) == (0, text)

        code, status = invoke(["status", "--offline", "--json"])
        @test code == 0
        @test occursin("\"action\":\"status\"", status)
        @test occursin("\"branch\":\"dev\"", status)
        @test occursin("example.invalid/Library", status)
        @test occursin("\"staged\":", status)
        @test occursin("\"head\":", status)

        code, history = invoke(["history", "--offline", "--json"])
        @test code == 0
        @test occursin("\"action\":\"history\"", history)
        @test occursin("base", history)
        @test Ramure.git(root, "show-ref") == refs
        @test Ramure.inspect_repo(root).dirty
    end
end

@testset "release previews and TTY version editing never write the matrix" begin
    mktempdir() do parent
        root = repo(parent, "Library")
        file = joinpath(root, "Project.toml")
        original = read(file, String)
        refs = Ramure.git(root, "show-ref")
        output = IOBuffer()
        code = Ramure.interactive_cli(["release", "local", "--root", root, "--offline",
            "--set", "Library=patch", "--json"], output; input=IOBuffer(), interactive=false)
        @test code == 0
        text = String(take!(output))
        @test occursin("\"action\":\"release\"", text)
        @test occursin("\"state\":\"complete\"", text)
        @test occursin("Library", text)
        @test occursin("patch", text)
        @test read(file, String) == original
        @test Ramure.git(root, "show-ref") == refs
        @test !isfile(Ramure.journal(root))

        output = IOBuffer()
        code = Ramure.interactive_cli(["release", "local", "--root", root, "--offline"], output;
            input=IOBuffer("e\npatch\ny\n"), interactive=true)
        @test code == 0
        text = String(take!(output))
        @test occursin("e=edit versions", text)
        @test occursin("Version for Library", text)
        @test occursin("patch", text)
        @test occursin("complete", text)
        @test read(file, String) == original
        @test Ramure.git(root, "show-ref") == refs
        @test !isfile(Ramure.journal(root))
    end
end

@testset "prepare is inert without a pin and applies only the approved fresh plan" begin
    mktempdir() do parent
        root = repo(parent, "Library")
        run(`git -C $root switch -qc feature/nav`)
        write(joinpath(root, "play.jl"), "42\n")
        run(`git -C $root commit -qam feature-work`)
        file = joinpath(root, "Project.toml")
        original = read(file, String)
        head = Ramure.inspect_repo(root).head
        refs = Ramure.git(root, "show-ref")
        args = ["prepare", "nav", "--root", root, "--offline", "--set", "Library=patch", "--json"]

        output = IOBuffer()
        @test Ramure.interactive_cli(args, output; input=IOBuffer(), interactive=false) == 0
        text = String(take!(output))
        @test occursin("\"result\":null", text)
        @test occursin("Library", text)
        @test occursin("patch", text)
        @test read(file, String) == original
        @test Ramure.inspect_repo(root).head == head
        @test Ramure.git(root, "show-ref") == refs
        @test !isfile(Ramure.journal(root))

        @test_throws ArgumentError Ramure.interactive_cli([args..., "--expect", repeat("0", 64)],
            IOBuffer(); input=IOBuffer(), interactive=false)
        @test read(file, String) == original
        @test Ramure.git(root, "show-ref") == refs

        plan = Ramure.intent_plan(:prepare; root, name="nav", offline=true,
            choices=Dict("Library"=>"patch"))
        output = IOBuffer()
        @test Ramure.interactive_cli([args..., "--expect", plan.pin], output;
            input=IOBuffer(), interactive=false) == 0
        text = String(take!(output))
        @test occursin("\"state\":\"complete\"", text)
        @test occursin("0.5.3", text)
        @test occursin("version = \"0.5.3\"", read(file, String))
        @test Ramure.inspect_repo(root).head == head
        @test Ramure.inspect_repo(root).branch == "feature/nav"
        @test isempty(Ramure.git(root, "diff", "--cached", "--name-only"))
    end
end

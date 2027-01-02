function _interactive_test_plan(action, pin; name="nav", root="/tmp", rows=nothing,
        steps=["Inspect"], external=false, kind=:read)
    if isnothing(rows)
        rows = [Dict{String,String}("path"=>"/tmp/repository", "state"=>"pending")]
    end
    return (;schema=1, action, name, root, pin, rows, steps, external,
        request=(token="raw-secret",), members=Pair{String,String}[],
        kind, payload="raw-secret")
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

@testset "intent dispatch routes repository verbs and keeps init with the legacy handler" begin
    pin = repeat("a", 64)
    routed = [
        ["add", "."], ["add", "src/file.jl", "--json"], ["unstage", "play.jl"],
        ["branch"], ["worktree", "--json"], ["switch", "dev"], ["remote"],
        ["remote", "add", "upstream", "https://example.invalid/u"],
        ["remote", "set-url", "origin", "https://example.invalid/o"],
        ["remote", "remove", "upstream"], ["identity"],
        ["identity", "Author", "author@example.invalid"],
        ["push", "--branch", "feature/nav"],
        ["push", "--branch", "feature/nav", "--expect", pin],
        ["clone", "https://example.invalid/repo", "dest"], ["uninit"],
    ]
    for args in routed
        @test Ramure.is_intent_command(args)
    end
    legacy = [
        ["init"], ["init", "--local"], ["init", "--shared"], ["init", "--dry-run"],
        ["init", "--expect", pin], ["push_branch", "feature/nav"], ["status", "julia"],
    ]
    for args in legacy
        @test !Ramure.is_intent_command(args)
    end
    usage = Ramure.INTENT_USAGE
    for line in ("ramure add PATH...", "ramure unstage PATH...", "ramure branch [--json]",
            "ramure worktree [--json]", "ramure switch BRANCH", "ramure remote [--json]",
            "ramure remote add NAME URL", "ramure remote set-url NAME URL",
            "ramure remote remove NAME", "ramure identity [NAME EMAIL]",
            "ramure push --branch BRANCH", "ramure init [--dry-run | --expect PIN] [--json]",
            "ramure clone URL DEST", "ramure uninit [--dry-run | --expect PIN] [--json]")
        @test occursin(line, usage)
    end
end

@testset "intent parser maps repository verbs to actions and arguments" begin
    req = Ramure._intent_cli_parse(["add", ".", "src/file.jl"])
    @test req.action === :add
    @test req.arguments == [".", "src/file.jl"]
    req = Ramure._intent_cli_parse(["unstage", "play.jl", "--root", "/tmp/example", "--json"])
    @test req.action === :unstage
    @test req.arguments == ["play.jl"]
    @test req.root == "/tmp/example" && req.json
    @test Ramure._intent_cli_parse(["branch"]).action === :branch
    @test isempty(Ramure._intent_cli_parse(["branch"]).arguments)
    @test Ramure._intent_cli_parse(["worktree"]).action === :worktree
    req = Ramure._intent_cli_parse(["switch", "feature/nav"])
    @test req.action === :switch
    @test req.arguments == ["feature/nav"]
    @test isempty(Ramure._intent_cli_parse(["remote"]).arguments)
    req = Ramure._intent_cli_parse(["remote", "add", "upstream", "https://example.invalid/u"])
    @test req.action === :remote
    @test req.arguments == ["add", "upstream", "https://example.invalid/u"]
    @test Ramure._intent_cli_parse(["remote", "set-url", "origin", "https://example.invalid/o"]).arguments ==
        ["set-url", "origin", "https://example.invalid/o"]
    @test Ramure._intent_cli_parse(["remote", "remove", "upstream"]).arguments == ["remove", "upstream"]
    req = Ramure._intent_cli_parse(["push", "--branch", "feature/nav"])
    @test req.action === :push_branch
    @test req.arguments == ["feature/nav"]
    req = Ramure._intent_cli_parse(["push", "--branch=feature/nav", "--expect", "pin"])
    @test req.action === :push_branch
    @test req.arguments == ["feature/nav"]
    @test req.expected == "pin"
    req = Ramure._intent_cli_parse(["push", "nav"])
    @test req.action === :push
    @test req.name == "nav"
    @test isempty(req.arguments)
    req = Ramure._intent_cli_parse(["init", "--root", "/tmp/fresh", "--dry-run"])
    @test req.action === :init
    @test isempty(req.arguments)
    @test req.root == "/tmp/fresh" && req.dry_run
    req = Ramure._intent_cli_parse(["clone", "https://example.invalid/repo", "dest"])
    @test req.action === :clone
    @test req.arguments == ["https://example.invalid/repo", "dest"]
    @test Ramure._intent_cli_parse(["uninit"]).action === :uninit
    @test isempty(Ramure._intent_cli_parse(["identity"]).arguments)
    req = Ramure._intent_cli_parse(["identity", "Author", "author@example.invalid"])
    @test req.action === :identity
    @test req.arguments == ["Author", "author@example.invalid"]

    invalid = [
        ["add"], ["unstage"], ["switch"], ["switch", "a", "b"],
        ["branch", "extra"], ["worktree", "extra"], ["uninit", "extra"], ["init", "extra"],
        ["clone", "only-url"], ["clone", "a", "b", "c"],
        ["identity", "only-name"], ["identity", "a", "b", "c"],
        ["remote", "add", "name"], ["remote", "add", "name", "url", "extra"],
        ["remote", "set-url", "name"], ["remote", "remove"], ["remote", "remove", "a", "b"],
        ["remote", "bogus", "x"], ["push", "--branch"], ["push", "--branch", ""],
        ["push", "nav", "--branch", "feature/x"], ["push", "--branch", "a", "--branch", "b"],
        ["status", "--branch", "x"], ["add", ".", "--name", "x"], ["add", ".", "--local"],
        ["add", ".", "--message", "m"], ["add", ".", "--target", "t"],
        ["add", ".", "--family", "f"], ["add", ".", "--set", "A=patch"],
        ["add", ".", "--tag-mode", "local"], ["add", ".", "--wait"],
        ["remote", "--name", "x"], ["clone", "u", "d", "--name", "x"],
        ["identity", "a", "b", "--local"], ["switch", "dev", "--name", "x"],
        ["push_branch", "feature/nav"], ["add", ""], ["add", "bad\npath"],
    ]
    for args in invalid
        @test_throws ArgumentError Ramure._intent_cli_parse(args)
    end
    req = Ramure._intent_cli_parse(["add", "."])
    @test Ramure._intent_cli_complete(req, IOBuffer(), IOBuffer(), false)
    @test_throws ArgumentError Ramure._intent_cli_complete(Ramure._IntentCliRequest(action=:add),
        IOBuffer(), IOBuffer(), false)
    @test_throws ArgumentError Ramure._intent_cli_complete(Ramure._IntentCliRequest(action=:switch),
        IOBuffer(), IOBuffer(), false)
    @test_throws ArgumentError Ramure._intent_cli_complete(
        Ramure._IntentCliRequest(action=:clone, arguments=["only"]),
        IOBuffer(), IOBuffer(), false)
end

@testset "repository read plans skip approval while write plans keep it" begin
    for action in (:branch, :worktree, :remote, :identity)
        plan = _interactive_test_plan(action, "read-pin")
        req = Ramure._IntentCliRequest(action=action)
        @test Ramure._intent_cli_decision(req, plan, IOBuffer(), IOBuffer(), false).kind === :execute
    end
    writeplan = _interactive_test_plan(:remote, "write-pin"; kind=:remotes)
    req = Ramure._IntentCliRequest(action=:remote, arguments=["remove", "upstream"])
    @test Ramure._intent_cli_decision(req, writeplan, IOBuffer(), IOBuffer(), false).kind === :preview
    req.expected = "write-pin"
    @test Ramure._intent_cli_decision(req, writeplan, IOBuffer(), IOBuffer(), false).kind === :execute
    switchplan = _interactive_test_plan(:switch, "switch-pin"; kind=:branches)
    req = Ramure._IntentCliRequest(action=:switch, arguments=["main"])
    @test Ramure._intent_cli_decision(req, switchplan, IOBuffer(), IOBuffer(), false).kind === :preview
    external = _interactive_test_plan(:push_branch, "push-pin"; kind=:remotes, external=true)
    req = Ramure._IntentCliRequest(action=:push_branch, arguments=["feature/nav"])
    @test Ramure._intent_cli_decision(req, external, IOBuffer(), IOBuffer(), false).kind === :preview
    bootstrap = _interactive_test_plan(:init, "init-pin"; kind=:bootstrap)
    req = Ramure._IntentCliRequest(action=:init)
    @test Ramure._intent_cli_decision(req, bootstrap, IOBuffer(), IOBuffer(), false).kind === :preview
end

@testset "repository listings execute read-only without a pin and stay deterministic" begin
    mktempdir() do parent
        root = repo(parent, "Library")
        function invoke(args)
            output = IOBuffer()
            code = Ramure.interactive_cli(args, output; input=IOBuffer(), interactive=false)
            return code, String(take!(output))
        end
        refs = Ramure.git(root, "show-ref")
        code, text = invoke(["branch", "--root", root, "--json"])
        @test code == 0
        @test occursin("\"action\":\"branch\"", text)
        @test occursin("\"branch\":\"dev\"", text)
        @test occursin("\"branch\":\"main\"", text)
        @test occursin("\"state\":\"complete\"", text)
        @test !occursin("payload", text)
        @test count(char -> char == '\n', text) == 1
        @test invoke(["branch", "--root", root, "--json"]) == (code, text)
        code, text = invoke(["worktree", "--root", root, "--json"])
        @test code == 0
        @test occursin("\"action\":\"worktree\"", text)
        @test occursin(basename(root), text)
        @test occursin("\"state\":\"complete\"", text)
        code, text = invoke(["remote", "--root", root, "--json"])
        @test code == 0
        @test occursin("\"action\":\"remote\"", text)
        @test occursin("\"name\":\"origin\"", text)
        @test occursin("example.invalid/Library", text)
        @test invoke(["remote", "--root", root, "--json"]) == (code, text)
        code, text = invoke(["identity", "--root", root, "--json"])
        @test code == 0
        @test occursin("\"action\":\"identity\"", text)
        @test occursin("Ramure Tests", text)
        @test occursin("test@example.invalid", text)
        @test occursin("\"state\":\"complete\"", text)
        code, text = invoke(["branch", "--root", root])
        @test code == 0
        @test occursin("Intent branch", text)
        @test occursin("Review ", text)
        @test Ramure.git(root, "show-ref") == refs
        @test !isfile(Ramure.journal(root))
        @test !Ramure.inspect_repo(root).dirty
    end
end

@testset "add and unstage preview without a pin and apply only the approved plan" begin
    mktempdir() do parent
        root = repo(parent, "Library")
        function invoke(args)
            output = IOBuffer()
            code = Ramure.interactive_cli(args, output; input=IOBuffer(), interactive=false)
            return code, String(take!(output))
        end
        write(joinpath(root, "play.jl"), "changed\n")
        refs = Ramure.git(root, "show-ref")
        head = Ramure.inspect_repo(root).head
        code, text = invoke(["add", "play.jl", "--root", root, "--json"])
        @test code == 0
        @test occursin("\"action\":\"add\"", text)
        @test occursin("\"result\":null", text)
        @test !occursin("payload", text)
        @test invoke(["add", "play.jl", "--root", root, "--json"]) == (code, text)
        @test isempty(Ramure.git(root, "diff", "--cached", "--name-only"))
        @test_throws ArgumentError invoke(["add", "play.jl", "--root", root,
            "--expect", repeat("0", 64), "--json"])
        @test isempty(Ramure.git(root, "diff", "--cached", "--name-only"))
        plan = Ramure.intent_plan(:add; root, arguments=["play.jl"])
        code, text = invoke(["add", "play.jl", "--root", root, "--expect", plan.pin, "--json"])
        @test code == 0
        @test occursin("\"state\":\"complete\"", text)
        @test Ramure.git(root, "diff", "--cached", "--name-only") == "play.jl"
        @test Ramure.git(root, "show-ref") == refs
        @test Ramure.inspect_repo(root).head == head
        code, text = invoke(["unstage", "play.jl", "--root", root, "--json"])
        @test code == 0
        @test occursin("\"action\":\"unstage\"", text)
        @test occursin("\"result\":null", text)
        @test Ramure.git(root, "diff", "--cached", "--name-only") == "play.jl"
        uplan = Ramure.intent_plan(:unstage; root, arguments=["play.jl"])
        code, text = invoke(["unstage", "play.jl", "--root", root, "--expect", uplan.pin, "--json"])
        @test code == 0
        @test occursin("\"state\":\"complete\"", text)
        @test isempty(Ramure.git(root, "diff", "--cached", "--name-only"))
        write(joinpath(root, "new.jl"), "new\n")
        plan = Ramure.intent_plan(:add; root, arguments=["."])
        code, text = invoke(["add", ".", "--root", root, "--expect", plan.pin, "--json"])
        @test code == 0
        @test sort(split(Ramure.git(root, "diff", "--cached", "--name-only"), '\n'; keepempty=false)) ==
            ["new.jl", "play.jl"]
        @test Ramure.git(root, "show-ref") == refs
        @test_throws ArgumentError Ramure.interactive_cli(["add", "missing.jl", "--root", root],
            IOBuffer(); input=IOBuffer(), interactive=false)
        @test_throws ArgumentError Ramure.interactive_cli(["add", "../outside", "--root", root],
            IOBuffer(); input=IOBuffer(), interactive=false)
        @test isempty(Ramure.git(root, "diff", "--name-only"))
    end
end

@testset "switch previews and applies only a reviewed clean checkout move" begin
    mktempdir() do parent
        root = repo(parent, "Library")
        function invoke(args)
            output = IOBuffer()
            code = Ramure.interactive_cli(args, output; input=IOBuffer(), interactive=false)
            return code, String(take!(output))
        end
        refs = Ramure.git(root, "show-ref")
        code, text = invoke(["switch", "main", "--root", root, "--json"])
        @test code == 0
        @test occursin("\"action\":\"switch\"", text)
        @test occursin("\"result\":null", text)
        @test Ramure.inspect_repo(root).branch == "dev"
        @test_throws ArgumentError invoke(["switch", "main", "--root", root,
            "--expect", repeat("0", 64), "--json"])
        @test Ramure.inspect_repo(root).branch == "dev"
        plan = Ramure.intent_plan(:switch; root, arguments=["main"])
        code, text = invoke(["switch", "main", "--root", root, "--expect", plan.pin, "--json"])
        @test code == 0
        @test occursin("\"state\":\"complete\"", text)
        @test Ramure.inspect_repo(root).branch == "main"
        @test Ramure.git(root, "show-ref") == refs
        back = Ramure.intent_plan(:switch; root, arguments=["dev"])
        code, text = invoke(["switch", "dev", "--root", root, "--expect", back.pin, "--json"])
        @test code == 0
        @test Ramure.inspect_repo(root).branch == "dev"
        same = Ramure.intent_plan(:switch; root, arguments=["dev"])
        @test same.rows[1]["current"] == "true"
        code, text = invoke(["switch", "dev", "--root", root, "--expect", same.pin, "--json"])
        @test code == 0
        @test Ramure.inspect_repo(root).branch == "dev"
        write(joinpath(root, "untracked"), "keep\n")
        @test_throws ArgumentError Ramure.interactive_cli(["switch", "main", "--root", root],
            IOBuffer(); input=IOBuffer(), interactive=false)
        @test read(joinpath(root, "untracked"), String) == "keep\n"
        rm(joinpath(root, "untracked"))
        @test_throws ArgumentError Ramure.interactive_cli(["switch", "missing", "--root", root],
            IOBuffer(); input=IOBuffer(), interactive=false)
        @test Ramure.inspect_repo(root).branch == "dev"
        @test Ramure.git(root, "show-ref") == refs
    end
end

@testset "remote configuration changes preview and apply with approval" begin
    mktempdir() do parent
        root = repo(parent, "Library")
        function invoke(args)
            output = IOBuffer()
            code = Ramure.interactive_cli(args, output; input=IOBuffer(), interactive=false)
            return code, String(take!(output))
        end
        function remotes()
            return split(Ramure.git(root, "remote"), '\n'; keepempty=false)
        end
        code, text = invoke(["remote", "add", "upstream", "https://example.invalid/upstream",
            "--root", root, "--json"])
        @test code == 0
        @test occursin("\"action\":\"remote\"", text)
        @test occursin("\"result\":null", text)
        @test !("upstream" in remotes())
        plan = Ramure.intent_plan(:remote; root,
            arguments=["add", "upstream", "https://example.invalid/upstream"])
        code, text = invoke(["remote", "add", "upstream", "https://example.invalid/upstream",
            "--root", root, "--expect", plan.pin, "--json"])
        @test code == 0
        @test occursin("\"state\":\"complete\"", text)
        @test "upstream" in remotes()
        @test Ramure.git(root, "remote", "get-url", "upstream") == "https://example.invalid/upstream"
        @test_throws ArgumentError Ramure.intent_plan(:remote; root,
            arguments=["add", "upstream", "https://example.invalid/again"])
        plan = Ramure.intent_plan(:remote; root,
            arguments=["set-url", "upstream", "https://example.invalid/other"])
        code, text = invoke(["remote", "set-url", "upstream", "https://example.invalid/other",
            "--root", root, "--expect", plan.pin, "--json"])
        @test code == 0
        @test Ramure.git(root, "remote", "get-url", "upstream") == "https://example.invalid/other"
        plan = Ramure.intent_plan(:remote; root, arguments=["remove", "upstream"])
        code, text = invoke(["remote", "remove", "upstream", "--root", root,
            "--expect", plan.pin, "--json"])
        @test code == 0
        @test !("upstream" in remotes())
        @test_throws ArgumentError Ramure.intent_plan(:remote; root,
            arguments=["set-url", "origin", "https://example.invalid/z"])
        @test_throws ArgumentError Ramure.intent_plan(:remote; root, arguments=["remove", "origin"])
        err = try
            Ramure.interactive_cli(["remote", "add", "bad", "https://user:secret@example.invalid/x",
                "--root", root], IOBuffer(); input=IOBuffer(), interactive=false)
            nothing
        catch caught
            caught
        end
        @test err isa ArgumentError
        @test !occursin("secret", sprint(showerror, err))
        @test !("bad" in remotes())
    end
end

@testset "identity reads and updates only the local author with approval" begin
    mktempdir() do parent
        root = repo(parent, "Library")
        function invoke(args)
            output = IOBuffer()
            code = Ramure.interactive_cli(args, output; input=IOBuffer(), interactive=false)
            return code, String(take!(output))
        end
        code, text = invoke(["identity", "New Author", "new@example.invalid", "--root", root, "--json"])
        @test code == 0
        @test occursin("\"action\":\"identity\"", text)
        @test occursin("\"result\":null", text)
        @test Ramure.git(root, "config", "--local", "user.name") == "Ramure Tests"
        plan = Ramure.intent_plan(:identity; root, arguments=["New Author", "new@example.invalid"])
        code, text = invoke(["identity", "New Author", "new@example.invalid", "--root", root,
            "--expect", plan.pin, "--json"])
        @test code == 0
        @test occursin("\"state\":\"complete\"", text)
        @test Ramure.git(root, "config", "--local", "user.name") == "New Author"
        @test Ramure.git(root, "config", "--local", "user.email") == "new@example.invalid"
        code, text = invoke(["identity", "--root", root, "--json"])
        @test code == 0
        @test occursin("New Author", text)
        @test occursin("\"state\":\"complete\"", text)
        @test_throws ArgumentError Ramure.interactive_cli(["identity", "Name", "not-an-email",
            "--root", root], IOBuffer(); input=IOBuffer(), interactive=false)
        @test Ramure.git(root, "config", "--local", "user.name") == "New Author"
    end
end

@testset "push --branch reviews and sends one work branch without force or tags" begin
    mktempdir() do parent
        root = repo(parent, "Push")
        origin = joinpath(parent, "origin.git")
        run(`git clone -q --bare $root $origin`)
        run(`git -C $root remote set-url origin $origin`)
        run(`git -C $root switch -qc feature/nav`)
        write(joinpath(root, "play.jl"), "42\n")
        run(`git -C $root commit -qam nav`)
        run(`git -C $root tag -a -m reviewed reviewed-tag`)
        run(`git -C $root config push.followTags true`)
        function invoke(args)
            output = IOBuffer()
            code = Ramure.interactive_cli(args, output; input=IOBuffer(), interactive=false)
            return code, String(take!(output))
        end
        tip = Ramure.headref(root, "feature/nav")
        remote_refs = Ramure.git(origin, "show-ref")
        code, text = invoke(["push", "--branch", "feature/nav", "--root", root, "--json"])
        @test code == 0
        @test occursin("\"action\":\"push_branch\"", text)
        @test occursin("\"external\":true", text)
        @test occursin("\"result\":null", text)
        @test Ramure.git(origin, "show-ref") == remote_refs
        @test_throws ArgumentError invoke(["push", "--branch", "feature/nav", "--root", root,
            "--expect", repeat("0", 64), "--json"])
        @test Ramure.git(origin, "show-ref") == remote_refs
        plan = Ramure.intent_plan(:push_branch; root, arguments=["feature/nav"])
        @test plan.external
        code, text = invoke(["push", "--branch", "feature/nav", "--root", root,
            "--expect", plan.pin, "--json"])
        @test code == 0
        @test occursin("\"state\":\"complete\"", text)
        @test Ramure.headref(origin, "feature/nav") == tip
        @test Ramure.headref(root, "feature/nav") == tip
        @test isempty(Ramure.git(origin, "tag", "--list"))
        @test_throws ArgumentError Ramure.interactive_cli(["push", "--branch", "dev", "--root", root],
            IOBuffer(); input=IOBuffer(), interactive=false)
        @test_throws ArgumentError Ramure.interactive_cli(["push", "--branch", "feature/nav",
            "--offline", "--root", root], IOBuffer(); input=IOBuffer(), interactive=false)
        @test_throws ArgumentError Ramure.intent_plan(:push_branch; root, arguments=["bugfix/nav"])
        @test Ramure.headref(origin, "dev") == Ramure.headref(root, "dev")
    end
end

@testset "init, clone and uninit plan fresh repositories through the intent path" begin
    withenv("GIT_DIR"=>nothing, "GIT_WORK_TREE"=>nothing, "GIT_COMMON_DIR"=>nothing) do
    mktempdir() do parent
        function invoke(args)
            output = IOBuffer()
            code = Ramure.interactive_cli(args, output; input=IOBuffer(), interactive=false)
            return code, String(take!(output))
        end
        fresh = mkdir(joinpath(parent, "fresh"))
        code, text = invoke(["init", "--root", fresh, "--json"])
        @test code == 0
        @test occursin("\"action\":\"init\"", text)
        @test occursin("\"result\":null", text)
        @test !ispath(joinpath(fresh, ".git"))
        @test isempty(readdir(fresh))
        plan = Ramure.intent_plan(:init; root=fresh)
        code, text = invoke(["init", "--root", fresh, "--expect", plan.pin, "--json"])
        @test code == 0
        @test occursin("\"state\":\"complete\"", text)
        @test isdir(joinpath(fresh, ".git"))
        @test Ramure.git(fresh, "branch", "--show-current") == "dev"
        @test Ramure.local_schema(fresh) == "1"
        @test_throws ArgumentError Ramure.intent_plan(:init; root=fresh)
        code, text = invoke(["uninit", "--root", fresh, "--json"])
        @test code == 0
        @test occursin("\"action\":\"uninit\"", text)
        @test occursin("\"result\":null", text)
        @test Ramure.local_schema(fresh) == "1"
        uplan = Ramure.intent_plan(:uninit; root=fresh)
        code, text = invoke(["uninit", "--root", fresh, "--expect", uplan.pin, "--json"])
        @test code == 0
        @test occursin("\"state\":\"complete\"", text)
        @test Ramure.local_schema(fresh) == "absent"
        @test isdir(joinpath(fresh, ".git"))
        @test_throws ArgumentError Ramure.intent_plan(:uninit; root=fresh)

        src = repo(parent, "Source")
        root = realpath(parent)
        dest = joinpath(root, "cloned")
        code, text = invoke(["clone", src, dest, "--root", root, "--json"])
        @test code == 0
        @test occursin("\"action\":\"clone\"", text)
        @test occursin("\"external\":true", text)
        @test occursin("\"result\":null", text)
        @test !ispath(dest)
        plan = Ramure.intent_plan(:clone; root, arguments=[src, dest])
        @test plan.external
        code, text = invoke(["clone", src, dest, "--root", root, "--expect", plan.pin, "--json"])
        @test code == 0
        @test occursin("\"state\":\"complete\"", text)
        @test Ramure.git(dest, "rev-parse", "HEAD") == Ramure.git(src, "rev-parse", "HEAD")
        @test_throws ArgumentError Ramure.intent_plan(:clone; root, arguments=[src, dest])
        @test_throws ArgumentError Ramure.intent_plan(:clone; root,
            arguments=["https://user:pass@example.invalid/x", joinpath(root, "other")])
        @test_throws ArgumentError Ramure.intent_plan(:clone; root,
            arguments=[src, joinpath(root, "other")], offline=true)
        @test_throws ArgumentError Ramure.interactive_cli(["clone", src, joinpath(root, "other"),
            "--offline", "--root", root], IOBuffer(); input=IOBuffer(), interactive=false)
        @test !ispath(joinpath(root, "other"))
    end
    end
end

@testset "repository writes reuse TTY approval and decline cleanly" begin
    mktempdir() do parent
        root = repo(parent, "Library")
        write(joinpath(root, "play.jl"), "tty\n")
        output = IOBuffer()
        code = Ramure.interactive_cli(["add", "play.jl", "--root", root], output;
            input=IOBuffer("n\n"), interactive=true)
        @test code == 1
        @test occursin("Approve this exact plan?", String(take!(output)))
        @test isempty(Ramure.git(root, "diff", "--cached", "--name-only"))
        output = IOBuffer()
        code = Ramure.interactive_cli(["add", "play.jl", "--root", root], output;
            input=IOBuffer("y\n"), interactive=true)
        @test code == 0
        text = String(take!(output))
        @test occursin("Approve this exact plan?", text)
        @test occursin("complete", text)
        @test Ramure.git(root, "diff", "--cached", "--name-only") == "play.jl"
        output = IOBuffer()
        code = Ramure.interactive_cli(["add", "play.jl", "--root", root, "--dry-run"], output;
            input=IOBuffer(), interactive=false)
        @test code == 0
        @test occursin("No changes applied", String(take!(output)))
    end
end

using Test, Ramure, TOML

function test_registration_row(provider;registry=nothing,tag_owner=nothing,schema=1)
    row = Dict{String,Any}("provider"=>provider)
    isnothing(schema) || (row["version"] = schema)
    isnothing(registry) || (row["registry"] = registry)
    isnothing(tag_owner) || (row["tag_owner"] = tag_owner)
    return row
end

test_registration_policy(row) = Ramure.registration_policy(Dict{String,Any}("registration"=>row))

function test_registration_repo(root,name;provider="local",registry="Local",tag_owner=nothing,
                                origin=nothing,uuid="00000000-0000-4000-8000-000000000001")
    dir = repo(root,name)
    owner = isnothing(tag_owner) ? (provider == "general" ? "tagbot" : "publish") : tag_owner
    text = """
    name = "$name"
    uuid = "$uuid"
    version = "0.5.2"
    [ramure.registration]
    version = 1
    provider = "$provider"
    """
    if provider != "none"
        provider == "local" && (text *= "registry = \"$registry\"\n")
        text *= "tag_owner = \"$owner\"\n"
    end
    write(joinpath(dir,"Project.toml"),text)
    run(`git -C $dir add Project.toml`)
    run(`git -C $dir commit -qm registration`)
    isnothing(origin) || run(`git -C $dir remote set-url origin $origin`)
    return dir
end

function test_observation(plan;package=(commit=plan.commit,tree=plan.tree),tag=nothing,
                          identity=nothing,registry=nothing,requests=NamedTuple[],
                          comment_url=nothing,problems=String[])
    return (;package,tag,identity,registry,requests,comment_url,problems)
end

function test_registry(plan;name=plan.name,uuid=plan.uuid,version=plan.version,tree=plan.tree)
    return (;name,uuid,version,tree)
end

function test_request(plan;url="https://github.com/JuliaRegistries/General/pull/42",state=:open,
                      name=plan.name,uuid=plan.uuid,version=plan.version,
                      commit=plan.commit,tree=plan.tree)
    return (;url,state,name,uuid,version,commit,tree)
end

function test_adapter(observation;on_submit=nothing)
    submissions = Ref(0)
    observations = Ref(0)
    observe = function (plan,origin)
        observations[] += 1
        return observation isa Function ? observation(plan,origin) : observation
    end
    submit = function (plan,origin)
        submissions[] += 1
        isnothing(on_submit) || on_submit(plan,origin)
        return nothing
    end
    return (observe=observe,submit=submit),(;submissions,observations)
end

@testset "Registration policy is versioned and fixes tag ownership" begin
    @test isnothing(Ramure.registration_policy(Dict{String,Any}()))
    @test isnothing(test_registration_policy(test_registration_row("none")))
    general = test_registration_policy(test_registration_row("general"))
    @test general.provider === :general && general.registry == "General"
    @test general.tag_owner === :tagbot && general.version == 1
    explicit = test_registration_row("general";tag_owner="tagbot",schema=1)
    @test test_registration_policy(explicit) == general
    @test test_registration_policy(test_registration_row("general";schema=nothing)) == general
    local_policy = test_registration_policy(test_registration_row("local";registry="TeamRegistry"))
    @test local_policy.provider === :local && local_policy.registry == "TeamRegistry"
    @test local_policy.tag_owner === :publish
    for schema in (0,2,true,"1")
        @test_throws ArgumentError test_registration_policy(test_registration_row("general";schema))
    end
    @test_throws ArgumentError test_registration_policy(test_registration_row("other"))
    @test_throws ArgumentError test_registration_policy(test_registration_row("general";registry="General"))
    @test_throws ArgumentError test_registration_policy(test_registration_row("general";tag_owner="publish"))
    @test_throws ArgumentError test_registration_policy(test_registration_row("local";registry="Local",tag_owner="tagbot"))
    @test_throws ArgumentError test_registration_policy(test_registration_row("local"))
    for name in ("","../Local","Bad-Name","1Local","Local/Child")
        @test_throws ArgumentError test_registration_policy(test_registration_row("local";registry=name))
    end
    @test_throws ArgumentError test_registration_policy(test_registration_row("none";registry="Local"))
    unknown = test_registration_row("general")
    unknown["token"] = "not-allowed"
    @test_throws ArgumentError test_registration_policy(unknown)
end

@testset "Registration plans use committed package snapshots and support subdirectories" begin
    mktempdir() do root
        dir = test_registration_repo(root,"Package")
        plan = Ramure.registration_plan(dir,"HEAD")
        @test plan.provider === :local && plan.registry == "Local"
        @test plan.tag_owner === :publish && plan.tag == "v0.5.2"
        @test plan.name == "Package" && plan.uuid == "00000000-0000-4000-8000-000000000001"
        @test plan.version == v"0.5.2" && plan.root == realpath(dir) == plan.repo
        @test plan.path == "" && plan.commit == Ramure.git(dir,"rev-parse","HEAD")
        @test plan.tree == Ramure.git(dir,"rev-parse","HEAD^{tree}")
        @test occursin(r"^[0-9a-f]{64}$",plan.pin)
        @test Ramure.registration_plan(dir,plan.commit) == plan
        write(joinpath(dir,"Project.toml"),"name=\"Changed\"\nversion=\"9.0.0\"\n")
        write(joinpath(dir,"play.jl"),"error(\"untrusted project code must not run\")")
        @test Ramure.registration_plan(dir,plan.commit) == plan
        @test Ramure.registration_plan(dir,"HEAD") == plan

        mono = test_registration_repo(root,"Mono";provider="none")
        nested = mkdir(joinpath(mono,"nested"))
        id = "00000000-0000-4000-8000-000000000002"
        write(joinpath(nested,"Project.toml"),"""
        name = "Nested"
        uuid = "$id"
        version = "1.2.3"
        [ramure.registration]
        provider = "local"
        registry = "Local"
        """)
        write(joinpath(nested,"code.jl"),"error(\"never execute\")")
        run(`git -C $mono add nested`)
        run(`git -C $mono commit -qm nested`)
        @test isnothing(Ramure.registration_plan(mono,"HEAD"))
        child = Ramure.registration_plan(nested,"HEAD")
        @test child.root == realpath(nested) && child.repo == realpath(mono)
        @test child.path == "nested" && child.name == "Nested" && child.version == v"1.2.3"
        @test Ramure.registration_intent_file(child) != Ramure.registration_intent_file(plan)
        write(joinpath(nested,"Project.toml"),"not committed")
        @test Ramure.registration_plan(nested,"HEAD") == child
    end
end

@testset "General plans accept only credential-free GitHub origins" begin
    for (origin,expected) in (
        "https://github.com/Team/Project.git" => "Team/Project",
        "git@github.com:Team/Project.git" => "Team/Project",
        "ssh://git@github.com/Team/Project" => "Team/Project")
        @test Ramure.registration_github_repository(origin) == expected
    end
    for origin in ("https://token@github.com/Team/Project.git","https://example.invalid/Team/Project",
                   "https://github.com/Team/Project.git?token=secret","https://github.com/Team")
        @test_throws ArgumentError Ramure.registration_github_repository(origin)
    end
    mktempdir() do root
        dir = test_registration_repo(root,"Package";provider="general",
            origin="git@github.com:Team/Package.git")
        plan = Ramure.registration_plan(dir,"HEAD")
        @test plan.repository == "Team/Package"
        @test plan.origin == "https://github.com/Team/Package.git"
        @test plan.registry == "General" && plan.tag_owner === :tagbot
        subdirectory = merge(plan,(path="nested",))
        @test_throws ArgumentError Ramure.github_registration_observe(subdirectory,plan.origin;query=nothing)
        @test_throws ArgumentError Ramure.github_registration_submit!(subdirectory,plan.origin;query=nothing)
        run(`git -C $dir remote set-url origin https://user:secret@github.com/Team/Package.git`)
        @test_throws ArgumentError Ramure.registration_plan(dir,"HEAD")
    end
end

@testset "Status checks package, registry, tag and request evidence" begin
    mktempdir() do root
        dir = test_registration_repo(root,"Package")
        plan = Ramure.registration_plan(dir,"HEAD")
        other = repeat("f",40)
        other_uuid = "00000000-0000-4000-8000-000000000002"
        @test other != plan.commit && other != plan.tree
        ready = test_observation(plan;tag=plan.commit)
        adapter,calls = test_adapter(ready)
        status = Ramure.registration_status(plan;adapter)
        @test status.state === :absent && status.ready && status.tagged
        @test status.evidence === :none
        @test !isfile(Ramure.registration_intent_file(plan))
        @test_throws ArgumentError Ramure.registration_status(plan)

        cases = (
            test_observation(plan;package=nothing,tag=plan.commit) => :conflict,
            test_observation(plan;package=(commit=other,tree=plan.tree),tag=plan.commit) => :conflict,
            test_observation(plan;package=(commit=plan.commit,tree=other),tag=plan.commit) => :conflict,
            test_observation(plan;tag=other) => :conflict,
            test_observation(plan;tag=plan.commit,identity=(name="Other",uuid=plan.uuid)) => :conflict,
            test_observation(plan;tag=plan.commit,identity=(name=plan.name,uuid=other_uuid)) => :conflict,
            test_observation(plan;tag=plan.commit,registry=test_registry(plan;tree=other)) => :conflict,
            test_observation(plan;tag=plan.commit,registry=test_registry(plan;uuid=other_uuid)) => :conflict,
            test_observation(plan;tag=plan.commit,identity=(name=plan.name,uuid=other)) => :uncertain,
            test_observation(plan;registry=test_registry(plan)) => :conflict,
            test_observation(plan;tag=plan.commit,registry=test_registry(plan)) => :registered,
            test_observation(plan;tag=plan.commit,requests=[test_request(plan)]) => :pending,
            test_observation(plan;tag=plan.commit,requests=[test_request(plan;state=:closed)]) => :conflict,
            test_observation(plan;tag=plan.commit,requests=[test_request(plan;state=:merged)]) => :uncertain,
            test_observation(plan;tag=plan.commit,requests=[test_request(plan;tree=other)]) => :conflict,
            test_observation(plan;tag=plan.commit,requests=[test_request(plan),test_request(plan;url="https://example.invalid/other")]) => :conflict,
            test_observation(plan;tag=plan.commit,comment_url="https://example.invalid/comment") => :pending,
            test_observation(plan) => :pending,
            test_observation(plan;problems=["ambiguous remote identity"]) => :conflict)
        for (observation,expected) in cases
            adapter,_ = test_adapter(observation)
            status = Ramure.registration_status(plan;adapter)
            @test status.state === expected
        end
        request = test_request(plan)
        adapter,_ = test_adapter(test_observation(plan;tag=plan.commit,requests=[request]))
        status = Ramure.registration_status(plan;adapter)
        @test status.url == request.url && status.evidence === :request && !status.ready
        adapter,_ = test_adapter((p,o) -> error("private remote diagnostic"))
        status = Ramure.registration_status(plan;adapter)
        @test status.state === :uncertain && !occursin("private",status.detail)
    end
end

@testset "A real local publish group owns the tag used for registration" begin
    mktempdir() do root
        dir = test_registration_repo(root,"Package")
        git(args...) = run(`git -C $dir $args`)
        git("branch","-f","main","HEAD")
        file = joinpath(dir,"Project.toml")
        write(file,replace(read(file,String),"0.5.2"=>"0.5.3"))
        git("commit","-qam","release")
        remote = dir * ".git"
        run(`git clone -q --bare $dir $remote`)
        git("remote","set-url","origin",remote)
        git("fetch","-q","origin")
        git("switch","-q","-c","feature/local")
        Ramure.publish!("local";root=dir,tag_mode=:local,validate=Returns(true))
        review = Ramure.push_review("local",:publish;root=dir)
        Ramure.push_group!("local",:publish;root=dir,expected=review.pin)
        plan = Ramure.registration_plan(dir,Ramure.headref(dir,"main"))
        @test plan.version == v"0.5.3"
        @test Ramure.git(remote,"rev-parse","refs/tags/$(plan.tag)") == plan.commit
        remote = Ref{Any}(test_observation(plan;tag=plan.commit))
        adapter,calls = test_adapter((p,o) -> remote[];
            on_submit=(p,o) -> (remote[] = test_observation(p;tag=p.commit,registry=test_registry(p))))
        @test Ramure.registration_status(plan;adapter).state === :absent
        @test !isfile(Ramure.registration_intent_file(plan))
        result = Ramure.submit_registration!(plan;adapter,expected=plan.pin)
        @test result.state === :registered && result.tagged
        @test calls.submissions[] == 1
        intent = TOML.parsefile(Ramure.registration_intent_file(plan))
        @test intent["state"] == "registered" && intent["attempts"] == 1
        again = Ramure.submit_registration!(plan;adapter)
        @test again.state === :registered && calls.submissions[] == 1
        remote[] = test_observation(plan;tag=plan.commit)
        @test_throws ArgumentError Ramure.submit_registration!(plan;adapter,retry=true)
        @test calls.submissions[] == 1
        @test TOML.parsefile(Ramure.registration_intent_file(plan))["state"] == "registered"
        @test Ramure.git(dir,"tag","--list") == plan.tag
        @test !isfile(joinpath(dir,"Manifest.toml")) && !Ramure.inspect_repo(dir).dirty
        @test_throws ArgumentError Ramure.submit_registration!(plan;adapter,expected="stale")
    end
end

function test_manual_publication(plan)
    mode = plan.provider === :local ? "local" : "registry"
    row = Dict{String,Any}("root"=>plan.root,"candidate"=>plan.commit,
                           "tag"=>plan.tag,"tag_mode"=>mode)
    data = Dict{String,Any}("name"=>"local","mode"=>"publish","complete"=>true,"rows"=>[row])
    Ramure.write_journal(Ramure.journal(plan.repo),data)
    plan.provider === :local && run(`git -C $(plan.repo) tag $(plan.tag) $(plan.commit)`)
    return nothing
end

@testset "General submission is idempotent and leaves tagging to TagBot" begin
    mktempdir() do root
        dir = test_registration_repo(root,"Package";provider="general",
            origin="https://github.com/Team/Package.git")
        plan = Ramure.registration_plan(dir,"HEAD")
        test_manual_publication(plan)
        pr_url = "https://github.com/JuliaRegistries/General/pull/42"
        comment_url = "https://github.com/Team/Package/commit/$(plan.commit)#commitcomment-1"
        request = test_request(plan;url=pr_url)
        remote = Ref{Any}(test_observation(plan;tag=nothing))
        durable = Ref("")
        adapter,calls = test_adapter((p,o) -> remote[];
            on_submit=function (p,o)
                durable[] = TOML.parsefile(Ramure.registration_intent_file(p))["state"]
                remote[] = test_observation(p;requests=[request],comment_url)
            end)
        result = Ramure.submit_registration!(plan;adapter)
        @test result.state === :pending && result.url == pr_url == result.pr_url
        @test result.comment_url == comment_url && durable[] == "submitting"
        @test calls.submissions[] == 1 && isempty(Ramure.git(dir,"tag","--list"))
        @test Ramure.submit_registration!(plan;adapter).state === :pending
        @test calls.submissions[] == 1
        remote[] = test_observation(plan;tag=plan.commit,registry=test_registry(plan),
                                    requests=[test_request(plan;url=pr_url,state=:merged)],comment_url)
        status = Ramure.registration_status(plan;adapter)
        @test status.state === :registered && status.tagged && status.pr_url == pr_url
        @test isempty(Ramure.git(dir,"tag","--list"))
    end
end

@testset "Uncertain submissions are durable and never blindly repeated" begin
    for silent in (false,true)
        mktempdir() do root
            dir = test_registration_repo(root,"Package")
            plan = Ramure.registration_plan(dir,"HEAD")
            test_manual_publication(plan)
            remote = Ref{Any}(test_observation(plan;tag=plan.commit))
            adapter,calls = test_adapter((p,o) -> remote[];
                on_submit=(p,o) -> silent ? nothing : error("token-secret"))
            err = try
                Ramure.submit_registration!(plan;adapter)
                nothing
            catch e
                e
            end
            @test err isa ArgumentError
            @test !occursin("token-secret",sprint(showerror,err))
            file = Ramure.registration_intent_file(plan)
            intent = TOML.parsefile(file)
            @test intent["state"] == "uncertain" && intent["attempts"] == 1
            @test !occursin("token-secret",read(file,String))
            @test_throws ArgumentError Ramure.submit_registration!(plan;adapter)
            @test calls.submissions[] == 1
            request = test_request(plan)
            remote[] = test_observation(plan;tag=plan.commit,requests=[request])
            result = Ramure.submit_registration!(plan;adapter)
            @test result.state === :pending && result.url == request.url
            @test calls.submissions[] == 1
            @test TOML.parsefile(file)["state"] == "pending"
            remote[] = test_observation(plan;tag=plan.commit)
            @test_throws ArgumentError Ramure.submit_registration!(plan;adapter)
            @test calls.submissions[] == 1
            @test TOML.parsefile(file)["state"] == "uncertain"
            @test TOML.parsefile(file)["url"] == request.url
        end
    end
end

@testset "Explicit retry requires a fresh absent result" begin
    mktempdir() do root
        dir = test_registration_repo(root,"Package")
        plan = Ramure.registration_plan(dir,"HEAD")
        test_manual_publication(plan)
        remote = Ref{Any}(test_observation(plan;tag=plan.commit))
        attempts = Ref(0)
        adapter,calls = test_adapter((p,o) -> remote[];
            on_submit=function (p,o)
                attempts[] += 1
                attempts[] == 1 && error("uncertain")
                remote[] = test_observation(p;tag=p.commit,registry=test_registry(p))
            end)
        @test_throws ArgumentError Ramure.submit_registration!(plan;adapter)
        @test_throws ArgumentError Ramure.submit_registration!(plan;adapter)
        @test calls.submissions[] == 1
        result = Ramure.submit_registration!(plan;adapter,retry=true)
        @test result.state === :registered && calls.submissions[] == 2
        @test TOML.parsefile(Ramure.registration_intent_file(plan))["attempts"] == 2
    end
end

@testset "Origin credentials stay out of plans, journals and diagnostics" begin
    mktempdir() do root
        origin = "https://user:secret@example.invalid/Package.git?token=querysecret"
        dir = test_registration_repo(root,"Package";origin)
        plan = Ramure.registration_plan(dir,"HEAD")
        @test plan.origin == "example.invalid/Package.git"
        @test !occursin("secret",string(plan))
        test_manual_publication(plan)
        remote = Ref{Any}(test_observation(plan;tag=plan.commit))
        seen_origin = Ref("")
        adapter,calls = test_adapter(function (p,o)
            seen_origin[] = o
            return remote[]
        end;on_submit=(p,o) -> (remote[] = test_observation(p;tag=p.commit,registry=test_registry(p))))
        @test Ramure.submit_registration!(plan;adapter).state === :registered
        @test seen_origin[] == origin
        file = Ramure.registration_intent_file(plan)
        @test !occursin("secret",read(file,String))
        run(`git -C $dir remote set-url origin https://example.invalid/Changed.git`)
        before = calls.observations[]
        @test_throws ArgumentError Ramure.registration_status(plan;adapter)
        @test calls.observations[] == before
    end
end

@testset "Mocked GitHub adapter verifies General and Registrator evidence" begin
    mktempdir() do root
        dir = test_registration_repo(root,"Package";provider="general",
            origin="https://github.com/Team/Package.git")
        plan = Ramure.registration_plan(dir,"HEAD")
        pr_url = "https://github.com/JuliaRegistries/General/pull/42"
        comment_url = "https://github.com/Team/Package/commit/$(plan.commit)#commitcomment-1"
        registered_tree = Ref{Union{Nothing,String}}(plan.tree)
        pr_state = Ref(:none)
        pr_tree = Ref(plan.tree)
        function query(endpoint,program=nothing,fields...;allow_missing=false,paginate=false,method="GET",raw=false)
            revision = "?ref=" * repeat("b",40)
            if endswith(endpoint,revision)
                endpoint = chop(endpoint;tail=length(revision))
                if endswith(endpoint,"/Versions.toml")
                    return "[\"$(plan.version)\"]\ngit-tree-sha1 = \"$(pr_tree[])\"\n"
                end
            end
            if endpoint == "repos/Team/Package/commits/$(plan.commit)"
                return "$(plan.commit)\t$(plan.tree)\n"
            elseif occursin("/git/matching-refs/tags/",endpoint)
                return ""
            elseif endpoint == "repos/Team/Package/commits/$(plan.commit)/comments?per_page=100"
                if pr_state[] === :none
                    return ""
                elseif occursin("select",something(program,""))
                    return comment_url * "\n"
                elseif occursin("scan",something(program,""))
                    return pr_url * "\n"
                end
            elseif endpoint == "repos/JuliaRegistries/General/contents/Registry.toml"
                return """
                name = "General"
                [packages]
                [packages.$(plan.uuid)]
                name = "$(plan.name)"
                path = "P/$(plan.name)"
                """
            elseif endpoint == "repos/JuliaRegistries/General/contents/P/$(plan.name)/Package.toml"
                return "name=\"$(plan.name)\"\nuuid=\"$(plan.uuid)\"\nrepo=\"https://github.com/Team/Package.git\"\n"
            elseif endpoint == "repos/JuliaRegistries/General/contents/P/$(plan.name)/Versions.toml"
                isnothing(registered_tree[]) && return ""
                return "[\"$(plan.version)\"]\ngit-tree-sha1 = \"$(registered_tree[])\"\n"
            elseif endpoint == "search/issues"
                return pr_state[] === :none ? "" : pr_url * "\n"
            elseif endpoint == "repos/JuliaRegistries/General/pulls/42"
                state = pr_state[] === :merged ? "closed" : pr_state[] === :closed ? "closed" : "open"
                merged = pr_state[] === :merged ? "true" : "false"
                return join([state,merged,pr_url,"true","true","false","true","false",repeat("b",40)],'\t') * "\n"
            end
            error("Unexpected mocked GitHub endpoint: " * endpoint)
        end
        observation = Ramure.github_registration_observe(plan,plan.origin;query)
        status = Ramure.classify_registration(plan,observation)
        @test status.state === :registered && !status.tagged
        registered_tree[] = repeat("f",40)
        observation = Ramure.github_registration_observe(plan,plan.origin;query)
        @test Ramure.classify_registration(plan,observation).state === :conflict
        registered_tree[] = nothing
        pr_state[] = :open
        observation = Ramure.github_registration_observe(plan,plan.origin;query)
        status = Ramure.classify_registration(plan,observation)
        @test status.state === :pending && status.url == pr_url == status.pr_url
        @test status.comment_url == comment_url && length(observation.requests) == 1
        pr_tree[] = repeat("e",40)
        @test_throws "files differ" Ramure.github_registration_observe(plan,plan.origin;query)
        pr_tree[] = plan.tree
        pr_state[] = :merged
        observation = Ramure.github_registration_observe(plan,plan.origin;query)
        @test Ramure.classify_registration(plan,observation).state === :uncertain
        pr_state[] = :closed
        observation = Ramure.github_registration_observe(plan,plan.origin;query)
        @test Ramure.classify_registration(plan,observation).state === :conflict

        sent = Ref{NamedTuple}()
        function submit_query(endpoint,program=nothing,fields...;allow_missing=false,paginate=false,method="GET",raw=false)
            sent[] = (;endpoint,program,fields,allow_missing,paginate,method,raw)
            return comment_url * "\n"
        end
        submitted = Ramure.github_registration_submit!(plan,plan.origin;query=submit_query)
        @test submitted.comment_url == comment_url
        @test sent[].method == "POST" && sent[].endpoint == "repos/Team/Package/commits/$(plan.commit)/comments"
        @test "body=@JuliaRegistrator register" in sent[].fields
        @test !sent[].raw && !sent[].paginate
        command = Ramure.github_registration_command("search/issues",".items[].html_url",
            "q=repo:JuliaRegistries/General is:pr Package 0.5.2","per_page=100";paginate=true)
        @test count(x -> x == "-f",command.exec) == 2
        @test "per_page=100" in command.exec && "--paginate" in command.exec
        @test command.exec[end] == "search/issues"
        endpoint = "repos/Team/Package/commits/$(plan.commit)/comments"
        post = Ramure.github_registration_command(endpoint,".html_url",
            "body=@JuliaRegistrator register";method="POST")
        @test post.exec[end-2:end] == ["-f","body=@JuliaRegistrator register",endpoint]
    end
end

@testset "Annotated GitHub tags are peeled to the reviewed commit" begin
    mktempdir() do root
        dir = test_registration_repo(root,"Package";provider="general",
            origin="https://github.com/Team/Package.git")
        plan = Ramure.registration_plan(dir,"HEAD")
        tag_oid = repeat("a",40)
        function query(endpoint,program=nothing,fields...;kwargs...)
            if occursin("matching-refs",endpoint)
                return "refs/tags/$(plan.tag)\t$tag_oid\ttag\n"
            elseif endpoint == "repos/Team/Package/git/tags/$tag_oid"
                return "$(plan.commit)\tcommit\n"
            end
            error("Unexpected tag query")
        end
        @test Ramure.github_tag_target(query,plan) == plan.commit
    end
end

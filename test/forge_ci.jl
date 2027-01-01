using Test, Ramure

# Offline tests for the forge CI policies, reports and targeted retries.
# Every forge response is injected through `query`; no network, `gh` or `glab`
# binary is ever executed. Repositories come from the shared `repo` fixture.

function forge_ci_repo(parent, name, ci; origin=nothing)
    root = repo(parent, name)
    file = joinpath(root, "Project.toml")
    write(file, read(file, String) * ci)
    Ramure.git(root, "add", "Project.toml")
    Ramure.git(root, "commit", "-qm", "ci policy")
    isnothing(origin) || Ramure.git(root, "remote", "set-url", "origin", origin)
    return root
end

@testset "CI policy accepts GitLab and validates optional jobs for both forges" begin
    @test isnothing(Ramure.ci_policy(Dict()))
    github = Ramure.ci_policy(Dict("ci"=>Dict{String,Any}(
        "provider"=>"github","workflow"=>"CI.yml","required_jobs"=>["Linux"],"optional_jobs"=>["macOS"])))
    @test github.provider == "github" && github.workflow == "CI.yml"
    @test github.jobs == ["Linux"] && github.optional_jobs == ["macOS"]
    @test_throws ArgumentError Ramure.ci_policy(Dict("ci"=>Dict{String,Any}(
        "provider"=>"github","workflow"=>"CI.yml")))
    @test_throws ArgumentError Ramure.ci_policy(Dict("ci"=>Dict{String,Any}(
        "provider"=>"github","required_jobs"=>["Linux"])))
    @test_throws ArgumentError Ramure.ci_policy(Dict("ci"=>Dict{String,Any}(
        "provider"=>"bitbucket","workflow"=>"CI.yml","required_jobs"=>["Linux"])))
    @test_throws ArgumentError Ramure.ci_policy(Dict("ci"=>Dict{String,Any}(
        "provider"=>"github","workflow"=>"CI.yml","required_jobs"=>["Linux"],"extra"=>1)))
    # The GitHub workflow rule is unchanged: no leading dot.
    @test_throws ArgumentError Ramure.ci_policy(Dict("ci"=>Dict{String,Any}(
        "provider"=>"github","workflow"=>".CI.yml","required_jobs"=>["Linux"])))
    gitlab = Ramure.ci_policy(Dict("ci"=>Dict{String,Any}("provider"=>"gitlab")))
    @test gitlab.provider == "gitlab" && gitlab.workflow == ""
    @test isempty(gitlab.jobs) && isempty(gitlab.optional_jobs)
    gitlab = Ramure.ci_policy(Dict("ci"=>Dict{String,Any}(
        "provider"=>"gitlab","workflow"=>".gitlab-ci.yml","required_jobs"=>["test"],"optional_jobs"=>["pages"])))
    @test gitlab.workflow == ".gitlab-ci.yml" && gitlab.jobs == ["test"] && gitlab.optional_jobs == ["pages"]
    @test_throws ArgumentError Ramure.ci_policy(Dict("ci"=>Dict{String,Any}(
        "provider"=>"gitlab","workflow"=>"not a workflow.yml")))
    @test_throws ArgumentError Ramure.ci_policy(Dict("ci"=>Dict{String,Any}(
        "provider"=>"gitlab","workflow"=>42)))
    @test_throws ArgumentError Ramure.ci_policy(Dict("ci"=>Dict{String,Any}(
        "provider"=>"gitlab","required_jobs"=>["test","test"])))
    @test_throws ArgumentError Ramure.ci_policy(Dict("ci"=>Dict{String,Any}(
        "provider"=>"gitlab","required_jobs"=>"test")))
    for provider in ("github","gitlab")
        base = Dict{String,Any}("provider"=>provider,"required_jobs"=>["test"])
        provider == "github" && (base["workflow"] = "CI.yml")
        policy(extra) = Ramure.ci_policy(Dict("ci"=>merge(base,extra)))
        @test policy(Dict{String,Any}("optional_jobs"=>["pages"])).optional_jobs == ["pages"]
        @test policy(Dict{String,Any}("optional_jobs"=>["build (ubuntu)"])).optional_jobs == ["build (ubuntu)"]
        @test isempty(policy(Dict{String,Any}("optional_jobs"=>String[])).optional_jobs)
        @test_throws ArgumentError policy(Dict{String,Any}("optional_jobs"=>["test"]))
        @test_throws ArgumentError policy(Dict{String,Any}("optional_jobs"=>["pages","pages"]))
        @test_throws ArgumentError policy(Dict{String,Any}("optional_jobs"=>["pages\n"]))
        @test_throws ArgumentError policy(Dict{String,Any}("optional_jobs"=>["pa\\ges"]))
        @test_throws ArgumentError policy(Dict{String,Any}("optional_jobs"=>[""]))
        @test_throws ArgumentError policy(Dict{String,Any}("optional_jobs"=>"pages"))
    end
end

@testset "Forge origins parse self-hosted GitLab subgroups without leaking secrets" begin
    @test Ramure.github_origin("git@github.com:team/example.git") == "team/example"
    @test Ramure.github_origin("https://github.com/team/example.git") == "team/example"
    @test_throws ArgumentError Ramure.github_origin("https://gitlab.com/team/example.git")
    @test Ramure.gitlab_origin("https://gitlab.com/group/project.git") == ("gitlab.com","group/project")
    @test Ramure.gitlab_origin("https://gitlab.com/group/sub/project") == ("gitlab.com","group/sub/project")
    @test Ramure.gitlab_origin("git@gitlab.com:group/sub/project.git") == ("gitlab.com","group/sub/project")
    @test Ramure.gitlab_origin("ssh://git@gitlab.com/group/sub/project.git") == ("gitlab.com","group/sub/project")
    @test Ramure.gitlab_origin("https://gitlab.example.com/group/project.git") == ("gitlab.example.com","group/project")
    @test Ramure.gitlab_origin("git@gitlab.example.com:group/sub/deep/project.git") ==
        ("gitlab.example.com","group/sub/deep/project")
    @test Ramure.gitlab_origin("https://gitlab.example.com:8443/group/project.git") ==
        ("gitlab.example.com:8443","group/project")
    @test Ramure.gitlab_origin("ssh://git@gitlab.example.com:2222/group/project.git") ==
        ("gitlab.example.com","group/project")
    @test Ramure.gitlab_origin("https://user@gitlab.com/group/project.git") == ("gitlab.com","group/project")
    for bad in ("https://user:token@gitlab.com/group/project.git",
                "https://gitlab.com/group/project.git?private=true",
                "https://gitlab.com/project.git",
                "https://gitlab.com/group/",
                "https://gitlab.com/group/pro ject.git",
                "git@gitlab.com:group/project.git/extra",
                "https://example.invalid/A",
                "not a url",
                "")
        @test_throws ArgumentError Ramure.gitlab_origin(bad)
    end
    try
        Ramure.gitlab_origin("https://user:secret-token@gitlab.com/group/project.git")
        @test false
    catch e
        @test e isa ArgumentError
        @test !occursin("secret-token", e.msg)
    end
end

@testset "GitLab pipelines require the exact SHA, push source and required jobs" begin
    tip = repeat("b", 40)
    tsv(args...) = join(args,'\t')
    origin = "https://gitlab.example.com/team/sub/project.git"
    url = "https://gitlab.example.com/team/sub/project/-/pipelines/77"
    policy = Ramure.ci_policy(Dict("ci"=>Dict{String,Any}("provider"=>"gitlab","required_jobs"=>["test","lint"])))
    pipe = tsv("77",tip,"dev","success","push",url)
    green = [tsv("1","test","success","","false","u1"), tsv("2","lint","success","","false","u2")]
    function verify(pipelines, jobs, pol=policy)
        function query(endpoint, selector, fields...; method="GET")
            @test method == "GET"
            if endswith(endpoint,"/pipelines")
                @test endpoint == "projects/team%2Fsub%2Fproject/pipelines"
                @test selector == "id,sha,ref,status,source,web_url"
                @test "sha=$tip" in fields && "ref=dev" in fields && "source=push" in fields && "per_page=1" in fields
                return pipelines
            end
            @test endpoint == "projects/team%2Fsub%2Fproject/pipelines/77/jobs"
            @test selector == "id,name,status,failure_reason,retried,web_url"
            @test "per_page=100" in fields
            return jobs
        end
        Ramure.check_gitlab_ci(pol, origin, "dev", tip; query)
    end
    @test verify([pipe], green) == url
    @test_throws "No matching" verify(String[], green)
    @test_throws "Unexpected" verify([tsv("77",repeat("c",40),"dev","success","push",url)], green)
    @test_throws "Unexpected" verify([tsv("77",tip,"other","success","push",url)], green)
    @test_throws "Unexpected" verify([tsv("77",tip,"dev","success","web",url)], green)
    for status in ("running","pending","failed","canceled")
        @test_throws ArgumentError verify([tsv("77",tip,"dev",status,"push",url)], green)
    end
    @test_throws "test" verify([pipe], green[2:2])
    @test_throws "test" verify([pipe], [green; green[1:1]])
    @test_throws "test" verify([pipe], [tsv("1","test","failed","script_failure","false","u1"); green[2:2]])
    @test_throws "test" verify([pipe], [tsv("1","test","skipped","","false","u1"); green[2:2]])
    # A superseded attempt is ignored; only the latest attempt counts.
    retried = [tsv("0","test","failed","runner_system_failure","true","u0"); green]
    @test verify([pipe], retried) == url
    # Without required jobs the pipeline success is enough and no workflow is consulted.
    bare = Ramure.ci_policy(Dict("ci"=>Dict{String,Any}("provider"=>"gitlab")))
    @test verify([pipe], String[], bare) == url
    # A configured workflow file does not change the GitLab endpoints.
    withworkflow = Ramure.ci_policy(Dict("ci"=>Dict{String,Any}(
        "provider"=>"gitlab","workflow"=>".gitlab-ci.yml","required_jobs"=>["test"])))
    @test verify([pipe], green[1:1], withworkflow) == url
end

@testset "Publication CI dispatches both forges through one injected query" begin
    mktempdir() do parent
        gh = forge_ci_repo(parent, "GhPack", """
        [ramure.ci]
        provider = "github"
        workflow = "CI.yml"
        required_jobs = ["Linux"]
        """; origin="git@github.com:team/ghpack.git")
        gl = forge_ci_repo(parent, "GlPack", """
        [ramure.ci]
        provider = "gitlab"
        required_jobs = ["test"]
        optional_jobs = ["pages"]
        """; origin="https://gitlab.example.com/team/sub/glpack.git")
        ghtip = Ramure.headref(gh,"dev")
        gltip = Ramure.headref(gl,"dev")
        ghitem = Dict("root"=>gh,"tip"=>ghtip,"dev"=>"dev")
        glitem = Dict("root"=>gl,"tip"=>gltip,"dev"=>"dev")
        ghorigins = Dict(gh=>"git@github.com:team/ghpack.git")
        glorigins = Dict(gl=>"https://gitlab.example.com/team/sub/glpack.git")
        tsv(args...) = join(args,'\t')
        posts = Ref(0)
        function query(endpoint, selector, fields...; method="GET")
            if method == "POST"
                posts[] += 1
                return String[]
            end
            if startswith(endpoint,"repos/")
                if endswith(endpoint,"/runs")
                    @test endpoint == "repos/team/ghpack/actions/workflows/CI.yml/runs"
                    @test "head_sha=$ghtip" in fields && "branch=dev" in fields && "event=push" in fields
                    return [tsv("42",ghtip,"completed","success")]
                end
                @test endpoint == "repos/team/ghpack/actions/runs/42/jobs"
                @test selector == ".jobs[] | [.name,.status,.conclusion] | @tsv"
                return [tsv("Linux","completed","success")]
            end
            if endswith(endpoint,"/pipelines")
                @test endpoint == "projects/team%2Fsub%2Fglpack/pipelines"
                @test "sha=$gltip" in fields && "ref=dev" in fields && "source=push" in fields
                return [tsv("77",gltip,"dev","success","push","u77")]
            end
            @test endpoint == "projects/team%2Fsub%2Fglpack/pipelines/77/jobs"
            return [tsv("1","test","success","","false","u1"),
                    tsv("2","pages","failed","script_failure","false","u2")]
        end
        @test isnothing(Ramure.check_publication_ci([ghitem],ghorigins;query))
        @test isnothing(Ramure.check_publication_ci([glitem],glorigins;query))
        @test isnothing(Ramure.check_publication_ci([ghitem,glitem],merge(ghorigins,glorigins);query))
        @test posts[] == 0
        # The optional GitLab job failed but never gates; a required job does.
        failing(e, s, f...; method="GET") = endswith(e,"/pipelines") ?
            [tsv("77",gltip,"dev","success","push","u77")] :
            [tsv("1","test","failed","script_failure","false","u1")]
        @test_throws "test" Ramure.check_publication_ci([glitem],glorigins;query=failing)
        missing(e, s, f...; method="GET") = endswith(e,"/runs") ?
            [tsv("42",ghtip,"completed","success")] : String[]
        @test_throws "Linux" Ramure.check_publication_ci([ghitem],ghorigins;query=missing)
        # A repository without a policy never contacts the forge.
        nocontact(args...; kwargs...) = error("unexpected contact")
        plain = repo(parent,"Plain")
        item = Dict("root"=>plain,"tip"=>Ramure.headref(plain,"dev"),"dev"=>"dev")
        @test isnothing(Ramure.check_publication_ci([item],Dict(plain=>"https://example.invalid/Plain");query=nocontact))
        # Origins are validated before any forge contact.
        @test_throws "github.com origin" Ramure.check_publication_ci([ghitem],
            Dict(gh=>"https://example.invalid/gh");query=nocontact)
        @test_throws ArgumentError Ramure.check_publication_ci([glitem],
            Dict(gl=>"https://example.invalid/A");query=nocontact)
    end
end

@testset "ci_report classifies GitHub jobs and never retries" begin
    mktempdir() do parent
        root = forge_ci_repo(parent, "Pack", """
        [ramure.ci]
        provider = "github"
        workflow = "CI.yml"
        required_jobs = ["Linux"]
        optional_jobs = ["macOS"]
        """; origin="git@github.com:team/pack.git")
        tip = Ramure.headref(root,"dev")
        tsv(args...) = join(args,'\t')
        posts = Ref(0)
        function query(endpoint, selector, fields...; method="GET")
            if method == "POST"
                posts[] += 1
                return String[]
            end
            if endswith(endpoint,"/runs")
                @test endpoint == "repos/team/pack/actions/workflows/CI.yml/runs"
                @test "head_sha=$tip" in fields && "branch=dev" in fields && "event=push" in fields
                return [tsv("42",tip,"completed","failure")]
            end
            @test endpoint == "repos/team/pack/actions/runs/42/jobs"
            @test selector == ".jobs[] | [.id,.name,.status,(.conclusion // \"\"),.html_url] | @tsv"
            @test "filter=latest" in fields && "per_page=100" in fields
            # Job rows mirror the five-column selector: id, name, status, conclusion, url.
            return [tsv("7","Linux","completed","failure","u7"),
                    tsv("8","macOS","completed","success","u8"),
                    tsv("9","Windows","completed","startup_failure","u9"),
                    tsv("10","Lint","in_progress","","u10"),
                    tsv("11","Docs","completed","skipped","u11")]
        end
        report = Ramure.ci_report(root; query)
        @test report.provider === :github && report.host == "github.com" && report.project == "team/pack"
        @test report.workflow == "CI.yml" && report.branch == "dev" && report.tip == tip
        @test report.id == "42" && report.status == "completed" && report.conclusion == "failure"
        @test endswith(report.url,"/runs/42")
        @test report.required_jobs == ["Linux"] && report.optional_jobs == ["macOS"]
        byname = Dict(job.name=>job for job in report.jobs)
        @test sort!(collect(keys(byname))) == ["Docs","Lint","Linux","Windows","macOS"]
        @test byname["Linux"].classification === :failed && byname["Linux"].required && !byname["Linux"].optional
        @test byname["macOS"].classification === :success && byname["macOS"].optional && !byname["macOS"].required
        @test byname["Windows"].classification === :transient
        @test !byname["Windows"].required && !byname["Windows"].optional
        @test byname["Lint"].classification === :pending
        @test byname["Docs"].classification === :skipped
        @test posts[] == 0
        @test Ramure.ci_report(root; branch="dev", query).tip == tip
        @test Ramure.ci_report(mkdir(joinpath(root,"sub")); query).tip == tip
        @test read_project(root).integration == "dev"
        @test_throws ArgumentError Ramure.ci_report(root; branch="absent", query)
        @test_throws ArgumentError Ramure.ci_report(root; branch="-x", query)
        Ramure.git(root,"switch","-q","--detach")
        @test_throws ArgumentError Ramure.ci_report(root; query)
        Ramure.git(root,"switch","-q","dev")
        noresponse(e, s, f...; method="GET") = String[]
        missing = Ramure.ci_report(root; query=noresponse)
        @test missing.status == "missing" && missing.id == "" && missing.url == ""
        @test isempty(missing.jobs) && missing.provider === :github && missing.tip == tip
        @test missing.required_jobs == ["Linux"] && missing.optional_jobs == ["macOS"]
        wrongsha(e, s, f...; method="GET") = endswith(e,"/runs") ?
            [tsv("42",repeat("z",40),"completed","success")] : String[]
        @test_throws "Unexpected" Ramure.ci_report(root; query=wrongsha)
        # The policy is read from the tip commit, not the dirty checkout.
        project = joinpath(root,"Project.toml")
        saved = read(project,String)
        write(project,"name = \"Pack\"\n")
        @test Ramure.ci_report(root; query).tip == tip
        write(project,saved)
        @test posts[] == 0
        plain = repo(parent,"Plain")
        nocontact(args...; kwargs...) = error("unexpected contact")
        @test isnothing(Ramure.ci_report(plain; query=nocontact))
    end
end

@testset "ci_report classifies GitLab jobs on a self-hosted subgroup" begin
    mktempdir() do parent
        root = forge_ci_repo(parent, "GlPack", """
        [ramure.ci]
        provider = "gitlab"
        required_jobs = ["test"]
        optional_jobs = ["pages"]
        """; origin="git@gitlab.example.com:team/sub/glpack.git")
        tip = Ramure.headref(root,"dev")
        tsv(args...) = join(args,'\t')
        posts = Ref(0)
        function query(endpoint, selector, fields...; method="GET")
            if method == "POST"
                posts[] += 1
                return String[]
            end
            if endswith(endpoint,"/pipelines")
                @test endpoint == "projects/team%2Fsub%2Fglpack/pipelines"
                @test selector == "id,sha,ref,status,source,web_url"
                @test "sha=$tip" in fields && "ref=dev" in fields && "source=push" in fields && "per_page=1" in fields
                return [tsv("77",tip,"dev","success","push","u77")]
            end
            @test endpoint == "projects/team%2Fsub%2Fglpack/pipelines/77/jobs"
            @test selector == "id,name,status,failure_reason,retried,web_url"
            @test "per_page=100" in fields
            return [tsv("1","test","success","","false","u1"),
                    tsv("2","pages","failed","script_failure","false","u2"),
                    tsv("3","deploy","failed","runner_system_failure","false","u3"),
                    tsv("4","build","running","","false","u4"),
                    tsv("5","old","failed","api_failure","true","u5")]
        end
        report = Ramure.ci_report(root; query)
        @test report.provider === :gitlab && report.host == "gitlab.example.com"
        @test report.project == "team/sub/glpack" && report.workflow == ""
        @test report.branch == "dev" && report.tip == tip
        @test report.id == "77" && report.status == "success" && report.conclusion == ""
        @test report.required_jobs == ["test"] && report.optional_jobs == ["pages"]
        byname = Dict(job.name=>job for job in report.jobs)
        @test sort!(collect(keys(byname))) == ["build","deploy","pages","test"]
        @test byname["test"].classification === :success && byname["test"].required
        @test byname["pages"].classification === :failed && byname["pages"].optional
        @test byname["pages"].reason == "script_failure"
        @test byname["deploy"].classification === :transient
        @test !byname["deploy"].required && !byname["deploy"].optional
        @test byname["build"].classification === :pending
        @test posts[] == 0
    end
end

@testset "retry_ci! rechecks identity and retries only transient GitHub jobs" begin
    mktempdir() do parent
        root = forge_ci_repo(parent, "Pack", """
        [ramure.ci]
        provider = "github"
        workflow = "CI.yml"
        required_jobs = ["Linux"]
        """; origin="git@github.com:team/pack.git")
        tip = Ramure.headref(root,"dev")
        tsv(args...) = join(args,'\t')
        posts = String[]
        runs = Ref([tsv("42",tip,"completed","failure")])
        jobs = Ref([tsv("7","Linux","completed","failure","u7"),
                    tsv("8","Flaky","completed","timed_out","u8")])
        function query(endpoint, selector, fields...; method="GET")
            if method == "POST"
                push!(posts, endpoint)
                jobs[] = [tsv("7","Linux","completed","failure","u7"),
                          tsv("9","Flaky","in_progress","","u9")]
                return String[]
            end
            endswith(endpoint,"/runs") && return runs[]
            occursin("/jobs",endpoint) || error("unexpected endpoint $endpoint")
            return jobs[]
        end
        report = Ramure.ci_report(root; query)
        @test isempty(posts)
        flaky = only(filter(job->job.name=="Flaky",report.jobs))
        @test flaky.classification === :transient && flaky.id == "8"
        @test_throws ArgumentError Ramure.retry_ci!(report,"Linux")
        @test_throws ArgumentError Ramure.retry_ci!(report,"absent")
        @test_throws ArgumentError Ramure.retry_ci!(report,42)
        @test_throws ArgumentError Ramure.retry_ci!(Dict(),"Flaky")
        @test isempty(posts)
        updated = Ramure.retry_ci!(report,"Flaky")
        @test posts == ["repos/team/pack/actions/jobs/8/rerun"]
        reflaky = only(filter(job->job.name=="Flaky",updated.jobs))
        @test reflaky.id == "9" && reflaky.classification === :pending
        @test updated.required_jobs == ["Linux"] && updated.id == "42"
        # The stale report no longer matches the forge and cannot retry again.
        @test_throws "ci_report again" Ramure.retry_ci!(report,"Flaky")
        @test length(posts) == 1
        # A moved run invalidates the report.
        runs[] = [tsv("42",tip,"completed","failure")]
        jobs[] = [tsv("8","Flaky","completed","timed_out","u8")]
        report2 = Ramure.ci_report(root; query)
        runs[] = [tsv("43",tip,"completed","failure")]
        @test_throws "ci_report again" Ramure.retry_ci!(report2,"Flaky")
        @test length(posts) == 1
        # A job that changed state invalidates the report.
        report3 = Ramure.ci_report(root; query)
        jobs[] = [tsv("8","Flaky","completed","success","u8")]
        @test_throws "ci_report again" Ramure.retry_ci!(report3,"Flaky")
        @test length(posts) == 1
        # Job ids target precisely; ambiguous names are refused.
        jobs[] = [tsv("8","Flaky","completed","timed_out","u8"),
                  tsv("11","Flaky","completed","timed_out","u11")]
        report4 = Ramure.ci_report(root; query)
        @test_throws "ambiguous" Ramure.retry_ci!(report4,"Flaky")
        @test length(posts) == 1
        Ramure.retry_ci!(report4,"11")
        @test length(posts) == 2 && posts[end] == "repos/team/pack/actions/jobs/11/rerun"
        # A report without a run has nothing to retry.
        noresponse(e, s, f...; method="GET") = String[]
        empty = Ramure.ci_report(root; query=noresponse)
        @test_throws ArgumentError Ramure.retry_ci!(empty,"Flaky")
        @test length(posts) == 2
    end
end

@testset "retry_ci! targets one GitLab job and rechecks the pipeline" begin
    mktempdir() do parent
        root = forge_ci_repo(parent, "GlPack", """
        [ramure.ci]
        provider = "gitlab"
        required_jobs = ["test"]
        """; origin="https://gitlab.example.com/team/glpack.git")
        tip = Ramure.headref(root,"dev")
        tsv(args...) = join(args,'\t')
        posts = String[]
        pipe = Ref(tsv("77",tip,"dev","failed","push","u77"))
        jobs = Ref([tsv("1","test","failed","runner_unreachable","false","u1"),
                    tsv("2","lint","failed","script_failure","false","u2")])
        function query(endpoint, selector, fields...; method="GET")
            if method == "POST"
                push!(posts, endpoint)
                pipe[] = tsv("77",tip,"dev","running","push","u77")
                jobs[] = [tsv("3","test","pending","","false","u3"),
                          tsv("2","lint","failed","script_failure","false","u2")]
                return String[]
            end
            endswith(endpoint,"/pipelines") && return [pipe[]]
            occursin("/jobs",endpoint) || error("unexpected endpoint $endpoint")
            return jobs[]
        end
        report = Ramure.ci_report(root; query)
        @test report.provider === :gitlab && report.status == "failed" && report.id == "77"
        byname = Dict(job.name=>job for job in report.jobs)
        @test byname["test"].classification === :transient
        @test byname["lint"].classification === :failed
        @test_throws ArgumentError Ramure.retry_ci!(report,"lint")
        @test isempty(posts)
        updated = Ramure.retry_ci!(report,"test")
        @test posts == ["projects/team%2Fglpack/jobs/1/retry"]
        @test updated.status == "running"
        @test only(filter(job->job.name=="test",updated.jobs)).classification === :pending
        @test_throws "ci_report again" Ramure.retry_ci!(report,"test")
        @test length(posts) == 1
    end
end

@testset "glab JSON responses are parsed offline without new dependencies" begin
    @test Ramure.parse_json("null") === nothing
    @test Ramure.parse_json("true") === true
    @test Ramure.parse_json("false") === false
    @test Ramure.parse_json("42") == 42
    @test Ramure.parse_json("-2.5e2") == -250.0
    @test Ramure.parse_json("\"hello\"") == "hello"
    @test Ramure.parse_json("\"a\\nb\\t\\\"q\\\"\\\\\"") == "a\nb\t\"q\"\\"
    @test Ramure.parse_json("\"\\u0041\\u00e9\"") == "Aé"
    @test Ramure.parse_json("\"\\ud83d\\ude00\"") == "😀"
    @test Ramure.parse_json(" [ 1 , {\"a\" : [true, null]} ] ") ==
        Any[1, Dict{String,Any}("a"=>Any[true,nothing])]
    @test Ramure.parse_json("{\"a\":1,\"a\":2}") == Dict{String,Any}("a"=>2)
    for bad in ("", "{", "[1,]", "{\"a\"}", "{\"a\":}", "[1 2]", "01", "tru", "\"\\x\"",
                "\"\\u12\"", "\"\\ud83d\"", "{\"a\":1} x", "[", "\"unterminated", "1.", "+1", ".5")
        @test_throws ArgumentError Ramure.parse_json(bad)
    end
    text = "[{\"id\":77,\"sha\":\"abc\",\"retried\":false,\"reason\":null,\"web_url\":\"u\",\"extra\":{\"n\":1}}," *
           "{\"id\":78,\"sha\":null,\"retried\":true}]"
    @test Ramure.glab_response_lines(text,"id,sha,retried,reason,web_url") ==
        ["77\tabc\tfalse\t\tu", "78\t\ttrue\t\t"]
    @test Ramure.glab_response_lines("{\"id\":5}", "id,missing") == ["5\t"]
    @test_throws ArgumentError Ramure.glab_response_lines("[{\"a\":{\"b\":1}}]", "a")
    @test_throws ArgumentError Ramure.glab_response_lines("not json", "id")
    @test_throws ArgumentError Ramure.glab_response_lines("[1,2]", "id")
end

@testset "GitHub publication checks keep their exact-SHA contract" begin
    tip = repeat("a",40)
    tsv(args...) = join(args,'\t')
    policy = Ramure.ci_policy(Dict("ci"=>Dict{String,Any}(
        "provider"=>"github","workflow"=>"CI.yml","required_jobs"=>["Linux"],"optional_jobs"=>["macOS"])))
    @test policy.jobs == ["Linux"] && policy.optional_jobs == ["macOS"]
    function query(endpoint, jq, fields...)
        if endswith(endpoint,"/runs")
            @test endpoint == "repos/team/example/actions/workflows/CI.yml/runs"
            @test "head_sha=$tip" in fields && "branch=next" in fields && "event=push" in fields
            return [tsv("42",tip,"completed","success")]
        end
        @test endpoint == "repos/team/example/actions/runs/42/jobs"
        @test jq == ".jobs[] | [.name,.status,.conclusion] | @tsv"
        return [tsv("Linux","completed","success")]
    end
    @test endswith(Ramure.check_github_ci(policy,"git@github.com:team/example.git","next",tip;query),"/runs/42")
    @test endswith(Ramure.check_github_ci(policy,"https://github.com/team/example.git","next",tip;query),"/runs/42")
    # Optional jobs are reported by ci_report and never gate the publication check.
    @test isnothing(Ramure.check_publication_ci(Dict{String,String}[],Dict{String,String}();query=(args...)->String[]))
end

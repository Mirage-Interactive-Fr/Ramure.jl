# The integration commit supplies the policy as well as the release tree.
# Reading configuration and preparing plans never requires a forge client.
function ci_policy(cfg)
    haskey(cfg,"ci") || return nothing
    ci = table(cfg,"ci")
    checkkeys(ci,("provider","workflow","required_jobs"),"ramure.ci")
    field(ci,"provider","") == "github" || invalid("Expected github in ramure.ci.provider")
    workflow = field(ci,"workflow","")
    occursin(r"^[A-Za-z0-9_-][A-Za-z0-9_.-]*\.ya?ml\z",workflow) ||
        invalid("Expected a workflow filename in ramure.ci.workflow")
    jobs = get(ci,"required_jobs",nothing)
    jobs isa AbstractVector && !isempty(jobs) &&
        all(s -> s isa String && !isempty(strip(s)) && !occursin(r"[[:cntrl:]\\]",s),jobs) &&
        allunique(jobs) || invalid("Expected distinct job names in ramure.ci.required_jobs")
    return (;workflow,jobs)
end

function github_ci_query(endpoint, query, fields...)
    args = endswith(endpoint,"/jobs") ? ["--paginate"] : String[]
    for field in fields
        append!(args,["-f",field])
    end
    cmd = `gh api --hostname github.com -X GET $endpoint $args --jq $query`
    result = try
        read(cmd,String)
    catch e
        e isa InterruptException && rethrow()
        invalid("Cannot verify CI at $endpoint. Check the GitHub CLI, access and network.")
    end
    return split(chomp(result),'\n';keepempty=false)
end

function check_github_ci(policy, origin, branch, tip; query=github_ci_query)
    m = match(r"^(?:https://github\.com/|git@github\.com:|ssh://git@github\.com/)([A-Za-z0-9_-]+/[A-Za-z0-9_.-]+?)(?:\.git)?\z",origin)
    isnothing(m) && invalid("GitHub CI requires a github.com origin")
    repo = m.captures[1]
    actions = "repos/$repo/actions"
    label = "$repo $(policy.workflow) on $branch at $tip"
    runs = query("$actions/workflows/$(policy.workflow)/runs",
        ".workflow_runs[] | [.id,.head_sha,.status,.conclusion] | @tsv",
        "event=push","branch=$branch","head_sha=$tip","per_page=1")
    length(runs) == 1 || invalid("No matching push CI run for $label")
    fields = split(only(runs),'\t')
    length(fields) == 4 && occursin(r"^[0-9]+\z",fields[1]) && fields[2] == tip ||
        invalid("Unexpected CI run for $label")
    id, _, status, conclusion = fields
    url = "https://github.com/$repo/actions/runs/$id"
    status == "completed" && conclusion == "success" ||
        invalid("CI $status $conclusion for $label. See $url")
    jobs = query("$actions/runs/$id/jobs",
        ".jobs[] | [.name,.status,.conclusion] | @tsv","filter=latest","per_page=100")
    for name in policy.jobs
        matches = filter(line -> startswith(line,"$name\t"),jobs)
        length(matches) == 1 && only(matches) == "$name\tcompleted\tsuccess" ||
            invalid("Required CI job '$name' missing, ambiguous or unsuccessful. See $url")
    end
    return url
end

function check_publication_ci(items, origins; query=github_ci_query)
    for item in items
        path, tip = item["root"], item["tip"]
        data = TOML.parse(git(path,"show","$tip:Project.toml"))
        policy = ci_policy(table(data,"ramure"))
        isnothing(policy) && continue
        check_github_ci(policy,origins[path],item["dev"],tip;query)
    end
end

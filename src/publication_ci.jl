# The integration commit supplies the policy as well as the release tree.
# Reading configuration and preparing plans never requires a forge client.
function ci_policy(cfg)
    haskey(cfg,"ci") || return nothing
    ci = table(cfg,"ci")
    checkkeys(ci,("provider","workflow","required_jobs","optional_jobs"),"ramure.ci")
    provider = field(ci,"provider","")
    provider in ("github","gitlab") || invalid("Expected github or gitlab in ramure.ci.provider")
    if provider == "github"
        workflow = field(ci,"workflow","")
        occursin(r"^[A-Za-z0-9_-][A-Za-z0-9_.-]*\.ya?ml\z",workflow) ||
            invalid("Expected a workflow filename in ramure.ci.workflow")
    else
        # GitLab pipelines are matched by exact SHA and ref, so no workflow file is
        # required; when given, the conventional leading dot is allowed.
        workflow = get(ci,"workflow","")
        if workflow != ""
            workflow isa String && !isempty(strip(workflow)) ||
                invalid("workflow must be a nonempty string")
            occursin(r"^\.?[A-Za-z0-9_-][A-Za-z0-9_.-]*\.ya?ml\z",workflow) ||
                invalid("Expected a workflow filename in ramure.ci.workflow")
        end
        workflow = String(workflow)
    end
    function jobnames(key, mandatory)
        local jobs = get(ci,key,nothing)
        if isnothing(jobs)
            mandatory && invalid("Expected distinct job names in ramure.ci.$key")
            return String[]
        end
        jobs isa AbstractVector && allunique(jobs) &&
            all(s -> s isa String && !isempty(strip(s)) && !occursin(r"[[:cntrl:]\\]",s),jobs) ||
            invalid("Expected distinct job names in ramure.ci.$key")
        mandatory && isempty(jobs) && invalid("Expected distinct job names in ramure.ci.$key")
        return String[jobs...]
    end
    jobs = jobnames("required_jobs",provider == "github")
    optional_jobs = jobnames("optional_jobs",false)
    isdisjoint(jobs,optional_jobs) ||
        invalid("Job names must not appear in both ramure.ci.required_jobs and ramure.ci.optional_jobs")
    return (;provider,workflow,jobs,optional_jobs)
end

function github_origin(origin)
    m = match(r"^(?:https://github\.com/|git@github\.com:|ssh://git@github\.com/)([A-Za-z0-9_-]+/[A-Za-z0-9_.-]+?)(?:\.git)?\z",origin)
    isnothing(m) && invalid("GitHub CI requires a github.com origin")
    return m.captures[1]
end

function github_ci_query(endpoint, query, fields...; method="GET")
    args = method == "GET" && endswith(endpoint,"/jobs") ? ["--paginate"] : String[]
    for field in fields
        append!(args,["-f",field])
    end
    cmd = if method == "GET"
        `gh api --hostname github.com -X GET $endpoint $args --jq $query`
    else
        `gh api --hostname github.com -X $method $endpoint $args`
    end
    result = try
        read(cmd,String)
    catch e
        e isa InterruptException && rethrow()
        invalid("Cannot verify CI at $endpoint. Check the GitHub CLI, access and network.")
    end
    return split(chomp(result),'\n';keepempty=false)
end

function check_github_ci(policy, origin, branch, tip; query=github_ci_query)
    repo = github_origin(origin)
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

# Parse a GitLab origin into (host, project path). Self-hosted hosts, ports and
# subgroups are supported. Origins embedding a password or token are rejected,
# and the origin is never echoed in errors because it may contain secrets.
function gitlab_origin(origin)
    origin isa AbstractString || invalid("Expected a GitLab origin URL")
    authority = match(r"^(?:https?|ssh)://([^/?#]*)@",origin)
    (!isnothing(authority) && occursin(':',authority.captures[1])) &&
        invalid("GitLab origin must not embed a username and password")
    m = match(r"^(https?|ssh)://(?:([^@/:]+)@)?([A-Za-z0-9.-]+)(?::([0-9]+))?/(.+?)(?:\.git)?\z",origin)
    if !isnothing(m)
        scheme, host, port, path = m.captures[1], m.captures[3], m.captures[4], m.captures[5]
    else
        m = match(r"^(?:([^@/:]+)@)?([A-Za-z0-9.-]+):(.+?)(?:\.git)?\z",origin)
        isnothing(m) && invalid("GitLab CI requires an HTTP(S) or SSH GitLab origin")
        scheme, host, port, path = "ssh", m.captures[2], nothing, m.captures[3]
    end
    occursin(r"^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?\z",host) ||
        invalid("Invalid GitLab host in origin")
    if !isnothing(port) && scheme != "ssh"
        host = "$host:$port"
    end
    segments = split(path,'/')
    length(segments) >= 2 &&
        all(segment -> occursin(r"^[A-Za-z0-9_][A-Za-z0-9_.-]*\z",segment) &&
            !endswith(segment,".git"),segments) ||
        invalid("Invalid GitLab project path in origin")
    return String(host), String(path)
end

# Minimal JSON reader for `glab api` response bodies, keeping the forge
# transports dependency-free. Credentials never reach this code: gh and glab
# hold the tokens, and only response text is parsed here.
json_malformed() = invalid("Malformed JSON in glab response")

function json_ws(bytes, i)
    while i <= length(bytes) && bytes[i] in (0x20,0x09,0x0a,0x0d)
        i += 1
    end
    return i
end

function json_literal(bytes, i, word)
    for byte in codeunits(word)
        (i <= length(bytes) && bytes[i] == byte) || return false
        i += 1
    end
    return true
end

function json_hex4(bytes, i)
    value = 0
    for _ in 1:4
        i <= length(bytes) || json_malformed()
        byte = bytes[i]
        digit = if 0x30 <= byte <= 0x39
            byte - 0x30
        elseif 0x41 <= byte <= 0x46
            byte - 0x41 + 10
        elseif 0x61 <= byte <= 0x66
            byte - 0x61 + 10
        else
            json_malformed()
        end
        value = value * 16 + digit
        i += 1
    end
    return value, i
end

const JSON_ESCAPES = Dict(0x22=>0x22, 0x5c=>0x5c, 0x2f=>0x2f, 0x62=>0x08,
    0x66=>0x0c, 0x6e=>0x0a, 0x72=>0x0d, 0x74=>0x09)

function json_string(bytes, i)
    io = IOBuffer()
    while true
        i <= length(bytes) || json_malformed()
        byte = bytes[i]
        if byte == 0x22
            return (String(take!(io)), i + 1)
        elseif byte == 0x5c
            i += 1
            i <= length(bytes) || json_malformed()
            escape = bytes[i]
            if escape == 0x75
                code, next = json_hex4(bytes, i + 1)
                if 0xd800 <= code <= 0xdbff
                    (next + 1 <= length(bytes) && bytes[next] == 0x5c && bytes[next + 1] == 0x75) ||
                        json_malformed()
                    low, next = json_hex4(bytes, next + 2)
                    0xdc00 <= low <= 0xdfff || json_malformed()
                    code = 0x10000 + (code - 0xd800) * 0x400 + (low - 0xdc00)
                elseif 0xdc00 <= code <= 0xdfff
                    json_malformed()
                end
                write(io, Char(code))
                i = next - 1
            elseif haskey(JSON_ESCAPES, escape)
                write(io, JSON_ESCAPES[escape])
            else
                json_malformed()
            end
            i += 1
        elseif byte < 0x20
            json_malformed()
        else
            write(io, byte)
            i += 1
        end
    end
end

function json_number(bytes, i)
    start = i
    if bytes[i] == 0x2d
        i += 1
        i <= length(bytes) || json_malformed()
    end
    if bytes[i] == 0x30
        i += 1
    elseif 0x31 <= bytes[i] <= 0x39
        while i <= length(bytes) && 0x30 <= bytes[i] <= 0x39
            i += 1
        end
    else
        json_malformed()
    end
    if i <= length(bytes) && bytes[i] == 0x2e
        i += 1
        (i <= length(bytes) && 0x30 <= bytes[i] <= 0x39) || json_malformed()
        while i <= length(bytes) && 0x30 <= bytes[i] <= 0x39
            i += 1
        end
    end
    if i <= length(bytes) && (bytes[i] == 0x65 || bytes[i] == 0x45)
        i += 1
        if i <= length(bytes) && (bytes[i] == 0x2b || bytes[i] == 0x2d)
            i += 1
        end
        (i <= length(bytes) && 0x30 <= bytes[i] <= 0x39) || json_malformed()
        while i <= length(bytes) && 0x30 <= bytes[i] <= 0x39
            i += 1
        end
    end
    text = String(bytes[start:i - 1])
    value = tryparse(Int, text)
    isnothing(value) && (value = tryparse(Float64, text))
    isnothing(value) && json_malformed()
    return value, i
end

function json_object(bytes, i)
    object = Dict{String,Any}()
    i = json_ws(bytes, i)
    if i <= length(bytes) && bytes[i] == 0x7d
        return (object, i + 1)
    end
    while true
        i = json_ws(bytes, i)
        (i <= length(bytes) && bytes[i] == 0x22) || json_malformed()
        key, i = json_string(bytes, i + 1)
        i = json_ws(bytes, i)
        (i <= length(bytes) && bytes[i] == 0x3a) || json_malformed()
        value, i = json_value(bytes, i + 1)
        object[key] = value
        i = json_ws(bytes, i)
        if i <= length(bytes) && bytes[i] == 0x2c
            i += 1
        elseif i <= length(bytes) && bytes[i] == 0x7d
            return (object, i + 1)
        else
            json_malformed()
        end
    end
end

function json_array(bytes, i)
    array = Any[]
    i = json_ws(bytes, i)
    if i <= length(bytes) && bytes[i] == 0x5d
        return (array, i + 1)
    end
    while true
        value, i = json_value(bytes, i)
        push!(array, value)
        i = json_ws(bytes, i)
        if i <= length(bytes) && bytes[i] == 0x2c
            i += 1
        elseif i <= length(bytes) && bytes[i] == 0x5d
            return (array, i + 1)
        else
            json_malformed()
        end
    end
end

function json_value(bytes, i)
    i = json_ws(bytes, i)
    i <= length(bytes) || json_malformed()
    byte = bytes[i]
    if byte == 0x7b
        return json_object(bytes, i + 1)
    elseif byte == 0x5b
        return json_array(bytes, i + 1)
    elseif byte == 0x22
        return json_string(bytes, i + 1)
    elseif byte == 0x74
        json_literal(bytes, i, "true") && return (true, i + 4)
    elseif byte == 0x66
        json_literal(bytes, i, "false") && return (false, i + 5)
    elseif byte == 0x6e
        json_literal(bytes, i, "null") && return (nothing, i + 4)
    elseif byte == 0x2d || 0x30 <= byte <= 0x39
        return json_number(bytes, i)
    end
    json_malformed()
end

function parse_json(text)
    bytes = Vector{UInt8}(codeunits(text))
    value, i = json_value(bytes, 1)
    json_ws(bytes, i) == length(bytes) + 1 || json_malformed()
    return value
end

json_cell(::Nothing) = ""
json_cell(value::Bool) = string(value)
json_cell(value::Real) = string(value)
json_cell(value::AbstractString) = String(value)
json_cell(_) = invalid("Unexpected nested value in glab response")

# Format a glab response body as TSV lines over the comma-separated selector
# columns. Null and absent fields become empty cells.
function glab_response_lines(text, selector)
    columns = String.(split(selector, ','))
    data = parse_json(text)
    rows = data isa AbstractVector ? data : Any[data]
    return map(rows) do row
        row isa AbstractDict || invalid("Unexpected glab response")
        join((json_cell(get(row, column, nothing)) for column in columns), '\t')
    end
end

function gitlab_ci_query(host, endpoint, selector, fields...; method="GET")
    args = String[]
    if method == "GET" && endswith(endpoint,"/jobs")
        push!(args,"--paginate")
    end
    for field in fields
        append!(args,["-f",field])
    end
    cmd = `glab api --hostname $host -X $method $endpoint $args`
    result = try
        read(cmd,String)
    catch e
        e isa InterruptException && rethrow()
        invalid("Cannot verify CI at $endpoint on $host. Check the GitLab CLI (glab), access and network.")
    end
    method == "GET" || return String[]
    return glab_response_lines(result, selector)
end

# Bind the GitLab host into the transport so injected queries share one
# (endpoint, selector, fields...; method) contract across both forges.
function gitlab_transport(host, query)
    isnothing(query) || return query
    function transport(endpoint, selector, fields...; method="GET")
        gitlab_ci_query(host, endpoint, selector, fields...; method=method)
    end
    return transport
end

# Runner-side failures that an explicit retry may fix. Every other
# non-successful state is a real failure and is never retried by this package.
const GITHUB_TRANSIENT_CONCLUSIONS = ("startup_failure","timed_out")
const GITLAB_TRANSIENT_REASONS = ("runner_system_failure","runner_unreachable",
    "stuck_or_timeout_failure","api_failure","scheduler_failure","job_execution_timeout")

function classify_github_job(status, conclusion)
    status == "completed" || return :pending
    conclusion == "success" && return :success
    conclusion in GITHUB_TRANSIENT_CONCLUSIONS && return :transient
    conclusion == "skipped" && return :skipped
    return :failed
end

function classify_gitlab_job(status, reason)
    status == "success" && return :success
    status in ("created","pending","running","scheduled","manual") && return :pending
    status == "skipped" && return :skipped
    status == "failed" && reason in GITLAB_TRANSIENT_REASONS && return :transient
    return :failed
end

# Normalized forge state: (id, url, status, conclusion, jobs) with jobs as
# (id, name, status, conclusion, reason, url) rows, or nothing when no
# push-triggered run exists at the exact tip. Identity mismatches are errors.
function github_ci_state(project, workflow, branch, tip, query)
    actions = "repos/$project/actions"
    label = "$project $workflow on $branch at $tip"
    runs = query("$actions/workflows/$workflow/runs",
        ".workflow_runs[] | [.id,.head_sha,.status,.conclusion] | @tsv",
        "event=push","branch=$branch","head_sha=$tip","per_page=1")
    isempty(runs) && return nothing
    length(runs) == 1 || invalid("Ambiguous CI runs for $label")
    columns = split(only(runs),'\t';keepempty=true)
    length(columns) == 4 && occursin(r"^[0-9]+\z",columns[1]) && columns[2] == tip ||
        invalid("Unexpected CI run for $label")
    id = String(columns[1])
    status = String(columns[3])
    conclusion = columns[4] == "null" ? "" : String(columns[4])
    url = "https://github.com/$project/actions/runs/$id"
    lines = query("$actions/runs/$id/jobs",
        ".jobs[] | [.id,.name,.status,(.conclusion // \"\"),.html_url] | @tsv",
        "filter=latest","per_page=100")
    jobs = map(lines) do line
        fields = split(line,'\t';keepempty=true)
        length(fields) == 5 && occursin(r"^[0-9]+\z",fields[1]) && !isempty(fields[2]) ||
            invalid("Unexpected CI job for $label")
        cell = fields[4] == "null" ? "" : String(fields[4])
        (;id=String(fields[1]), name=String(fields[2]), status=String(fields[3]),
         conclusion=cell, reason="", url=String(fields[5]))
    end
    return (;id=id, url=url, status=status, conclusion=conclusion, jobs=jobs)
end

function gitlab_ci_state(project, branch, tip, query)
    encoded = replace(project,"/"=>"%2F")
    label = "$project on $branch at $tip"
    pipelines = query("projects/$encoded/pipelines","id,sha,ref,status,source,web_url",
        "sha=$tip","ref=$branch","source=push","per_page=1")
    isempty(pipelines) && return nothing
    length(pipelines) == 1 || invalid("Ambiguous CI pipelines for $label")
    columns = split(only(pipelines),'\t';keepempty=true)
    length(columns) == 6 && occursin(r"^[0-9]+\z",columns[1]) && columns[2] == tip &&
        columns[3] == branch && columns[5] == "push" ||
        invalid("Unexpected CI pipeline for $label")
    id = String(columns[1])
    status = String(columns[4])
    url = String(columns[6])
    lines = query("projects/$encoded/pipelines/$id/jobs",
        "id,name,status,failure_reason,retried,web_url","per_page=100")
    jobs = NamedTuple[]
    for line in lines
        fields = split(line,'\t';keepempty=true)
        length(fields) == 6 && occursin(r"^[0-9]+\z",fields[1]) && !isempty(fields[2]) ||
            invalid("Unexpected CI job for $label")
        fields[5] == "true" && continue
        push!(jobs,(;id=String(fields[1]), name=String(fields[2]), status=String(fields[3]),
            conclusion="", reason=String(fields[4]), url=String(fields[6])))
    end
    return (;id=id, url=url, status=status, conclusion="", jobs=jobs)
end

function check_gitlab_ci(policy, origin, branch, tip; query=nothing)
    host, project = gitlab_origin(origin)
    transport = gitlab_transport(host, query)
    label = "$project on $branch at $tip"
    state = gitlab_ci_state(project, branch, tip, transport)
    isnothing(state) && invalid("No matching push CI pipeline for $label")
    state.status == "success" || invalid("CI pipeline $(state.status) for $label. See $(state.url)")
    for name in policy.jobs
        matches = filter(job -> job.name == name, state.jobs)
        length(matches) == 1 && only(matches).status == "success" ||
            invalid("Required CI job '$name' missing, ambiguous or unsuccessful. See $(state.url)")
    end
    return state.url
end

function build_ci_report(provider, host, project, workflow, branch, tip, policy, state, query)
    jobs = NamedTuple[]
    if !isnothing(state)
        for job in state.jobs
            classification = provider === :github ?
                classify_github_job(job.status, job.conclusion) :
                classify_gitlab_job(job.status, job.reason)
            push!(jobs,(;id=job.id, name=job.name, status=job.status,
                conclusion=job.conclusion, reason=job.reason, classification=classification,
                required=job.name in policy.jobs, optional=job.name in policy.optional_jobs,
                url=job.url))
        end
    end
    return (;provider=provider, host=host, project=project, workflow=workflow,
        branch=branch, tip=tip,
        id=isnothing(state) ? "" : state.id,
        url=isnothing(state) ? "" : state.url,
        status=isnothing(state) ? "missing" : state.status,
        conclusion=isnothing(state) ? "" : state.conclusion,
        required_jobs=policy.jobs, optional_jobs=policy.optional_jobs,
        jobs=jobs, query=query)
end

"""
    ci_report(root; branch=nothing, query=nothing)

Report the push CI status of the local branch tip in the repository at `root`,
reading the `ramure.ci` policy from the tip commit. `branch` defaults to the
checked-out branch. Only push-triggered runs at the exact tip SHA are
considered, on GitHub and on GitLab (self-hosted hosts and subgroups
included). Returns `nothing` when the tip declares no CI policy.

Every job is classified as `:success`, `:pending`, `:transient` (a runner-side
failure an explicit retry may fix), `:skipped` or `:failed`, and flagged
against the configured `required_jobs` and `optional_jobs`. Optional jobs
never block publication; they are reported here. Nothing is retried
implicitly. `query` injects the forge transport for offline tests; the default
transports shell out to `gh` or `glab`, which hold the credentials.
"""
function ci_report(root; branch=nothing, query=nothing)
    root = realpath(git(realpath(root),"rev-parse","--show-toplevel"))
    if isnothing(branch)
        branch = git(root,"branch","--show-current")
        isempty(branch) && invalid("CI report needs a branch; the checkout at $root is detached")
    end
    branch isa AbstractString && !isempty(strip(branch)) || invalid("Expected a branch name")
    branch = String(branch)
    startswith(branch,"-") && invalid("Invalid branch: $branch")
    tip = try
        git(root,"check-ref-format","refs/heads/$branch")
        git(root,"rev-parse","--verify","refs/heads/$branch")
    catch e
        e isa InterruptException && rethrow()
        invalid("Unknown or invalid local branch: $branch")
    end
    data = TOML.parse(git(root,"show","$tip:Project.toml"))
    policy = ci_policy(table(data,"ramure"))
    isnothing(policy) && return nothing
    origin = try
        git(root,"remote","get-url","origin")
    catch e
        e isa InterruptException && rethrow()
        invalid("Repository at $root has no origin remote")
    end
    if policy.provider == "github"
        project = github_origin(origin)
        transport = something(query,github_ci_query)
        state = github_ci_state(project, policy.workflow, branch, tip, transport)
        return build_ci_report(:github,"github.com",project,policy.workflow,branch,tip,policy,state,transport)
    end
    host, project = gitlab_origin(origin)
    transport = gitlab_transport(host, query)
    state = gitlab_ci_state(project, branch, tip, transport)
    return build_ci_report(:gitlab,host,project,policy.workflow,branch,tip,policy,state,transport)
end

"""
    retry_ci!(report, job)

Explicitly retry one job from a `ci_report` report. `job` is a job name
(unique in the report) or a job id. Only jobs classified `:transient` are
retried; any other state is refused. The run and job identity is rechecked
against the forge before the retry is sent, and any change since the report
aborts with an `ArgumentError`. Returns the refreshed report. Nothing is ever
retried implicitly.
"""
function retry_ci!(report, job)
    job isa AbstractString && !isempty(strip(job)) || invalid("Expected a CI job name or id")
    job = String(job)
    expected = (:provider,:host,:project,:workflow,:branch,:tip,:id,:url,:status,
        :conclusion,:required_jobs,:optional_jobs,:jobs,:query)
    (report isa NamedTuple && all(field -> hasproperty(report,field), expected)) ||
        invalid("Expected a report from ci_report")
    report.provider in (:github,:gitlab) || invalid("Expected a report from ci_report")
    byid = filter(row -> row.id == job, report.jobs)
    target = if !isempty(byid)
        only(byid)
    else
        byname = filter(row -> row.name == job, report.jobs)
        isempty(byname) && invalid("No CI job '$job' in the report for $(report.project) at $(report.tip)")
        length(byname) == 1 || invalid("CI job name '$job' is ambiguous; pass the job id from the report")
        only(byname)
    end
    target.classification === :transient ||
        invalid("CI job '$(target.name)' is $(target.classification), not a transient runner failure; refusing to retry")
    query = report.query
    state = report.provider === :github ?
        github_ci_state(report.project, report.workflow, report.branch, report.tip, query) :
        gitlab_ci_state(report.project, report.branch, report.tip, query)
    (isnothing(state) || state.id != report.id || state.status != report.status ||
        state.conclusion != report.conclusion) &&
        invalid("CI run changed since the report; run ci_report again before retrying")
    current = filter(row -> row.id == target.id, state.jobs)
    length(current) == 1 || invalid("CI job '$(target.name)' changed since the report; run ci_report again")
    now = only(current)
    (now.name == target.name && now.status == target.status &&
        now.conclusion == target.conclusion && now.reason == target.reason) ||
        invalid("CI job '$(target.name)' changed state since the report; run ci_report again")
    if report.provider === :github
        query("repos/$(report.project)/actions/jobs/$(target.id)/rerun","";method="POST")
    else
        encoded = replace(report.project,"/"=>"%2F")
        query("projects/$encoded/jobs/$(target.id)/retry","";method="POST")
    end
    refreshed = report.provider === :github ?
        github_ci_state(report.project, report.workflow, report.branch, report.tip, query) :
        gitlab_ci_state(report.project, report.branch, report.tip, query)
    policy = (;jobs=report.required_jobs, optional_jobs=report.optional_jobs)
    return build_ci_report(report.provider, report.host, report.project, report.workflow,
        report.branch, report.tip, policy, refreshed, query)
end

function check_publication_ci(items, origins; query=github_ci_query)
    for item in items
        path, tip = item["root"], item["tip"]
        data = TOML.parse(git(path,"show","$tip:Project.toml"))
        policy = ci_policy(table(data,"ramure"))
        isnothing(policy) && continue
        if policy.provider == "github"
            check_github_ci(policy,origins[path],item["dev"],tip;query)
        else
            # Only an injected query is shared across providers; the default
            # GitHub transport cannot serve GitLab.
            check_gitlab_ci(policy,origins[path],item["dev"],tip;
                query=query === github_ci_query ? nothing : query)
        end
    end
end

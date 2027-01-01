# Registration plans bind committed package metadata, not the working tree.
# Remote adapters are the only functions allowed to contact a forge or registry.
function registration_uuid(value)
    value isa AbstractString || invalid("Expected a package UUID string")
    parsed = tryparse(Base.UUID,String(value))
    isnothing(parsed) && invalid("Invalid package UUID")
    return string(parsed)
end

function registration_oid(value)
    value isa AbstractString || invalid("Invalid Git object identifier")
    text = String(value)
    occursin(r"^(?:[0-9a-fA-F]{40}|[0-9a-fA-F]{64})\z",text) ||
        invalid("Invalid Git object identifier")
    return lowercase(text)
end

"""
    registration_policy(cfg)

Validate the `[ramure.registration]` table inside a `[ramure]` dictionary.
The optional `version` key is schema 1. General uses registry `General` and
`tag_owner = "tagbot"`; local registries require a registry name and use
`tag_owner = "publish"`. Missing and `provider = "none"` policies return
`nothing`.
"""
function registration_policy(cfg)
    haskey(cfg,"registration") || return nothing
    row = table(cfg,"registration")
    checkkeys(row,("version","provider","registry","tag_owner"),"ramure.registration")
    schema = get(row,"version",1)
    schema isa Integer && !(schema isa Bool) && schema == 1 ||
        invalid("Unsupported ramure.registration version")
    provider = field(row,"provider","none")
    provider in ("general","local","none") || invalid("Unknown registration provider: $provider")
    if provider == "none"
        !haskey(row,"registry") && !haskey(row,"tag_owner") ||
            invalid("Disabled registration takes no registry or tag owner")
        return nothing
    end
    default_owner = provider == "general" ? "tagbot" : "publish"
    owner = field(row,"tag_owner",default_owner)
    if provider == "general"
        owner == "tagbot" || invalid("General registration tags only through TagBot")
        !haskey(row,"registry") || invalid("General uses the fixed General registry")
        return (;version=1,provider=:general,registry="General",tag_owner=:tagbot)
    end
    owner == "publish" || invalid("Local registration tags only through the publish group")
    registry = field(row,"registry","")
    occursin(r"^[A-Za-z][A-Za-z0-9_]*\z",registry) || invalid("Invalid local registry name")
    return (;version=1,provider=:local,registry,tag_owner=:publish)
end

function registration_origin_label(origin)
    origin isa String && !isempty(origin) && !occursin(r"[[:cntrl:]]",origin) ||
        invalid("Invalid registration origin")
    url = first(split(origin,['?','#']))
    label = replace(url,r"^(?:[a-zA-Z][a-zA-Z0-9+.-]*://)?[^/]*@" => "")
    isempty(label) && invalid("Invalid registration origin")
    return label
end

function registration_github_repository(origin)
    origin isa String && !occursin(r"[[:cntrl:]]",origin) || invalid("Invalid GitHub origin")
    m = match(r"^(?:https://github\.com/|git@github\.com:|ssh://git@github\.com/)([A-Za-z0-9_-]+/[A-Za-z0-9_.-]+?)(?:\.git)?\z",origin)
    isnothing(m) && invalid("General registration requires a credential-free github.com origin")
    return String(m.captures[1])
end

"""
    registration_plan(root=pwd(), commit="HEAD")

Read package identity, version, registration policy and Git tree from the
committed `Project.toml`. `root` may be a package subdirectory of a larger
Git checkout. Return `nothing` when registration is absent or disabled.
The plan contains a redacted origin label and an origin digest, never the
raw origin. Its `pin` covers every registration-relevant field.
"""
function registration_plan(root::AbstractString=pwd(),commit::AbstractString="HEAD")
    requested = realpath(root)
    repo = realpath(git(requested,"rev-parse","--show-toplevel"))
    relative = relpath(requested,repo)
    first(splitpath(relative)) == ".." && invalid("Package directory is outside its repository")
    path = relative == "." ? "" : replace(relative,'\\' => '/')
    occursin(r"[[:cntrl:]]",path) && invalid("Invalid package directory")
    project_path = isempty(path) ? "Project.toml" : path * "/Project.toml"
    startswith(commit,"-") && invalid("Invalid commit")
    occursin(r"[[:cntrl:]]",commit) && invalid("Invalid commit")
    oid = registration_oid(git(repo,"rev-parse","--verify",string(commit) * "^{commit}"))
    entries = split(git(repo,"ls-tree",oid,"--",":(literal)" * project_path),'\n';keepempty=false)
    length(entries) == 1 || invalid("Missing committed Project.toml at $project_path")
    m = match(r"^100(?:644|755) blob ((?:[0-9a-f]{40}|[0-9a-f]{64}))\t",only(entries))
    isnothing(m) && invalid("Project.toml must be a regular Git blob")
    data = TOML.parse(git(repo,"show",oid * ":" * project_path))
    cfg = table(data,"ramure")
    get(cfg,"schema",1) === 1 || invalid("Unsupported Ramure schema")
    policy = registration_policy(cfg)
    isnothing(policy) && return nothing
    name = field(data,"name","")
    occursin(r"^[A-Za-z][A-Za-z0-9_]*\z",name) || invalid("Invalid Julia package name")
    uuid = registration_uuid(field(data,"uuid",""))
    version = version_number(get(data,"version",nothing))
    integration = field(cfg,"integration_line","dev")
    publication = field(cfg,"publication_line","main")
    integration == publication && invalid("Integration and publication lines must differ")
    check_branch(repo,integration)
    check_branch(repo,publication)
    tree = registration_oid(git(repo,"rev-parse","--verify",oid * "^{tree}"))
    origin = git(repo,"remote","get-url","origin")
    repository = policy.provider === :general ? registration_github_repository(origin) : nothing
    label = policy.provider === :general ? "https://github.com/" * repository * ".git" :
        registration_origin_label(origin)
    origin_digest = bytes2hex(sha256(origin))
    tag = "v" * string(version)
    io = IOBuffer()
    put(x) = print(io,ncodeunits(string(x)),':',x)
    for value in ("ramure-registration-v1",policy.version,policy.provider,policy.registry,
                  policy.tag_owner,repo,path,name,uuid,version,oid,tree,integration,
                  publication,tag,origin_digest,something(repository,""))
        put(value)
    end
    pin = bytes2hex(sha256(take!(io)))
    return (;provider=policy.provider,pin,root=requested,repo,path,name,uuid,version,
            commit=oid,tree,integration,publication,registry=policy.registry,
            tag_owner=policy.tag_owner,tag,origin=label,origin_digest,repository)
end

function registration_intent_file(plan)
    identity = join((plan.repo,plan.path,plan.name,plan.uuid,string(plan.version),
                     plan.registry,string(plan.provider)),'\0')
    digest = bytes2hex(sha256(identity))
    return joinpath(common_dir(plan.repo),"ramure-registration-" * digest * ".toml")
end

function refresh_registration_plan(plan)
    plan isa NamedTuple || invalid("Expected a registration plan")
    required = (:provider,:pin,:root,:repo,:path,:name,:uuid,:version,:commit,:tree,
                :integration,:publication,:registry,:tag_owner,:tag,:origin,:origin_digest,:repository)
    all(name -> hasproperty(plan,name),required) || invalid("Incomplete registration plan")
    fresh = registration_plan(plan.root,plan.commit)
    fresh == plan || invalid("Registration plan changed; review again")
    return fresh
end

function registration_origin(plan)
    origin = git(plan.repo,"remote","get-url","origin")
    bytes2hex(sha256(origin)) == plan.origin_digest || invalid("Registration origin changed")
    return origin
end

function registration_url(value)
    isnothing(value) && return nothing
    value isa AbstractString || invalid("Invalid registration URL")
    text = String(value)
    !isempty(text) && length(text) <= 2048 && !occursin(r"[[:cntrl:]]",text) ||
        invalid("Invalid registration URL")
    return text
end

function registration_detail(value)
    text = replace(string(value),r"[[:cntrl:]]" => " ")
    return length(text) <= 2048 ? text : first(text,2048)
end

function registration_result(plan,state;url=nothing,pr_url=nothing,comment_url=nothing,
                             tagged=false,ready=false,evidence=:none,detail="")
    return (;state,provider=plan.provider,pin=plan.pin,url,pr_url,comment_url,tagged,
            ready,evidence,detail=registration_detail(detail),name=plan.name,uuid=plan.uuid,
            version=plan.version,commit=plan.commit,tree=plan.tree,registry=plan.registry)
end

function observation_option(observation,name,default)
    return hasproperty(observation,name) ? getproperty(observation,name) : default
end

# Adapter observations contain evidence, not a preselected status. Ramure
# compares package commit/tree, tag target, registry UUID/name/version/tree,
# and every matching request before classifying the remote state.
function classify_registration(plan,observation)
    observation isa NamedTuple || invalid("Registration adapter must return a named tuple")
    hasproperty(observation,:package) || invalid("Registration observation lacks package evidence")
    package = observation.package
    if isnothing(package)
        return registration_result(plan,:conflict;detail="The package commit is absent remotely")
    end
    package isa NamedTuple && hasproperty(package,:commit) && hasproperty(package,:tree) ||
        invalid("Invalid package observation")
    package_commit = registration_oid(package.commit)
    package_tree = registration_oid(package.tree)
    if package_commit != plan.commit || package_tree != plan.tree
        return registration_result(plan,:conflict;detail="Remote package commit or tree differs")
    end
    raw_tag = observation_option(observation,:tag,nothing)
    tag = isnothing(raw_tag) ? nothing : registration_oid(raw_tag)
    tagged = tag == plan.commit
    if !isnothing(tag) && !tagged
        return registration_result(plan,:conflict;tagged=false,detail="Remote version tag targets another commit")
    end
    problems = observation_option(observation,:problems,String[])
    problems isa AbstractVector && all(x -> x isa String,problems) || invalid("Invalid observation problems")
    if !isempty(problems)
        return registration_result(plan,:conflict;tagged,detail=join(problems,"; "))
    end
    identity = observation_option(observation,:identity,nothing)
    if !isnothing(identity)
        identity isa NamedTuple && hasproperty(identity,:name) && hasproperty(identity,:uuid) ||
            invalid("Invalid registry identity")
        if identity.name != plan.name || registration_uuid(identity.uuid) != plan.uuid
            return registration_result(plan,:conflict;tagged,detail="Registry package name or UUID differs")
        end
    end
    registered = false
    registry = observation_option(observation,:registry,nothing)
    if !isnothing(registry)
        registry isa NamedTuple && all(name -> hasproperty(registry,name),(:name,:uuid,:version,:tree)) ||
            invalid("Invalid registry version observation")
        actual_version = version_number(string(registry.version))
        actual_tree = registration_oid(registry.tree)
        if registry.name != plan.name || registration_uuid(registry.uuid) != plan.uuid ||
                actual_version != plan.version
            return registration_result(plan,:conflict;tagged,detail="Registry version identity differs")
        end
        if actual_tree != plan.tree
            return registration_result(plan,:conflict;tagged,detail="Registry version tree differs")
        end
        registered = true
    end
    raw_requests = observation_option(observation,:requests,NamedTuple[])
    raw_requests isa AbstractVector || invalid("Invalid registration requests")
    matching = Dict{String,NamedTuple}()
    for raw in raw_requests
        raw isa NamedTuple && all(name -> hasproperty(raw,name),(:url,:state,:name,:uuid,:version,:tree)) ||
            invalid("Invalid registration request")
        url = registration_url(raw.url)
        isnothing(url) && invalid("Registration request lacks a URL")
        state = raw.state isa Symbol ? raw.state : raw.state isa String ? Symbol(raw.state) : invalid("Invalid request state")
        state in (:open,:closed,:merged) || invalid("Invalid request state")
        request = (;url,state,name=raw.name,uuid=registration_uuid(raw.uuid),
                   version=version_number(string(raw.version)),
                   commit=hasproperty(raw,:commit) && !isnothing(raw.commit) ? registration_oid(raw.commit) : nothing,
                   tree=registration_oid(raw.tree))
        related = (request.name == plan.name && request.version == plan.version) ||
                  (request.uuid == plan.uuid && request.version == plan.version)
        related || continue
        if request.name != plan.name || request.uuid != plan.uuid || request.version != plan.version ||
                request.tree != plan.tree ||
                (!isnothing(request.commit) && request.commit != plan.commit)
            return registration_result(plan,:conflict;tagged,url,detail="An existing request targets different package content")
        end
        if haskey(matching,url) && matching[url] != request
            return registration_result(plan,:conflict;tagged,url,detail="Conflicting registration requests share a URL")
        end
        matching[url] = request
    end
    if length(matching) > 1
        return registration_result(plan,:conflict;tagged,detail="Multiple matching registration requests exist")
    end
    request = isempty(matching) ? nothing : only(values(matching))
    comment_url = registration_url(observation_option(observation,:comment_url,nothing))
    if registered
        plan.provider === :local && !tagged &&
            return registration_result(plan,:conflict;tagged,detail="Local registration requires the publish group tag")
        url = isnothing(request) ? comment_url : request.url
        pr_url = plan.provider === :general && !isnothing(request) ? request.url : nothing
        detail = plan.provider === :general && !tagged ?
            "Registry UUID, version and tree verified; TagBot tag is pending" :
            "Registry UUID, version and tree verified"
        return registration_result(plan,:registered;url,pr_url,comment_url,tagged,
                                   evidence=:registry,detail)
    end
    if !isnothing(request)
        if request.state === :open
            pr_url = plan.provider === :general ? request.url : nothing
            return registration_result(plan,:pending;url=request.url,pr_url,comment_url,tagged,
                                       evidence=:request,detail="A matching registration request is open")
        elseif request.state === :closed
            pr_url = plan.provider === :general ? request.url : nothing
            return registration_result(plan,:conflict;url=request.url,pr_url,comment_url,tagged,
                                       evidence=:request,detail="The matching registration request was closed unmerged")
        end
        return registration_result(plan,:uncertain;url=request.url,comment_url,tagged,
                                   evidence=:request,detail="A merged request is not visible in the registry")
    end
    if !isnothing(comment_url)
        return registration_result(plan,:pending;url=comment_url,comment_url,tagged,
                                   evidence=:comment,detail="A Registrator command exists and awaits a registry request")
    end
    if plan.provider === :local && !tagged
        return registration_result(plan,:pending;tagged,detail="Publish the exact version tag before local registration")
    end
    if plan.provider === :general && tagged
        return registration_result(plan,:uncertain;tagged,detail="A version tag exists without verified registration evidence")
    end
    return registration_result(plan,:absent;tagged,ready=true,detail="No matching registry entry or request was found")
end

function registration_adapter(provider;query=github_registration_query)
    provider === :local && invalid("Local registration requires a caller-supplied LocalRegistry adapter")
    provider === :general || invalid("Unknown registration provider")
    return (;
        observe=(plan,origin) -> github_registration_observe(plan,origin;query=query),
        submit=(plan,origin) -> github_registration_submit!(plan,origin;query=query)
    )
end

function select_registration_adapter(plan,adapter,query,submitting)
    isnothing(adapter) && plan.provider === :general && !isempty(plan.path) &&
        invalid("General subdirectory registration requires a caller adapter")
    selected = isnothing(adapter) ? registration_adapter(plan.provider;query=query) : adapter
    hasproperty(selected,:observe) || invalid("Registration adapter lacks observe")
    submitting && !hasproperty(selected,:submit) && invalid("Registration adapter lacks submit")
    return selected
end

function current_registration_status(plan,adapter)
    origin = registration_origin(plan)
    try
        return classify_registration(plan,adapter.observe(plan,origin))
    catch err
        err isa InterruptException && rethrow()
        return registration_result(plan,:uncertain;
            detail="Remote registration state could not be verified; no retry is safe")
    end
end

"""
    registration_status(plan; adapter=nothing, query=github_registration_query)

Return remote evidence as a named tuple with `state`, `url`, `pr_url`,
`comment_url`, `tagged`, `ready`, `evidence` and `detail`. States include
`:absent`, `:pending`, `:registered`, `:conflict` and `:uncertain`.
General uses the GitHub CLI adapter by default. Local registries require
`adapter=(observe=f, submit=f)`; both functions receive `(plan, origin)`.
This function never submits or writes an intent journal.
"""
function registration_status(plan;adapter=nothing,query=github_registration_query)
    refresh_registration_plan(plan)
    selected = select_registration_adapter(plan,adapter,query,false)
    return current_registration_status(plan,selected)
end

function read_registration_intent(plan)
    file = registration_intent_file(plan)
    if !ispath(file) && !islink(file)
        return nothing
    end
    isfile(file) && !islink(file) || invalid("Invalid registration intent journal")
    data = TOML.parsefile(file)
    get(data,"schema",nothing) === 1 || invalid("Unsupported registration intent schema")
    get(data,"pin",nothing) == plan.pin || invalid("Registration intent belongs to a different plan")
    expected = Dict("provider"=>string(plan.provider),"root"=>plan.root,"repo"=>plan.repo,
        "path"=>plan.path,"name"=>plan.name,"uuid"=>plan.uuid,"version"=>string(plan.version),
        "commit"=>plan.commit,"tree"=>plan.tree,"registry"=>plan.registry,
        "tag_owner"=>string(plan.tag_owner),"tag"=>plan.tag,"origin"=>plan.origin,
        "origin_digest"=>plan.origin_digest,"repository"=>something(plan.repository,""))
    for (key,value) in expected
        get(data,key,nothing) == value || invalid("Registration intent identity changed")
    end
    get(data,"state",nothing) in ("submitting","uncertain","pending","registered","conflict") ||
        invalid("Invalid registration intent state")
    attempts = get(data,"attempts",nothing)
    attempts isa Integer && !(attempts isa Bool) && attempts >= 0 || invalid("Invalid registration attempt count")
    registration_url(get(data,"url",nothing))
    registration_url(get(data,"comment_url",nothing))
    return data
end

function write_registration_intent(plan,state;attempts,url=nothing,comment_url=nothing)
    previous = read_registration_intent(plan)
    if !isnothing(previous)
        isnothing(url) && (url = get(previous,"url",nothing))
        isnothing(comment_url) && (comment_url = get(previous,"comment_url",nothing))
    end
    data = Dict{String,Any}("schema"=>1,"pin"=>plan.pin,"state"=>string(state),
        "provider"=>string(plan.provider),"root"=>plan.root,"repo"=>plan.repo,"path"=>plan.path,
        "name"=>plan.name,"uuid"=>plan.uuid,"version"=>string(plan.version),
        "commit"=>plan.commit,"tree"=>plan.tree,"registry"=>plan.registry,
        "tag_owner"=>string(plan.tag_owner),"tag"=>plan.tag,"origin"=>plan.origin,
        "origin_digest"=>plan.origin_digest,"repository"=>something(plan.repository,""),
        "attempts"=>Int(attempts))
    isnothing(url) || (data["url"] = registration_url(url))
    isnothing(comment_url) || (data["comment_url"] = registration_url(comment_url))
    write_journal(registration_intent_file(plan),data)
    return data
end

function record_registration_status(plan,status,attempts)
    state = status.state === :registered ? "registered" : status.state === :pending ? "pending" :
        status.state === :conflict ? "conflict" : "uncertain"
    return write_registration_intent(plan,state;attempts,url=status.url,comment_url=status.comment_url)
end

# Registration never creates a release tag. It consumes the exact completed
# publish row and enforces the configured tag owner before any remote write.
function check_registration_publication(plan)
    file = journal(plan.repo)
    isfile(file) && !islink(file) || invalid("Run the publish group before registration")
    data = TOML.parsefile(file)
    get(data,"complete",false) === true && get(data,"mode",nothing) == "publish" ||
        invalid("Registration requires a completed publish group")
    rows = get(data,"rows",nothing)
    rows isa AbstractVector || invalid("Invalid publish group journal")
    expected_mode = plan.provider === :local ? "local" : "registry"
    matches = filter(rows) do row
        row isa AbstractDict && get(row,"root",nothing) == plan.root &&
            get(row,"candidate",nothing) == plan.commit && get(row,"tag",nothing) == plan.tag &&
            get(row,"tag_mode",nothing) == expected_mode
    end
    length(matches) == 1 || invalid("The publish group does not own this registration and tag mode")
    git(plan.repo,"rev-parse","--verify",plan.commit * "^{tree}") == plan.tree ||
        invalid("Registration commit tree changed")
    target = git(plan.repo,"for-each-ref","--format=%(objectname)","refs/tags/" * plan.tag)
    if plan.provider === :local
        target == plan.commit || invalid("Local registration requires the exact publish group tag")
    else
        isempty(target) || invalid("General registration leaves tag creation to TagBot")
    end
    return nothing
end

"""
    submit_registration!(plan; adapter=nothing, query=github_registration_query,
                         expected=nothing, retry=false)

Reconcile remote state, durably journal intent, and submit only an absent,
ready plan. Existing matching requests and exact registry entries are never
resubmitted. `expected` optionally checks `plan.pin`. After an uncertain or
interrupted submission, pass `retry=true` only after a fresh status is
`:absent` and ready; otherwise Ramure refuses another remote write.
The built-in GitHub adapter is root-only; subdirectory plans need a caller
adapter that selects the package directory explicitly.

LocalRegistry.jl is intentionally not imported or installed. A local caller
adapter supplies `observe(plan, origin)` and `submit(plan, origin)`. Observation
fields are `package=(commit, tree)`, optional `tag`, `identity`, `registry`,
`requests`, `comment_url` and `problems`. Registry evidence contains `name`,
`uuid`, `version` and `tree`; requests also contain `url`, `state`, and may
contain `commit`. The submit return value is deliberately ignored: a fresh
observation must confirm the result.
"""
function submit_registration!(plan;adapter=nothing,query=github_registration_query,
                              expected=nothing,retry=false)
    refresh_registration_plan(plan)
    isnothing(expected) || expected == plan.pin || invalid("Registration review changed")
    retry isa Bool || invalid("retry must be Bool")
    selected = select_registration_adapter(plan,adapter,query,true)
    file = registration_intent_file(plan)
    return mkpidlock(file * ".lock";wait=false) do
        refresh_registration_plan(plan)
        previous = read_registration_intent(plan)
        prior = isnothing(previous) ? "" : previous["state"]
        attempts = isnothing(previous) ? 0 : Int(previous["attempts"])
        status = current_registration_status(plan,selected)
        if status.state === :registered
            record_registration_status(plan,status,attempts)
            return status
        end
        prior == "registered" && invalid("A previously registered version is not verified; refusing resubmission")
        if status.state === :conflict
            record_registration_status(plan,status,attempts)
            invalid("Registration conflict: " * status.detail)
        end
        if status.state === :uncertain
            if !isnothing(previous) && prior != "conflict"
                record_registration_status(plan,status,attempts)
            end
            invalid("Registration status is uncertain; no submission was attempted")
        end
        if status.state === :pending && status.evidence in (:request,:comment)
            record_registration_status(plan,status,attempts)
            return status
        end
        if !isnothing(previous) && prior in ("submitting","uncertain","pending","conflict")
            if !retry || status.state !== :absent || !status.ready
                if prior in ("submitting","uncertain","pending")
                    write_registration_intent(plan,"uncertain";attempts,url=status.url,
                                              comment_url=status.comment_url)
                end
                invalid("Previous registration outcome is unresolved; refusing blind resubmission")
            end
        end
        status.state === :absent && status.ready || invalid("Registration is not ready: " * status.detail)
        check_registration_publication(plan)
        write_registration_intent(plan,"submitting";attempts=attempts+1)
        after = try
            origin = registration_origin(plan)
            selected.submit(plan,origin)
            current_registration_status(plan,selected)
        catch err
            write_registration_intent(plan,"uncertain";attempts=attempts+1)
            err isa InterruptException && rethrow()
            invalid("Registration outcome is uncertain; inspect status before any retry")
        end
        if after.state === :registered ||
                after.state === :pending && after.evidence in (:request,:comment)
            record_registration_status(plan,after,attempts+1)
            return after
        elseif after.state === :conflict
            record_registration_status(plan,after,attempts+1)
            invalid("Registration conflict after submission: " * after.detail)
        end
        write_registration_intent(plan,"uncertain";attempts=attempts+1,url=after.url,
                                  comment_url=after.comment_url)
        invalid("Registration outcome is uncertain; inspect status before any retry")
    end
end

# GitHub's jq output keeps the adapter independent of a JSON package.
function github_registration_command(endpoint,program=nothing,fields...;
                                     paginate=false,method="GET",raw=false)
    args = String["api","--hostname","github.com","-X",method]
    paginate && push!(args,"--paginate")
    raw && append!(args,["-H","Accept: application/vnd.github.raw+json"])
    isnothing(program) || append!(args,["--jq",program])
    for field in fields
        append!(args,["-f",field])
    end
    push!(args,endpoint)
    return Cmd(vcat(String["gh"],args))
end

function github_registration_query(endpoint,program=nothing,fields...;
                                   allow_missing=false,paginate=false,method="GET",raw=false)
    cmd = github_registration_command(endpoint,program,fields...;
                                      paginate=paginate,method=method,raw=raw)
    errors = IOBuffer()
    output = try
        read(pipeline(cmd;stderr=errors),String)
    catch err
        err isa InterruptException && rethrow()
        message = String(take!(errors))
        if allow_missing && (occursin("HTTP 404",message) || occursin("404 Not Found",message))
            return nothing
        end
        invalid("GitHub registration request failed; check gh authentication, access and network")
    end
    return output
end

github_lines(text) = split(strip(text),'\n';keepempty=false)

function github_pair(text)
    lines = github_lines(text)
    length(lines) == 1 || invalid("Unexpected GitHub registration response")
    fields = split(only(lines),'\t';keepempty=true)
    length(fields) == 2 || invalid("Unexpected GitHub registration response")
    return String.(fields)
end

function github_url(value)
    url = registration_url(strip(value))
    isnothing(url) && invalid("Missing GitHub URL")
    startswith(url,"https://github.com/") || invalid("Unexpected GitHub URL")
    return url
end

function github_tag_target(query,plan)
    endpoint = "repos/$(plan.repository)/git/matching-refs/tags/$(plan.tag)"
    text = query(endpoint,".[] | [.ref,.object.sha,.object.type] | @tsv";allow_missing=true)
    isnothing(text) && return nothing
    rows = filter(github_lines(text)) do line
        fields = split(line,'\t';keepempty=true)
        length(fields) == 3 && fields[1] == "refs/tags/$(plan.tag)"
    end
    isempty(rows) && return nothing
    length(rows) == 1 || invalid("Ambiguous GitHub version tag")
    fields = split(only(rows),'\t';keepempty=true)
    oid,kind = registration_oid(fields[2]),fields[3]
    for _ in 1:4
        kind == "commit" && return oid
        kind == "tag" || invalid("Unsupported GitHub tag object")
        text = query("repos/$(plan.repository)/git/tags/$oid","[.object.sha,.object.type] | @tsv";
                     allow_missing=true)
        isnothing(text) && invalid("GitHub tag target is unavailable")
        oid,kind = github_pair(text)
        oid = registration_oid(oid)
    end
    invalid("GitHub annotated tag chain is too deep")
end

function github_command_comment(query,plan)
    endpoint = "repos/$(plan.repository)/commits/$(plan.commit)/comments?per_page=100"
    program = """
    .[] | select(.body | test("^@JuliaRegistrator register[[:space:]]*\$")) | .html_url
    """
    text = query(endpoint,program;paginate=true)
    urls = unique([github_url(line) for line in github_lines(text)])
    length(urls) <= 1 || invalid("Multiple Registrator commands exist for this commit")
    return isempty(urls) ? nothing : only(urls)
end

function github_comment_prs(query,plan)
    endpoint = "repos/$(plan.repository)/commits/$(plan.commit)/comments?per_page=100"
    program = """
    .[] | .body | scan("https://github.com/JuliaRegistries/General/pull/[0-9]+")
    """
    lines = github_lines(query(endpoint,program;paginate=true))
    return unique([github_url(line) for line in lines])
end

function github_search_prs(query,plan)
    program = ".items[].html_url"
    fields = ("q=repo:JuliaRegistries/General is:pr $(plan.name) $(plan.version)","per_page=100")
    text = query("search/issues",program,fields...;paginate=true)
    urls = String[]
    for line in github_lines(text)
        url = github_url(line)
        occursin(r"^https://github\.com/JuliaRegistries/General/pull/[0-9]+\z",url) && push!(urls,url)
    end
    return unique(urls)
end

function registration_registry_path(path)
    path isa String && !isempty(path) && !isabspath(path) && !occursin(r"[[:cntrl:]\\]",path) ||
        invalid("Invalid registry package path")
    parts = split(path,'/')
    all(part -> occursin(r"^[A-Za-z0-9_.-]+\z",part) && part != "." && part != "..",parts) ||
        invalid("Invalid registry package path")
    return path
end

function github_registry_version(query,plan;ref=nothing)
    suffix = isnothing(ref) ? "" : "?ref=" * registration_oid(ref)
    text = query("repos/JuliaRegistries/General/contents/Registry.toml" * suffix;raw=true,allow_missing=true)
    isnothing(text) && invalid("General Registry.toml is unavailable")
    root = TOML.parse(text)
    haskey(root,"packages") || invalid("General Registry.toml is incomplete")
    packages = table(root,"packages")
    matches = Any[]
    for (id,row) in packages
        row isa AbstractDict || invalid("Invalid General package entry")
        if lowercase(id) == plan.uuid || get(row,"name",nothing) == plan.name
            push!(matches,id => row)
        end
    end
    length(matches) <= 1 || invalid("Ambiguous General package identity")
    if isempty(matches)
        return (;identity=nothing,registry=nothing,problems=String[])
    end
    id,row = only(matches)
    path = registration_registry_path(field(row,"path",""))
    base = "repos/JuliaRegistries/General/contents/$path"
    package_text = query(base * "/Package.toml" * suffix;raw=true,allow_missing=true)
    versions_text = query(base * "/Versions.toml" * suffix;raw=true,allow_missing=true)
    if isnothing(package_text) || isnothing(versions_text)
        invalid("General package metadata is incomplete")
    end
    package = TOML.parse(package_text)
    name = field(package,"name","")
    uuid = registration_uuid(field(package,"uuid",""))
    identity = (;name,uuid)
    problems = String[]
    (field(row,"name","") != name || lowercase(id) != uuid) &&
        push!(problems,"General package index and identity differ")
    repo = get(package,"repo",nothing)
    if !isnothing(repo)
        try
            actual = registration_github_repository(repo)
            lowercase(actual) == lowercase(something(plan.repository,"")) ||
                push!(problems,"General package repository differs")
        catch err
            err isa ArgumentError || rethrow()
            push!(problems,"General package repository is not a supported GitHub origin")
        end
    end
    versions = TOML.parse(versions_text)
    registry = nothing
    if haskey(versions,string(plan.version))
        row = table(versions,string(plan.version))
        tree = registration_oid(field(row,"git-tree-sha1",""))
        registry = (;name,uuid,version=plan.version,tree)
    end
    return (;identity,registry,problems)
end

function github_registration_requests(query,plan,urls,linked)
    requests = NamedTuple[]
    for url in urls
        m = match(r"^https://github\.com/JuliaRegistries/General/pull/([0-9]+)\z",url)
        isnothing(m) && invalid("Invalid General pull request URL")
        program = """
        [.state, .merged, .html_url,
         ((.title + .body) | contains("$(plan.name)")),
         ((.title + .body) | contains("$(plan.version)")),
         ((.title + .body) | contains("$(plan.uuid)")),
         ((.title + .body) | contains("$(plan.commit)")),
         ((.title + .body) | contains("$(plan.tree)")), .head.sha] | @tsv
        """
        text = query("repos/JuliaRegistries/General/pulls/$(m.captures[1])",program;allow_missing=true)
        if isnothing(text)
            url in linked && invalid("The linked General pull request is unavailable")
            continue
        end
        fields = split(strip(text),'\t';keepempty=true)
        length(fields) == 9 && all(x -> x in ("true","false"),fields[4:8]) ||
            invalid("Unexpected General pull request response")
        state,merged,actual = fields[1:3]
        actual == url || invalid("General pull request URL changed")
        name_ok,version_ok,uuid_ok,commit_ok,tree_ok = map(x -> x == "true",fields[4:8])
        # Registrator names the package commit but normally omits UUID and tree.
        # Read both from the same immutable PR revision, never from a moving branch.
        if name_ok && version_ok && commit_ok
            snapshot = github_registry_version(query,plan;ref=String(fields[9]))
            expected = (;name=plan.name,uuid=plan.uuid,version=plan.version,tree=plan.tree)
            isempty(snapshot.problems) && snapshot.registry == expected ||
                invalid("General pull request files differ from the approved release")
            uuid_ok = tree_ok = true
        end
        if name_ok && version_ok && uuid_ok && commit_ok && tree_ok
            request_state = if merged == "true"
                :merged
            elseif state == "open"
                :open
            elseif state == "closed"
                :closed
            else
                invalid("Unexpected General pull request state")
            end
            push!(requests,(;url,state=request_state,name=plan.name,uuid=plan.uuid,
                            version=plan.version,commit=plan.commit,tree=plan.tree))
        elseif url in linked || name_ok && version_ok && uuid_ok
            invalid("A General pull request does not bind the exact package commit and tree")
        end
        merged in ("true","false") || invalid("Unexpected General merge state")
    end
    return requests
end

function github_registration_observe(plan,origin;query=github_registration_query)
    plan.provider === :general || invalid("Expected a General registration plan")
    isempty(plan.path) || invalid("General subdirectory registration requires a caller adapter")
    endpoint = "repos/$(plan.repository)/commits/$(plan.commit)"
    text = query(endpoint,"[.sha,.commit.tree.sha] | @tsv";allow_missing=true)
    if isnothing(text)
        return (;package=nothing,tag=nothing,identity=nothing,registry=nothing,
                requests=NamedTuple[],comment_url=nothing,problems=String[])
    end
    commit,tree = github_pair(text)
    package = (;commit=registration_oid(commit),tree=registration_oid(tree))
    tag = github_tag_target(query,plan)
    comment_url = github_command_comment(query,plan)
    registry = github_registry_version(query,plan)
    linked_urls = github_comment_prs(query,plan)
    linked = Set(linked_urls)
    urls = unique(vcat(linked_urls,github_search_prs(query,plan)))
    requests = github_registration_requests(query,plan,urls,linked)
    return (;package,tag,identity=registry.identity,registry=registry.registry,
            requests,comment_url,problems=registry.problems)
end

"""Create exactly one commit comment for JuliaRegistrator; never create a tag."""
function github_registration_submit!(plan,origin;query=github_registration_query)
    plan.provider === :general || invalid("Expected a General registration plan")
    isempty(plan.path) || invalid("General subdirectory registration requires a caller adapter")
    endpoint = "repos/$(plan.repository)/commits/$(plan.commit)/comments"
    text = query(endpoint,".html_url","body=@JuliaRegistrator register";method="POST")
    isnothing(text) && invalid("GitHub did not return a Registrator comment")
    return (;comment_url=github_url(text))
end

# Maintenance patches use a versioned integration branch and Git tags only.
# They never participate in the multi-branch release matrix or a registry.

function _patch_digest(parts...)
    io = IOBuffer()
    for part in parts
        value = string(part)
        print(io,ncodeunits(value),':',value)
    end
    return bytes2hex(sha256(take!(io)))
end

function _patch_family(family, suffix)
    family isa AbstractString || invalid("Expected a version family string")
    text = String(family)
    m = match(r"^v?([0-9]+)\.([0-9]+)(?:\.([0-9]+))?(?:/([A-Za-z0-9][A-Za-z0-9_-]*))?$",text)
    isnothing(m) && invalid("Expected MAJOR.MINOR, a patch version or a maintenance branch")
    major, minor, patch, role = m.captures
    !isnothing(role) && (!isnothing(patch) || role != suffix) &&
        invalid("Maintenance branch does not match the project suffix")
    base = version_number("$major.$minor.0")
    requested = isnothing(patch) ? nothing : version_number("$major.$minor.$patch")
    normalized = "v$(base.major).$(base.minor)"
    return (;family=normalized,requested,branch=normalized*"/"*suffix,base)
end

function _patch_tag_version(tag, family)
    startswith(tag,family*".") || return nothing
    startswith(tag,"v") || return nothing
    text = chopprefix(tag,"v")
    occursin(r"^[0-9]+\.[0-9]+\.[0-9]+$",text) || return nothing
    version = tryparse(VersionNumber,text)
    isnothing(version) && return nothing
    string(version) == text || return nothing
    base = version_number(chopprefix(family,"v")*".0")
    version.major == base.major && version.minor == base.minor || return nothing
    return version
end

function _patch_local_tags(root, family)
    result = Dict{String,Any}()
    for tag in split(git(root,"tag","--list",family*".*"),'\n';keepempty=false)
        version = _patch_tag_version(tag,family)
        isnothing(version) && continue
        ref = "refs/tags/"*tag
        oid = git(root,"rev-parse","--verify",ref)
        commit = git(root,"rev-parse","--verify",ref*"^{}")
        git(root,"cat-file","-t",commit) == "commit" || invalid("Patch tag $tag is not a commit")
        result[tag] = (;version,oid,commit)
    end
    return result
end

function _patch_tag_commit(root, tag)
    isempty(git(root,"tag","--list",tag)) && return nothing
    ref = "refs/tags/"*tag
    oid = git(root,"rev-parse","--verify",ref)
    commit = git(root,"rev-parse","--verify",ref*"^{}")
    git(root,"cat-file","-t",commit) == "commit" || invalid("Functional tag $tag is not a commit")
    return (;oid,commit)
end

function _patch_functional(root, family)
    info = line_tags(root,chopprefix(family,"v"))
    isnothing(info) && invalid("Missing functional tag $family or $family.0")
    alias = _patch_tag_commit(root,family)
    alias === nothing && (alias = (;oid="",commit=""))
    return merge(info,(;alias_oid=alias.oid,alias_commit=alias.commit))
end

function _patch_remote_refs(root, origin, family, branch, dev, main)
    patterns = ["refs/heads/"*branch,"refs/heads/"*dev,"refs/heads/"*main,
                "refs/tags/"*family,"refs/tags/"*family*".*"]
    output = git(root,"ls-remote","origin",patterns...)
    refs = Dict{String,String}()
    peeled = Dict{String,String}()
    for line in split(output,'\n';keepempty=false)
        fields = split(line,'\t';limit=2)
        length(fields) == 2 || invalid("Unexpected origin response at $(destination_label(origin))")
        oid, ref = fields
        if endswith(ref,"^{}")
            peeled[replace(ref,"^{}"=>"")] = oid
        else
            refs[ref] = oid
        end
    end
    tags = Dict{String,Any}()
    prefix = "refs/tags/"
    for (ref,oid) in refs
        startswith(ref,prefix) || continue
        tag = chopprefix(ref,prefix)
        version = _patch_tag_version(tag,family)
        isnothing(version) && continue
        tags[tag] = (;version,oid,commit=get(peeled,ref,oid))
    end
    return (;refs,peeled,tags)
end

function _patch_remote_tag_commit(remote, tag)
    haskey(remote.tags,tag) && return remote.tags[tag].commit
    ref = "refs/tags/"*tag
    oid = get(remote.refs,ref,"")
    isempty(oid) && return nothing
    return get(remote.peeled,ref,oid)
end

function _patch_remote_functional(remote, family)
    patch0 = get(remote.tags,family*".0",nothing)
    ref = "refs/tags/"*family
    alias_oid = get(remote.refs,ref,"")
    alias_commit = isempty(alias_oid) ? "" : get(remote.peeled,ref,alias_oid)
    if patch0 !== nothing
        !isempty(alias_oid) && alias_commit != patch0.commit &&
            invalid("Functional tags $family and $family.0 point to different commits")
        base = patch0.commit
    elseif !isempty(alias_oid)
        base = alias_commit
    else
        invalid("Missing remote functional tag $family or $family.0")
    end
    return (;base,alias_oid,alias_commit)
end

function _patch_history(tags, excluded)
    io = IOBuffer()
    for tag in sort!(collect(keys(tags)))
        tag == excluded && continue
        row = tags[tag]
        for value in (tag,string(row.version),row.oid,row.commit)
            text = string(value)
            print(io,ncodeunits(text),':',text)
        end
    end
    return bytes2hex(sha256(take!(io)))
end

function _patch_snapshot_history(tags, excluded, alias_oid, alias_commit)
    return _patch_digest("ramure-patch-history-v1",_patch_history(tags,excluded),alias_oid,alias_commit)
end

function _patch_ancestor(root, ancestor, descendant)
    cmd = `$(git_cmd()) --no-optional-locks --no-replace-objects -c core.fsmonitor=false -C $root merge-base --is-ancestor $ancestor $descendant`
    return success(pipeline(cmd;stdout=devnull,stderr=devnull))
end

function _patch_require_ancestor(root, ancestor, descendant, message)
    _patch_ancestor(root,ancestor,descendant) || invalid(message)
    return true
end

function _patch_project_at(root, oid)
    data = TOML.parse(git(root,"show",oid*":Project.toml"))
    version = version_number(get(data,"version",nothing))
    return data,version,table(data,"ramure")
end

function _patch_uuid(data)
    id = get(data,"uuid",nothing)
    isnothing(id) && return ""
    id isa String || invalid("Expected a string package uuid")
    return id
end

function _patch_read_journal(root)
    file = journal(root)
    (ispath(file) || islink(file)) || return nothing
    isfile(file) && !islink(file) || invalid("Invalid patch operation journal")
    return TOML.parsefile(file)
end

function _patch_journal_family(data, root, family, branch)
    data isa AbstractDict || return false
    return get(data,"mode","") == "patch" && get(data,"root","") == root &&
        get(data,"family","") == family && get(data,"branch","") == branch
end

function _patch_journal_candidate(data, root, family, branch, tip, tag, version)
    _patch_journal_family(data,root,family,branch) || return false
    return get(data,"tip","") == tip && get(data,"candidate","") == tip &&
        get(data,"tag","") == tag && get(data,"version","") == string(version)
end

function _patch_same_operation(data, plan)
    data isa AbstractDict || return false
    _patch_journal_candidate(data,plan.root,plan.family,plan.branch,plan.tip,plan.tag,plan.version) ||
        return false
    return get(data,"base","") == plan.base &&
        get(data,"previous","") == string(plan.previous) &&
        get(data,"identity","") == _patch_identity(plan)
end

function _patch_identity(plan)
    return _patch_digest("ramure-patch-identity-v1",plan.root,plan.family,plan.branch,
        plan.version,plan.tag,plan.tip,plan.candidate,plan.base,plan.previous,plan.previous_tag,
        plan.functional_base,plan.functional_tag,plan.name,plan.uuid,plan.dev,plan.main,plan.history)
end

function _patch_pin(plan)
    return _patch_digest("ramure-patch-v1",plan.root,plan.family,plan.branch,
        plan.version,plan.tag,plan.tip,plan.candidate,plan.base,plan.previous,plan.previous_tag,
        plan.functional_base,plan.functional_tag,plan.name,plan.uuid,plan.dev,plan.main,
        plan.dev_tip,plan.main_tip,plan.origin,plan.local_only,plan.remote_base,
        plan.remote_dev,plan.remote_main,plan.remote_tag,plan.local_tag,plan.history,
        plan.remote_history)
end

function _patch_string(data, key)
    value = get(data,key,nothing)
    value isa String || invalid("Invalid patch journal field: $key")
    return value
end

function _patch_restore(data, root, origin, requested, local_only)
    get(data,"local_only",nothing) === local_only ||
        invalid("Retry a pending patch with its original local-only mode")
    previous = version_number(_patch_string(data,"previous"))
    isnothing(requested) || requested == previous ||
        invalid("Family base alias does not name the previous patch")
    version = version_number(_patch_string(data,"version"))
    plan = (;root,family=_patch_string(data,"family"),branch=_patch_string(data,"branch"),
        version,tag=_patch_string(data,"tag"),tip=_patch_string(data,"tip"),
        candidate=_patch_string(data,"candidate"),base=_patch_string(data,"base"),previous,
        previous_tag=_patch_string(data,"previous_tag"),
        functional_base=_patch_string(data,"functional_base"),
        functional_tag=_patch_string(data,"functional_tag"),name=_patch_string(data,"package"),
        uuid=_patch_string(data,"uuid"),dev=_patch_string(data,"dev"),main=_patch_string(data,"main"),
        dev_tip=_patch_string(data,"dev_tip"),main_tip=_patch_string(data,"main_tip"),origin,
        local_only,remote_base=_patch_string(data,"remote_base"),
        remote_dev=_patch_string(data,"remote_dev"),remote_main=_patch_string(data,"remote_main"),
        remote_tag=_patch_string(data,"remote_tag"),local_tag=_patch_string(data,"local_tag"),
        history=_patch_string(data,"history"),remote_history=_patch_string(data,"remote_history"))
    pin = _patch_string(data,"pin")
    get(data,"identity","") == _patch_identity(plan) && _patch_pin(plan) == pin ||
        invalid("Patch journal review changed")
    return merge(plan,(;pin))
end

"""
    patch_plan(root, family; local_only=false)

Review one maintenance patch without changing refs. `family` may be `1.2` or
`v1.2`, its maintenance branch `v1.2/dev`, or the previous patch tag `v1.2.0`;
these aliases must identify the same previous patch. The maintenance branch
tip is the candidate and its committed Project.toml must declare the next patch.

The functional baseline is `v1.2.0` or `v1.2`; when both tags exist they must
point to the same commit. The functional base and previous patch must be
ancestors of the candidate. Local-only plans do not contact origin. Remote plans bind the
origin's maintenance, dev, main and family tag refs into the review pin.
An incomplete matching journal is restored for retry with its original pin.
"""
function patch_plan(root, family; local_only=false)
    local_only isa Bool || invalid("local_only must be a Bool")
    project = read_project(root)
    repository = inspect_repo(root)
    repository.root == project.root || invalid("Expected one project at the repository root")
    root = project.root
    parsed = _patch_family(family,project.maintenance_suffix)
    normalized, requested, branch, functional = parsed.family,parsed.requested,parsed.branch,parsed.base
    dev, main = project.integration,project.publication
    branch in (dev,main) && invalid("Maintenance branch overlaps a release line")
    for name in (branch,dev,main)
        check_branch(root,name)
    end
    tip = headref(root,branch)
    dev_tip, main_tip = headref(root,dev),headref(root,main)
    candidate, version, cfg = _patch_project_at(root,tip)
    field(cfg,"integration_line","dev") == dev &&
        field(cfg,"publication_line","main") == main &&
        field(cfg,"maintenance_suffix","dev") == project.maintenance_suffix ||
        invalid("Maintenance project settings differ from the checkout")
    ci_policy(cfg)
    get(candidate,"name",project.name) == project.name || invalid("Unexpected project name")
    tag = "v$version"
    origin = git(root,"remote","get-url","origin")
    isempty(origin) && invalid("Missing origin")
    existing = _patch_read_journal(root)
    if _patch_journal_family(existing,root,normalized,branch)
        complete = get(existing,"complete",false) === true
        if !complete
            get(existing,"tip","") == tip || invalid("Maintenance branch changed during a pending patch")
            return _patch_restore(existing,root,origin,requested,local_only)
        elseif local_only && get(existing,"local_only",nothing) === true &&
                _patch_journal_candidate(existing,root,normalized,branch,tip,tag,version)
            return _patch_restore(existing,root,origin,requested,local_only)
        end
    end

    version.major == functional.major && version.minor == functional.minor && version > functional ||
        invalid("Prepared version is outside $normalized")
    tags = _patch_local_tags(root,normalized)
    functional_info = _patch_functional(root,normalized)
    recovery = _patch_journal_candidate(existing,root,normalized,branch,tip,tag,version)
    local_row = get(tags,tag,nothing)
    if local_row !== nothing
        recovery || invalid("Local patch tag already exists: $tag")
        local_row.oid == tip && local_row.commit == tip ||
            invalid("Existing patch tag is not the reviewed lightweight tag")
    elseif recovery && get(existing,"local",false) === true
        invalid("Local patch tag disappeared: $tag")
    end
    for (name,row) in tags
        name == tag && continue
        row.version > version && invalid("Version does not exceed local tag $name")
    end
    lower = [row.version for (name,row) in tags if name != tag && row.version < version]
    if isempty(lower)
        functional_info.baseline_tag == normalized || invalid("Missing previous patch for $normalized")
        previous, previous_tag, base = functional,functional_info.baseline_tag,functional_info.base
    else
        previous = maximum(lower)
        previous_tag = "v$previous"
        haskey(tags,previous_tag) || invalid("Missing previous patch tag $previous_tag")
        base = tags[previous_tag].commit
    end
    next_version(previous,:patch) == version ||
        invalid("Prepared Project.toml version must be the next patch after $previous")
    isnothing(requested) || requested == previous ||
        invalid("Family base alias does not name the previous patch")
    functional_tag, functional_base = functional_info.baseline_tag,functional_info.base
    if local_row === nothing
        functional_info.latest_tag == previous_tag && functional_info.latest == base ||
            invalid("Previous patch is not the latest family tag")
    else
        functional_info.latest_tag == tag && functional_info.latest == tip ||
            invalid("Candidate tag is not the latest family tag")
    end
    if recovery
        get(existing,"base","") == base && get(existing,"previous","") == string(previous) ||
            invalid("Patch journal base changed")
    end
    basedata, baseversion, _ = _patch_project_at(root,base)
    functionaldata, functionalversion, _ = _patch_project_at(root,functional_base)
    baseversion == previous && functionalversion == functional ||
        invalid("Patch tag and Project.toml versions are incoherent")
    identity_ok = get(candidate,"name",project.name) == get(basedata,"name",project.name) &&
        _patch_uuid(candidate) == _patch_uuid(basedata) &&
        _patch_uuid(basedata) == _patch_uuid(functionaldata)
    identity_ok || invalid("Patch package identity changed")
    _patch_require_ancestor(root,functional_base,base,"Functional base is not an ancestor of the previous patch")
    _patch_require_ancestor(root,base,tip,"Previous patch is not an ancestor of the maintenance candidate")
    history = _patch_snapshot_history(tags,tag,functional_info.alias_oid,functional_info.alias_commit)
    local_tag = local_row === nothing ? "" : tip

    remote_base = remote_dev = remote_main = remote_tag = remote_history = ""
    if !local_only
        remote = _patch_remote_refs(root,origin,normalized,branch,dev,main)
        branchref = "refs/heads/"*branch
        remote_base = get(remote.refs,branchref,"")
        if isempty(remote_base)
            base == functional_base || invalid("Missing previously published maintenance branch $branch")
            isempty(git(root,"for-each-ref","--format=%(objectname)","refs/remotes/origin/$branch")) ||
                invalid("Previously tracked maintenance branch disappeared")
        else
            _patch_require_ancestor(root,base,remote_base,"Previous patch is not an ancestor of the remote branch")
            _patch_require_ancestor(root,remote_base,tip,"Remote maintenance branch diverged from the candidate")
        end
        remote_dev = get(remote.refs,"refs/heads/"*dev,"")
        remote_main = get(remote.refs,"refs/heads/"*main,"")
        remote_row = get(remote.tags,tag,nothing)
        if remote_row !== nothing
            (recovery && local_row !== nothing) || invalid("Remote patch tag already exists: $tag")
            remote_row.oid == tip && remote_row.commit == tip && remote_base == tip ||
                invalid("Remote patch tag and branch are not the reviewed lightweight pair")
            remote_tag = tip
        elseif recovery && get(existing,"remote_verified",false) === true
            invalid("Remote patch tag disappeared: $tag")
        end
        for (name,row) in remote.tags
            name == tag && continue
            row.version > version && invalid("Version does not exceed remote tag $name")
        end
        remote_functional = _patch_remote_functional(remote,normalized)
        remote_functional.base == functional_base || invalid("Remote functional base changed")
        for (name,commit) in ((previous_tag,base),(functional_tag,functional_base))
            _patch_remote_tag_commit(remote,name) == commit ||
                invalid("Remote functional base or previous patch tag changed: $name")
        end
        remote_history = _patch_snapshot_history(remote.tags,tag,
            remote_functional.alias_oid,remote_functional.alias_commit)
    end
    plan = (;root,family=normalized,branch,version,tag,tip,candidate=tip,base,previous,
        previous_tag,functional_base,functional_tag,name=project.name,uuid=_patch_uuid(candidate),
        dev,main,dev_tip,main_tip,origin,local_only,remote_base,remote_dev,remote_main,
        remote_tag,local_tag,history,remote_history)
    if recovery
        get(existing,"identity","") == _patch_identity(plan) || invalid("Patch journal review changed")
    end
    return merge(plan,(;pin=_patch_pin(plan)))
end

const _PATCH_PLAN_FIELDS = (:root,:family,:branch,:version,:tag,:tip,:candidate,:base,:previous,
    :previous_tag,:functional_base,:functional_tag,:name,:uuid,:dev,:main,:dev_tip,:main_tip,
    :origin,:local_only,:remote_base,:remote_dev,:remote_main,:remote_tag,:local_tag,:history,
    :remote_history,:pin)

function _patch_validate_plan(plan)
    all(key -> hasproperty(plan,key),_PATCH_PLAN_FIELDS) || invalid("Invalid patch plan")
    for key in (:root,:family,:branch,:tag,:tip,:candidate,:base,:previous_tag,:functional_base,
                :functional_tag,:name,:uuid,:dev,:main,:dev_tip,:main_tip,:origin,:remote_base,
                :remote_dev,:remote_main,:remote_tag,:local_tag,:history,:remote_history,:pin)
        getproperty(plan,key) isa String || invalid("Invalid patch plan field: $key")
    end
    plan.version isa VersionNumber && plan.previous isa VersionNumber &&
        plan.local_only isa Bool || invalid("Invalid patch plan versions or mode")
    occursin(r"^[0-9a-f]{64}$",plan.pin) || invalid("Invalid patch review pin")
    _patch_pin(plan) == plan.pin || invalid("Patch plan review is stale")
    functional = version_number(chopprefix(plan.family,"v")*".0")
    previous_tag_ok = plan.previous_tag == "v$(plan.previous)" ||
        (plan.previous == functional && plan.previous_tag == plan.family)
    plan.candidate == plan.tip && plan.tag == "v$(plan.version)" && previous_tag_ok &&
        next_version(plan.previous,:patch) == plan.version || invalid("Incoherent patch versions")
    plan.functional_tag in (plan.family,"v$functional") && plan.version.major == functional.major &&
        plan.version.minor == functional.minor && plan.previous.major == functional.major &&
        plan.previous.minor == functional.minor && plan.previous < plan.version ||
        invalid("Patch family changed")
    plan.branch == plan.family*"/"*read_project(plan.root).maintenance_suffix ||
        invalid("Maintenance branch changed")
    for oid in (plan.tip,plan.base,plan.functional_base,plan.dev_tip,plan.main_tip)
        occursin(r"^(?:[0-9a-f]{40}|[0-9a-f]{64})$",oid) || invalid("Invalid patch commit")
    end
    plan.local_tag in ("",plan.tip) && plan.remote_tag in ("",plan.tip) ||
        invalid("Invalid patch tag state")
    occursin(r"^[0-9a-f]{64}$",plan.history) || invalid("Invalid patch history")
    if plan.local_only
        isempty(plan.remote_base) && isempty(plan.remote_dev) && isempty(plan.remote_main) &&
            isempty(plan.remote_tag) && isempty(plan.remote_history) || invalid("Local plan has remote state")
    else
        ((isempty(plan.remote_base) && plan.base == plan.functional_base) || occursin(r"^(?:[0-9a-f]{40}|[0-9a-f]{64})$",plan.remote_base)) &&
            occursin(r"^[0-9a-f]{64}$",plan.remote_history) || invalid("Invalid remote patch state")
    end
    return true
end

function _patch_check_local(plan, data)
    project = read_project(plan.root)
    project.root == plan.root && project.name == plan.name &&
        project.integration == plan.dev && project.publication == plan.main &&
        plan.branch == plan.family*"/"*project.maintenance_suffix ||
        invalid("Patch project settings changed")
    repository = inspect_repo(plan.root)
    repository.root == plan.root || invalid("Patch repository changed")
    repository.dirty && invalid("Dirty checkout at $(plan.root)")
    check_idle(plan.root)
    for name in (plan.branch,plan.dev,plan.main)
        check_branch(plan.root,name)
    end
    headref(plan.root,plan.branch) == plan.tip && headref(plan.root,plan.dev) == plan.dev_tip &&
        headref(plan.root,plan.main) == plan.main_tip || invalid("Local patch refs changed")
    candidate, version, cfg = _patch_project_at(plan.root,plan.tip)
    version == plan.version && get(candidate,"name",project.name) == plan.name &&
        _patch_uuid(candidate) == plan.uuid && field(cfg,"integration_line","dev") == plan.dev &&
        field(cfg,"publication_line","main") == plan.main &&
        field(cfg,"maintenance_suffix","dev") == project.maintenance_suffix ||
        invalid("Patch candidate changed")
    basedata, baseversion, _ = _patch_project_at(plan.root,plan.base)
    _, functionalversion, _ = _patch_project_at(plan.root,plan.functional_base)
    baseversion == plan.previous && functionalversion == version_number(chopprefix(plan.family,"v")*".0") &&
        get(candidate,"name",project.name) == get(basedata,"name",project.name) &&
        _patch_uuid(candidate) == _patch_uuid(basedata) || invalid("Patch base changed")
    _patch_require_ancestor(plan.root,plan.functional_base,plan.base,"Functional base ancestry changed")
    _patch_require_ancestor(plan.root,plan.base,plan.tip,"Previous patch ancestry changed")
    tags = _patch_local_tags(plan.root,plan.family)
    functional_info = _patch_functional(plan.root,plan.family)
    functional_info.baseline_tag == plan.functional_tag &&
        functional_info.base == plan.functional_base || invalid("Functional base tag changed")
    previous_row = _patch_tag_commit(plan.root,plan.previous_tag)
    previous_row !== nothing && previous_row.commit == plan.base || invalid("Previous patch tag changed")
    history = _patch_snapshot_history(tags,plan.tag,functional_info.alias_oid,functional_info.alias_commit)
    history == plan.history || invalid("Local patch tag history changed")
    row = get(tags,plan.tag,nothing)
    matching = _patch_same_operation(data,plan)
    if row === nothing
        plan.local_tag == plan.tip && invalid("Local patch tag disappeared")
        matching && get(data,"local",false) === true && invalid("Journaled local tag is missing")
        return :absent
    end
    row.oid == plan.tip && row.commit == plan.tip || invalid("Local patch tag changed")
    plan.local_tag == plan.tip || matching || invalid("Local patch tag appeared after review")
    return :present
end

function _patch_check_remote(plan, data)
    plan.local_only && return :local
    push_destination(plan.root,plan.origin)
    remote = _patch_remote_refs(plan.root,plan.origin,plan.family,plan.branch,plan.dev,plan.main)
    get(remote.refs,"refs/heads/"*plan.dev,"") == plan.remote_dev &&
        get(remote.refs,"refs/heads/"*plan.main,"") == plan.remote_main ||
        invalid("Remote dev or main changed during patch publication")
    functional_info = _patch_remote_functional(remote,plan.family)
    functional_info.base == plan.functional_base || invalid("Remote functional base changed")
    for (name,commit) in ((plan.previous_tag,plan.base),(plan.functional_tag,plan.functional_base))
        _patch_remote_tag_commit(remote,name) == commit ||
            invalid("Remote patch base tag changed: $name")
    end
    history = _patch_snapshot_history(remote.tags,plan.tag,
        functional_info.alias_oid,functional_info.alias_commit)
    history == plan.remote_history || invalid("Remote patch tag history changed")
    branch = get(remote.refs,"refs/heads/"*plan.branch,"")
    row = get(remote.tags,plan.tag,nothing)
    matching = _patch_same_operation(data,plan)
    if row === nothing
        plan.remote_tag == plan.tip && invalid("Remote patch tag disappeared")
        matching && get(data,"remote_verified",false) === true &&
            invalid("Journaled remote tag is missing")
        if branch == plan.remote_base
            return plan.remote_base == plan.tip ? :candidate : :pending
        end
        if branch == plan.tip && matching && get(data,"ci_pending",false) === true
            return :ci_pending
        end
        invalid("Remote maintenance branch changed or is partially updated")
    end
    row.oid == plan.tip && row.commit == plan.tip && branch == plan.tip ||
        invalid("Remote maintenance branch and lightweight tag are incoherent")
    if plan.remote_tag != plan.tip
        matching && get(data,"push_attempted",false) === true ||
            invalid("Remote patch changed after review")
    end
    return :sent
end

function _patch_ci(plan; query=github_ci_query)
    item = Dict{String,String}("root"=>plan.root,"candidate"=>plan.tip,
        "tip"=>plan.tip,"dev"=>plan.branch)
    check_publication_ci([item],Dict(plan.root=>plan.origin);query)
    return true
end

function _patch_ci_required(plan)
    _,_,cfg = _patch_project_at(plan.root,plan.tip)
    return ci_policy(cfg) !== nothing
end

function _patch_data(plan; tagged, push_attempted, ci_pending=false, ci_verified=false)
    item = Dict{String,String}("root"=>plan.root,"candidate"=>plan.tip,"tip"=>plan.tip,
        "dev"=>plan.branch,"branch"=>plan.branch,"base"=>plan.base,"tag"=>plan.tag)
    return Dict{String,Any}("mode"=>"patch","name"=>plan.tag,"complete"=>false,
        "pin"=>plan.pin,"identity"=>_patch_identity(plan),
        "root"=>plan.root,"family"=>plan.family,"branch"=>plan.branch,
        "version"=>string(plan.version),"tag"=>plan.tag,"tip"=>plan.tip,"candidate"=>plan.tip,
        "base"=>plan.base,"previous"=>string(plan.previous),"previous_tag"=>plan.previous_tag,
        "functional_base"=>plan.functional_base,"functional_tag"=>plan.functional_tag,
        "package"=>plan.name,"uuid"=>plan.uuid,"dev"=>plan.dev,"main"=>plan.main,
        "dev_tip"=>plan.dev_tip,"main_tip"=>plan.main_tip,
        "origin"=>destination_label(plan.origin),"local_only"=>plan.local_only,
        "remote_base"=>plan.remote_base,"remote_dev"=>plan.remote_dev,
        "remote_main"=>plan.remote_main,"remote_tag"=>plan.remote_tag,
        "local_tag"=>plan.local_tag,"history"=>plan.history,"remote_history"=>plan.remote_history,
        "local"=>tagged,"push_attempted"=>push_attempted,"remote_verified"=>false,
        "ci_pending"=>ci_pending,"ci_verified"=>ci_verified,"state"=>"planned","rows"=>[item])
end

function _patch_create_tag(plan, present)
    zero = repeat("0",length(plan.tip))
    commands = "verify refs/heads/$(plan.branch) $(plan.tip)\n" *
        "verify refs/heads/$(plan.dev) $(plan.dev_tip)\n" *
        "verify refs/heads/$(plan.main) $(plan.main_tip)\n"
    if present
        commands *= "verify refs/tags/$(plan.tag) $(plan.tip)\n"
    else
        commands *= "update refs/tags/$(plan.tag) $(plan.tip) $zero\n"
    end
    cmd = `$(git_cmd()) -C $(plan.root) update-ref --no-deref --stdin -m "Ramure patch $(plan.tag)"`
    run(pipeline(cmd;stdin=IOBuffer(commands)))
    git(plan.root,"rev-parse","--verify","refs/tags/$(plan.tag)") == plan.tip ||
        invalid("Patch tag verification failed")
    git(plan.root,"cat-file","-t","refs/tags/$(plan.tag)") == "commit" ||
        invalid("Patch tag must be lightweight")
    return true
end

"""
    publish_patch!(plan; validate)

Validate the exact `root`/`candidate` row, create the reviewed lightweight tag,
and, unless `plan.local_only`, atomically push the maintenance branch and tag.
The callback must return `true`. No dev or main ref is updated. Remote origin
URLs and refs are verified before and after delivery. When CI is configured,
the maintenance candidate is sent first if necessary and the tag is withheld
until the existing CI check is green; retry the same plan while CI is pending.
Local-only publication defers CI and all remote access.

The operation is journaled under Git metadata. Retry an incomplete operation
with the original plan (or `patch_plan` in the same mode) and a validator.
Already-created local tags and atomically delivered remote pairs are recognized
without being overwritten. A completed local-only plan can be replanned with
`local_only=false` to defer delivery until later.
"""
function publish_patch!(plan::NamedTuple; validate)
    _patch_validate_plan(plan)
    root = plan.root
    file = journal(root)
    members = [root=>plan.origin]
    before = _patch_read_journal(root)
    recovering = before !== nothing && get(before,"complete",false) !== true &&
        _patch_same_operation(before,plan) && get(before,"pin","") == plan.pin ? file : nothing
    return with_locks(members;recovering) do
        existing = _patch_read_journal(root)
        if existing !== nothing && get(existing,"complete",false) !== true
            _patch_same_operation(existing,plan) && get(existing,"pin","") == plan.pin ||
                invalid("Different pending patch operation")
        end
        matching = _patch_same_operation(existing,plan)
        local_state = _patch_check_local(plan,existing)
        remote_state = _patch_check_remote(plan,existing)
        rows = [Dict{String,String}("root"=>root,"candidate"=>plan.candidate)]
        validate(deepcopy(rows)) === true || invalid("Patch candidate qualification failed")
        _patch_read_journal(root) == existing || invalid("Patch journal changed during qualification")
        local_state = _patch_check_local(plan,existing)
        remote_state = _patch_check_remote(plan,existing)
        ci_required = !plan.local_only && _patch_ci_required(plan)
        ci_ok = false
        if ci_required && remote_state in (:candidate,:ci_pending,:sent)
            _patch_ci(plan)
            ci_ok = true
            _patch_read_journal(root) == existing || invalid("Patch journal changed during CI qualification")
        end
        attempted = remote_state === :sent ||
            (matching && get(existing,"push_attempted",false) === true)
        local_done = local_state === :present || (matching && get(existing,"local",false) === true)
        ci_pending = ci_required && matching && get(existing,"ci_pending",false) === true
        ci_verified = ci_required && (ci_ok || matching && get(existing,"ci_verified",false) === true)
        data = _patch_data(plan;tagged=local_done,push_attempted=attempted,ci_pending,ci_verified)
        write_journal(file,data)
        if ci_required && remote_state === :pending
            data["ci_pending"] = true
            data["ci_verified"] = false
            data["push_attempted"] = true
            data["state"] = "ci"
            write_journal(file,data)
            spec = plan.tip*":refs/heads/"*plan.branch
            cmd = `$(git_cmd()) --no-optional-locks --no-replace-objects -c core.fsmonitor=false -C $root push --no-follow-tags --recurse-submodules=no --porcelain origin $spec`
            success(pipeline(cmd;stdout=devnull,stderr=devnull)) ||
                invalid("Patch candidate push failed at $(destination_label(plan.origin)). Review remote refs before retrying.")
            remote_state = _patch_check_remote(plan,data)
            remote_state === :ci_pending || invalid("Unconfirmed patch candidate push")
            _patch_ci(plan)
            data["ci_verified"] = true
            data["state"] = "ci-verified"
            write_journal(file,data)
        elseif ci_ok
            data["ci_verified"] = true
            data["state"] = "ci-verified"
            write_journal(file,data)
        end
        _patch_create_tag(plan,local_state === :present)
        data["local"] = true
        data["state"] = "local"
        write_journal(file,data)
        _patch_check_local(plan,data) === :present || invalid("Local patch tag was not preserved")
        if plan.local_only
            data["complete"] = true
            data["state"] = "local-only"
            write_journal(file,data)
            return data
        end
        remote_state = _patch_check_remote(plan,data)
        if remote_state !== :sent
            data["push_attempted"] = true
            data["state"] = "pushing"
            write_journal(file,data)
            remote_state = _patch_check_remote(plan,data)
        end
        if remote_state !== :sent
            specs = [plan.tip*":refs/heads/"*plan.branch,plan.tip*":refs/tags/"*plan.tag]
            cmd = `$(git_cmd()) --no-optional-locks --no-replace-objects -c core.fsmonitor=false -C $root push --atomic --no-follow-tags --recurse-submodules=no --porcelain origin $specs`
            success(pipeline(cmd;stdout=devnull,stderr=devnull)) ||
                invalid("Patch push failed at $(destination_label(plan.origin)). Review remote refs before retrying.")
        end
        _patch_check_remote(plan,data) === :sent || invalid("Unconfirmed patch push")
        data["remote_verified"] = true
        data["state"] = "verified"
        write_journal(file,data)
        _patch_check_local(plan,data) === :present || invalid("Local refs changed before completion")
        _patch_check_remote(plan,data) === :sent || invalid("Remote refs changed before completion")
        data["complete"] = true
        data["state"] = "sent"
        write_journal(file,data)
        return data
    end
end

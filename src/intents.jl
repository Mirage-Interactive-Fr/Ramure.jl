# The CLI and graphical clients review the same projection. Keep credentials,
# Git credentials embedded in remotes and the private implementation payload out of it.
const INTENT_SCHEMA = 1

function intent_digest(parts...)
    io = IOBuffer()
    for part in parts
        value = string(part)
        print(io,ncodeunits(value),':',value)
    end
    return bytes2hex(sha256(take!(io)))
end

intent_row(;kwargs...) = Dict{String,String}(string(k)=>string(v) for (k,v) in kwargs)
function intent_fields(row, keys)
    result = Dict{String,String}()
    for k in keys
        v = row isa AbstractDict ? get(row,string(k),get(row,k,nothing)) : get(row,k,nothing)
        v === nothing && continue
        result[string(k)] = v isa AbstractVector ? join(v,", ") : string(v)
    end
    return result
end

function intent_record(req,group,kind,payload,sourcepin,rows,steps;external=false)
    public_rows = Dict{String,String}[rows...]
    members = Pair{String,String}[group...]
    allunique(first.(members)) || invalid("Duplicate intent member")
    digest = intent_digest("ramure-intent",INTENT_SCHEMA,kind,req.action,req.root,req.name,
        req.arguments,req.message,req.family,req.targets,req.offline,req.local_only,req.tag_mode,
        sort!(collect(req.choices);by=first),publication_members(members),sourcepin,steps,external,
        [sort!(collect(row);by=first) for row in public_rows])
    return (;schema=INTENT_SCHEMA,req.action,req.name,req.root,pin=digest,rows=public_rows,
        steps=String[steps...],external,request=req,members,kind,payload)
end

"""Public, versioned representation of an intent. Approval always binds to the original pin."""
intent_summary(plan) = Dict{String,Any}("schema"=>INTENT_SCHEMA,"action"=>String(plan.action),
    "name"=>plan.name,"root"=>plan.root,"pin"=>plan.pin,"rows"=>deepcopy(plan.rows),
    "steps"=>copy(plan.steps),"external"=>plan.external)

function intent_config(root)
    isfile(joinpath(root,"Project.toml")) || return Dict{String,Any}()
    definitions(root)
end

"""Return available feature names without querying any remote."""
function intent_names(root=pwd())
    sort!(collect(keys(table(intent_config(root),"features"))))
end

function intent_name(root,action,name)
    !isempty(name) && return name
    names = intent_names(root)
    if !isempty(names)
        only_active = filter(names) do key
            all(local_members(root,key)) do (path,_)
                isdir(path) && git(path,"branch","--show-current") == "feature/$key"
            end
        end
        length(only_active)==1 && return only(only_active)
        length(names)==1 && return only(names)
        invalid("Select a feature: " * join(names,", "))
    end
    action === :checkout && invalid("Enter a feature name")
    branch = git(root,"branch","--show-current")
    startswith(branch,"feature/") && return String(chopprefix(branch,"feature/"))
    action === :integrate && return branch
    action in (:release,:prepare,:publish,:push,:resume) && isfile(journal(root)) &&
        return String(operation_status(root)["name"])
    return action in (:release,:prepare,:publish,:push) ? "default" : ""
end

function intent_single(root)
    dir = realpath(git(root,"rev-parse","--show-toplevel"))
    url = "origin" in split(git(dir,"remote"),'\n') ? git(dir,"remote","get-url","origin") : ""
    [dir=>url]
end

function intent_local(root,name)
    isempty(name) || isempty(intent_names(root)) ? intent_single(root) : local_members(root,name)
end

function intent_read(req,group)
    action = req.action
    rows = Dict{String,String}[]
    if action === :status
        for row in workspace_status(req.root,isempty(req.name) || isempty(intent_names(req.root)) ? nothing : req.name)
            d = intent_fields(row,(:path,:branch,:dirty,:ahead,:behind,:staged,:head))
            d["summary"] = row.branch * (isempty(row.head) ? " (unborn)" : "") * (row.dirty ? " dirty" : " clean")
            d["origin"] = isempty(something(row.origin,"")) ? "local" : destination_label(row.origin)
            push!(rows,d)
        end
    else
        for (dir,_) in group
            if action === :history
                value = git(dir,"log","--no-decorate","--format=%h %s","-25")
                push!(rows,intent_row(path=dir,history=value))
            else
                for scope in ("staged","unstaged")
                    flags = scope == "staged" ? ["--cached"] : String[]
                    value = git(dir,"diff","--no-ext-diff","--no-textconv",flags...,"--")
                    push!(rows,intent_row(path=dir,scope=scope,diff=value))
                end
            end
        end
    end
    return intent_record(req,group,:read,nothing,"",rows,["Inspect local repositories"])
end

function intent_push(req,group)
    previous = last_publication(req.name,group)
    mode = previous === nothing ? :dev : :publish
    plan = push_review(req.name,mode;root=req.root)
    rows = [intent_row(path=r.path,destination=r.destination,commit=r.candidate,
        refs=join(first.(r.updates),", "),state=r.state) for r in plan.rows]
    intent_record(req,group,:push,(;mode,plan),plan.pin,rows,
        ["Send reviewed $mode references","Verify remote commits"];external=true)
end

function intent_pull(req,group)
    plans = map(group) do (path,_)
        check_idle(path)
        inspect_repo(path).dirty && invalid("Commit or set aside local edits in $path before pulling")
        p = sync_status(path)
        p.state in (:current,:behind,:ahead) || invalid("Review $(p.state) upstream in $path")
        p
    end
    rows = [intent_fields(p,(:root,:branch,:upstream,:ahead,:behind,:state,:environment_files)) for p in plans]
    intent_record(req,group,:pull,plans,getproperty.(plans,:pin),rows,
        ["Fast-forward to cached upstreams only. Run ramure fetch first to refresh references."])
end

function intent_integration(req,group)
    if req.action === :integrate && length(group)==1
        path = first(group).first
        branch = git(path,"branch","--show-current")
        if !startswith(branch,"feature/") && any(prefix->startswith(branch,prefix),read_project(path).work_prefixes)
            req.name in (branch,last(split(branch,'/'))) || invalid("Select the active work branch $branch")
            plan = integrate_line_plan(path,branch)
            row = intent_fields(plan,(:root,:branch,:target,:base,:tip))
            return intent_record(req,group,:line_integration,plan,plan.pin,[row],
                ["Test candidate","Integrate into $(plan.target) locally"])
        end
    end
    if req.offline || any(p->isempty(last(p)),group)
        p = offline_plan(req.root,req.name,req.action)
        return intent_record(req,group,:offline,p,p.pin,
            [intent_fields(r,(:root,:path,:branch,:dev,:base,:tip,:action)) for r in p.rows],
            ["Use local commits only. Remote state is unverified.",String(req.action)])
    end
    if req.action === :checkout
        rows = prepare(req.name,group,"checkout")
        return intent_record(req,group,:checkout,rows,rows,
            [intent_fields(r,(:root,:branch,:base,:tip,:previous)) for r in rows],["Switch participating checkouts"])
    end
    ahead = any(group) do (dir,_)
        dev = read_project(dir).integration
        headref(dir,dev) != git(dir,"rev-parse","--verify","refs/remotes/origin/$dev")
    end
    p = integration_review(req.name,group;local_ahead=ahead)
    intent_record(req,group,:integrate,(;p,ahead),p.pin,
        [intent_fields(r,(:root,:branch,:dev,:base,:tip,:remote_base)) for r in p.rows],
        ["Test candidate commits","Advance local integration lines only"])
end

"""Review an action without moving refs. Use the same function for CLI and GUI approvals."""
function intent_plan(action::Symbol;root=get(ENV,"RAMURE_WORKSPACE",pwd()),name="",message="",family="",
        arguments=String[],targets=String[],offline=false,local_only=false,choices=Dict{String,String}(),tag_mode=:auto)
    root = realpath(root)
    args = String[arguments...]
    if action in (:add,:unstage,:branch,:switch,:worktree,:remote,:push_branch,:init,:clone,:uninit,:identity)
        isempty(name) && isempty(message) && isempty(targets) && isempty(family) && isempty(choices) && !local_only && tag_mode === :auto || invalid("Unexpected options for $action")
        req = (;action,root,name="",arguments=args,message="",family="",targets=String[],offline,local_only,choices=Dict{String,String}(),tag_mode)
        return repository_intent(req)
    end
    isempty(args) || invalid("Unexpected arguments for $action")
    tag_mode in (:auto,:registry,:product,:local) || invalid("Unknown tag policy")
    offline && action in (:push,:pull) && invalid("Remote delivery unavailable offline")
    offline && action === :publish && !local_only && invalid("Use release to plan offline or reconnect to publish")
    line = action in (:maintenance,:hotfix,:fix,:bugfix,:work,:propagate) || action === :publish && !isempty(family)
    name = line ? String(name) : intent_name(root,action,String(name))
    req = (;action,root,name,arguments=args,message=String(message),family=String(family),targets=String[targets...],
        offline,local_only,choices=Dict{String,String}(String(k)=>string(v) for (k,v) in choices),tag_mode)
    group = line ? intent_single(root) : intent_local(root,name)
    if action in (:status,:diff,:history)
        return intent_read(req,group)
    elseif action === :pull
        return intent_pull(req,group)
    elseif action === :commit
        p = commit_plan(root,isempty(name) || isempty(intent_names(root)) ? nothing : name,req.message)
        return intent_record(req,group,:commit,p,p.pin,
            [intent_fields(r,(:path,:root,:branch,:head,:files,:staged,:state)) for r in p.rows],
            ["Commit only the staged paths",req.message])
    elseif action in (:checkout,:integrate)
        return intent_integration(req,group)
    elseif action === :push
        return intent_push(req,group)
    elseif action === :prepare
        p = prepare_versions(name;root,choices=req.choices)
        return intent_record(req,group,:prepare,p,p.pin,
            [intent_fields(r,propertynames(r)) for r in p.rows],
            ["Edit reviewed Project.toml files","Review the diff, stage and commit separately"])
    elseif action === :propagate
        p = propagation_plan(root,name,req.targets)
        return intent_record(req,group,:propagate,p,p.pin,
            [intent_fields(r,(:target,:branch,:base,:state,:status,:source,:action)) for r in p.rows],
            ["Test the selected correction separately for each target","Apply without merging line histories"])
    elseif action === :publish && !isempty(family)
        p = patch_plan(root,req.family;local_only)
        return intent_record(req,group,:patch,p,p.pin,
            [intent_fields(p,(:root,:branch,:version,:tag,:tip))],["Publish a maintenance patch only"];external=!local_only)
    elseif line
        isempty(name) && invalid("Enter a work name or version family")
        p = line_plan(root,action,name;family=isempty(family) ? nothing : req.family)
        return intent_record(req,group,:line,p,p.pin,
            [intent_fields(p,(:root,:branch,:target,:base))],[action === :maintenance ? "Prepare local maintenance line" : "Prepare and select local $(action) line"])
    elseif action in (:release,:publish,:resume)
        return delivery_plan(req,group)
    end
    invalid("Unknown action: $action")
end

function apply_intent!(p,validate)
    q = p.payload
    kind = p.kind
    if kind === :identity
        apply_identity!(q)
    elseif kind === :indexops
        indexops_apply!(q)
    elseif kind === :branches
        branches_apply!(q)
    elseif kind === :remotes
        remotes_apply!(q)
    elseif kind === :bootstrap
        bootstrap_apply!(q)
    elseif kind === :commit
        commit_group!(q)
    elseif kind === :line
        apply_line!(q;select=p.action !== :maintenance)
    elseif kind === :line_integration
        integrate_line!(q;validate)
    elseif kind === :patch
        publish_patch!(q;validate)
    elseif kind === :propagate
        propagate!(q;validate)
    elseif kind === :offline
        offline_apply!(q;validate)
    elseif kind === :checkout
        start_group(p.name,p.members,"checkout",nothing;reviewed_rows=q)
    elseif kind === :integrate
        integrate!(p.name,p.members;validate,local_ahead=q.ahead,expected=q.p.pin)
    elseif kind === :push
        push_group!(p.name,q.mode;root=p.root,expected=q.plan.pin)
    elseif kind === :pull
        for (pair,plan) in zip(p.members,q)
            plan.state === :behind && sync_branch!(first(pair);expected=plan.pin)
        end
    elseif kind === :prepare
        apply_versions!(q)
    elseif kind === :continue_local
        resume!(p.name,p.members;expected=get(q,"review",nothing))
    elseif kind in (:delivery,:continue_delivery)
        return execute_delivery!(p,validate)
    else
        invalid("Unknown intent kind")
    end
    isempty(p.members) && return (;state=:complete,summary="$(p.action) completed")
    return (;state=:complete,summary="$(p.action) completed for $(length(p.members)) repositories")
end

"""Rebuild a reviewed action from the workspace before applying the approved pin."""
function execute_intent!(review;expected,validate=test_candidates)
    review.pin == expected || invalid("Approval does not match the reviewed plan")
    request = review.request
    p = intent_plan(request.action;Base.structdiff(request,(action=nothing,))...)
    p.pin == expected || invalid("Plan changed. Review the current state before continuing.")
    p.kind === :read && return (;state=:complete,summary=join(p.steps,". "))
    context = p.kind === :delivery ? Dict("release"=>p.payload.pin) : Dict{String,String}()
    isempty(p.members) && return apply_intent!(p,validate)
    handle = ledger_begin!(p.members,p.action,p.name,p.pin;context)
    try
        result = apply_intent!(p,validate)
        ledger_record!(handle,"result";state=result.state)
        return result
    catch
        ledger_record!(handle,"interrupted";state=:failed)
        rethrow()
    end
end

function repository_intent(req)
    action, root, args = req.action, req.root, req.arguments
    req.offline && action in (:clone,:push_branch) && invalid("Remote delivery unavailable offline")
    operation = [String(action); args]
    group = Pair{String,String}[]
    if action in (:init,:clone,:uninit)
        kind,plan = :bootstrap,bootstrap_plan(root,operation)
    else
        group = intent_single(root)
        if action === :identity
            kind,plan = :identity,identity_plan(root,args)
        elseif action in (:add,:unstage)
            kind,plan = :indexops,indexops_plan(root,operation)
        elseif action in (:branch,:worktree,:switch)
            kind,plan = :branches,branches_plan(root,operation)
        else
            params = action === :push_branch ? ["push-branch";args] : args
            kind,plan = :remotes,remotes_plan(root,params)
        end
    end
    if action in (:branch,:worktree) || (action in (:remote,:identity) && isempty(args))
        kind = :read
    end
    intent_record(req,group,kind,plan,plan.pin,plan.rows,plan.steps;external=plan.external)
end

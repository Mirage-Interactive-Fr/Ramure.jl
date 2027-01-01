# Release choices, host publication and registry submission are separate phases.
# In particular the existence of a tag does not prove a registry submission.
function configured_tag_mode(row)
    data = TOML.parse(git(row.root,"show","$(row.tip):Project.toml"))
    provider = get(table(table(data,"ramure"),"registration"),"provider","none")
    provider == "general" && return :registry
    provider == "local" && return :local
    return row.kind === :application ? :local : :registry
end

function last_publication(name,members)
    firstroot = first(members).first
    isfile(journal(firstroot)) || return nothing
    data = operation_status(firstroot)
    data["mode"] == "publish" && data["name"] == name || return nothing
    data["members"] == publication_members(members) || invalid("Release group changed. Review destinations.")
    all(r -> headref(r["root"],r["dev"]) in (r["candidate"],r["tip"]),data["rows"]) ||
        return nothing
    return data
end

function release_overview(rows,origins,mode)
    map(rows) do r
        row = intent_row(project=r.name,path=r.root,kind=r.kind,previous=r.previous,
            change=r.action,version=r.proposed,prepared=r.prepared,branch=r.integration,
            commit=r.tip,destination=destination_label(origins[r.root]),publication=r.publication)
        if r.action != "none"
            row["tag"] = publication_tag_mode(r,mode) === :local ? "v$(r.proposed)" : "Registry workflow"
            data = TOML.parse(git(r.root,"show","$(r.tip):Project.toml"))
            cfg = table(data,"ramure")
            row["registry"] = get(table(cfg,"registration"),"provider","none")
            row["ci"] = get(table(cfg,"ci"),"provider","none")
        end
        isempty(r.blockers) || (row["blocked"] = join(r.blockers,"; "))
        row
    end
end

function pending_delivery(req,group,data)
    result = recovery_review(req.name,req.root,group,data)
    rows = release_overview(result.rows,Dict(group),result.tag_mode)
    completed = data["complete"]
    oldpin = data["pin"]
    for row in rows
        row["local"] = row["project"] in result.completed ? "complete" : "pending"
    end
    if completed && req.local_only
        return intent_record(req,group,:read,nothing,oldpin,rows,["Already published locally"])
    end
    steps = completed ? String[] : ["Resume reviewed local publication"]
    if !req.local_only
        append!(steps,["Recheck CI and send pending refs","Check registration in dependency order"])
    end
    payload = (;data,completed,mode=result.tag_mode)
    return intent_record(req,group,:continue_delivery,payload,
        intent_digest(oldpin,[r["candidate"] for r in data["rows"]]),rows,steps;external=!req.local_only)
end

function delivery_plan(req,group)
    name,root = req.name,req.root
    resume_pin = nothing
    if req.action === :resume
        firstroot = first(group).first
        op = isfile(journal(firstroot)) ? operation_status(firstroot) : nothing
        if isnothing(op) || (op["complete"] && op["mode"] != "publish")
            entries = ledger_list(firstroot)
            isempty(entries) && invalid("No operation to resume")
            entry = first(entries)
            entry["name"] == name && entry["action"] in (:publish,:resume) &&
                entry["state"] in (:pending,:failed) || invalid("No pending delivery. Review publish or push.")
            resume_pin = get(entry["context"],"release",nothing)
            isnothing(resume_pin) && invalid("Missing release review")
        elseif op["name"] != name
            invalid("Select the original operation name")
        elseif startswith(op["mode"],"offline-")
            action = op["mode"] == "offline-checkout" ? :checkout : :integrate
            plan = offline_plan(root,name,action)
            return intent_record(req,group,:offline,plan,plan.pin,
                [intent_fields(r,(:root,:branch,:base,:tip)) for r in plan.rows],["Resume local work"])
        elseif op["mode"] != "publish"
            op["complete"] && invalid("The local operation is complete. Use push to send integration commits.")
            rows = [intent_fields(r,(:root,:branch,:candidate,:base,:tip,:state)) for r in op["rows"]]
            return intent_record(req,group,:continue_local,op,get(op,"review",""),rows,
                ["Resume $(op["mode"]) after checking the original commits"])
        end
    end
    if req.action !== :release
        previous = last_publication(name,group)
        if previous !== nothing
            return pending_delivery(req,group,previous)
        end
        req.action === :resume && isnothing(resume_pin) && invalid("Release refs changed. Review the current plan before continuing.")
    end
    rows = release_matrix(name;root,choices=req.choices)
    mode = req.tag_mode === :auto ? :configured : req.tag_mode
    pin = release_pin(name,rows;root,tag_mode=mode)
    isnothing(resume_pin) || pin == resume_pin || invalid("Release changed. Review publish again.")
    origins = Dict(group)
    overview = release_overview(rows,origins,mode)
    if req.action === :release
        return intent_record(req,group,:read,rows,pin,overview,
            ["Review independent versions","Prepare changes on work branches before integration"])
    end
    isempty(req.choices) || invalid("Prepare version choices before publishing")
    if all(r->r.action=="none",rows)
        return intent_record(req,group,:read,nothing,pin,overview,["No new versions to publish"])
    end
    release_check(rows)
    paths = Set(r.root for r in rows if r.action != "none")
    for (r,info) in zip(rows,overview)
        r.root in paths || continue
        if info["registry"] != "none"
            publication_tag_mode(r,mode) == configured_tag_mode(r) ||
                invalid("Tag policy conflicts with the configured registry in $(r.name)")
            registration_plan(r.root,r.tip)
        end
        inspect_repo(r.root).dirty && invalid("Review uncommitted changes in $(r.root)")
        (occupied(r.root,r.integration) || occupied(r.root,r.publication)) &&
            invalid("Switch release branches to a work branch before publishing $(r.name)")
        req.local_only && continue
        push_destination(r.root,origins[r.root])
        line = "refs/heads/" * r.publication
        git(r.root,"ls-remote","--refs","origin",line) == r.base*"\t"*line ||
            invalid("Remote publication line changed in $(r.name)")
        check_remote_version(r.root,"v$(r.proposed)")
    end
    steps = String[]
    devpin = ""
    if !req.local_only
        selected = filter(pair->pair.first in paths,group)
        dev = push_plan(name,:dev,root,selected)
        devpin = dev.pin
        for row in dev.rows
            only(filter(d->d["path"]==row.path,overview))["integration_push"] = String(row.state)
        end
        any(r->r.state===:pending,dev.rows) && push!(steps,"Send pending integration commits before CI")
    end
    append!(steps,["Verify required CI jobs","Test immutable candidates","Advance local publication and integration branches"])
    req.local_only || append!(steps,["Send reviewed refs per repository","Submit configured registrations in dependency order"])
    intent_record(req,group,:delivery,(;mode,pin,paths,devpin),intent_digest(pin,devpin),overview,steps;external=!req.local_only)
end

function finish_delivery(p,data)
    p.request.local_only && return (;state=:complete,summary="Published locally. Use publish again to deliver.")
    review = push_review(p.name,:publish;root=p.root)
    approved = Dict(r["root"]=>r["candidate"] for r in data["rows"])
    Dict(r.path=>r.candidate for r in review.rows) == approved || invalid("Release commits changed")
    push_group!(p.name,:publish;expected=review.pin,root=p.root)
    for row in review.rows
        submission = registration_plan(row.path,row.candidate)
        submission === nothing && continue
        outcome = submit_registration!(submission)
        outcome.state === :registered && continue
        return (;state=outcome.state,summary="Registration $(outcome.state) for $(basename(row.path)). Review before resuming.")
    end
    return (;state=:complete,summary="Verified publication in $(length(review.rows)) repositories")
end

function execute_delivery!(p,validate)
    q = p.payload
    if p.kind === :continue_delivery
        data = q.completed ? q.data : resume_publication!(p.name;root=p.root,expected=q.data["pin"])
        return finish_delivery(p,data)
    end
    if !p.request.local_only
        selected = filter(pair->pair.first in q.paths,p.members)
        push_selected!(p.name,:dev,p.root,selected,q.devpin)
        for row in p.rows
            get(row,"ci","none") == "none" && continue
            report = ci_report(row["path"];branch=row["branch"])
            isnothing(report) && invalid("The reviewed CI policy changed")
            report.tip == row["commit"] || invalid("Integration changed while checking CI")
            if report.status in ("missing","queued","waiting","pending","requested","running","in_progress","created","preparing")
                return (;state=:pending,summary="Waiting for CI on $(report.tip). Use resume.")
            end
        end
    end
    data = publish!(p.name;root=p.root,validate,tag_mode=q.mode,expected=q.pin)
    return finish_delivery(p,data)
end

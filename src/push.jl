# A push is a separate, explicit operation. The completed local journal fixes
# its scope. Remote refs themselves record progress after an interruption.
function destination_label(origin)
    occursin(r"[[:cntrl:]]",origin) && invalid("Invalid origin")
    url = first(split(origin, ['?', '#']))
    return replace(url,r"^(?:[a-zA-Z]+://)?[^/]*@" => "")
end

function push_destination(root, origin)
    for flags in (["--all"], ["--push","--all"])
        git(root,"remote","get-url",flags...,"origin") == origin ||
            invalid("Expected a single matching origin for fetch and push at $root")
    end
    git(root,"config","--type=bool","--default=false","--get","remote.origin.mirror") == "false" ||
        invalid("Mirror remotes cannot receive a group push")
    inspect_repo(root).dirty && invalid("Uncommitted changes at $root")
end

function push_state(root, origin, updates, candidate, release_tags)
    push_destination(root,origin)
    refs = first.(updates)
    remote = Dict{String,String}()
    for line in split(git(root,"ls-remote","--refs","origin",refs...),'\n';keepempty=false)
        oid, ref = split(line,'\t')
        remote[ref] = oid
    end
    for ref in refs
        git(root,"rev-parse","--verify",ref) == candidate ||
            invalid("Local $ref changed at $root")
    end
    all(ref -> get(remote,ref,"") == candidate, refs) && return :sent
    all(u -> get(remote,first(u),"") == last(u), updates) ||
        invalid("Unexpected remote refs at $root")
    foreach(tag -> check_remote_version(root,tag),release_tags)
    return :pending
end

function push_plan(name, mode, root, group)
    if mode === :dev
        items = map(group) do (path, _)
            check_idle(path)
            project = read_project(path)
            dev = project.integration
            dev != project.publication || invalid("Use publish for the publication line")
            check_branch(path,dev)
            tip = headref(path,dev)
            base = git(path,"rev-parse","--verify","refs/remotes/origin/$dev")
            git(path,"merge-base","--is-ancestor",base,tip)
            Dict("root"=>path,"dev"=>dev,"base"=>base,"tip"=>tip,"candidate"=>tip)
        end
    else
        data = operation_status(first(group).first)
        data["complete"] && data["name"] == name && data["mode"] == String(mode) ||
            invalid("Expected a completed local $mode operation for $name")
        items = data["rows"]
        if mode === :publish
            recovery_review(name,root,group,data)
        elseif mode === :integrate
            get(data,"review",nothing) == integration_pin(name,group,items) ||
                invalid("Push requires a reviewed integration")
            [r["root"] for r in items] == first.(group) || invalid("Integration members changed")
        else
            invalid("Select dev, integrate or publish")
        end
    end
    origins = Dict(group)
    rows = NamedTuple[]
    io = IOBuffer()
    put(x) = print(io,ncodeunits(string(x)),':',x)
    put("ramure-push-v1")
    put(mode)
    put(name)
    for item in items
        path, candidate = item["root"], item["candidate"]
        origin = origins[path]
        project = read_project(path)
        base, tip = item["base"], item["tip"]
        for oid in (candidate,base,tip)
            occursin(r"^(?:[0-9a-f]{40}|[0-9a-f]{64})\z",oid) || invalid("Invalid commit")
        end
        mode === :dev || git(path,"show","-s","--format=%P",candidate) == (mode === :publish && base == tip ? base : "$base $tip") ||
            invalid("Unexpected candidate parents")
        git(path,"rev-parse","$candidate^{tree}") == git(path,"rev-parse","$tip^{tree}") ||
            invalid("Unexpected candidate tree")
        item["dev"] == project.integration || invalid("Integration line changed")
        check_branch(path,project.integration)
        updates = ["refs/heads/" * project.integration => (mode === :publish ? tip : get(item,"remote_base",base))]
        if mode === :publish
            check_branch(path,project.publication)
            push!(updates,"refs/heads/" * project.publication => base)
            if item["tag_mode"] == "local"
                for tag in publication_tags(item)
                    push!(updates,"refs/tags/" * tag => "")
                end
            end
        elseif mode === :integrate
            branch = "feature/$name"
            check_branch(path,branch)
            item["branch"] == branch && headref(path,branch) == tip || invalid("Feature advanced")
        end
        destination = destination_label(origin)
        release_tags = mode === :publish ? publication_tags(item) : String[]
        state = push_state(path,origin,updates,candidate,release_tags)
        put(path)
        put(origin)
        put(candidate)
        for (ref,old) in updates
            put(ref)
            put(old)
        end
        push!(rows,(;path,destination,candidate,updates,state,release_tags))
    end
    return (;rows,pin=bytes2hex(sha256(take!(io))))
end

function push_group(name,mode,root,isolated)
    mode in (:dev,:integrate,:publish) || invalid("Select dev, integrate or publish")
    isolated || return feature_members(name,root)
    mode === :integrate || invalid("Publication uses the original workspace")
    return session_context(name;workspace=root).session.members
end

"""Inspect a completed operation against its origins without updating remote refs."""
function push_review(name,mode;root=get(ENV,"RAMURE_WORKSPACE",pwd()),isolated=false)
    group = push_group(name,mode,root,isolated)
    push_plan(name,mode,root,group)
end

"""Send exactly the reviewed Git refs, atomically per origin. Replan dev pushes after partial progress."""
function push_group!(name,mode;expected,root=get(ENV,"RAMURE_WORKSPACE",pwd()),isolated=false)
    group = push_group(name,mode,root,isolated)
    push_selected!(name,mode,root,group,expected;isolated,subset=false)
end

function push_selected!(name,mode,root,group,expected;isolated=false,subset=true)
    paths = Set(first.(group))
    function current_members()
        members = push_group(name,mode,root,isolated)
        subset ? filter(pair->first(pair) in paths,members) : members
    end
    return with_locks(group) do
        current_members() == group || invalid("Group changed")
        plan = push_plan(name,mode,root,group)
        expected == plan.pin || invalid("Push review changed")
        origins = Dict(group)
        if mode === :publish
            pending = Set(row.path for row in plan.rows if row.state === :pending)
            items = operation_status(first(group).first)["rows"]
            check_publication_ci(filter(r -> r["root"] in pending, items), origins)
        end
        for row in plan.rows
            path = row.path
            state() = push_state(path,origins[path],row.updates,row.candidate,row.release_tags)
            state() === :sent && continue
            specs = [row.candidate * ":" * first(u) for u in row.updates]
            cmd = `$(git_cmd()) --no-optional-locks --no-replace-objects -c core.fsmonitor=false -C $path push --atomic --no-follow-tags --recurse-submodules=no --porcelain origin $specs`
            success(pipeline(cmd;stdout=devnull,stderr=devnull)) || invalid("Push failed at $path. Review remote refs before retrying.")
            state() === :sent || invalid("Unconfirmed push at $path")
        end
        final = push_plan(name,mode,root,group)
        identity_refs(row) = (row.path,row.candidate,first.(row.updates))
        unchanged = mode === :dev ? (current_members() == group &&
            identity_refs.(final.rows) == identity_refs.(plan.rows)) : final.pin == expected
        unchanged && all(row -> row.state === :sent, final.rows) ||
            invalid("Remote verification failed")
        return final
    end
end

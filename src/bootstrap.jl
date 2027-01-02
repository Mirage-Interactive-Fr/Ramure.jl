# A new checkout has no common directory to lock yet. Reserve its destination
# exclusively and never reuse, replace or recursively remove an existing path.
function bootstrap_plan(root::String,args::Vector{String})
    root = realpath(root)
    action = first(args)
    external = action == "clone"
    if external
        length(args) == 3 || invalid("Expected clone URL DESTINATION")
        url = _remotes_url(args[2])
        destination = abspath(root,args[3])
        parent = dirname(destination)
        isdir(parent) || invalid("Create the destination parent first")
        destination = joinpath(realpath(parent),basename(destination))
        (ispath(destination) || islink(destination)) && invalid("Choose a new destination")
        row = intent_row(source=destination_label(url),destination=destination)
        steps = ["Clone the default branch into a new directory"]
        proof = destination
    elseif action == "init"
        length(args) == 1 || invalid("Expected init")
        metadata = joinpath(root,".git")
        (ispath(metadata) || islink(metadata) ||
            success(pipeline(`$(git_cmd()) -C $root rev-parse --git-dir`;stdout=devnull,stderr=devnull))) &&
            invalid("This directory already belongs to a repository")
        any(k->haskey(ENV,k),("GIT_DIR","GIT_WORK_TREE","GIT_COMMON_DIR")) &&
            invalid("Cannot initialize with a redirected repository")
        file = joinpath(root,"Project.toml")
        shared = isfile(file) && !islink(file)
        proof = shared ? bytes2hex(sha256(read(file))) : "local"
        row = intent_row(path=root,branch="dev",activation=shared ? "project or local fallback" : "local")
        steps = ["Initialize dev without committing files","Activate Ramure"]
    elseif action == "uninit"
        length(args) == 1 || invalid("Expected uninit")
        proof = (common_dir(root),local_schema(root))
        proof[2] == "1" || invalid("No local Ramure activation to remove")
        row = intent_row(path=root,activation="local")
        steps = ["Remove the local activation only. Project settings and history are preserved."]
    else
        invalid("Unknown setup action")
    end
    return (;root,args,external,rows=[row],steps,pin=intent_digest(root,args,proof))
end

function bootstrap_apply!(plan)
    root,args = plan.root,plan.args
    function apply()
        fresh = bootstrap_plan(root,args)
        fresh.pin == plan.pin || invalid("Setup changed. Review again.")
        if first(args) == "clone"
            dest = fresh.rows[1]["destination"]
            mkdir(dest)
            cmd = `$(git_cmd()) -C $root clone --no-local --no-recurse-submodules -- $(args[2]) $dest`
            success(pipeline(cmd;stdout=devnull,stderr=devnull)) ||
                invalid("Clone failed. Inspect the new directory and check access to the origin.")
        elseif first(args) == "init"
            mkdir(joinpath(root,".git"))
            git(root,"init","-q","-b","dev")
            fresh.rows[1]["activation"] == "local" ? init_repo!(root;shared=false) : init_repo!(root)
        else
            git(root,"config","--local","--unset","ramure.schema")
        end
    end
    first(args) == "uninit" ? with_locks(apply,[root=>""]) : apply()
end

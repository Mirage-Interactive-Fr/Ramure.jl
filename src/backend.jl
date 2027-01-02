# Keep the selected executable and its search paths private to child processes.
# Probe once per search path, including tests which hide the system installation.
const GIT_PROBE = ReentrantLock()
const GIT_SELECTION = Ref{Union{Nothing,Tuple{String,String}}}(nothing)

function system_git()
    path = get(ENV, "PATH", "")
    lock(GIT_PROBE) do
        previous = GIT_SELECTION[]
        previous !== nothing && previous[1] == path && return previous[2]
        exe = isempty(path) ? nothing : Sys.which("git")
        selected = ""
        # On macOS the system shim can open an installation dialog on first use.
        if Sys.isapple() && exe == "/usr/bin/git" &&
                !success(pipeline(`/usr/bin/xcode-select -p`;stdout=devnull,stderr=devnull))
            exe = nothing
        end
        if exe !== nothing && isabspath(exe)
            try
                output = read(pipeline(`$exe --version`;stderr=devnull),String)
                version = match(r"^git version (\d+\.\d+\.\d+)",output)
                if version !== nothing && VersionNumber(version[1]) >= v"2.38"
                    selected = exe
                end
            catch e
                e isa Union{ProcessFailedException,Base.IOError,SystemError} || rethrow()
            end
        end
        GIT_SELECTION[] = (path,selected)
        selected
    end
end

"""Return a fresh command for the compatible system executable or the private Git artifact."""
function git_cmd()
    exe = system_git()
    isempty(exe) || return Cmd([exe])
    cmd = Git.git()
    # macOS Git artifacts use a shell launcher which calls dirname, basename
    # and readlink. Keep the private binaries first, then allow OS utilities.
    if Sys.isapple()
        path = only(x for x in cmd.env if startswith(x,"PATH="))
        cmd = addenv(cmd, "PATH" => chopprefix(path,"PATH=") * ":/usr/bin:/bin")
    end
    return cmd
end

git_command(args) = `$(git_cmd()) $args`

# A fresh installation may have no global author. Keep setup local to the
# repository and make every existing value visible before it is changed.
function identity_plan(root,args)
    length(args) in (0,2) || invalid("Expected identity [NAME EMAIL]")
    current = [git(root,"config","--local","--default=","--get",key)
               for key in ("user.name","user.email")]
    row = intent_row(repository=root,local_author=current[1],local_email=current[2])
    if !isempty(args)
        all(v->!isempty(strip(v)) && strip(v)==v && !occursin(r"[[:cntrl:]<>]",v),args) ||
            invalid("Enter an author name and email without control characters or angle brackets")
        occursin(r"^[^\s@]+@[^\s@]+\z",args[2]) || invalid("Invalid author email")
        row["new_author"],row["new_email"] = args
    end
    return (;root,args,rows=[row],pin=intent_digest(root,current,args),external=false,
            steps=[isempty(args) ? "Inspect local author settings" : "Set the author for future commits in this repository only"])
end

function apply_identity!(plan)
    with_locks([plan.root=>""]) do
        identity_plan(plan.root,plan.args).pin == plan.pin || invalid("Local author changed")
        for (key,value) in zip(("user.name","user.email"),plan.args)
            git(plan.root,"config","--local",key,value)
        end
        identity_plan(plan.root,plan.args).rows[1]["local_email"] == plan.args[2] ||
            invalid("Review the local author settings")
    end
end

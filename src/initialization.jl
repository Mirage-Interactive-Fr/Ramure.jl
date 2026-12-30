# Registration belongs to the clone. Project settings belong to a worktree.
local_schema(dir) = git(dir,"config","--local","--default=absent","--get","ramure.schema")

function init_pin(path,action,content,expected)
    pin = bytes2hex(sha256(join((path,string(action),content),'\0')))
    expected === nothing || pin == expected || invalid("Initialization changed. Review again.")
    return pin
end

"""
    init_repo!(dir=pwd(); shared=nothing, dry_run=false, expected=nothing)

Prepare shared settings when possible, otherwise register the clone locally
and return the reason. Pass shared=true for strict shared mode or false for
local registration only. No branch, index, remote or Julia environment changes.
"""
function init_repo!(dir::AbstractString=pwd(); shared::Union{Nothing,Bool}=nothing, dry_run=false, expected=nothing)
    if isnothing(shared)
        if expected !== nothing
            review = init_repo!(dir;dry_run=true)
            review.pin == expected || invalid("Initialization changed. Review again.")
            return init_repo!(dir;shared=!hasproperty(review,:reason),dry_run,expected)
        end
        try
            return init_repo!(dir;shared=true,dry_run,expected)
        catch err
            err isa Union{ArgumentError,TOML.ParserError,SystemError,Base.IOError} || rethrow()
            fallback = init_repo!(dir;shared=false,dry_run,expected)
            reason = err isa TOML.ParserError ? "Invalid Project.toml" :
                     err isa ArgumentError ? err.msg : "Cannot safely write Project.toml"
            return (;fallback..., reason)
        end
    end
    if !shared
        root = common_dir(dir)
        schema = local_schema(dir)
        schema in ("absent","1") || invalid("Unsupported local Ramure schema")
        action = schema == "1" ? :unchanged : :enable
        pin = init_pin(root,action,schema,expected)
        if schema == "absent" && !dry_run
            git(dir,"config","--local","ramure.schema","1")
        end
        return (;path=root,action,pin)
    end
    git(dir,"rev-parse","--is-inside-work-tree") == "true" ||
        invalid("Shared settings require a working tree. Use ramure init --local for local activation.")
    root = realpath(git(dir,"rev-parse","--show-toplevel"))
    file = joinpath(root,"Project.toml")
    islink(file) && invalid("Linked Project.toml. Use ramure init --local for local activation.")
    existing = ispath(file)
    existing && !isfile(file) && invalid("Expected a regular Project.toml")
    isempty(git(root,"ls-files","--unmerged","--","Project.toml")) ||
        invalid("Resolve Project.toml first or use ramure init for local activation.")
    original = existing ? read(file,String) : ""
    data = TOML.parse(original)
    if haskey(data,"ramure")
        get(table(data,"ramure"),"schema",1) === 1 || invalid("Unsupported Ramure schema")
        return (;path=file,action=:unchanged,pin=init_pin(file,:unchanged,original,expected))
    end
    check_idle(root)
    if !existing
        isempty(git(root,"ls-files","--","Project.toml")) &&
            isempty(git(root,"diff","--cached","--name-only","--","Project.toml")) ||
            invalid("Project.toml is absent from the checkout. Use ramure init to keep it absent.")
        !ispath(joinpath(root,"JuliaProject.toml")) || invalid("JuliaProject.toml already exists")
    end
    newline = occursin("\r\n",original) ? "\r\n" : "\n"
    separator = isempty(original) ? "" : endswith(original,"\n") ? newline : newline^2
    updated = original * separator * "[ramure]" * newline * "schema = 1" * newline
    data["ramure"] = Dict("schema"=>1)
    TOML.parse(updated) == data || invalid("Cannot safely append Ramure settings")
    action = existing ? :append : :create
    pin = init_pin(file,action,original,expected)
    if !dry_run
        mkpidlock(file * ".ramure.lock"; wait=false) do
            mktemp(root) do staged, io
                write(io,updated)
                close(io)
                check_idle(root)
                if existing
                    !islink(file) && isfile(file) && read(file,String) == original ||
                        invalid("Project.toml changed during initialization")
                    chmod(staged,filemode(file) & 0o777)
                    Base.Filesystem.rename(staged,file)
                else
                    hardlink(staged,file)
                end
            end
        end
    end
    return (;path=file,action,pin)
end

function print_repo_status(io, dir=pwd())
    bare = git(dir,"rev-parse","--is-bare-repository") == "true"
    branch = git(dir,"branch","--show-current")
    head = git(dir,"rev-parse","--revs-only","HEAD")
    state = bare ? "bare" : isempty(git(dir,"status","--porcelain=v1","--untracked-files=normal")) ?
        "clean" : "dirty"
    println(io,isempty(branch) ? "(detached)" : branch," ",isempty(head) ? "(unborn)" : head," ",state)
    local_schema(dir) == "1" && println(io,"Ramure enabled locally")
end

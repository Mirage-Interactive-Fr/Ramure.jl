const USAGE = """
ramure status [julia]
ramure run TARGET [ARGS ...]
ramure checkout NAME [--dry-run | --isolated]
ramure resume NAME
ramure check [--ci]
ramure plan checkout NAME PATH ORIGIN [PATH ORIGIN ...]
ramure plan publish PATH CHANGE [PATH CHANGE ...]

CHANGE is fix, feature, breaking, patch, minor, major or X.Y.Z.
Plans use local refs. Checkout and resume verify origin before modifying local checkouts."""

function arguments(args, first)
    n = length(args) - first + 1
    n >= 2 && iseven(n) || invalid("Expected one or more argument pairs")
    return [args[i] => args[i+1] for i in first:2:length(args)]
end

function cli(args, io)
    if isempty(args) || args == ["--help"] || args == ["-h"]
        println(io, USAGE)
    elseif args == ["--version"]
        println(io, "ramure 0.2.0")
    elseif length(args) >= 2 && first(args) == "run"
        run_target(args[2]; args=args[3:end])
    elseif args == ["status"]
        r = inspect_repo()
        println(io, isempty(r.branch) ? "(detached)" : r.branch, " ", r.head, r.dirty ? " dirty" : " clean")
    elseif args == ["status", "julia"] || args == ["check"] || args == ["check", "--ci"]
        p = read_project()
        validate_workspace(p.root)
        check_branch(p.root, p.integration)
        check_branch(p.root, p.publication)
        println(io, p.name, " ", something(p.version, "unversioned"), " ", p.kind)
        println(io, "Integration ", p.integration, " -> ", p.publication)
        for name in sort!(collect(keys(p.targets)))
            println(io, name, " ", relpath(p.targets[name], p.root))
        end
        println(io, "Project settings valid")
    elseif length(args) in (2,3) && args[1] == "checkout"
        members = feature_members(args[2])
        if length(args) == 3 && args[3] == "--isolated"
            session = open_session!(args[2], members)
            for (path, _) in session.members
                println(io, path)
            end
            return 0
        end
        if length(args) == 3
            args[3] == "--dry-run" || invalid(USAGE)
            for row in plan_checkout(args[2], members)
                println(io, row.action, " ", row.root, " ", row.branch, " ", row.tip)
            end
        else
            checkout!(args[2], members)
            println(io, "Selected feature/", args[2])
        end
    elseif length(args) == 2 && args[1] == "resume"
        resume!(args[2])
        println(io, "Completed ", args[2])
    elseif length(args) >= 2 && args[1:2] == ["plan", "checkout"]
        length(args) >= 3 || invalid("Missing feature")
        for r in plan_checkout(args[3], arguments(args, 4))
            println(io, r.action, " ", r.branch, " ", r.root, " base=", r.base, " tip=", r.tip)
        end
    elseif length(args) >= 2 && args[1:2] == ["plan", "publish"]
        pairs = Pair{String,Union{String,Symbol}}[]
        for (dir, change) in arguments(args, 3)
            push!(pairs, dir => (isdigit(first(change)) ? change : Symbol(change)))
        end
        for r in plan_release(pairs)
            println(io, r.name, " ", r.previous, " -> ", r.proposed, " ", r.kind)
        end
    else
        invalid(USAGE)
    end
    return 0
end

"""Command line entry point. Returns zero on success and one on invalid input."""
function @main(args::Vector{String})
    try
        return cli(args, Core.stdout)
    catch e
        e isa InterruptException && rethrow()
        println(stderr, "ramure: ", sprint(showerror, e))
        return 1
    end
end

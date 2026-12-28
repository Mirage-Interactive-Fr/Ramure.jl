const USAGE = """
ramure status [julia]
ramure check [--ci]
ramure plan checkout NAME PATH ORIGIN [PATH ORIGIN ...]
ramure plan publish PATH CHANGE [PATH CHANGE ...]

CHANGE is fix, feature, breaking, patch, minor, major or X.Y.Z.
All operations are read-only and use local Git refs."""

function arguments(args, first)
    n = length(args) - first + 1
    n >= 2 && iseven(n) || invalid("Expected one or more argument pairs")
    return [args[i] => args[i+1] for i in first:2:length(args)]
end

function cli(args, io)
    if isempty(args) || args == ["--help"] || args == ["-h"]
        println(io, USAGE)
    elseif args == ["--version"]
        println(io, "ramure 0.1.0")
    elseif args == ["status"]
        r = inspect_repo()
        println(io, isempty(r.branch) ? "(detached)" : r.branch, " ", r.head, r.dirty ? " dirty" : " clean")
    elseif args == ["status", "julia"] || args == ["check"] || args == ["check", "--ci"]
        p = read_project()
        check_branch(p.root, p.integration)
        check_branch(p.root, p.publication)
        println(io, p.name, " ", something(p.version, "unversioned"), " ", p.kind)
        println(io, "Integration ", p.integration, " -> ", p.publication)
        for name in sort!(collect(keys(p.targets)))
            println(io, name, " ", relpath(p.targets[name], p.root))
        end
        println(io, "Project settings valid")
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
        println(Core.stderr, "ramure: ", e isa ArgumentError && e.msg isa String ? e.msg::String : "check the project and local Git references")
        return 1
    end
end

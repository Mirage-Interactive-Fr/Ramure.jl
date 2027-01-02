# Capture the package version while compiling. A standalone bundle does not
# need the source checkout or the caller's active project to report its version.
const CLI_VERSION = let project = joinpath(@__DIR__, "..", "Project.toml")
    Base.include_dependency(project)
    VersionNumber(TOML.parsefile(project)["version"])
end

const USAGE = INTENT_USAGE * "\n" * """
ramure init [--local | --shared] [--dry-run | --expect PIN]
ramure status [julia]
ramure doctor
ramure qualify PROFILE EVIDENCE NEW_CATALOGUE
ramure qualification PROFILE [CATALOGUE]
ramure fetch
ramure plan sync
ramure sync --expect PIN
ramure docs [PAGE]
ramure new script NAME [EXTRA ...]
ramure run [--session NAME] TARGET [ARGS ...]
ramure status julia --session NAME
ramure resolve --session NAME [--from PROJECT]
ramure checkout NAME [--isolated] [--dry-run]
ramure resume NAME
ramure resume publication NAME --expect PIN
ramure check [--ci]
ramure plan test FEATURE [INSTANCE ...] [--committed] [--only MEMBER:INSTANCE ...]
ramure test FEATURE [INSTANCE ...] [--committed] [--jobs N] [--threads N[,M]] [--timeout SECONDS] [--only MEMBER:INSTANCE ...] [--expect PIN]
ramure plan checkout NAME PATH ORIGIN [PATH ORIGIN ...]
ramure plan push dev|integrate|publish NAME [--isolated]
ramure push dev|integrate|publish NAME [--isolated] --expect PIN
ramure plan publish FEATURE
ramure release set FEATURE PACKAGE CHANGE
ramure release check FEATURE
ramure plan integrate NAME [--isolated] [--local-ahead]
ramure plan adopt NAME
ramure adopt NAME --test --expect PIN
ramure integrate NAME --test [--isolated] [--local-ahead] --expect PIN
ramure resume NAME [--isolated] --expect PIN
ramure publish NAME --test [--product-tags|--all-tags] [--expect PIN]
ramure plan publish PATH CHANGE [PATH CHANGE ...]

CHANGE is fix, feature, breaking, patch, minor, major or X.Y.Z.
Integration, adoption and push plans contact origins. Other plans use local refs. Checkout and resume verify origin before modifying local checkouts."""

function arguments(args, first)
    n = length(args) - first + 1
    n >= 2 && iseven(n) || invalid("Expected one or more argument pairs")
    return [args[i] => args[i+1] for i in first:2:length(args)]
end

function cli(args, io)
    if isempty(args) || args == ["--help"] || args == ["-h"]
        println(io, USAGE)
    elseif is_intent_command(args)
        return interactive_cli(args,io)
    elseif length(args) == 2 && first(args) in ("checkout","init") && last(args) in ("--help","-h")
        println(io,USAGE)
    elseif first(args) == "init"
        if !success(pipeline(`$(git_cmd()) rev-parse --git-dir`;stdout=devnull,stderr=devnull))
            return interactive_cli(args,io)
        end
        flags = args[2:end]
        expected = nothing
        if length(flags) >= 2 && flags[end-1] == "--expect"
            expected = pop!(flags)
            pop!(flags)
            occursin(r"^[0-9a-f]{64}$",expected) && !("--dry-run" in flags) || invalid(USAGE)
        end
        allunique(flags) && count(x -> x != "--dry-run",flags) <= 1 && all(x -> x in ("--local","--shared","--dry-run"),flags) || invalid(USAGE)
        dry_run = "--dry-run" in flags
        shared = "--local" in flags ? false : "--shared" in flags ? true : nothing
        result = init_repo!(; shared, dry_run,expected)
        label = dry_run ? "Plan $(result.action)" :
            get((;enable="Enabled locally",create="Created",append="Added shared settings",unchanged="Already configured"),result.action,"Ramure")
        println(io,label," ",result.path)
        dry_run && println(io,"Review ",result.pin)
        hasproperty(result,:reason) && println(io,"Shared settings deferred. ",result.reason)
    elseif args == ["--version"]
        println(io, "ramure ", CLI_VERSION)
    elseif first(args) == "docs" && length(args) <= 2
        pages = documentation_pages()
        if length(args) == 1
            println(io,"Documentation ",first(pages).head)
            foreach(p -> println(io,p.path,"  ",p.title),pages)
        else
            index = findfirst(p -> p.path == args[2],pages)
            isnothing(index) && invalid("Unknown documentation page")
            print(io,pages[index].source)
        end
    elseif first(args) == "test" || (length(args) >= 2 && args[1:2] == ["plan","test"])
        return battery_cli(args, io)
    elseif length(args) >= 3 && args[1:2] == ["new", "script"]
        println(io, create_target!(args[3]; extras=args[4:end]))
    elseif length(args) >= 2 && first(args) == "run"
        if args[2] == "--session"
            length(args) >= 4 || invalid(USAGE)
            context = session_context(args[3])
            run_target(args[4]; context..., args=args[5:end])
        else
            run_target(args[2]; args=args[3:end])
        end
    elseif length(args) in (3,5) && args[1:2] == ["resolve","--session"]
        length(args) == 5 && args[4] != "--from" && invalid(USAGE)
        println(io, resolve_session!(args[3]; from=length(args) == 5 ? args[5] : nothing))
    elseif length(args) == 4 && args[1:3] == ["status","julia","--session"]
        context = session_context(args[4])
        println(io, "Project ", context.root)
        for row in session_local_sources(args[4],get(ENV,"RAMURE_WORKSPACE",inspect_repo().root))
            println(io,"Local dependency ",row.name," ",row.id," ",row.path," ",row.head)
        end
        report = session_status(context.session)
        println(io,"Workspace ",report.state," ",something(report.manifest,""))
        for (uuid,source) in sort!(collect(report.sources); by=first)
            println(io, uuid, " ", source)
        end
        isempty(report.problems) || invalid(join(report.problems,"\n"))
    elseif args == ["fetch"] || args == ["plan","sync"] || (length(args) == 3 && args[1:2] == ["sync","--expect"])
        plan = first(args) == "fetch" ? fetch_updates!() : first(args) == "sync" ? sync_branch!(;expected=args[3]) : sync_status()
        println(io,plan.state," ",plan.branch," ",plan.upstream," ahead=",plan.ahead," behind=",plan.behind)
        plan.environment && println(io,"Julia environment files differ")
        for path in plan.environment_files
            println(io,"  ",escape_string(path))
        end
        plan.state == :behind && println(io,"Review ",plan.pin)
    elseif length(args) == 4 && first(args) == "qualify"
        println(io,qualify!(args[2],args[3],args[4]))
    elseif length(args) in (2,3) && first(args) == "qualification"
        manifest = julia_status().manifest
        isnothing(manifest) && invalid("No manifest selected")
        catalogue = length(args) == 3 ? TOML.parsefile(args[3]) : nothing
        project = joinpath(realpath(pwd()),"Project.toml")
        result = qualification_status(read(manifest),catalogue;profile=args[2],
            project=dirname(manifest) == dirname(project) ? read(project) : nothing,root=dirname(project))
        println(io,result.state," ",result.digest," ",something(result.evidence,""))
        return result.state === :matched ? 0 : 1
    elseif args == ["doctor"]
        diagnosis = doctor()
        println(io,"Julia environment: ",diagnosis.state)
        println(io,"Manifest: ",something(diagnosis.manifest,"(none)"))
        foreach(problem -> println(io,"  ",problem),diagnosis.problems)
        return diagnosis.state == :consistent ? 0 : 1
    elseif args == ["status"]
        print_repo_status(io)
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
        args == ["check", "--ci"] && check_julia(p.root)
        println(io, "Project settings valid")
        if args == ["status", "julia"]
            report = julia_status(p.root)
            println(io, "Manifest ", something(report.manifest, "(unresolved)"))
            for row in report.entries
                println(io, row.name, " ", row.uuid, " ", row.source,
                        " locked=", something(row.locked, "-"),
                        " path=", something(row.path, "-"),
                        " checkout=", something(row.actual, "-"),
                        " state=", row.state)
            end
        end
    elseif length(args) == 4 && args[1] == "checkout" && Set(args[3:4]) == Set(["--dry-run","--isolated"])
        members = feature_members(args[2])
        rows = open_session!(args[2], members; dry_run=true)
        session = session_for(args[2], members, session_parent())
        for (row,(path,_)) in zip(rows,session.members)
            println(io, row.action, " ", path, " ", row.branch, " ", row.tip)
        end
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
    elseif length(args) == 5 && args[1:2] == ["resume","publication"] && args[4] == "--expect"
        resume_publication!(args[3];expected=args[5])
        println(io, "Completed local publication for ",args[3])
    elseif length(args) == 3 && args[1:2] == ["plan","adopt"]
        review = adoption_review(args[3])
        for row in review.rows
            println(io,row["root"]," ",row["dev"]," ",row["candidate"]," = ",
                    row["base"]," + ",row["branch"]," ",row["tip"])
        end
        println(io,"Review ",review.pin)
    elseif length(args) == 5 && args[1] == "adopt" && args[3:4] == ["--test","--expect"]
        adopt_integration!(args[2];expected=args[5],validate=test_candidates)
        println(io,"Recorded local integration for ",args[2])
    elseif length(args) in (3,4,5) && args[1:2] == ["plan","integrate"]
        name = args[3]
        flags = args[4:end]
        local_ahead = !isempty(flags) && last(flags) == "--local-ahead"
        local_ahead && pop!(flags)
        isempty(flags) || flags == ["--isolated"] || invalid(USAGE)
        group = isempty(flags) ? feature_members(name) : session_context(name).session.members
        review = integration_review(name,group;local_ahead)
        for row in review.rows
            local_ahead && println(io,"Local only · origin/",row["dev"]," ",row["remote_base"])
            println(io,row["root"]," ",row["dev"]," ",row["base"]," <- ",row["branch"]," ",row["tip"])
        end
        println(io,"Review ",review.pin)
    elseif length(args) >= 4 && args[1] in ("integrate","resume") && args[end-1] == "--expect"
        name = args[2]
        flags = args[3:end-2]
        testing = args[1] == "integrate"
        local_ahead = testing && !isempty(flags) && last(flags) == "--local-ahead"
        local_ahead && pop!(flags)
        required = testing ? ["--test"] : String[]
        isolated = flags == [required; "--isolated"]
        isolated || flags == required || invalid(USAGE)
        group = isolated ? session_context(name).session.members : feature_members(name)
        if testing
            integrate!(name,group;validate=test_candidates,expected=args[end],local_ahead)
        else
            resume!(name,group;expected=args[end])
        end
        println(io,"Completed ",name)
    elseif length(args) in (4,5) && args[1:2] == ["plan","push"]
        length(args) == 4 || args[5] == "--isolated" || invalid(USAGE)
        review = push_review(args[4],Symbol(args[3]);isolated=length(args)==5)
        for row in review.rows
            println(io,row.state," ",row.path," -> ",row.destination," ",join((ref * "@" * (isempty(old) ? "new" : old) for (ref,old) in row.updates),", ")," -> ",row.candidate)
        end
        println(io,"Push review ",review.pin)
    elseif length(args) in (5,6) && args[1] == "push" && args[end-1] == "--expect"
        length(args) == 5 || args[4] == "--isolated" || invalid(USAGE)
        result = push_group!(args[3],Symbol(args[2]);isolated=length(args)==6,expected=args[end])
        println(io,"Verified ",length(result.rows)," remote repositories")
    elseif length(args) == 2 && args[1] == "resume"
        resume!(args[2])
        println(io, "Completed ", args[2])
    elseif length(args) >= 2 && args[1:2] == ["plan", "checkout"]
        length(args) >= 3 || invalid("Missing feature")
        for r in plan_checkout(args[3], arguments(args, 4))
            println(io, r.action, " ", r.branch, " ", r.root, " base=", r.base, " tip=", r.tip)
        end
    elseif length(args) >= 3 && args[3] == "--test" && first(args) == "publish"
        flags = args[4:end]
        mode = if !isempty(flags) && first(flags) in ("--product-tags","--all-tags")
            popfirst!(flags) == "--all-tags" ? :local : :product
        else
            :registry
        end
        isempty(flags) || (length(flags)==2 && first(flags)=="--expect") || invalid(USAGE)
        expected = isempty(flags) ? release_pin(args[2],release_matrix(args[2]);tag_mode=mode) : last(flags)
        println(io, "Publication pin ", expected)
        flush(io)
        publish!(args[2]; validate=test_candidates, tag_mode=mode, expected)
        println(io, "Completed local publication for ", args[2])
    elseif length(args) == 3 && args[3] == "--test" && first(args) == "integrate"
        integrate!(args[2]; validate=test_candidates)
        println(io, "Completed local ", first(args), " for ", args[2])
    elseif length(args) == 5 && args[1:2] == ["release", "set"]
        set_release!(get(ENV, "RAMURE_WORKSPACE", pwd()), args[3], args[4], args[5])
    elseif length(args) == 3 && args[1:2] in (["plan", "publish"], ["release", "check"])
        rows = release_matrix(args[3])
        for row in rows
            println(io, row.name, " ", row.previous, " -> ", row.proposed, " ", row.action)
            for tag in member_tags(row)
                println(io,"  --all-tags: ",tag)
            end
            for msg in row.blockers
                println(io, "  ! ", msg)
            end
        end
        first(args) == "release" && release_check(rows)
        println(io, "registry pin ", release_pin(args[3],rows))
        println(io, "product pin ", release_pin(args[3],rows; tag_mode=:product))
        println(io, "all-tags pin ", release_pin(args[3],rows; tag_mode=:local))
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

# Base.showerror for a failed Cmd can serialize the entire inherited environment.
# The child's own stderr already carries its diagnostics.
function cli_diagnostic(e::ProcessFailedException)
    codes = [p.termsignal == 0 ? "exit $(p.exitcode)" : "signal $(p.termsignal)" for p in e.procs]
    return "Child process failed (" * join(codes, ", ") * ")"
end
cli_diagnostic(e::Base.IOError) = "I/O operation failed (code $(e.code))"
cli_diagnostic(e) = sprint(showerror,e)

"""Command line entry point. Returns zero on success and one on invalid input."""
function @main(args::Vector{String})
    try
        return cli(args, Core.stdout)
    catch e
        e isa InterruptException && rethrow()
        println(stderr, "ramure: ", cli_diagnostic(e))
        return 1
    end
end

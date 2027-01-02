const INTENT_USAGE = """
Intent commands (write actions require --expect PIN or explicit TTY approval):
ramure status [NAME] [--offline] [--json]
ramure diff [NAME] [--offline] [--json]
ramure history [NAME] [--offline] [--json]
ramure commit [-m MESSAGE] [--dry-run | --expect PIN] [--json]
ramure checkout --name NAME [--dry-run | --expect PIN] [--offline] [--json]
ramure integrate [NAME] [--dry-run | --expect PIN] [--offline] [--json]
ramure push [NAME] [--dry-run | --expect PIN] [--json]
ramure pull [NAME] [--dry-run | --expect PIN] [--json]
ramure release [NAME] [--set PACKAGE=CHANGE ...] [--dry-run] [--json]
ramure prepare [NAME] [--set PACKAGE=CHANGE ...] [--dry-run | --expect PIN] [--json]
ramure publish [NAME] [--local] [--wait] [--dry-run | --expect PIN] [--json]
ramure publish --family PATCH_FAMILY [--local] [--dry-run | --expect PIN] [--json]
ramure resume [--name NAME] [--local] [--dry-run | --expect PIN] [--json]
ramure maintenance FAMILY [--dry-run | --expect PIN] [--json]
ramure hotfix NAME FAMILY [--dry-run | --expect PIN] [--json]
ramure fix NAME [--dry-run | --expect PIN] [--json]
ramure bugfix NAME [--dry-run | --expect PIN] [--json]
ramure work NAME [--dry-run | --expect PIN] [--json]
ramure propagate SOURCE TARGET... [--dry-run | --expect PIN] [--json]
ramure add PATH... [--dry-run | --expect PIN] [--json]
ramure unstage PATH... [--dry-run | --expect PIN] [--json]
ramure branch [--json]
ramure worktree [--json]
ramure switch BRANCH [--dry-run | --expect PIN] [--json]
ramure remote [--json]
ramure remote add NAME URL [--dry-run | --expect PIN] [--json]
ramure remote set-url NAME URL [--dry-run | --expect PIN] [--json]
ramure remote remove NAME [--dry-run | --expect PIN] [--json]
ramure identity [NAME EMAIL] [--dry-run | --expect PIN] [--json]
ramure push --branch BRANCH [--dry-run | --expect PIN] [--json]
ramure init [--dry-run | --expect PIN] [--json]
ramure clone URL DEST [--dry-run | --expect PIN] [--json]
ramure uninit [--dry-run | --expect PIN] [--json]

Common options: --root PATH, --name NAME, --offline, --local, --json,
--dry-run, and --expect PIN. Release and prepare accept repeated
--set PACKAGE=CHANGE (or --choice PACKAGE=CHANGE). Publish accepts
--family FAMILY and --tag-mode auto|registry|product|local. Propagate
accepts repeated --target TARGET. Add and unstage take one or more
repository-relative paths (dot selects the whole repository), switch takes
one local branch, and branch, worktree, remote or identity without
arguments are read-only listings. Clone and push --branch contact a
remote. Init on this path plans a fresh repository outside one; inside an
existing repository init keeps the legacy handler. On a TTY, ambiguous
names and release/prepare version choices prompt before approval.
Distinct legacy v0.2 forms stay with the original handler; plain status
uses this report."""

const _INTENT_CLI_ACTIONS = (:status, :diff, :history, :commit, :checkout,
    :integrate, :push, :pull, :release, :prepare, :publish, :resume,
    :maintenance, :hotfix, :fix, :bugfix, :work, :propagate, :add, :unstage,
    :branch, :worktree, :switch, :remote, :clone, :uninit, :identity)
# Repository actions review one local checkout. init is routed by the legacy
# handler and push_branch is spelled push --branch, so neither leads a verb.
const _INTENT_CLI_REPOSITORY = (:add, :unstage, :branch, :worktree, :switch,
    :remote, :push_branch, :init, :clone, :uninit, :identity)
const _INTENT_CLI_READ_ONLY = (:status, :diff, :history, :release)
const _INTENT_CLI_NAMED = (:status, :diff, :history, :commit, :checkout,
    :integrate, :push, :pull, :release, :prepare, :publish, :resume)
const _INTENT_CLI_LINE = (:maintenance, :hotfix, :fix, :bugfix, :work, :propagate)
const _INTENT_CLI_VOLATILE = ("state", "status", "local", "integration_push",
    "progress", "complete", "completed", "pending", "summary", "pin", "action", "external")

Base.@kwdef mutable struct _IntentCliRequest
    action::Symbol
    root::String = get(ENV, "RAMURE_WORKSPACE", pwd())
    name::String = ""
    message::String = ""
    family::String = ""
    targets::Vector{String} = String[]
    arguments::Vector{String} = String[]
    offline::Bool = false
    local_only::Bool = false
    choices::Dict{String,String} = Dict{String,String}()
    tag_mode::Symbol = :auto
    expected::String = ""
    dry_run::Bool = false
    json::Bool = false
    wait::Bool = false
    help::Bool = false
    message_set::Bool = false
end

_intent_cli_invalid(message="Invalid intent arguments") = throw(ArgumentError(message))

function _intent_cli_strings(args)
    args isa AbstractVector || return nothing
    all(arg -> arg isa AbstractString, args) || return nothing
    return String[String(arg) for arg in args]
end

function _intent_cli_legacy_checkout(args)
    length(args) in 2:4 || return false
    startswith(args[2], "-") && return false
    flags = args[3:end]
    return allunique(flags) && all(flag -> flag in ("--isolated", "--dry-run"), flags)
end

function _intent_cli_legacy_integrate(args)
    length(args) >= 3 || return false
    startswith(args[2], "-") && return false
    length(args) == 3 && return args[3] == "--test"
    args[end-1] == "--expect" || return false
    flags = args[3:end-2]
    if !isempty(flags) && last(flags) == "--local-ahead"
        flags = flags[1:end-1]
    end
    return flags == ["--test"] || flags == ["--test", "--isolated"]
end

function _intent_cli_legacy_publish(args)
    length(args) >= 3 || return false
    startswith(args[2], "-") && return false
    args[3] == "--test" || return false
    flags = args[4:end]
    if !isempty(flags) && first(flags) in ("--product-tags", "--all-tags")
        flags = flags[2:end]
    end
    return isempty(flags) || (length(flags) == 2 && first(flags) == "--expect")
end

function _intent_cli_legacy_push(args)
    length(args) in (5, 6) || return false
    args[2] in ("dev", "integrate", "publish") || return false
    startswith(args[3], "-") && return false
    args[end-1] == "--expect" || return false
    return length(args) == 5 || args[4] == "--isolated"
end

function _intent_cli_legacy_resume(args)
    length(args) == 2 && return !startswith(args[2], "-")
    if length(args) == 5 && args[2] == "publication" && args[4] == "--expect"
        return !startswith(args[3], "-")
    end
    length(args) in (4, 5) || return false
    startswith(args[2], "-") && return false
    args[end-1] == "--expect" || return false
    flags = args[3:end-2]
    return isempty(flags) || flags == ["--isolated"]
end

function _intent_cli_legacy_release(args)
    return (length(args) == 5 && args[2] == "set") ||
           (length(args) == 3 && args[2] == "check")
end

"""Return true only for the shared intent path, not an exact legacy v0.2 form."""
function is_intent_command(args)::Bool
    tokens = _intent_cli_strings(args)
    (isnothing(tokens) || isempty(tokens)) && return false
    isempty(tokens) && return false
    action = first(tokens)
    action == "plan" && return false
    length(tokens) == 2 && action == "checkout" && last(tokens) in ("--help", "-h") && return false
    if action == "status"
        return length(tokens) == 1 || tokens[2] != "julia"
    end
    action == "checkout" && return !_intent_cli_legacy_checkout(tokens)
    action == "integrate" && return !_intent_cli_legacy_integrate(tokens)
    action == "publish" && return !_intent_cli_legacy_publish(tokens)
    action == "push" && return !_intent_cli_legacy_push(tokens)
    action == "resume" && return !_intent_cli_legacy_resume(tokens)
    action == "release" && return !_intent_cli_legacy_release(tokens)
    return Symbol(action) in _INTENT_CLI_ACTIONS
end

function _intent_cli_assignment(value)
    occursin("=", value) || _intent_cli_invalid("Expected PACKAGE=CHANGE")
    parts = split(value, "="; limit=2)
    key, choice = String(parts[1]), String(parts[2])
    if isempty(key) || isempty(choice) || occursin('\0', key * choice)
        _intent_cli_invalid("Expected PACKAGE=CHANGE")
    end
    return key => choice
end

function _intent_cli_parse(args)
    tokens = _intent_cli_strings(args)
    (isnothing(tokens) || isempty(tokens)) && _intent_cli_invalid()
    isempty(tokens) && _intent_cli_invalid()
    action = Symbol(first(tokens))
    (action in _INTENT_CLI_ACTIONS || action === :init) ||
        _intent_cli_invalid("Unknown intent action")
    req = _IntentCliRequest(action=action)
    positional = String[]
    seen = Set{String}()
    branch = ""
    function mark(key)
        key in seen && _intent_cli_invalid("Repeated intent option")
        push!(seen, key)
        return nothing
    end
    i = 2
    function value(inline)
        isnothing(inline) || return inline
        i == length(tokens) && _intent_cli_invalid("Missing intent option value")
        i += 1
        return tokens[i]
    end
    function boolean(inline)
        isnothing(inline) || _intent_cli_invalid("Intent flag does not take a value")
        return nothing
    end
    while i <= length(tokens)
        token = tokens[i]
        if token == "--"
            append!(positional, tokens[i+1:end])
            break
        end
        option, inline = token, nothing
        if startswith(token, "--") && occursin("=", token)
            parts = split(token, "="; limit=2)
            option, inline = String(parts[1]), String(parts[2])
        elseif startswith(token, "-m") && length(token) > 2
            option, inline = "-m", token[3:end]
        end
        if option in ("--help", "-h")
            boolean(inline); mark("help"); req.help = true
        elseif option == "--json"
            boolean(inline); mark("json"); req.json = true
        elseif option == "--dry-run"
            boolean(inline); mark("dry_run"); req.dry_run = true
        elseif option == "--offline"
            boolean(inline); mark("offline"); req.offline = true
        elseif option == "--local"
            boolean(inline); mark("local"); req.local_only = true
        elseif option == "--wait"
            boolean(inline); mark("wait"); req.wait = true
        elseif option == "--expect"
            mark("expect"); req.expected = value(inline)
            isempty(req.expected) && _intent_cli_invalid("Empty expected pin")
        elseif option == "--root"
            mark("root"); req.root = value(inline)
        elseif option == "--name"
            mark("name"); req.name = value(inline)
        elseif option == "--branch"
            mark("branch"); branch = value(inline)
            isempty(branch) && _intent_cli_invalid("Empty branch name")
        elseif option == "--family"
            mark("family"); req.family = value(inline)
        elseif option in ("--message", "-m")
            mark("message"); req.message = value(inline); req.message_set = true
        elseif option == "--target"
            push!(req.targets, value(inline))
        elseif option in ("--set", "--choice")
            pair = _intent_cli_assignment(value(inline))
            haskey(req.choices, first(pair)) && _intent_cli_invalid("Repeated release choice")
            req.choices[first(pair)] = last(pair)
        elseif option == "--tag-mode"
            mark("tag_mode")
            mode = value(inline)
            mode in ("auto", "registry", "product", "local") || _intent_cli_invalid("Unknown tag policy")
            req.tag_mode = Symbol(mode)
        elseif option == "--product-tags"
            boolean(inline); mark("tag_mode"); req.tag_mode = :product
        elseif option == "--all-tags"
            boolean(inline); mark("tag_mode"); req.tag_mode = :local
        elseif option == "--registry-tags"
            boolean(inline); mark("tag_mode"); req.tag_mode = :registry
        elseif startswith(option, "-")
            _intent_cli_invalid("Unknown intent option")
        else
            push!(positional, token)
        end
        i += 1
    end
    req.help && return req
    if action === :release && !isempty(positional) && first(positional) in ("check", "set")
        if first(positional) == "check"
            length(positional) == 2 || _intent_cli_invalid()
            req.name = positional[2]
            req.dry_run = true
            empty!(positional)
        else
            length(positional) == 4 || _intent_cli_invalid()
            req.action = :prepare
            action = :prepare
            req.name = positional[2]
            haskey(req.choices, positional[3]) && _intent_cli_invalid("Repeated release choice")
            req.choices[positional[3]] = positional[4]
            empty!(positional)
        end
    end
    if action === :commit
        if !isempty(positional)
            req.message_set && _intent_cli_invalid("Repeated commit message")
            req.message = join(positional, " ")
            req.message_set = true
        end
    elseif action === :propagate
        if !isempty(positional)
            if isempty(req.name)
                req.name = first(positional)
                positional = positional[2:end]
            end
            prepend!(req.targets, positional)
        end
    elseif action === :hotfix
        length(positional) <= 2 || _intent_cli_invalid()
        if !isempty(positional)
            isempty(req.name) || _intent_cli_invalid("Repeated intent name")
            req.name = first(positional)
        end
        if length(positional) == 2
            isempty(req.family) || _intent_cli_invalid("Repeated intent family")
            req.family = positional[2]
        end
    elseif action === :publish
        length(positional) <= 2 || _intent_cli_invalid()
        if !isempty(positional)
            isempty(req.name) || _intent_cli_invalid("Repeated intent name")
            req.name = first(positional)
        end
        if length(positional) == 2
            isempty(req.family) || _intent_cli_invalid("Repeated intent family")
            req.family = positional[2]
        end
    elseif action === :push && !isempty(branch)
        isempty(positional) || _intent_cli_invalid("Push --branch takes no positional name")
        isempty(req.name) || _intent_cli_invalid("Name is not valid for this action")
        req.action = :push_branch
        action = :push_branch
        req.arguments = [branch]
    elseif action === :push && length(positional) > 1 && first(positional) in ("dev", "integrate", "publish")
        _intent_cli_invalid("Legacy push modes use the original command handler")
    elseif action in (:add, :unstage)
        isempty(positional) && _intent_cli_invalid("Expected at least one repository path")
        isempty(req.name) || _intent_cli_invalid("Name is not valid for this action")
        req.arguments = copy(positional)
    elseif action in (:branch, :worktree, :uninit, :init)
        isempty(positional) || _intent_cli_invalid("Unexpected positional arguments")
        isempty(req.name) || _intent_cli_invalid("Name is not valid for this action")
    elseif action === :switch
        length(positional) == 1 || _intent_cli_invalid("Expected exactly one branch name")
        isempty(req.name) || _intent_cli_invalid("Name is not valid for this action")
        req.arguments = copy(positional)
    elseif action === :remote
        isempty(req.name) || _intent_cli_invalid("Name is not valid for this action")
        if isempty(positional)
            req.arguments = String[]
        elseif first(positional) in ("add", "set-url")
            length(positional) == 3 ||
                _intent_cli_invalid("Expected NAME URL after remote " * first(positional))
            req.arguments = copy(positional)
        elseif first(positional) == "remove"
            length(positional) == 2 || _intent_cli_invalid("Expected NAME after remote remove")
            req.arguments = copy(positional)
        else
            _intent_cli_invalid("Unknown remote action")
        end
    elseif action === :clone
        length(positional) == 2 || _intent_cli_invalid("Expected clone URL DEST")
        isempty(req.name) || _intent_cli_invalid("Name is not valid for this action")
        req.arguments = copy(positional)
    elseif action === :identity
        length(positional) in (0, 2) || _intent_cli_invalid("Expected identity [NAME EMAIL]")
        isempty(req.name) || _intent_cli_invalid("Name is not valid for this action")
        req.arguments = copy(positional)
    else
        length(positional) <= 1 || _intent_cli_invalid()
        if !isempty(positional)
            isempty(req.name) || _intent_cli_invalid("Repeated intent name")
            req.name = first(positional)
        end
    end
    for (key, item) in (("root", req.root), ("name", req.name), ("family", req.family),
                        ("expect", req.expected))
        occursin(r"[[:cntrl:]]", item) && _intent_cli_invalid("Invalid control character in " * key)
    end
    all(target -> !isempty(target) && !occursin(r"[[:cntrl:]]", target), req.targets) ||
        _intent_cli_invalid("Invalid intent target")
    all(argument -> !isempty(argument) && !occursin(r"[[:cntrl:]]", argument), req.arguments) ||
        _intent_cli_invalid("Invalid intent argument")
    action in _INTENT_CLI_REPOSITORY && !isempty(req.name) &&
        _intent_cli_invalid("Name is not valid for this action")
    action in _INTENT_CLI_REPOSITORY && req.local_only &&
        _intent_cli_invalid("Local option is not valid for this action")
    !isempty(branch) && action !== :push_branch &&
        _intent_cli_invalid("Branch option is only valid for push")
    allunique(req.targets) || _intent_cli_invalid("Repeated intent target")
    all(pair -> !occursin(r"[[:cntrl:]]", first(pair) * last(pair)), req.choices) ||
        _intent_cli_invalid("Invalid release choice")
    isempty(req.root) && _intent_cli_invalid("Empty intent root")
    occursin('\0', req.message) && _intent_cli_invalid("Invalid commit message")
    req.message_set && action !== :commit && _intent_cli_invalid("Message is only valid for commit")
    !isempty(req.targets) && action !== :propagate && _intent_cli_invalid("Targets are only valid for propagate")
    !isempty(req.choices) && !(action in (:release, :prepare)) &&
        _intent_cli_invalid("Version choices are only valid for release or prepare")
    !isempty(req.family) && !(action in (:publish, :hotfix)) &&
        _intent_cli_invalid("Family is not valid for this action")
    req.tag_mode !== :auto && !(action in (:publish, :release, :resume)) &&
        _intent_cli_invalid("Tag policy is not valid for this action")
    req.dry_run && !isempty(req.expected) && _intent_cli_invalid("Choose either dry-run or expected pin")
    req.wait && action !== :publish && _intent_cli_invalid("Wait is only valid for publish")
    req.wait && (req.dry_run || !isempty(req.family)) &&
        _intent_cli_invalid("Wait requires a regular publishing plan")
    return req
end

function _intent_cli_plan(req)
    return intent_plan(req.action; root=req.root, name=req.name, message=req.message,
        family=req.family, arguments=copy(req.arguments), targets=copy(req.targets),
        offline=req.offline, local_only=req.local_only,
        choices=Dict{String,String}(req.choices), tag_mode=req.tag_mode)
end

function _intent_cli_public_summary(plan)
    raw = intent_summary(plan)
    raw isa AbstractDict || _intent_cli_invalid("Invalid intent summary")
    required = ("schema", "action", "name", "root", "pin", "rows", "steps", "external")
    all(key -> haskey(raw, key), required) || _intent_cli_invalid("Incomplete intent summary")
    raw["rows"] isa AbstractVector && raw["steps"] isa AbstractVector ||
        _intent_cli_invalid("Invalid intent summary collections")
    raw["external"] isa Bool || _intent_cli_invalid("Invalid external marker")
    raw["schema"] isa Integer || _intent_cli_invalid("Invalid intent schema")
    rows = Dict{String,String}[]
    for row in raw["rows"]
        row isa AbstractDict || _intent_cli_invalid("Invalid intent row")
        projected = Dict{String,String}()
        for (key, value) in row
            (key isa AbstractString || key isa Symbol) && value isa AbstractString ||
                _intent_cli_invalid("Invalid intent row field")
            projected[String(key)] = String(value)
        end
        push!(rows, projected)
    end
    steps = String[]
    for step in raw["steps"]
        step isa AbstractString || _intent_cli_invalid("Invalid intent step")
        push!(steps, String(step))
    end
    for key in ("action", "name", "root", "pin")
        raw[key] isa AbstractString || raw[key] isa Symbol ||
            _intent_cli_invalid("Invalid intent summary field")
    end
    return Dict{String,Any}("schema"=>Int(raw["schema"]),
        "action"=>String(raw["action"]), "name"=>String(raw["name"]),
        "root"=>String(raw["root"]), "pin"=>String(raw["pin"]), "rows"=>rows,
        "steps"=>steps, "external"=>raw["external"])
end

function _intent_cli_utf8_sequence(bytes, index)
    first = Int(bytes[index])
    remaining = length(bytes) - index
    function continuation(offset)
        return 0x80 <= Int(bytes[index+offset]) <= 0xbf
    end
    if 0xc2 <= first <= 0xdf
        remaining >= 1 && continuation(1) && return 2
    elseif 0xe0 <= first <= 0xef
        if remaining >= 2 && continuation(1) && continuation(2)
            second = Int(bytes[index+1])
            (first != 0xe0 || second >= 0xa0) && (first != 0xed || second <= 0x9f) && return 3
        end
    elseif 0xf0 <= first <= 0xf4
        if remaining >= 3 && continuation(1) && continuation(2) && continuation(3)
            second = Int(bytes[index+1])
            (first != 0xf0 || second >= 0x90) && (first != 0xf4 || second <= 0x8f) && return 4
        end
    end
    return 0
end

function _intent_cli_json_string(value::AbstractString)
    bytes = codeunits(value)
    io = IOBuffer()
    hex = "0123456789abcdef"
    print(io, '"')
    i = 1
    while i <= length(bytes)
        byte = Int(bytes[i])
        if byte == 0x22
            print(io, "\\\"")
        elseif byte == 0x5c
            print(io, "\\\\")
        elseif byte == 0x08
            print(io, "\\b")
        elseif byte == 0x09
            print(io, "\\t")
        elseif byte == 0x0a
            print(io, "\\n")
        elseif byte == 0x0c
            print(io, "\\f")
        elseif byte == 0x0d
            print(io, "\\r")
        elseif byte < 0x20 || byte == 0x7f
            print(io, "\\u00", hex[(byte >> 4) + 1], hex[(byte & 0x0f) + 1])
        elseif byte < 0x80
            write(io, bytes[i])
        else
            count = _intent_cli_utf8_sequence(bytes, i)
            if count == 0
                print(io, "\\ufffd")
            else
                for offset in 0:count-1
                    write(io, bytes[i+offset])
                end
                i += count
                continue
            end
        end
        i += 1
    end
    print(io, '"')
    return String(take!(io))
end

function _intent_cli_json_write(io, value)
    if value === nothing
        print(io, "null")
    elseif value isa Bool
        print(io, value ? "true" : "false")
    elseif value isa AbstractString
        print(io, _intent_cli_json_string(value))
    elseif value isa Symbol
        print(io, _intent_cli_json_string(string(value)))
    elseif value isa Integer
        print(io, string(value))
    elseif value isa AbstractFloat
        isfinite(value) || _intent_cli_invalid("Non-finite JSON number")
        print(io, string(value))
    elseif value isa AbstractDict
        all(key -> key isa AbstractString || key isa Symbol || key isa Integer, keys(value)) ||
            _intent_cli_invalid("Unsupported JSON key")
        items = [(string(key), item) for (key, item) in value]
        sort!(items; by=first)
        allunique(first.(items)) || _intent_cli_invalid("Duplicate JSON key")
        print(io, '{')
        for (index, (key, item)) in enumerate(items)
            index == 1 || print(io, ',')
            print(io, _intent_cli_json_string(key), ':')
            _intent_cli_json_write(io, item)
        end
        print(io, '}')
    elseif value isa AbstractVector || value isa Tuple
        print(io, '[')
        for (index, item) in enumerate(value)
            index == 1 || print(io, ',')
            _intent_cli_json_write(io, item)
        end
        print(io, ']')
    else
        _intent_cli_invalid("Unsupported JSON value")
    end
    return nothing
end

_intent_cli_json(value) = sprint(_intent_cli_json_write, value)
_intent_cli_human(value) = escape_string(string(value))

function _intent_cli_show(req, summary, io, interactive)
    req.json && !interactive && return nothing
    out = req.json ? stderr : io
    println(out, "Intent ", _intent_cli_human(summary["action"]),
        isempty(summary["name"]) ? "" : " " * _intent_cli_human(summary["name"]))
    for step in summary["steps"]
        println(out, "  Step: ", _intent_cli_human(step))
    end
    for (index, row) in enumerate(summary["rows"])
        println(out, "  Row ", index, ':')
        for key in sort!(collect(keys(row)))
            println(out, "    ", _intent_cli_human(key), " = ", _intent_cli_human(row[key]))
        end
    end
    summary["external"] && println(out, "  External action: explicit approval required")
    println(out, "Review ", _intent_cli_human(summary["pin"]))
    flush(out)
    return nothing
end

_intent_cli_prompt_io(req, io) = req.json ? stderr : io

function _intent_cli_read(input)
    try
        return readline(input)
    catch err
        err isa EOFError || rethrow()
        return ""
    end
end

function _intent_cli_ask(req, io, input, label)
    out = _intent_cli_prompt_io(req, io)
    print(out, _intent_cli_human(label), ' ')
    flush(out)
    return _intent_cli_read(input)
end

function _intent_cli_menu(req, io, input, label, options; empty_label="Choose (empty cancels):")
    out = _intent_cli_prompt_io(req, io)
    println(out, _intent_cli_human(label))
    for (index, option) in enumerate(options)
        println(out, "  ", index, ") ", _intent_cli_human(option))
    end
    answer = strip(_intent_cli_ask(req, io, input, empty_label))
    isempty(answer) && return nothing
    index = tryparse(Int, answer)
    if !isnothing(index)
        1 <= index <= length(options) || _intent_cli_invalid("Invalid interactive choice")
        return options[index]
    end
    answer in options && return answer
    _intent_cli_invalid("Invalid interactive choice")
end

function _intent_cli_names(root)
    try
        return sort!(unique(String[name for name in intent_names(root)]))
    catch err
        err isa InterruptException && rethrow()
        return String[]
    end
end

function _intent_cli_complete(req, io, input, interactive)
    if interactive && isempty(req.name) && req.action in _INTENT_CLI_NAMED &&
            !(req.action === :publish && !isempty(req.family))
        names = _intent_cli_names(req.root)
        if length(names) > 1
            chosen = _intent_cli_menu(req, io, input, "Select a feature:", names)
            isnothing(chosen) && return false
            req.name = chosen
        end
    end
    if interactive && req.action === :commit && isempty(strip(req.message))
        req.message = _intent_cli_ask(req, io, input, "Commit message:")
        req.message_set = true
    end
    if interactive && isempty(req.name) &&
            (req.action in _INTENT_CLI_LINE || req.action === :checkout)
        answer = strip(_intent_cli_ask(req, io, input, "Exact name:"))
        isempty(answer) && return false
        req.name = answer
    end
    if interactive && req.action === :hotfix && isempty(req.family)
        answer = strip(_intent_cli_ask(req, io, input, "Exact hotfix family:"))
        isempty(answer) && return false
        req.family = answer
    end
    if interactive && req.action === :propagate && isempty(req.targets)
        answer = strip(_intent_cli_ask(req, io, input, "Comma-separated targets:"))
        isempty(answer) && return false
        append!(req.targets, map(strip, split(answer, ',')))
    end
    req.action === :commit && isempty(strip(req.message)) &&
        _intent_cli_invalid("Commit message required")
    req.action === :checkout && isempty(req.name) && _intent_cli_invalid("Feature name required")
    req.action in _INTENT_CLI_LINE && isempty(req.name) && _intent_cli_invalid("Name required")
    req.action === :hotfix && isempty(req.family) && _intent_cli_invalid("Hotfix family required")
    req.action === :propagate && isempty(req.targets) && _intent_cli_invalid("Propagation targets required")
    allunique(req.targets) && all(target -> !isempty(target), req.targets) ||
        _intent_cli_invalid("Invalid propagation targets")
    req.action in (:add, :unstage) && isempty(req.arguments) &&
        _intent_cli_invalid("Repository paths required")
    req.action in (:switch, :push_branch) && length(req.arguments) != 1 &&
        _intent_cli_invalid("Branch name required")
    req.action === :clone && length(req.arguments) != 2 &&
        _intent_cli_invalid("Clone URL and destination required")
    req.action === :identity && !(length(req.arguments) in (0, 2)) &&
        _intent_cli_invalid("Identity takes NAME EMAIL")
    return true
end

function _intent_cli_edit_versions(req, plan, io, input)
    summary = _intent_cli_public_summary(plan)
    keys = String[]
    editable = Dict{String,Dict{String,String}}()
    for row in summary["rows"]
        key = ""
        for candidate in ("project", "name", "package", "deliverable")
            if haskey(row, candidate) && !isempty(row[candidate])
                key = row[candidate]
                break
            end
        end
        if !isempty(key) && !(key in keys)
            push!(keys, key)
            editable[key] = row
        end
    end
    isempty(keys) && _intent_cli_invalid("No editable version rows")
    before = Dict{String,String}(req.choices)
    options = ["keep", "prepared", "patch", "minor", "major", "feature", "fix", "breaking", "none", "exact"]
    for key in keys
        row = editable[key]
        current = get(row, "change", get(row, "choice", get(row, "action",
            get(row, "version", get(row, "proposed", "")))))
        choice = _intent_cli_menu(req, io, input,
            "Version for " * key * " (current " * current * "):", options;
            empty_label="Choose (empty keeps current):")
        (isnothing(choice) || choice == "keep") && continue
        if choice == "exact"
            choice = strip(_intent_cli_ask(req, io, input, "Exact stable version for " * key * ":"))
            isempty(choice) && continue
            version = tryparse(VersionNumber, choice)
            isnothing(version) && _intent_cli_invalid("Invalid stable version")
            isempty(version.prerelease) && isempty(version.build) && string(version) == choice ||
                _intent_cli_invalid("Invalid stable version")
        end
        req.choices[key] = choice
    end
    return req.choices == before ? plan : _intent_cli_plan(req)
end

function _intent_cli_decision(req, plan, io, input, interactive)
    req.dry_run && return (;kind=:preview, pin="")
    readonly = !plan.external && (plan.action in _INTENT_CLI_READ_ONLY ||
        (plan.action in _INTENT_CLI_REPOSITORY && plan.kind === :read))
    editable = interactive && isempty(req.expected) && plan.action in (:release, :prepare)
    if !isempty(req.expected)
        req.expected == plan.pin || _intent_cli_invalid("Intent plan changed; review the new pin")
        return (;kind=:execute, pin=req.expected)
    end
    readonly && !editable && return (;kind=:execute, pin=plan.pin)
    interactive || return (;kind=:preview, pin="")
    label = editable ? "Approve this exact plan? [y/N, e=edit versions]:" :
        "Approve this exact plan? [y/N]:"
    answer = lowercase(strip(_intent_cli_ask(req, io, input, label)))
    editable && answer == "e" && return (;kind=:edit, pin="")
    answer in ("y", "yes") && return (;kind=:execute, pin=plan.pin)
    return (;kind=:cancel, pin="")
end

function _intent_cli_result(result)
    result isa NamedTuple && hasproperty(result, :state) && hasproperty(result, :summary) ||
        _intent_cli_invalid("Invalid intent result")
    result.summary isa AbstractString || _intent_cli_invalid("Invalid intent result summary")
    state = result.state isa Symbol ? result.state : Symbol(string(result.state))
    return (;state, summary=String(result.summary))
end

function _intent_cli_projection(summary)
    rows = Dict{String,String}[]
    for row in summary["rows"]
        projected = Dict{String,String}()
        for (key, value) in row
            key in _INTENT_CLI_VOLATILE && continue
            projected[key] = value
        end
        push!(rows, projected)
    end
    return (;name=summary["name"], root=summary["root"],
        external=summary["external"], rows)
end

function _intent_cli_resume_request(req, plan)
    return _IntentCliRequest(action=:resume, root=plan.root, name=plan.name,
        family=req.family, targets=copy(req.targets), offline=req.offline,
        local_only=req.local_only, choices=Dict{String,String}(req.choices),
        tag_mode=req.tag_mode, json=req.json)
end

function _intent_cli_wait(req, plan, result; planner=_intent_cli_plan,
        executor=execute_intent!, pause=()->sleep(30))
    approved = _intent_cli_projection(_intent_cli_public_summary(plan))
    current = result
    while current.state === :pending
        pause()
        resume = planner(_intent_cli_resume_request(req, plan))
        summary = _intent_cli_public_summary(resume)
        summary["action"] == "resume" || _intent_cli_invalid("Wait requires a fresh resume plan")
        _intent_cli_projection(summary) == approved ||
            _intent_cli_invalid("Resume targets changed; explicit approval required")
        current = _intent_cli_result(executor(resume; expected=resume.pin))
    end
    return current
end

function _intent_cli_emit(req, summary, result, io)
    if req.json
        public_result = isnothing(result) ? nothing : Dict{String,Any}(
            "state"=>string(result.state), "summary"=>result.summary)
        println(io, _intent_cli_json(Dict{String,Any}(
            "summary"=>summary, "result"=>public_result)))
    elseif isnothing(result)
        println(io, "No changes applied. Review the pin and rerun with --expect PIN.")
    else
        println(io, _intent_cli_human(result.state), " ", _intent_cli_human(result.summary))
    end
    return nothing
end

function _intent_cli_return_code(result)
    isnothing(result) && return 0
    result.state in (:cancel, :cancelled, :pending, :blocked, :failed, :failure, :declined) && return 1
    return 0
end

"""Run an intent command. Previews return zero; declined or pending executions return one."""
function interactive_cli(args, io; input=stdin, interactive=isa(input, Base.TTY))::Int
    req = _intent_cli_parse(args)
    if req.help
        println(io, INTENT_USAGE)
        return 0
    end
    _intent_cli_complete(req, io, input, interactive) || begin
        summary = Dict{String,Any}("schema"=>1, "action"=>String(req.action), "name"=>req.name,
            "root"=>req.root, "pin"=>"", "rows"=>Dict{String,String}[],
            "steps"=>String[], "external"=>false)
        result = (;state=:cancelled, summary="Interactive selection cancelled")
        _intent_cli_emit(req, summary, result, io)
        return 1
    end
    plan = _intent_cli_plan(req)
    while true
        summary = _intent_cli_public_summary(plan)
        _intent_cli_show(req, summary, io, interactive)
        decision = _intent_cli_decision(req, plan, io, input, interactive)
        decision.kind === :edit && begin
            plan = _intent_cli_edit_versions(req, plan, io, input)
            continue
        end
        decision.kind === :cancel && begin
            result = (;state=:cancelled, summary="Approval declined")
            _intent_cli_emit(req, summary, result, io)
            return 1
        end
        decision.kind === :preview && begin
            _intent_cli_emit(req, summary, nothing, io)
            return 0
        end
        result = _intent_cli_result(execute_intent!(plan; expected=decision.pin))
        if req.wait && result.state === :pending
            req.json || println(io, "Publication pending; waiting with fresh resume plans.")
            result = _intent_cli_wait(req, plan, result)
        end
        _intent_cli_emit(req, summary, result, io)
        return _intent_cli_return_code(result)
    end
end

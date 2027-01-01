# The ledger keeps the history of group operations as one durable TOML record
# per operation, replicated under the Git common directory of every member so
# any member can list and resume it. Records live in ramure-ledger/ next to
# the 0.2 journals but never read or write them. Ledger locks are held only
# during the short critical sections of begin, record and resume; listing is
# lock-free because records are replaced atomically. Text values are stored
# without URL credentials, queries or fragments so tokens never reach a
# record, and error messages never echo record contents.

const LEDGER_DIR = "ramure-ledger"
const LEDGER_LOCK = "ramure-ledger.lock"
const LEDGER_ID = r"^[0-9a-f]{64}\z"
const LEDGER_CNTRL = r"[[:cntrl:]]"

"""
    LedgerHandle

Handle to one ledger operation, returned by `ledger_begin!` and
`ledger_resume` and consumed by `ledger_record!`. `action` and `state` are
Symbols; `events` use the stored record form (string states). `dirs` are the
Git common directories holding the record copies.
"""
mutable struct LedgerHandle
    id::String
    action::Symbol
    name::String
    pin::String
    state::Symbol
    context::Dict{String,Any}
    events::Vector{Dict{String,Any}}
    dirs::Vector{String}
    created::Float64
    updated::Float64
end

ledger_file(dir, id) = joinpath(dir, LEDGER_DIR, id * ".toml")
ledger_files(handle) = [ledger_file(dir, handle.id) for dir in handle.dirs]

# Store text without control characters, and strip URL credentials, queries
# and fragments wherever a URL appears, so embedded tokens never reach a
# record while the surrounding text is preserved.
function ledger_text(value::AbstractString)
    text = String(value)
    occursin(LEDGER_CNTRL, text) && invalid("Invalid control character in ledger text")
    occursin("://", text) || return text
    text = replace(text, r"([a-zA-Z][a-zA-Z0-9+.-]*://)[^/\s]*@" => s"\1")
    return replace(text, r"[?#][^\s]*" => "")
end

function ledger_state(value)
    value isa Symbol || value isa AbstractString || invalid("Invalid ledger state")
    text = string(value)
    isempty(text) && invalid("Empty ledger state")
    occursin(LEDGER_CNTRL, text) && invalid("Invalid ledger state")
    return Symbol(text)
end

function ledger_int(value, what)
    try
        return Int64(value)
    catch err
        isa(err, InterruptException) && rethrow()
        invalid("Integer $what value out of range")
    end
end

# Context and details values must round-trip through TOML: tables, arrays,
# strings, booleans and numbers. Symbols become strings and integers become
# Int64 (unsigned values would print as hex); anything else is refused.
function ledger_value(value, what)
    value isa AbstractString && return ledger_text(value)
    value isa Symbol && return string(value)
    value isa Bool && return value
    value isa Integer && return ledger_int(value, what)
    value isa AbstractFloat && return Float64(value)
    value isa AbstractDict && return ledger_fields(value, what)
    value isa AbstractVector && return Any[ledger_value(item, what) for item in value]
    value isa Tuple && return Any[ledger_value(item, what) for item in value]
    invalid("Unsupported $what value of type $(typeof(value))")
end

function ledger_fields(data, what)
    data isa AbstractDict || invalid("Expected a $what table")
    fields = Dict{String,Any}()
    for (key, value) in data
        text = key isa Symbol ? string(key) : key
        text isa AbstractString || invalid("Invalid $what key")
        name = String(text)
        isempty(name) && invalid("Empty $what key")
        occursin(LEDGER_CNTRL, name) && invalid("Invalid $what key")
        fields[name] = ledger_value(value, what)
    end
    return fields
end

# Locks serialize the short ledger critical sections across processes. An
# existing lock file means another writer is active or crashed while holding
# it; both are reported as a busy ledger, as with the 0.2 ramure.lock.
function ledger_acquire(dirs)
    held = Any[]
    try
        for dir in sort!(unique(dirs))
            isdir(dir) || invalid("Missing ledger directory: $dir")
            path = joinpath(dir, LEDGER_LOCK)
            lock = try
                mkpidlock(path; wait=false, mode=0o600)
            catch err
                isa(err, InterruptException) && rethrow()
                ispath(path) && invalid("Ledger is busy at $dir")
                rethrow()
            end
            push!(held, lock)
        end
    catch
        foreach(close, reverse(held))
        rethrow()
    end
    return held
end

ledger_release(held) = foreach(close, reverse(held))

function ledger_prepare(dir)
    path = joinpath(dir, LEDGER_DIR)
    islink(path) && invalid("Linked ledger directory: $path")
    if ispath(path)
        isdir(path) || invalid("Invalid ledger directory: $path")
    else
        mkpath(path)
    end
    return path
end

# Read and normalize one record. Every copy of an operation must normalize to
# the same dictionary, which is what the copy-consistency checks compare.
function ledger_read(file)
    islink(file) && invalid("Linked ledger record: $file")
    ispath(file) || invalid("Missing ledger record: $file")
    isfile(file) || invalid("Invalid ledger record: $file")
    data = try
        TOML.parsefile(file)
    catch err
        isa(err, InterruptException) && rethrow()
        invalid("Malformed ledger record: $file")
    end
    data isa Dict{String,Any} || invalid("Malformed ledger record: $file")
    for key in ("id", "action", "name", "pin", "state")
        get(data, key, nothing) isa String || invalid("Malformed ledger record: $file")
    end
    isempty(data["state"]) && invalid("Malformed ledger record: $file")
    occursin(LEDGER_ID, data["id"]) || invalid("Malformed ledger record: $file")
    basename(file) == data["id"] * ".toml" || invalid("Malformed ledger record: $file")
    for key in ("created", "updated")
        value = get(data, key, nothing)
        value isa Real && !(value isa Bool) && !isnan(value) ||
            invalid("Malformed ledger record: $file")
        data[key] = Float64(value)
    end
    members = get(data, "members", nothing)
    members isa AbstractVector && !isempty(members) && allunique(members) &&
        all(member -> member isa String && isabspath(member) &&
            !occursin(LEDGER_CNTRL, member), members) ||
        invalid("Malformed ledger record: $file")
    data["members"] = String[member for member in members]
    context = get(data, "context", Dict{String,Any}())
    context isa AbstractDict || invalid("Malformed ledger record: $file")
    data["context"] = Dict{String,Any}(context)
    rows = get(data, "events", Any[])
    rows isa AbstractVector || invalid("Malformed ledger record: $file")
    events = Dict{String,Any}[]
    for row in rows
        row isa AbstractDict || invalid("Malformed ledger record: $file")
        event = Dict{String,Any}(row)
        for key in ("event", "state")
            value = get(event, key, nothing)
            value isa String && !isempty(value) || invalid("Malformed ledger record: $file")
        end
        moment = get(event, "time", nothing)
        moment isa Real && !(moment isa Bool) && !isnan(moment) ||
            invalid("Malformed ledger record: $file")
        event["time"] = Float64(moment)
        if haskey(event, "details")
            event["details"] isa AbstractDict || invalid("Malformed ledger record: $file")
            event["details"] = Dict{String,Any}(event["details"])
        end
        push!(events, event)
    end
    data["events"] = events
    return data
end

# Public rows expose action and state as Symbols, like the other status APIs;
# every other value is as stored in the record.
function ledger_row(data)
    events = Dict{String,Any}[]
    for event in data["events"]
        row = copy(event)
        row["state"] = Symbol(event["state"])
        push!(events, row)
    end
    return Dict{String,Any}("id" => data["id"], "action" => Symbol(data["action"]),
        "name" => data["name"], "pin" => data["pin"], "state" => Symbol(data["state"]),
        "context" => data["context"], "events" => events, "created" => data["created"],
        "updated" => data["updated"], "members" => data["members"])
end

function ledger_newid(dirs, action, name, pin)
    io = IOBuffer()
    for value in (string(time_ns()), tempname(cleanup=false), string(getpid()), string(action), name, pin)
        print(io, ncodeunits(value), ':', value)
    end
    for dir in dirs
        print(io, ncodeunits(dir), ':', dir)
    end
    return bytes2hex(sha256(take!(io)))
end

"""
    ledger_begin!(members, action::Symbol, name::String, pin::String; context=Dict{String,Any}())

Record the start of a group operation in the ledger of every member and
return a handle for `ledger_record!`. `members` is an iterable of
repository path => origin pairs, as for `checkout!`; only the paths are
used. Each member stores an identical record at
`<git common dir>/ramure-ledger/<id>.toml`, separate from the 0.2 operation
journals, so any member can list and resume the operation. The initial
state is `:pending` with no events; an operation that is never marked
otherwise stays pending, which is how interrupted operations remain
visible. `context` values must be TOML tables, arrays, strings, numbers or
booleans (Symbol keys and values become strings); URLs are stored without
credentials, query or fragment. `name` and `pin` are labels: only control
characters are rejected.
"""
function ledger_begin!(members, action::Symbol, name::String, pin::String; context=Dict{String,Any}())
    group = collect(members)
    isempty(group) && invalid("Empty group")
    dirs = sort!([common_dir(first(member)) for member in group])
    allunique(dirs) || invalid("Duplicate repository")
    for text in (string(action), name, pin)
        occursin(LEDGER_CNTRL, text) && invalid("Invalid control character in ledger field")
    end
    fields = ledger_fields(context, "context")
    id = ledger_newid(dirs, action, name, pin)
    now = time()
    data = Dict{String,Any}("id" => id, "action" => string(action), "name" => name,
        "pin" => pin, "state" => "pending", "created" => now, "updated" => now,
        "members" => dirs)
    isempty(fields) || (data["context"] = fields)
    held = ledger_acquire(dirs)
    try
        for dir in dirs
            ledger_prepare(dir)
        end
        for dir in dirs
            file = ledger_file(dir, id)
            (ispath(file) || islink(file)) && invalid("Ledger record already exists: $file")
        end
        for dir in dirs
            write_journal(ledger_file(dir, id), data)
        end
    finally
        ledger_release(held)
    end
    return LedgerHandle(id, action, name, pin, :pending, fields, Dict{String,Any}[], copy(dirs), now, now)
end

"""
    ledger_record!(handle, event::String; state=:pending, details=Dict{String,Any}())

Append an event to the operation's record under every member, update its
state and return the handle. The records are re-read under the ledger locks
before appending, so events written through another handle (for example
after `ledger_resume`) are preserved, and divergent, missing, linked or
malformed copies are refused with an ArgumentError. `state` is a Symbol or
string; `details` follows the same rules as `context` in `ledger_begin!`.
Concurrent writers serialize through the lock files; a writer that crashed
while holding a lock leaves a stale file that must be removed manually, as
with `ramure.lock`.
"""
function ledger_record!(handle::LedgerHandle, event::String; state=:pending, details=Dict{String,Any}())
    isempty(event) && invalid("Empty ledger event")
    text = ledger_text(event)
    newstate = ledger_state(state)
    extra = ledger_fields(details, "details")
    held = ledger_acquire(handle.dirs)
    try
        files = ledger_files(handle)
        records = [ledger_read(file) for file in files]
        data = first(records)
        all(record -> record == data, records) || invalid("Ledger copies differ for $(handle.id)")
        data["action"] == string(handle.action) && data["name"] == handle.name &&
            data["pin"] == handle.pin || invalid("Ledger handle does not match record $(handle.id)")
        sort(data["members"]) == sort(handle.dirs) ||
            invalid("Ledger membership changed for $(handle.id)")
        now = time()
        entry = Dict{String,Any}("event" => text, "state" => string(newstate), "time" => now)
        isempty(extra) || (entry["details"] = extra)
        events = copy(data["events"])
        push!(events, entry)
        data["state"] = string(newstate)
        data["updated"] = now
        data["events"] = events
        isempty(data["context"]) && delete!(data, "context")
        for file in files
            islink(file) && invalid("Linked ledger record: $file")
        end
        for file in files
            write_journal(file, data)
        end
        handle.state = newstate
        handle.events = events
        handle.updated = now
        return handle
    finally
        ledger_release(held)
    end
end

"""
    ledger_list(root; pending_only::Bool=false)

Return the ledger operations recorded for the repository containing `root`,
newest first, as a vector of dictionaries with the keys "id", "action",
"name", "pin", "state", "context", "events", "created", "updated" and
"members". "action", "state" and each event's "state" are Symbols; other
values are as stored in the record. Every member of a group sees the same
operation. With `pending_only=true`, only operations still in the `:pending`
state (begun but never marked otherwise, for example interrupted ones) are
returned. Listing takes no ledger lock because records are replaced
atomically; linked, unreadable or malformed records raise an ArgumentError.
"""
function ledger_list(root; pending_only::Bool=false)
    dir = joinpath(common_dir(root), LEDGER_DIR)
    rows = Dict{String,Any}[]
    if islink(dir)
        invalid("Linked ledger directory: $dir")
    elseif ispath(dir)
        isdir(dir) || invalid("Invalid ledger directory: $dir")
        for entry in sort(readdir(dir))
            endswith(entry, ".toml") || continue
            data = ledger_read(joinpath(dir, entry))
            if !pending_only || data["state"] == "pending"
                push!(rows, ledger_row(data))
            end
        end
    end
    sort!(rows, by = row -> (row["created"], row["id"]), rev = true)
    return rows
end

"""
    ledger_resume(root, id)

Return a handle for the ledger operation `id` recorded under the repository
containing `root`, so `ledger_record!` can append to it. All member copies
must be present and identical; the ledger locks are held while they are
verified. Completed and pending records can both be resumed.
"""
function ledger_resume(root, id::AbstractString)
    text = String(id)
    occursin(LEDGER_ID, text) || invalid("Invalid ledger id")
    own = common_dir(root)
    file = ledger_file(own, text)
    islink(file) && invalid("Linked ledger record: $file")
    isfile(file) || invalid("Unknown ledger id: $text")
    data = ledger_read(file)
    own in data["members"] || invalid("Ledger record does not include $own")
    held = ledger_acquire(data["members"])
    try
        records = [ledger_read(ledger_file(dir, text)) for dir in data["members"]]
        data = first(records)
        all(record -> record == data, records) || invalid("Ledger copies differ for $text")
        return LedgerHandle(text, Symbol(data["action"]), data["name"], data["pin"],
            Symbol(data["state"]), data["context"], data["events"],
            sort(data["members"]), data["created"], data["updated"])
    finally
        ledger_release(held)
    end
end

# Offline tests for the operation ledger (src/ledger.jl). Only local
# repositories from the repo() fixture are used; no remote is contacted.

@testset "Ledger beginning stores a durable record under every member" begin
    mktempdir() do root
        a = repo(root, "Alpha")
        b = repo(root, "Beta")
        members = [a => "https://example.invalid/Alpha", b => "https://example.invalid/Beta"]
        @test isempty(Ramure.ledger_list(a))
        @test isempty(Ramure.ledger_list(b))
        handle = Ramure.ledger_begin!(members, :checkout, "nav", "pin-1";
            context=Dict{String,Any}("attempt" => 1,
                "origin" => "https://user:s3cr3t@example.invalid/Alpha?key=qz7token"))
        @test handle isa Ramure.LedgerHandle
        @test handle.state === :pending
        @test occursin(r"^[0-9a-f]{64}\z", handle.id)
        for dir in (a, b)
            common = Ramure.common_dir(dir)
            record = joinpath(common, "ramure-ledger", handle.id * ".toml")
            @test isfile(record)
            @test !islink(record)
            text = read(record, String)
            @test !occursin("s3cr3t", text)
            @test !occursin("qz7token", text)
            # The 0.2 journals are untouched.
            @test !ispath(Ramure.journal(dir))
            @test !ispath(Ramure.participant_file(common))
        end
        for dir in (a, b)
            rows = Ramure.ledger_list(dir)
            @test rows isa Vector{Dict{String,Any}}
            @test length(rows) == 1
            row = only(rows)
            for key in ("action", "name", "pin", "state", "context", "events", "id")
                @test haskey(row, key)
            end
            @test row["id"] == handle.id
            @test row["action"] == :checkout
            @test row["name"] == "nav"
            @test row["pin"] == "pin-1"
            @test row["state"] == :pending
            @test row["context"] ==
                Dict{String,Any}("attempt" => 1, "origin" => "https://example.invalid/Alpha")
            @test isempty(row["events"])
        end
        # Any directory inside a member sees the same record.
        @test length(Ramure.ledger_list(mkdir(joinpath(a, "sub")))) == 1
        # Empty labels are allowed; only control characters are rejected.
        unnamed = Ramure.ledger_begin!(members, :pull, "", "")
        @test only(filter(row -> row["id"] == unnamed.id, Ramure.ledger_list(a)))["name"] == ""
        # The 0.2 group locks still work next to ledger records.
        @test Ramure.with_locks(() -> true, members)
    end
end

@testset "Ledger records events and resumes across members" begin
    mktempdir() do root
        a = repo(root, "Alpha")
        b = repo(root, "Beta")
        members = [a => "u-a", b => "u-b"]
        handle = Ramure.ledger_begin!(members, :integrate, "nav", "pin-2")
        Ramure.ledger_record!(handle, "candidates ready")
        @test handle.state === :pending
        Ramure.ledger_record!(handle, "integrated"; state=:completed,
            details=Dict{String,Any}("refs" => 2,
                "url" => "https://user:pw123@example.invalid/x.git?sig=zz9"))
        row = only(Ramure.ledger_list(a))
        @test row["state"] == :completed
        @test length(row["events"]) == 2
        first_event, last_event = row["events"]
        @test first_event["event"] == "candidates ready"
        @test first_event["state"] == :pending
        @test !haskey(first_event, "details")
        @test last_event["event"] == "integrated"
        @test last_event["state"] == :completed
        @test last_event["details"] ==
            Dict{String,Any}("refs" => 2, "url" => "https://example.invalid/x.git")
        # The other member's copy stays identical.
        @test only(Ramure.ledger_list(b)) == row
        # No credentials reach the stored records.
        for dir in (a, b)
            text = read(joinpath(Ramure.common_dir(dir), "ramure-ledger", handle.id * ".toml"), String)
            @test !occursin("pw123", text)
            @test !occursin("zz9", text)
        end
        # An interrupted operation stays pending and resumes from any member.
        stuck = Ramure.ledger_begin!(members, :checkout, "nav", "pin-3")
        @test [r["id"] for r in Ramure.ledger_list(a; pending_only=true)] == [stuck.id]
        resumed = Ramure.ledger_resume(b, stuck.id)
        @test resumed.id == stuck.id
        @test resumed.state === :pending
        @test resumed.action === :checkout
        @test resumed.name == "nav"
        Ramure.ledger_record!(resumed, "resumed"; state=:running)
        Ramure.ledger_record!(resumed, "done"; state=:completed)
        @test isempty(Ramure.ledger_list(a; pending_only=true))
        @test isempty(Ramure.ledger_list(b; pending_only=true))
        # Events appended through one handle are preserved for another.
        other = Ramure.ledger_resume(a, handle.id)
        Ramure.ledger_record!(other, "reviewed"; state=:reviewed)
        row = only(filter(r -> r["id"] == handle.id, Ramure.ledger_list(b)))
        @test [e["event"] for e in row["events"]] == ["candidates ready", "integrated", "reviewed"]
        @test row["state"] == :reviewed
        # A stale handle re-reads the records before appending.
        Ramure.ledger_record!(handle, "archived"; state=:archived)
        @test handle.state === :archived
        row = only(filter(r -> r["id"] == handle.id, Ramure.ledger_list(a)))
        @test [e["event"] for e in row["events"]] ==
            ["candidates ready", "integrated", "reviewed", "archived"]
        # Event text is stored without URL credentials as well.
        Ramure.ledger_record!(handle, "pushed https://user:pw123@example.invalid/x.git?sig=zz9";
            state=:sent)
        row = only(filter(r -> r["id"] == handle.id, Ramure.ledger_list(a)))
        @test row["events"][end]["event"] == "pushed https://example.invalid/x.git"
        @test row["state"] == :sent
    end
end

@testset "Ledger lists newest operations first" begin
    mktempdir() do root
        a = repo(root, "Alpha")
        members = [a => "u"]
        first_handle = Ramure.ledger_begin!(members, :checkout, "one", "p1")
        sleep(0.05)
        second_handle = Ramure.ledger_begin!(members, :checkout, "two", "p2")
        sleep(0.05)
        third_handle = Ramure.ledger_begin!(members, :publish, "three", "p3")
        rows = Ramure.ledger_list(a)
        @test [r["id"] for r in rows] == [third_handle.id, second_handle.id, first_handle.id]
        @test [r["name"] for r in rows] == ["three", "two", "one"]
        Ramure.ledger_record!(first_handle, "done"; state=:completed)
        @test [r["id"] for r in Ramure.ledger_list(a; pending_only=true)] ==
            [third_handle.id, second_handle.id]
    end
end

@testset "Ledger rejects invalid input without writing records" begin
    mktempdir() do root
        a = repo(root, "Alpha")
        b = repo(root, "Beta")
        members = [a => "u-a", b => "u-b"]
        @test_throws ArgumentError Ramure.ledger_begin!(Pair{String,String}[], :checkout, "n", "p")
        @test_throws ArgumentError Ramure.ledger_begin!([a => "u", a => "u"], :checkout, "n", "p")
        @test_throws ArgumentError Ramure.ledger_begin!(members, :checkout, "bad\nname", "p")
        @test_throws ArgumentError Ramure.ledger_begin!(members, :checkout, "n", "bad\npin")
        @test_throws ArgumentError Ramure.ledger_begin!(members, :checkout, "n", "p"; context="not a table")
        @test_throws ArgumentError Ramure.ledger_begin!(members, :checkout, "n", "p";
            context=Dict{String,Any}("" => 1))
        @test_throws ArgumentError Ramure.ledger_begin!(members, :checkout, "n", "p";
            context=Dict{Any,Any}(1 => "x"))
        @test_throws ArgumentError Ramure.ledger_begin!(members, :checkout, "n", "p";
            context=Dict{String,Any}("x" => nothing))
        @test_throws ArgumentError Ramure.ledger_begin!(members, :checkout, "n", "p";
            context=Dict{String,Any}("x" => missing))
        @test_throws ArgumentError Ramure.ledger_begin!(members, :checkout, "n", "p";
            context=Dict{String,Any}("x" => () -> 1))
        @test_throws ArgumentError Ramure.ledger_begin!(members, :checkout, "n", "p";
            context=Dict{String,Any}("x" => big(2)^100))
        @test isempty(Ramure.ledger_list(a))
        @test isempty(Ramure.ledger_list(b))
        handle = Ramure.ledger_begin!(members, :checkout, "n", "p")
        @test_throws ArgumentError Ramure.ledger_record!(handle, "")
        @test_throws ArgumentError Ramure.ledger_record!(handle, "bad\nevent")
        @test_throws ArgumentError Ramure.ledger_record!(handle, "e"; state=42)
        @test_throws ArgumentError Ramure.ledger_record!(handle, "e"; state="")
        @test_throws ArgumentError Ramure.ledger_record!(handle, "e"; details="nope")
        @test_throws ArgumentError Ramure.ledger_record!(handle, "e";
            details=Dict{String,Any}("x" => nothing))
        @test_throws ArgumentError Ramure.ledger_resume(a, "not-hex")
        @test_throws ArgumentError Ramure.ledger_resume(a, "F"^64)
        @test_throws ArgumentError Ramure.ledger_resume(a, "0"^64)
        @test_throws ArgumentError Ramure.ledger_resume(a, handle.id * "0")
        # Nothing was appended by the refused calls.
        @test isempty(only(Ramure.ledger_list(a))["events"])
        # String states are accepted and normalized to Symbols.
        Ramure.ledger_record!(handle, "e"; state="completed")
        @test handle.state === :completed
        @test only(Ramure.ledger_list(a))["state"] == :completed
    end
end

@testset "Ledger refuses malformed records" begin
    mktempdir() do root
        a = repo(root, "Alpha")
        dir = joinpath(Ramure.common_dir(a), "ramure-ledger")
        mkdir(dir)
        # Files that are not records are ignored.
        write(joinpath(dir, "notes.txt"), "ignore me")
        @test isempty(Ramure.ledger_list(a))
        id = "0"^64
        function write_record(data)
            open(joinpath(dir, id * ".toml"), "w") do io
                Ramure.TOML.print(io, data; sorted=true)
            end
        end
        base = Dict{String,Any}("id" => id, "action" => "checkout", "name" => "n",
            "pin" => "p", "state" => "pending", "created" => 1.0, "updated" => 1.0,
            "members" => [Ramure.common_dir(a)])
        # Unparseable TOML.
        write(joinpath(dir, id * ".toml"), "not = = toml")
        @test_throws ArgumentError Ramure.ledger_list(a)
        # A hand-written but well-formed record lists normally.
        write_record(base)
        @test length(Ramure.ledger_list(a)) == 1
        # The record id must match its file name.
        write_record(merge(base, Dict{String,Any}("id" => "1"^64)))
        @test_throws ArgumentError Ramure.ledger_list(a)
        # Required keys and shapes are enforced.
        for key in ("action", "name", "pin", "state", "created", "updated", "members")
            broken = copy(base)
            delete!(broken, key)
            write_record(broken)
            @test_throws ArgumentError Ramure.ledger_list(a)
        end
        write_record(merge(base, Dict{String,Any}("members" => "nowhere")))
        @test_throws ArgumentError Ramure.ledger_list(a)
        write_record(merge(base, Dict{String,Any}("members" => ["relative"])))
        @test_throws ArgumentError Ramure.ledger_list(a)
        write_record(merge(base, Dict{String,Any}("members" =>
            [Ramure.common_dir(a), Ramure.common_dir(a)])))
        @test_throws ArgumentError Ramure.ledger_list(a)
        write_record(merge(base, Dict{String,Any}("state" => "")))
        @test_throws ArgumentError Ramure.ledger_list(a)
        write_record(merge(base, Dict{String,Any}("created" => "yesterday")))
        @test_throws ArgumentError Ramure.ledger_list(a)
        write_record(merge(base, Dict{String,Any}("context" => "none")))
        @test_throws ArgumentError Ramure.ledger_list(a)
        write_record(merge(base, Dict{String,Any}("events" => "none")))
        @test_throws ArgumentError Ramure.ledger_list(a)
        write_record(merge(base, Dict{String,Any}("events" => [Dict{String,Any}("event" => "e")])))
        @test_throws ArgumentError Ramure.ledger_list(a)
        write_record(merge(base, Dict{String,Any}("events" =>
            [Dict{String,Any}("event" => "e", "state" => "pending", "time" => 1.0, "details" => 1)])))
        @test_throws ArgumentError Ramure.ledger_list(a)
        # A directory named like a record is refused too.
        write_record(base)
        mkdir(joinpath(dir, "sub.toml"))
        @test_throws ArgumentError Ramure.ledger_list(a)
        rm(joinpath(dir, "sub.toml"))
        @test length(Ramure.ledger_list(a)) == 1
    end
end

if Sys.isunix()
    @testset "Ledger refuses linked directories and records" begin
        mktempdir() do root
            a = repo(root, "Alpha")
            b = repo(root, "Beta")
            common = Ramure.common_dir(a)
            outside = mkdir(joinpath(root, "outside"))
            # A linked ledger directory is refused for listing and writing.
            symlink(outside, joinpath(common, "ramure-ledger"))
            @test_throws ArgumentError Ramure.ledger_list(a)
            @test_throws ArgumentError Ramure.ledger_begin!([a => "u-a"], :checkout, "n", "p")
            @test isempty(readdir(outside))
            rm(joinpath(common, "ramure-ledger"))
            @test isempty(Ramure.ledger_list(a))
            # A linked record file is refused for listing, recording, resuming.
            members = [a => "u-a", b => "u-b"]
            handle = Ramure.ledger_begin!(members, :checkout, "n", "p")
            record = joinpath(common, "ramure-ledger", handle.id * ".toml")
            target = joinpath(outside, "copy.toml")
            write(target, read(record, String))
            rm(record)
            symlink(target, record)
            @test_throws ArgumentError Ramure.ledger_list(a)
            @test_throws ArgumentError Ramure.ledger_record!(handle, "e")
            @test_throws ArgumentError Ramure.ledger_resume(a, handle.id)
            # The other member's copy is untouched and still lists.
            @test length(Ramure.ledger_list(b)) == 1
            rm(record)
            write(record, read(target, String))
            Ramure.ledger_record!(handle, "e")
            @test only(Ramure.ledger_list(a))["events"][1]["event"] == "e"
        end
    end
end

@testset "Ledger serializes writers through lock files" begin
    mktempdir() do root
        a = repo(root, "Alpha")
        b = repo(root, "Beta")
        members = [a => "u-a", b => "u-b"]
        handle = Ramure.ledger_begin!(members, :checkout, "n", "p")
        lock = joinpath(Ramure.common_dir(b), "ramure-ledger.lock")
        write(lock, "busy")
        try
            @test_throws ArgumentError Ramure.ledger_record!(handle, "e")
            @test_throws ArgumentError Ramure.ledger_begin!(members, :checkout, "n2", "p2")
            @test_throws ArgumentError Ramure.ledger_resume(a, handle.id)
            # Reading stays available while a writer holds the lock.
            @test length(Ramure.ledger_list(a)) == 1
            @test length(Ramure.ledger_list(b)) == 1
        finally
            rm(lock)
        end
        # Locks are released on every path; mutations work again.
        Ramure.ledger_record!(handle, "e")
        @test !ispath(lock)
        @test !ispath(joinpath(Ramure.common_dir(a), "ramure-ledger.lock"))
        @test only(Ramure.ledger_list(a))["events"][1]["event"] == "e"
        # A lock on any one member blocks the whole group without writing.
        write(lock, "busy")
        try
            @test_throws ArgumentError Ramure.ledger_record!(handle, "e2")
        finally
            rm(lock)
        end
        @test length(only(Ramure.ledger_list(a))["events"]) == 1
        @test only(Ramure.ledger_list(a))["state"] == :pending
    end
end

@testset "Ledger refuses divergent member copies" begin
    mktempdir() do root
        a = repo(root, "Alpha")
        b = repo(root, "Beta")
        members = [a => "u-a", b => "u-b"]
        handle = Ramure.ledger_begin!(members, :checkout, "n", "p")
        other = joinpath(Ramure.common_dir(b), "ramure-ledger", handle.id * ".toml")
        data = Ramure.TOML.parsefile(other)
        data["state"] = "completed"
        Ramure.write_journal(other, data)
        @test_throws ArgumentError Ramure.ledger_record!(handle, "e")
        @test_throws ArgumentError Ramure.ledger_resume(a, handle.id)
        # Each member still lists its own copy.
        @test only(Ramure.ledger_list(a))["state"] == :pending
        @test only(Ramure.ledger_list(b))["state"] == :completed
        # A malformed copy is refused as well.
        write(other, "garbage = = =")
        @test_throws ArgumentError Ramure.ledger_record!(handle, "e")
        @test_throws ArgumentError Ramure.ledger_list(b)
        @test length(Ramure.ledger_list(a)) == 1
    end
end

@testset "Ledger round-trips escaped, nested and empty values" begin
    mktempdir() do root
        a = repo(root, "Alpha")
        members = [a => "u"]
        handle = Ramure.ledger_begin!(members, :publish, "quo\"te\\back", "p\"in";
            context=Dict{String,Any}("nested" => Dict{String,Any}("deep" => [1, "two", true]),
                "sym" => :node, "pi" => 3.25, "empty" => Dict{String,Any}(), "list" => Any[]))
        row = only(Ramure.ledger_list(a))
        @test row["name"] == "quo\"te\\back"
        @test row["pin"] == "p\"in"
        @test row["action"] == :publish
        @test row["context"]["nested"]["deep"] == [1, "two", true]
        @test row["context"]["sym"] == "node"
        @test row["context"]["pi"] == 3.25
        @test row["context"]["empty"] == Dict{String,Any}()
        @test isempty(row["context"]["list"])
        Ramure.ledger_record!(handle, "ünïcode text"; state="done")
        row = only(Ramure.ledger_list(a))
        @test row["events"][1]["event"] == "ünïcode text"
        @test row["events"][1]["state"] == :done
        @test row["state"] == :done
    end
end

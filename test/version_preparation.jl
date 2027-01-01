# Offline coverage for reviewed working-tree version preparation. The shared
# repo(root, name) fixture supplies the Git and Ramure project baseline.

const _VP_TEST_IDS = Dict(
    "A" => "11111111-1111-1111-1111-111111111111",
    "B" => "22222222-2222-2222-2222-222222222222",
    "C" => "33333333-3333-3333-3333-333333333333",
    "Root" => "44444444-4444-4444-4444-444444444444",
    "Member" => "55555555-5555-5555-5555-555555555555",
    "External" => "66666666-6666-6666-6666-666666666666",
)

function _vp_test_repo(root, name; app=false)
    dir = repo(root, name; app)
    file = joinpath(dir, "Project.toml")
    id = get(_VP_TEST_IDS, name, "77777777-7777-7777-7777-777777777777")
    text = read(file, String)
    write(file, replace(text, "name = \"$name\"\n" => "name = \"$name\"\nuuid = \"$id\"\n"))
    run(`git -C $dir config core.autocrlf false`)
    run(`git -C $dir add Project.toml`)
    run(`git -C $dir commit -qm identity`)
    run(`git -C $dir branch -f main HEAD`)
    run(`git -C $dir update-ref refs/remotes/origin/dev HEAD`)
    # Preparation canonicalizes roots with realpath, and Git resolves linked
    # parents too (macOS /var -> /private/var), so fixtures compare real paths.
    return realpath(dir)
end

function _vp_test_feature(dir)
    run(`git -C $dir switch -qc feature/nav`)
    write(joinpath(dir, "play.jl"), "42\n")
    run(`git -C $dir commit -qam feature-work`)
    return dir
end

function _vp_test_group(root, names)
    io = IOBuffer()
    for name in names
        println(io, "[ramure.repositories.", name, "]")
        println(io, "path = \"", name, "\"")
        println(io, "origin = \"https://example.invalid/", name, "\"")
    end
    println(io, "[ramure.features.nav]")
    println(io, "members = [", join((string('"', name, '"') for name in names), ", "), "]")
    write(joinpath(root, "Project.toml"), String(take!(io)))
end

function _vp_test_row(plan, name)
    return only(filter(row -> row.name == name, plan.rows))
end

@testset "version preparation previews and applies only reviewed Project.toml bytes" begin
    mktempdir() do root
        dir = _vp_test_repo(root, "A")
        _vp_test_feature(dir)
        file = joinpath(dir, "Project.toml")
        original = read(file, String)
        head = Ramure.inspect_repo(dir).head
        @test_throws ArgumentError Ramure.prepare_versions("nav"; root=dir,
            choices=Dict("A" => "0.5.1"))
        plan = Ramure.prepare_versions("nav"; root=dir, choices=Dict("A" => :feature))
        @test hasproperty(plan, :rows) && hasproperty(plan, :pin)
        @test length(plan.pin) == 64
        row = only(plan.rows)
        @test row.root == realpath(dir)
        @test row.path == file
        @test row.member == "."
        @test row.name == "A"
        @test row.kind == :package
        @test row.branch == "feature/nav"
        @test row.previous == v"0.5.2" && row.current == v"0.5.2"
        @test row.prepared == v"0.5.2"
        @test row.proposed == v"0.5.3"
        @test row.changed
        @test isempty(row.compat)
        @test read(file, String) == original
        @test Ramure.apply_versions!(plan) === plan
        @test occursin("version = \"0.5.3\"", read(file, String))
        @test Ramure.inspect_repo(dir).head == head
        @test Ramure.inspect_repo(dir).branch == "feature/nav"
        @test isempty(Ramure.git(dir, "diff", "--cached", "--name-only"))
        @test Ramure.git(dir, "status", "--porcelain=v1", "--untracked-files=all") == " M Project.toml"
        @test Ramure.apply_versions!(plan) === plan
        write(joinpath(dir, "untracked"), "preserve")
        @test_throws ArgumentError Ramure.apply_versions!(plan)
        @test read(joinpath(dir, "untracked"), String) == "preserve"
    end

    mktempdir() do root
        dir = _vp_test_repo(root, "Root"; app=true)
        _vp_test_feature(dir)
        plan = Ramure.prepare_versions("nav"; root=dir, choices=Dict("Root" => :feature))
        @test only(plan.rows).kind == :application
        @test only(plan.rows).proposed == v"0.6.0"
        plan = Ramure.prepare_versions("nav"; root=dir, choices=Dict("Root" => :breaking))
        @test only(plan.rows).proposed == v"1.0.0"
    end
end

@testset "version preparation respects prepared dev and current HEAD" begin
    mktempdir() do root
        dir = _vp_test_repo(root, "A")
        file = joinpath(dir, "Project.toml")
        run(`git -C $dir switch -qc feature/nav`)
        run(`git -C $dir switch -q dev`)
        write(file, replace(read(file, String), "0.5.2" => "0.5.3"))
        run(`git -C $dir commit -qam prepared-dev`)
        run(`git -C $dir switch -q feature/nav`)
        plan = Ramure.prepare_versions("nav"; root=dir)
        @test only(plan.rows).previous == v"0.5.2"
        @test only(plan.rows).prepared == v"0.5.3"
        @test only(plan.rows).proposed == v"0.5.3"
        @test only(plan.rows).changed
        incremented = Ramure.prepare_versions("nav"; root=dir, choices=Dict("A" => :patch))
        @test only(incremented.rows).proposed == v"0.5.4"
        @test_throws ArgumentError Ramure.prepare_versions("nav"; root=dir,
            choices=Dict("A" => "0.5.2"))
        write(file, replace(read(file, String), "0.5.2" => "0.5.4"))
        run(`git -C $dir commit -qam prepared-feature`)
        current = Ramure.prepare_versions("nav"; root=dir)
        @test only(current.rows).previous == v"0.5.4"
        @test only(current.rows).prepared == v"0.5.3"
        @test only(current.rows).proposed == v"0.5.4"
        @test !only(current.rows).changed
        @test only(Ramure.prepare_versions("nav"; root=dir,
            choices=Dict("A" => :patch)).rows).proposed == v"0.5.5"
        @test_throws ArgumentError Ramure.prepare_versions("nav"; root=dir,
            choices=Dict("A" => "0.5.3"))
    end
end

@testset "version preparation matches internal deps and weakdeps by name and UUID" begin
    mktempdir() do root
        a = _vp_test_repo(root, "A")
        b = _vp_test_repo(root, "B")
        c = _vp_test_repo(root, "C")
        for dir in (a, b, c)
            _vp_test_feature(dir)
        end
        write(joinpath(b, "Project.toml"), read(joinpath(b, "Project.toml"), String) * """
        # dependency comment
        [deps]
        A = \"$(_VP_TEST_IDS["A"])\"
        External = \"$(_VP_TEST_IDS["External"])\"
        [compat]
        # compat comment
        """)
        write(joinpath(c, "Project.toml"), read(joinpath(c, "Project.toml"), String) * """
        [weakdeps]
        A = \"$(_VP_TEST_IDS["A"])\"
        [compat]
        A = \"0.4\" # old range
        """)
        for dir in (b, c)
            run(`git -C $dir add Project.toml`)
            run(`git -C $dir commit -qm dependency-metadata`)
        end
        _vp_test_group(root, ("A", "B", "C"))
        plan = Ramure.prepare_versions("nav"; root, choices=Dict("A" => :feature))
        brow = _vp_test_row(plan, "B")
        crow = _vp_test_row(plan, "C")
        @test length(brow.compat) == 1
        @test only(brow.compat).name == "A"
        @test only(brow.compat).action == :add
        @test only(brow.compat).previous === nothing
        @test only(brow.compat).proposed == "0.5.3"
        @test only(brow.compat).sections == ["deps"]
        @test length(crow.compat) == 1
        @test only(crow.compat).action == :widen
        @test only(crow.compat).previous == "0.4"
        @test only(crow.compat).proposed == "0.4, 0.5.3"
        @test only(crow.compat).sections == ["weakdeps"]
        @test !any(change -> change.name == "External", brow.compat)
        Ramure.apply_versions!(plan)
        bdata = Ramure.TOML.parsefile(joinpath(b, "Project.toml"))
        cdata = Ramure.TOML.parsefile(joinpath(c, "Project.toml"))
        @test bdata["compat"]["A"] == "0.5.3"
        @test !haskey(bdata["compat"], "External")
        @test cdata["compat"]["A"] == "0.4, 0.5.3"
        @test occursin("# dependency comment", read(joinpath(b, "Project.toml"), String))
        @test occursin("# compat comment", read(joinpath(b, "Project.toml"), String))
        @test occursin("# old range", read(joinpath(c, "Project.toml"), String))
    end

    mktempdir() do root
        a = _vp_test_repo(root, "A")
        b = _vp_test_repo(root, "B")
        _vp_test_feature(a)
        _vp_test_feature(b)
        file = joinpath(b, "Project.toml")
        write(file, read(file, String) * "\n[deps]\nA = \"$(_VP_TEST_IDS["C"])\"\n")
        run(`git -C $b add Project.toml`)
        run(`git -C $b commit -qm wrong-identity`)
        _vp_test_group(root, ("A", "B"))
        @test_throws ArgumentError Ramure.prepare_versions("nav"; root,
            choices=Dict("A" => :feature))
    end
end

@testset "version preparation handles recursive workspace projects" begin
    mktempdir() do root
        dir = _vp_test_repo(root, "Root"; app=true)
        member = mkdir(joinpath(dir, "Member"))
        member_file = joinpath(member, "Project.toml")
        write(member_file, """
        # member comment
        name = \"Member\"
        uuid = \"$(_VP_TEST_IDS["Member"])\"
        version = \"0.5.2\"
        [weakdeps]
        Root = \"$(_VP_TEST_IDS["Root"])\"
        """)
        root_file = joinpath(dir, "Project.toml")
        write(root_file, read(root_file, String) * """
        [workspace]
        projects = [\"Member\"]
        [deps]
        Member = \"$(_VP_TEST_IDS["Member"])\"
        """)
        run(`git -C $dir add .`)
        run(`git -C $dir commit -qm workspace`)
        run(`git -C $dir branch -f main HEAD`)
        _vp_test_feature(dir)
        plan = Ramure.prepare_versions("nav"; root=dir,
            choices=Dict("Root" => :feature, "Member" => :patch))
        @test length(plan.rows) == 2
        root_row = _vp_test_row(plan, "Root")
        member_row = _vp_test_row(plan, "Member")
        @test root_row.proposed == v"0.6.0"
        @test member_row.proposed == v"0.5.3"
        @test member_row.member == "Member"
        @test member_row.path == member_file
        @test only(root_row.compat).name == "Member"
        @test only(root_row.compat).proposed == "0.5.3"
        @test only(member_row.compat).name == "Root"
        @test only(member_row.compat).proposed == "0.6.0"
        Ramure.apply_versions!(plan)
        @test Ramure.TOML.parsefile(root_file)["version"] == "0.6.0"
        @test Ramure.TOML.parsefile(root_file)["compat"]["Member"] == "0.5.3"
        @test Ramure.TOML.parsefile(member_file)["version"] == "0.5.3"
        @test Ramure.TOML.parsefile(member_file)["compat"]["Root"] == "0.6.0"
        @test occursin("# member comment", read(member_file, String))
    end
end

@testset "version preparation preserves unrelated TOML text and line endings" begin
    mktempdir() do root
        dir = _vp_test_repo(root, "A")
        file = joinpath(dir, "Project.toml")
        text = read(file, String)
        text = replace(text, "version = \"0.5.2\"" => "version = '0.5.2' # keep version")
        text = "# top comment\n" * text * "\n[other]\nversion = \"9.9.9\" # nested version\n"
        write(file, replace(text, "\n" => "\r\n"))
        run(`git -C $dir add Project.toml`)
        run(`git -C $dir commit -qm formatting`)
        run(`git -C $dir branch -f main HEAD`)
        _vp_test_feature(dir)
        before = read(file, String)
        plan = Ramure.prepare_versions("nav"; root=dir, choices=Dict("A" => :patch))
        Ramure.apply_versions!(plan)
        after = read(file, String)
        @test occursin("\r\n", after)
        @test occursin("version = '0.5.3' # keep version", after)
        @test occursin("version = \"9.9.9\" # nested version", after)
        @test occursin("# top comment", after)
        @test replace(after, "0.5.3" => "0.5.2") == before
    end
end

@testset "version preparation rejects stale dirty and linked inputs and retries partial groups" begin
    mktempdir() do root
        a = _vp_test_repo(root, "A")
        b = _vp_test_repo(root, "B")
        _vp_test_feature(a)
        _vp_test_feature(b)
        _vp_test_group(root, ("A", "B"))
        plan = Ramure.prepare_versions("nav"; root,
            choices=Dict("A" => :patch, "B" => :patch))
        first_file, second_file = plan.files
        write(first_file.path, first_file.after)
        Ramure.apply_versions!(plan)
        @test read(first_file.path, String) == first_file.after
        @test read(second_file.path, String) == second_file.after
        @test Ramure.git(a, "status", "--porcelain=v1", "--untracked-files=all") == " M Project.toml"
        @test Ramure.git(b, "status", "--porcelain=v1", "--untracked-files=all") == " M Project.toml"
        write(first_file.path, read(first_file.path, String) * "# user edit\n")
        @test_throws ArgumentError Ramure.apply_versions!(plan)
        @test occursin("# user edit", read(first_file.path, String))
    end

    mktempdir() do root
        dir = _vp_test_repo(root, "A")
        _vp_test_feature(dir)
        plan = Ramure.prepare_versions("nav"; root=dir, choices=Dict("A" => :patch))
        file = joinpath(dir, "Project.toml")
        write(file, read(file, String) * "# dirty\n")
        @test_throws ArgumentError Ramure.apply_versions!(plan)
        @test occursin("# dirty", read(file, String))
    end

    mktempdir() do root
        dir = _vp_test_repo(root, "A")
        _vp_test_feature(dir)
        plan = Ramure.prepare_versions("nav"; root=dir, choices=Dict("A" => :patch))
        write(joinpath(dir, "play.jl"), "changed again\n")
        run(`git -C $dir commit -qam advanced-head`)
        @test_throws ArgumentError Ramure.apply_versions!(plan)
    end

    mktempdir() do root
        dir = _vp_test_repo(root, "A")
        _vp_test_feature(dir)
        plan = Ramure.prepare_versions("nav"; root=dir, choices=Dict("A" => :patch))
        run(`git -C $dir update-ref refs/heads/dev HEAD`)
        @test_throws ArgumentError Ramure.apply_versions!(plan)
    end

    if Sys.isunix()
        mktempdir() do root
            dir = _vp_test_repo(root, "A")
            _vp_test_feature(dir)
            plan = Ramure.prepare_versions("nav"; root=dir, choices=Dict("A" => :patch))
            file = joinpath(dir, "Project.toml")
            run(`mv $file $dir/Real.toml`)
            symlink("Real.toml", file)
            @test_throws ArgumentError Ramure.apply_versions!(plan)
            @test islink(file)
        end
    end
end

@testset "version preparation canonicalizes roots reached through linked paths" begin
    if Sys.isunix()
        mktempdir() do root
            dir = _vp_test_repo(root, "A")
            _vp_test_feature(dir)
            link = joinpath(root, "Linked")
            symlink(dir, link)
            plan = Ramure.prepare_versions("nav"; root=link, choices=Dict("A" => :patch))
            row = only(plan.rows)
            @test plan.root == realpath(dir)
            @test row.root == realpath(dir)
            @test row.path == joinpath(realpath(dir), "Project.toml")
            Ramure.apply_versions!(plan)
            @test occursin("version = \"0.5.3\"", read(joinpath(dir, "Project.toml"), String))
            @test Ramure.git(dir, "status", "--porcelain=v1", "--untracked-files=all") == " M Project.toml"
        end
    end
end

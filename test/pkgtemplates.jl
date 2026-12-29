using Test, Ramure, TOML
@test isnothing(Base.get_extension(Ramure, :RamurePkgTemplatesExt))
@test_throws ArgumentError Ramure.package_template()
using PkgTemplates
@test !isnothing(Base.get_extension(Ramure, :RamurePkgTemplatesExt))
@testset "Opt-in Julia templates" begin
    mktempdir() do dir
        opts = (;dir, user="Example", authors=["Test"], julia=v"1.13")
        for (forge, host, name) in ((:github, "github.com", "FirstGame"), (:gitlab, "git.example.org", "SecondGame"))
            t = Ramure.package_template(;opts...,forge,host,ssh=forge==:gitlab)
            t(name)
            root = joinpath(dir,name)
            p = read_project(root)
            @test p.kind == :package
            @test p.version == v"0.1.0"
            @test !haskey(TOML.parsefile(joinpath(root,"Project.toml")), "etendu")
            run(`$(Base.julia_cmd()) --startup-file=no --project=$root -e "using Pkg; Pkg.test()"`)
            @test haskey(p.targets,"test")
            @test Ramure.git(root,"rev-parse","dev") == Ramure.git(root,"rev-parse","main")
            @test !inspect_repo(root).dirty
            @test occursin("/.ramure/", read(joinpath(root,".gitignore"),String))
            @test Ramure.git(root,"remote","get-url","origin") ==
                (forge==:github ? "https://github.com/Example/FirstGame.jl" : "git@git.example.org:Example/SecondGame.jl.git")
            @test isfile(joinpath(root,".gitlab-ci.yml")) == (forge==:gitlab)
            @test isdir(joinpath(root,".github","workflows")) == (forge==:github)
        end
        Template(;opts...,plugins=[!Git])("Plain")
        @test !haskey(TOML.parsefile(joinpath(dir,"Plain","Project.toml")),"ramure")
        Template(;opts...,plugins=[!Git, ProjectFile(version=v"0.1.0"), Ramure.template_plugin()])("LocalOnly")
        @test !isdir(joinpath(dir,"LocalOnly",".git"))
        @test read_project(joinpath(dir,"LocalOnly")).integration == "dev"
        @test_throws ArgumentError Ramure.package_template(;opts...,integration="main")
    end
end

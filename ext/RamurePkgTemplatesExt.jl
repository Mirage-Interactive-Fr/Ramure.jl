module RamurePkgTemplatesExt

import Ramure
import PkgTemplates as PT
using TOML

struct RamurePlugin <: PT.Plugin
    integration::String
    publication::String
end

template_plugin(; integration="dev", publication="main") =
    RamurePlugin(integration, publication)

PT.gitignore(::RamurePlugin) = ["/.ramure/"]

function PT.validate(p::RamurePlugin, t::PT.Template)
    PT.hasplugin(t, PT.ProjectFile) || throw(ArgumentError("Ramure requires ProjectFile"))
    p.integration != p.publication || throw(ArgumentError("Choose distinct branches"))
    for name in (p.integration, p.publication)
        Ramure.git(pwd(), "check-ref-format", "--branch", name) == name ||
            throw(ArgumentError("Invalid branch name"))
    end
    branch = PT.default_branch(t)
    isnothing(branch) || branch == p.publication ||
        throw(ArgumentError("Set Git(branch=...) to the Ramure publication branch"))
end

# Tests may rewrite Project.toml. Append after those hooks and before Git commits.
PT.priority(::RamurePlugin, ::typeof(PT.hook)) = 0
function PT.hook(p::RamurePlugin, ::PT.Template, dir::AbstractString)
    path = joinpath(dir, "Project.toml")
    doc = TOML.parsefile(path)
    haskey(doc, "ramure") && throw(ArgumentError("Project already configures Ramure"))
    cfg = Dict{String,Any}("schema"=>1, "kind"=>"package",
        "integration_line"=>p.integration, "publication_line"=>p.publication)
    if isfile(joinpath(dir, "test", "runtests.jl")) && !isfile(joinpath(dir,"test","Project.toml"))
        extras = get(get(doc, "targets", Dict()), "test", String[])
        cfg["targets"] = Dict("test"=>Dict("script"=>"test/runtests.jl", "extras"=>extras))
    end
    open(path,"a") do io
        println(io)
        TOML.print(io, Dict("ramure"=>cfg); sorted=true)
    end
    Ramure.read_project(dir)
end

PT.priority(::RamurePlugin, ::typeof(PT.posthook)) = 4
function PT.posthook(p::RamurePlugin, t::PT.Template, dir::AbstractString)
    PT.hasplugin(t, PT.Git) || return
    repo = Ramure.inspect_repo(dir)
    repo.root == realpath(dir) && repo.branch == p.publication && !repo.dirty ||
        throw(ArgumentError("Expected a clean generated repository on the publication branch"))
    Ramure.git(dir, "branch", "--no-track", p.integration, repo.head)
    return nothing
end

function package_template(; forge=:github, host=nothing, publication="main",
        integration="dev", ssh=false, version=v"0.1.0", plugins=[], kwargs...)
    forge in (:github, :gitlab) || throw(ArgumentError("Use template_plugin() for a custom forge"))
    domain = something(host, forge == :github ? "github.com" : "gitlab.com")
    defaults = Any[PT.ProjectFile(;version), PT.Git(;branch=publication, ssh), Ramure.template_plugin(;integration,publication)]
    if forge == :gitlab
        append!(defaults, Any[!PT.GitHubActions, !PT.TagBot, !PT.Dependabot, PT.GitLabCI()])
    end
    PT.Template(;host=domain,plugins=[defaults;plugins],kwargs...)
end

end

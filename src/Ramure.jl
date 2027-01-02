"""
Coordinated version control and release planning for Julia projects backed by Git.
"""
module Ramure

using TOML
import Pkg
# This submodule initializes before the artifact wrappers imported by Git.
# JuliaC installs artifacts under share/julia, which an explicit user depot
# can otherwise hide. Never change the caller’s environment or a Julia REPL.
module BundledDepot
function __init__()
    binary = Sys.iswindows() ? "ramure.exe" : "ramure"
    isfile(joinpath(Sys.BINDIR,binary)) || return
    depot = normpath(Sys.BINDIR,"..","share","julia")
    isdir(joinpath(depot,"artifacts")) || return
    depot in DEPOT_PATH || push!(DEPOT_PATH,depot)
end
end

import Git
using SHA: sha256
using FileWatching.Pidfile: mkpidlock
export init_repo!
export intent_plan, intent_summary, execute_intent!, intent_names, workspace_status
export propagation_plan, propagate!, line_plan, apply_line!, work_target
export patch_plan, publish_patch!, prepare_versions, apply_versions!
export ci_report, retry_ci!, registration_plan, registration_status, ledger_list
export qualification_status, qualify!
export sync_status, fetch_updates!, sync_branch!
export doctor, check_julia, julia_status, read_project, inspect_repo, plan_checkout, plan_release, next_version
export push_review, push_group!
export adoption_review, adopt_integration!
export documentation_pages
export battery_plan, battery_pin, run_battery
export feature_members, checkout!, integration_review, integrate!, resume!, operation_status
export member_tags, release_matrix, release_check, release_pin, set_release!, publish!, pending_publication, resume_publication!
export open_session!, session_sources, session_status, session_context, resolve_session!
export create_target!, prepare_target!, with_target, run_target, target_extras

function _template_extension()
    ext = Base.get_extension(@__MODULE__, :RamurePkgTemplatesExt)
    isnothing(ext) && throw(ArgumentError("Load PkgTemplates with using PkgTemplates before generating a package"))
    return ext
end

"""Return an opt-in PkgTemplates plugin. Load PkgTemplates first."""
template_plugin(; kwargs...) = _template_extension().template_plugin(; kwargs...)

"""Build a PkgTemplates template for GitHub or GitLab with Ramure enabled."""
package_template(; kwargs...) = _template_extension().package_template(; kwargs...)

include("project.jl")
include("qualification.jl")
include("sessions.jl")
include("targets.jl")
include("backend.jl")
include("git.jl")
include("initialization.jl")
include("workspace.jl")
include("battery.jl")
include("documentation.jl")
include("operations.jl")
include("release.jl")
include("publication_ci.jl")
include("matrix.jl")
include("push.jl")
include("daily.jl")
include("offline.jl")
include("lines.jl")
include("propagation.jl")
include("patch_release.jl")
include("ledger.jl")
include("version_preparation.jl")
include("registration.jl")
include("delivery.jl")
include("intents.jl")
include("indexops.jl")
include("branches.jl")
include("remotes.jl")
include("bootstrap.jl")
include("interactive.jl")
include("cli.jl")

end

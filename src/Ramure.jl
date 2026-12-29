"""
Read-only inspection and release planning for Julia projects backed by Git.
"""
module Ramure

using TOML
import Pkg
using SHA: sha256
using FileWatching.Pidfile: mkpidlock
export check_julia, julia_status, read_project, inspect_repo, plan_checkout, plan_release, next_version
export push_review, push_group!
export adoption_review, adopt_integration!
export feature_members, checkout!, integration_review, integrate!, resume!, operation_status
export member_tags, release_matrix, release_check, release_pin, set_release!, publish!, pending_publication, resume_publication!
export open_session!, session_sources, session_context, resolve_session!
export create_target!, prepare_target!, with_target, run_target, target_extras

include("project.jl")
include("sessions.jl")
include("targets.jl")
include("git.jl")
include("workspace.jl")
include("operations.jl")
include("release.jl")
include("matrix.jl")
include("push.jl")
include("cli.jl")

end

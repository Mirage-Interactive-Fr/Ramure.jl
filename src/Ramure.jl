"""
Read-only inspection and release planning for Julia projects backed by Git.
"""
module Ramure

using TOML
export read_project, inspect_repo, plan_checkout, plan_release, next_version

include("project.jl")
include("git.jl")
include("release.jl")
include("cli.jl")

end

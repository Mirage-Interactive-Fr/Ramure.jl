# Restore the bundled depot before Git initializes its artifact wrappers.
module BundledDepot
function __init__()
    depot = normpath(Sys.BINDIR,"..","share","julia")
    isdir(joinpath(depot,"artifacts")) || return
    depot in DEPOT_PATH || push!(DEPOT_PATH,depot)
end
end

import Ramure: main

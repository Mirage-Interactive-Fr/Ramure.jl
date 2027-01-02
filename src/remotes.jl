# Remote configuration is reviewed locally. Only push-branch contacts a remote;
# public rows never contain credentials, query strings or URL fragments.
const REMOTES_WORK_PREFIXES = ("feature/", "work/", "fix/", "bugfix/", "hotfix/")

function _remotes_name(root, name)
    occursin(r"^[A-Za-z0-9_][A-Za-z0-9._-]*\z", name) || invalid("Invalid remote name")
    occursin("..", name) && invalid("Invalid remote name")
    endswith(name, ".") && invalid("Invalid remote name")
    endswith(lowercase(name), ".lock") && invalid("Invalid remote name")
    try
        git(root, "check-ref-format", "refs/remotes/$name/HEAD")
    catch err
        err isa ProcessFailedException || rethrow()
        invalid("Invalid remote name")
    end
    return name
end

# Accept local paths (including Windows paths), standard URL schemes and the
# usual git@host:path form. Remote helpers, option-like values and credentials
# are refused rather than stored or exposed in a review.
function _remotes_url(url)
    isempty(url) && invalid("Missing remote URL")
    occursin(r"[[:cntrl:]]", url) && invalid("Invalid remote URL")
    (startswith(url, "-") || strip(url) != url || occursin('?', url) ||
     occursin('#', url) || occursin(r"^[A-Za-z][A-Za-z0-9+.-]*::", url)) &&
        invalid("Unsafe remote URL")
    matched = match(r"^([A-Za-z][A-Za-z0-9+.-]*)://(.*)$", url)
    if !isnothing(matched)
        lowercase(matched.captures[1]) in ("file", "git", "http", "https", "ssh") ||
            invalid("Unsupported remote URL scheme")
        authority = first(split(matched.captures[2], '/'; limit=2))
        occursin('@', authority) && invalid("Credential-bearing remote URLs are not allowed")
        any(isspace, url) && invalid("Invalid remote URL")
    else
        scp = match(r"^([^@/:\s]+)@([^/:\s]+):(.+)$", url)
        if !isnothing(scp)
            scp.captures[1] == "git" || invalid("Credential-bearing remote URLs are not allowed")
            any(isspace, url) && invalid("Invalid remote URL")
        elseif occursin('@', url) && occursin(':', url) && !isabspath(url)
            invalid("Credential-bearing remote URLs are not allowed")
        end
    end
    return url
end

function _remotes_config(root, key)
    try
        return String.(split(git(root, "config", "--get-all", key), '\n'; keepempty=false))
    catch err
        err isa ProcessFailedException || rethrow()
        return String[]
    end
end

function _remotes_oid(root, ref)
    try
        return git(root, "rev-parse", "--verify", "--quiet", ref)
    catch err
        err isa ProcessFailedException || rethrow()
        return ""
    end
end

function _remotes_tracking(root, name)
    output = git(root, "for-each-ref", "--format=%(refname) %(objectname)", "refs/remotes/$name")
    refs = Pair{String,String}[]
    for line in split(output, '\n'; keepempty=false)
        fields = split(line, ' '; limit=2)
        length(fields) == 2 || invalid("Unexpected remote-tracking ref")
        push!(refs, String(fields[1]) => String(fields[2]))
    end
    sort!(refs; by=first)
    return refs
end

function _remotes_snapshot(root)
    names = String.(split(git(root, "remote"), '\n'; keepempty=false))
    sort!(names)
    allunique(names) || invalid("Duplicate remote name")
    snapshot = NamedTuple[]
    for name in names
        _remotes_name(root, name)
        urls = _remotes_config(root, "remote.$name.url")
        pushurls = _remotes_config(root, "remote.$name.pushurl")
        tracking = _remotes_tracking(root, name)
        push!(snapshot, (; name, urls, pushurls, tracking))
    end
    return snapshot
end

function _remotes_row(action, name, urls, pushurls, tracking)
    fetch = join(map(destination_label, urls), ", ")
    push = isempty(pushurls) ? fetch : join(map(destination_label, pushurls), ", ")
    refs = join((ref * "=" * oid for (ref, oid) in tracking), ", ")
    return intent_row(action=action, name=name, origin=name == "origin",
        url=fetch, push_url=push, tracking=refs)
end

function _remotes_result(root, args, action, snapshot, rows, steps, external, extra=(); details=(;))
    identity = Any[]
    for remote in snapshot
        push!(identity, remote.name, remote.urls, remote.pushurls, remote.tracking)
    end
    public_rows = [sort!(collect(row); by=first) for row in rows]
    pin = intent_digest("ramure-remotes", 1, action, root, args, identity, extra,
        steps, external, public_rows)
    base = (; pin, rows, steps=String[steps...], external, root,
        args=String[args...], action=Symbol(action))
    return merge(base, details)
end

function _remotes_branch(root, branch)
    isempty(branch) && invalid("Missing branch")
    any(isspace, branch) && invalid("Invalid branch name")
    try
        check_branch(root, branch)
    catch err
        err isa ProcessFailedException || rethrow()
        invalid("Invalid branch name")
    end
    return branch
end

function _remotes_ancestor(root, ancestor, descendant)
    try
        git(root, "merge-base", "--is-ancestor", ancestor, descendant)
        return true
    catch err
        err isa ProcessFailedException || rethrow()
        return false
    end
end

function _remotes_remote_oid(root, branch)
    ref = "refs/heads/$branch"
    lines = split(git(root, "ls-remote", "--refs", "origin", ref), '\n'; keepempty=false)
    isempty(lines) && return ""
    length(lines) == 1 || invalid("Ambiguous remote branch response")
    fields = split(only(lines), '\t'; limit=2)
    length(fields) == 2 && fields[2] == ref || invalid("Unexpected remote branch response")
    oid = String(fields[1])
    occursin(r"^(?:[0-9a-f]{40}|[0-9a-f]{64})\z", oid) || invalid("Invalid remote commit")
    return oid
end

"""
    remotes_plan(root, args)

Review remote configuration without writing. `args` is empty to inspect all
remotes, or one of `["add", name, url]`, `["set-url", name, url]`,
`["remove", name]` and `["push-branch", branch]`. Adding, changing or removing
a remote requires that it has no remote-tracking refs. URL changes require one
fetch URL and no push-URL override. New and pushed URLs reject credentials and
remote helpers; inspection and removal redact existing URLs.

`push-branch` contacts only `origin` and accepts clean, ordinary feature, work,
fix, bugfix and hotfix branches, including a branch absent from the remote. Protected
integration/publication lines, disabled prefixes, stale tracking refs and
non-fast-forwards are refused. The returned pin binds raw URL configuration,
branch policy and remote ref state while `rows` contains only sanitized strings.
"""
function remotes_plan(root::String, args::Vector{String})
    repo = inspect_repo(root)
    root = repo.root
    args = String[args...]
    action = isempty(args) ? "inspect" : args[1]
    if action == "inspect"
        isempty(args) || invalid("Inspect takes no arguments")
    elseif action in ("add", "set-url")
        length(args) == 3 || invalid("Expected a remote name and URL")
    elseif action in ("remove", "push-branch")
        length(args) == 2 || invalid("Expected one remote or branch name")
    else
        invalid("Unknown remotes action")
    end
    snapshot = _remotes_snapshot(root)
    rows = Dict{String,String}[]
    if action == "inspect"
        for remote in snapshot
            push!(rows, _remotes_row("inspect", remote.name, remote.urls,
                remote.pushurls, remote.tracking))
        end
        steps = ["Inspect configured remotes without fetching or changing refs"]
        return _remotes_result(root, args, action, snapshot, rows, steps, false)
    elseif action == "add"
        name = _remotes_name(root, args[2])
        url = _remotes_url(args[3])
        findfirst(remote -> remote.name == name, snapshot) === nothing ||
            invalid("Remote already exists: $name")
        isempty(_remotes_tracking(root, name)) ||
            invalid("Remote-tracking refs already exist for $name")
        push!(rows, _remotes_row(action, name, [url], String[], Pair{String,String}[]))
        steps = ["Add the reviewed remote without fetching or creating tracking refs"]
        return _remotes_result(root, args, action, snapshot, rows, steps, false;
            details=(; name, url))
    elseif action == "set-url"
        name = _remotes_name(root, args[2])
        url = _remotes_url(args[3])
        index = findfirst(remote -> remote.name == name, snapshot)
        isnothing(index) && invalid("Missing remote: $name")
        remote = snapshot[index]
        length(remote.urls) == 1 || invalid("Expected exactly one fetch URL for $name")
        isempty(remote.pushurls) || invalid("Remove the push-URL override before changing $name")
        isempty(remote.tracking) || invalid("Remote-tracking refs exist for $name")
        only(remote.urls) == url && invalid("Remote URL is unchanged")
        row = _remotes_row(action, name, [url], String[], Pair{String,String}[])
        row["previous_url"] = join(map(destination_label, remote.urls), ", ")
        push!(rows, row)
        steps = ["Change only the reviewed remote URL without fetching or moving tracking refs"]
        return _remotes_result(root, args, action, snapshot, rows, steps, false;
            details=(; name, url))
    elseif action == "remove"
        name = _remotes_name(root, args[2])
        index = findfirst(remote -> remote.name == name, snapshot)
        isnothing(index) && invalid("Missing remote: $name")
        remote = snapshot[index]
        isempty(remote.tracking) || invalid("Remote-tracking refs exist for $name")
        push!(rows, _remotes_row(action, name, remote.urls, remote.pushurls, remote.tracking))
        steps = ["Remove the reviewed remote configuration only when it has no tracking refs"]
        return _remotes_result(root, args, action, snapshot, rows, steps, false;
            details=(; name))
    end

    branch = _remotes_branch(root, args[2])
    repo.dirty && invalid("Uncommitted changes at $root")
    check_idle(root)
    project = read_project(root)
    branch in (project.integration, project.publication) &&
        invalid("Protected lines cannot be pushed with this action")
    prefixes = filter(prefix -> startswith(branch, prefix), REMOTES_WORK_PREFIXES)
    length(prefixes) == 1 || invalid("Only feature, work, fix, bugfix and hotfix branches can be pushed")
    prefix = only(prefixes)
    prefix in project.work_prefixes || invalid("This work branch prefix is disabled")
    tip = _remotes_oid(root, "refs/heads/$branch")
    isempty(tip) && invalid("Missing local branch: $branch")
    occursin(r"^(?:[0-9a-f]{40}|[0-9a-f]{64})\z", tip) || invalid("Invalid local commit")
    index = findfirst(remote -> remote.name == "origin", snapshot)
    isnothing(index) && invalid("Missing origin")
    origin = snapshot[index]
    length(origin.urls) == 1 || invalid("Expected exactly one origin URL")
    url = _remotes_url(only(origin.urls))
    push_destination(root, url)
    remote_oid = _remotes_remote_oid(root, branch)
    tracking_oid = _remotes_oid(root, "refs/remotes/origin/$branch")
    (!isempty(tracking_oid) && tracking_oid != remote_oid && tracking_oid != tip) &&
        invalid("Remote-tracking ref changed for $branch")
    push_state = if remote_oid == tip
        :sent
    else
        (!isempty(remote_oid) && !_remotes_ancestor(root, remote_oid, tip)) &&
            invalid("Remote branch is not an ancestor; refusing a non-fast-forward push")
        :pending
    end
    push!(rows, intent_row(action=action, name="origin", origin=true, branch=branch,
        destination=destination_label(url), tip=tip, remote=remote_oid,
        tracking=tracking_oid, state=push_state, prefix=prefix,
        integration=project.integration, publication=project.publication))
    steps = ["Send only $branch to origin without force or tags",
        "Verify the remote and local branch tips"]
    return _remotes_result(root, args, action, snapshot, rows, steps, true,
        (branch, tip, remote_oid, tracking_oid, push_state, prefix,
         project.integration, project.publication, project.work_prefixes);
        details=(; branch, tip, remote_oid, tracking_oid, push_state, prefix))
end

"""Replan under the repository lock and apply only the action matching `plan.pin`."""
function remotes_apply!(plan)
    root = plan.root
    args = plan.args
    return with_locks([root => ""]) do
        current = remotes_plan(root, args)
        current.pin == plan.pin || invalid("Remotes plan changed. Review again.")
        if current.action === :add
            git(root, "remote", "add", "--no-tags", current.name, current.url)
            snapshot = _remotes_snapshot(root)
            index = findfirst(remote -> remote.name == current.name, snapshot)
            isnothing(index) && invalid("Remote add verification failed")
            remote = snapshot[index]
            (remote.urls == [current.url] && isempty(remote.pushurls) &&
             isempty(remote.tracking)) || invalid("Remote add verification failed")
        elseif current.action === Symbol("set-url")
            git(root, "remote", "set-url", current.name, current.url)
            snapshot = _remotes_snapshot(root)
            index = findfirst(remote -> remote.name == current.name, snapshot)
            isnothing(index) && invalid("Remote URL verification failed")
            remote = snapshot[index]
            (remote.urls == [current.url] && isempty(remote.pushurls) &&
             isempty(remote.tracking)) || invalid("Remote URL verification failed")
        elseif current.action === :remove
            git(root, "remote", "remove", current.name)
            snapshot = _remotes_snapshot(root)
            findfirst(remote -> remote.name == current.name, snapshot) === nothing ||
                invalid("Remote remove verification failed")
            isempty(_remotes_tracking(root, current.name)) ||
                invalid("Remote remove changed tracking refs")
        elseif current.action === Symbol("push-branch")
            if current.push_state === :pending
                _remotes_remote_oid(root, current.branch) == current.remote_oid ||
                    invalid("Remote branch changed. Review again.")
                _remotes_oid(root, "refs/heads/$(current.branch)") == current.tip ||
                    invalid("Local branch changed. Review again.")
                _remotes_oid(root, "refs/remotes/origin/$(current.branch)") == current.tracking_oid ||
                    invalid("Remote-tracking ref changed. Review again.")
                spec = current.tip * ":refs/heads/" * current.branch
                try
                    git(root, "push", "--atomic", "--no-follow-tags",
                        "--recurse-submodules=no", "--porcelain", "origin", spec)
                catch err
                    err isa ProcessFailedException || rethrow()
                    invalid("Push failed for $(current.branch). Review remote refs before retrying.")
                end
            end
            _remotes_remote_oid(root, current.branch) == current.tip ||
                invalid("Remote verification failed")
            _remotes_oid(root, "refs/heads/$(current.branch)") == current.tip ||
                invalid("Local branch moved during push")
            tracking = _remotes_oid(root, "refs/remotes/origin/$(current.branch)")
            if current.push_state === :pending
                (tracking == current.tracking_oid || tracking == current.tip) ||
                    invalid("Unexpected remote-tracking ref after push")
            else
                tracking == current.tracking_oid || invalid("Remote-tracking ref changed")
            end
        end
        return merge(current, (; state=:complete))
    end
end

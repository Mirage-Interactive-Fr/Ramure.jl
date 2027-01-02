"""Read the committed Markdown pages of the Documentation member without executing a build."""
function documentation_pages(root=pwd())
    cfg = definitions(root)
    group = table(table(cfg,"features"),"documentation")
    "Documentation" in get(group,"members",[]) || invalid("Declare Documentation in the documentation feature")
    row = table(table(cfg,"repositories"),"Documentation")
    dir = realpath(joinpath(root,expanduser(field(row,"path",""))))
    realpath(git(dir,"rev-parse","--show-toplevel")) == dir || invalid("Invalid documentation root")
    git(dir,"remote","get-url","origin") == field(row,"origin","") || invalid("Documentation origin mismatch")
    head = git(dir,"rev-parse","--verify","HEAD^{commit}")
    entries = git(dir,"ls-tree","-rlz",head,"--","docs/src/")
    blobs = NamedTuple[]
    total = 0
    for line in split(entries,'\0';keepempty=false)
        header,path = split(line,'\t';limit=2)
        endswith(lowercase(path),".md") || continue
        mode,kind,oid,bytes = split(header)
        mode in ("100644","100755") && kind == "blob" || invalid("Unsupported documentation entry: $path")
        startswith(path,"docs/src/") && !occursin(r"[[:cntrl:]]",path) || invalid("Invalid documentation path")
        size = parse(Int,bytes)
        total += size
        size <= 1024^2 && total <= 16*1024^2 && length(blobs)<2048 || invalid("Documentation exceeds preview limits")
        push!(blobs,(;path=String(path),oid=String(oid),size))
    end
    isempty(blobs) && invalid("No committed Markdown pages in docs/src")
    input = IOBuffer(join((b.oid*"\n" for b in blobs)))
    cmd = `$(git_cmd()) --no-optional-locks --no-replace-objects -C $dir cat-file --batch`
    data = IOBuffer(read(pipeline(cmd;stdin=input)))
    pages = map(blobs) do b
        readline(data) == "$(b.oid) blob $(b.size)" || invalid("Unexpected documentation object")
        source = String(read(data,b.size))
        isvalid(source) && !occursin('\0',source) && read(data,UInt8)==0x0a || invalid("Invalid Markdown: $(b.path)")
        title = match(r"(?m)^# +([^\r\n]+)",source)
        label = b.path == "docs/src/index.md" ? "Documentation" :
            isnothing(title) ? splitext(basename(b.path))[1] : strip(title[1])
        (;head,path=b.path,title=String(label),source)
    end
    return sort!(pages;by=p -> (p.path != "docs/src/index.md",p.path))
end

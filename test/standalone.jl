# Exercise the packaged CLI as an end user, isolated from the builder's Git,
# global config, SSH credentials and Julia depot. Run from Binaries.yml.
using Test
cli = abspath(only(ARGS)) * (Sys.iswindows() ? ".exe" : "")
@test isfile(cli)
mktempdir() do root
    home = mkdir(joinpath(root,"empty home"))
    project = mkdir(joinpath(root,"new project"))
    env = Dict("PATH"=>"","HOME"=>home,"USERPROFILE"=>home,"XDG_CONFIG_HOME"=>home,
               "GIT_CONFIG_NOSYSTEM"=>"1","GIT_CONFIG_GLOBAL"=>joinpath(home,".gitconfig"),
               "JULIA_DEPOT_PATH"=>joinpath(home,"depot"))
    function command(args...)
        buffer = IOBuffer()
        cmd = addenv(Cmd(`$cli $args`;dir=project),env)
        success(pipeline(cmd;stdout=buffer,stderr=stderr)) || error("Standalone command failed: ",first(args))
        String(take!(buffer))
    end
    function approve(args...)
        preview = command(args...,"--dry-run","--json")
        pin = match(r"\"pin\"\s*:\s*\"([a-f0-9]{64})\"",preview)
        @test !isnothing(pin)
        @test occursin("complete",command(args...,"--expect",pin[1],"--json"))
    end
    @testset "Standalone workflows without a system installation" begin
        approve("init")
        approve("identity","Example Author","author@example.invalid")
        write(joinpath(project,"hello world.txt"),"hello\n")
        approve("add",".")
        @test occursin("hello world.txt",command("diff"))
        approve("unstage","hello world.txt")
        approve("add",".")
        approve("commit","-m","Initial revision")
        @test occursin("Initial revision",command("history"))
        @test occursin("dev",command("branch"))
        @test occursin("dev",command("worktree"))
        @test occursin("dev",command("status"))
    end
end

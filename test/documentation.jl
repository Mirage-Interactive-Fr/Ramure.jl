using Test, Ramure, TOML

@testset "Documentation is indexed from Git without invoking build code" begin
    mktempdir() do root
        dir = mkdir(joinpath(root,"site"))
        run(`git init -q $dir`)
        run(`git -C $dir remote add origin $dir`)
        open(joinpath(root,"Project.toml"),"w") do io
            TOML.print(io,Dict("ramure"=>Dict("repositories"=>Dict(
                "Documentation"=>Dict("path"=>"site","origin"=>dir)),
                "features"=>Dict("documentation"=>Dict("members"=>["Documentation"])))))
        end
        src = mkpath(joinpath(dir,"docs","src"))
        write(joinpath(dir,"docs","make.jl"),"error(\"do not run\")")
        write(joinpath(src,"index.md"),"Home")
        page = joinpath(src,"A page.md")
        write(page,"# Démo\n")
        run(`git -C $dir add .`)
        run(`git -C $dir -c user.name=Tester -c user.email=test@example.invalid commit -qm initial`)
        write(page,"private")
        pages = documentation_pages(root)
        @test length(pages) == 2
        @test first(pages).path == "docs/src/index.md"
        @test last(pages).title == "Démo"
        @test last(pages).source == "# Démo\n"
        cd(root) do
            io = IOBuffer()
            @test Ramure.cli(["docs","docs/src/A page.md"],io) == 0
            @test String(take!(io)) == "# Démo\n"
            @test_throws ArgumentError Ramure.cli(["docs","../Project.toml"],io)
        end
        run(`git -C $dir remote set-url origin elsewhere`)
        @test_throws ArgumentError documentation_pages(root)
    end
end

# Cosmopolitan executables: with the `cosmocc` that `COSMOCC` or the PATH has, and else the part of it that is a lazy artifact (which is downloaded here the first time)
@testset "Cosmopolitan executables" begin
    root = StaticCompiler.cosmocc_root()
    host = Sys.ARCH === :aarch64 ? "aarch64" : "x86_64"
    @test StaticCompiler.cosmocc_root(root) == root
    @test_throws ArgumentError StaticCompiler.cosmocc_root(tempdir())
    withenv("COSMOCC" => tempdir()) do
        @test_throws ArgumentError StaticCompiler.cosmocc_root()
    end
    @test_throws ArgumentError StaticCompiler.output_name(CosmopolitanToolchain(root), StaticTarget("x86_64-apple-macosx11.0.0"), "x")
    @test StaticCompiler.output_name(CosmopolitanToolchain(root), StaticTarget("x86_64-unknown-linux-gnu"), "x") == "x.x86_64.elf"
    @test_throws ArgumentError compile_cosmopolitan(() -> 0, (), tempname(), "x"; root, archs = ("riscv64",))

    # The architectures that this host can make code for: its own, and x86-64 from an AArch64 host with an `llc` that has it (`COSMOCC_TEST_LLC`)
    llc = Dict{String,Any}()
    haskey(ENV, "COSMOCC_TEST_LLC") && (llc["x86_64"] = `$(ENV["COSMOCC_TEST_LLC"])`)
    archs = host == "aarch64" && haskey(llc, "x86_64") ? ("x86_64", "aarch64") : (host,)

    function hello_cosmo()
        println(c"Hello from cosmopolitan!")
        return 0
    end
    dir = mktempdir()
    path = compile_cosmopolitan(hello_cosmo, (), dir, "hello_cosmo"; root, archs, llc)
    @test path == joinpath(dir, "hello_cosmo.com")
    @test isfile(path)
    @test readdir(dir) == ["hello_cosmo.com"]
    # (an APE is run through the shell: the system would not `exec` it)
    @test read(Sys.iswindows() ? `$path` : `/bin/sh $path`, String) == "Hello from cosmopolitan!\n"
end

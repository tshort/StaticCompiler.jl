# Cosmopolitan executables: with the `cosmocc` that `COSMOCC` or the PATH has, and else the part of it that is a lazy artifact (which is downloaded here the first time)
@testset "The flags of cosmocc" begin
    f = StaticCompiler.cosmocc_flags(`-mtiny -s -O2 -g -Wall -DFOO -I include -std=c11 -fno-pie -Xx86_64-mavx2 -Xx86_64-mno-sse4.2 -Xaarch64-march=armv8.2-a -lm -L/opt/lib -Wl,-Map=x.map -z noexecstack foo.o`)
    @test f.mode === :tiny && f.strip && !f.verbose && !f.fastmath
    @test f.link == ["-lm", "-L/opt/lib", "-Wl,-Map=x.map", "-z", "noexecstack"]
    @test f.objects == ["foo.o"]
    @test f.features == Dict("x86_64" => ["+avx2", "-sse4.2"])
    @test f.cpu == Dict("aarch64" => "armv8.2-a")
    @test isempty(f.ignored) # (the flags of the compilation of C are not reported)
    @test StaticCompiler.cosmocc_flags(f) === f
    @test StaticCompiler.cosmocc_flags("-mtiny -s") == StaticCompiler.cosmocc_flags(["-mtiny", "-s"]) == StaticCompiler.cosmocc_flags(`-s -mtiny`)
    @test StaticCompiler.cosmocc_flags(`-ffast-math -mavx2 -mno-fma`).fastmath
    both = StaticCompiler.cosmocc_flags(`-mavx2 -march=haswell`)
    @test both.features == Dict("x86_64" => ["+avx2"], "aarch64" => ["+avx2"]) && both.cpu == Dict("x86_64" => "haswell", "aarch64" => "haswell")
    @test StaticCompiler.cosmocc_flags(``) == StaticCompiler.CosmoccFlags()
    @test_throws ArgumentError StaticCompiler.cosmocc_flags(`-mtiny -mdbg`)
    @test_throws ArgumentError StaticCompiler.cosmocc_flags(`-o out foo.o`)
    @test_throws ArgumentError StaticCompiler.cosmocc_flags(`-march=native`)
    @test_throws ArgumentError StaticCompiler.cosmocc_flags(`foo.c`)
    @test_logs (:warn, r"not used.*--frobnicate") StaticCompiler.cosmocc_flags(`--frobnicate -mtiny`)
    # (the target of an architecture: the registers that cosmopolitan keeps for itself, and what the flags say)
    tc = CosmopolitanToolchain("/nonexistent"; flags = `-Xaarch64-mfp16fml -Xx86_64-mavx2`)
    arm = StaticCompiler.cosmopolitan_target(tc, "aarch64")
    @test StaticCompiler.target_triple(arm) == StaticCompiler.target_triple(StaticTarget("aarch64-unknown-linux-gnu")) && arm.toolchain === tc
    @test arm.machine.features == "+fp16fml,+reserve-x18,+reserve-x28"
    @test StaticCompiler.cosmopolitan_target(tc, "x86_64").machine.features == "+avx2"
    @test_throws ArgumentError StaticCompiler.cosmopolitan_target(tc, "riscv64")
    @test StaticCompiler.cosmo_systems(CosmopolitanToolchain("/x"; flags = `-moptlinux`)) == "linux" && StaticCompiler.cosmo_systems(tc) == "-1"
end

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

    # the tiny libraries make a smaller program that does the same, and `-s` a smaller one still
    tiny = compile_cosmopolitan(hello_cosmo, (), dir, "hello_tiny"; root, archs, llc, cflags = `-mtiny -s`)
    @test filesize(tiny) < filesize(path)
    @test read(Sys.iswindows() ? `$tiny` : `/bin/sh $tiny`, String) == "Hello from cosmopolitan!\n"
    # (the part that is downloaded has no libraries for the modes that are for Linux only)
    isdir(joinpath(root, "x86_64-linux-cosmo", "lib", "tinylinux")) ||
        @test_throws ArgumentError compile_cosmopolitan(hello_cosmo, (), dir, "x"; root, archs, llc, cflags = `-mtinylinux`)
end

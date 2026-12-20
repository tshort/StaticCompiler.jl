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
    arm = StaticCompiler.cosmopolitan_static_target(tc, "aarch64")
    @test StaticCompiler.target_triple(arm) == StaticCompiler.target_triple(StaticTarget("aarch64-unknown-linux-gnu")) && arm.toolchain === tc
    @test arm.machine.features == "+fp16fml,+reserve-x18,+reserve-x28"
    @test StaticCompiler.cosmopolitan_static_target(tc, "x86_64").machine.features == "+avx2"
    @test_throws ArgumentError StaticCompiler.cosmopolitan_static_target(tc, "riscv64")
    @test StaticCompiler.cosmo_systems(CosmopolitanToolchain("/x"; flags = `-moptlinux`)) == "linux" && StaticCompiler.cosmo_systems(tc) == "-1"
end

@testset "Cosmopolitan executables" begin
    root = StaticCompiler.cosmocc_root()
    host = Sys.ARCH === :aarch64 ? "aarch64" : "x86_64"
    @test StaticCompiler.cosmocc_root(root) == root
    if !Sys.iswindows() # (the `cosmocc` of a distribution stands for it: `Sys.which("cosmocc")` finds that)
        fake = mktempdir()
        mkpath(joinpath(fake, "bin"))
        foreach(f -> symlink(joinpath(root, "bin", f), joinpath(fake, "bin", f)), readdir(joinpath(root, "bin")))
        foreach(d -> symlink(joinpath(root, d), joinpath(fake, d)), ("x86_64-linux-cosmo", "aarch64-linux-cosmo"))
        write(joinpath(fake, "bin", "cosmocc"), "#!/bin/sh\n")
        @test StaticCompiler.cosmocc_root(joinpath(fake, "bin", "cosmocc")) == realpath(fake)
    end
    @test_throws ArgumentError StaticCompiler.cosmocc_root(tempdir())
    withenv("COSMOCC" => tempdir()) do
        @test_throws ArgumentError StaticCompiler.cosmocc_root()
    end
    @test_throws ArgumentError StaticCompiler.output_name(CosmopolitanToolchain(root), StaticTarget("x86_64-apple-macosx11.0.0"), "x")
    @test StaticCompiler.output_name(CosmopolitanToolchain(root), StaticTarget("x86_64-unknown-linux-gnu"), "x") == "x.x86_64.elf"
    @test_throws ArgumentError compile_cosmopolitan(() -> 0, (), tempname(), "x"; cosmocc = root, archs = ("riscv64",))

    # The architectures that this host can make code for: its own, and x86-64 from an AArch64 host with an `llc` that has it (`COSMOCC_TEST_LLC`)
    llc = Dict{String,Any}()
    haskey(ENV, "COSMOCC_TEST_LLC") && (llc["x86_64"] = `$(ENV["COSMOCC_TEST_LLC"])`)
    archs = host == "aarch64" && haskey(llc, "x86_64") ? ("x86_64", "aarch64") : (host,)

    function hello_cosmo()
        println(c"Hello from cosmopolitan!")
        return 0
    end
    dir = mktempdir()
    path = compile_cosmopolitan(hello_cosmo, (), dir, "hello_cosmo"; cosmocc = root, archs, llc)
    @test path == joinpath(dir, "hello_cosmo.com")
    @test isfile(path)
    @test readdir(dir) == ["hello_cosmo.com"]
    # (an APE is run through the shell: the system would not `exec` it)
    @test read(StaticCompiler.ape_command(path), String) == "Hello from cosmopolitan!\n"

    # the tiny libraries make a smaller program that does the same, and `-s` a smaller one still
    tiny = compile_cosmopolitan(hello_cosmo, (), dir, "hello_tiny"; cosmocc = root, archs, llc, cflags = `-mtiny -s`)
    @test filesize(tiny) < filesize(path)
    @test read(StaticCompiler.ape_command(tiny), String) == "Hello from cosmopolitan!\n"
    # (the part that is downloaded has no libraries for the modes that are for Linux only)
    isdir(joinpath(root, "x86_64-linux-cosmo", "lib", "tinylinux")) ||
        @test_throws ArgumentError compile_cosmopolitan(hello_cosmo, (), dir, "x"; cosmocc = root, archs, llc, cflags = `-mtinylinux`)
end

@testset "compile_cosmopolitan checks the signature, generate_cosmopolitan does not" begin
    root = StaticCompiler.cosmocc_root()
    host = Sys.ARCH === :aarch64 ? "aarch64" : "x86_64"
    unstable(x) = x > 0 ? 1 : 1.0 # (does not infer to a concrete type)
    @test_throws ErrorException compile_cosmopolitan(unstable, (Int,), mktempdir(), "u"; cosmocc = root, archs = (host,))
    # the lower-level one is the callback and the arguments of `generate_executable`: here a program that is made the same way
    function hello_low()
        println(c"low")
        return 0
    end
    dir = mktempdir()
    path = StaticCompiler.generate_cosmopolitan(hello_low, (), dir, "low"; cosmocc = root, archs = (host,))
    @test path == joinpath(dir, "low.com") && read(StaticCompiler.ape_command(path), String) == "low\n"
    # the targets are the targets of the executable: made by `cosmopolitan_static_targets`, or by hand, and the callback is what makes the program of each
    tc = CosmopolitanToolchain(root)
    targets = StaticCompiler.cosmopolitan_static_targets(tc, (host,))
    @test length(targets) == 1 && StaticCompiler.cosmo_arch(only(targets)) == host
    seen = String[]
    path = StaticCompiler.generate_cosmopolitan(targets) do target
        push!(seen, StaticCompiler.cosmo_arch(target))
        StaticCompiler.generate_executable(hello_low, (), dir, "cb"; target)
    end
    @test seen == [host] && path == joinpath(dir, "cb.com") && read(StaticCompiler.ape_command(path), String) == "low\n"

    # `target=` is the target of the executable, with what it says of the CPU and the features
    custom = StaticTarget("$host-unknown-linux-gnu", "generic", host == "aarch64" ? "+reserve-x18,+reserve-x28" : ""; toolchain = tc, retarget = true)
    path = compile_cosmopolitan(hello_low, (), dir, "mine"; target = custom)
    @test path == joinpath(dir, "mine.com") && read(StaticCompiler.ape_command(path), String) == "low\n"
    path = compile_cosmopolitan(hello_low, (), dir, "mine2"; target = [custom])
    @test isfile(path)
    # (and not with what makes the targets)
    @test_throws r"`archs`, `cflags`" compile_cosmopolitan(hello_low, (), dir, "x"; target = custom, archs = (host,), cflags = `-mtiny`)

    # the targets of one executable are checked
    other_arch = host == "aarch64" ? "x86_64" : "aarch64"
    foreign = StaticCompiler.cosmopolitan_static_target(tc, other_arch)
    @test_throws r"no code generator" StaticCompiler.generate_cosmopolitan(identity, [foreign]) # (no `llc`)
    @test_throws r"two for" StaticCompiler.generate_cosmopolitan(identity, [targets[1], targets[1]])
    @test_throws r"same toolchain" StaticCompiler.generate_cosmopolitan(identity, [targets[1], StaticCompiler.cosmopolitan_static_target(CosmopolitanToolchain(root; flags = `-mtiny`), other_arch; llc = `llc`)])
    @test_throws r"`CosmopolitanToolchain`" StaticCompiler.generate_cosmopolitan(identity, [StaticTarget("$host-unknown-linux-gnu"; retarget = true)])
    @test_throws r"at least one" StaticCompiler.generate_cosmopolitan(identity, StaticTarget[])
end

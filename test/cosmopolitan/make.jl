# Makes a cosmopolitan executable on this host, for its own architecture: `julia test/cosmopolitan/make.jl outdir`.
# It is kept as `outdir/<host>/<arch>/hello.com`, for `test/cosmopolitan/run.jl` to run on the machines of the same architecture, whatever their system (the point of a cosmopolitan executable: one file for Linux, macOS, Windows and the BSDs).
# The program prints a line and returns `argc + 41`: 42 when it is run with no arguments. It is linked with the `cosmocc` of `COSMOCC` or the PATH, or with the lazy artifact.
# (Julia's LLVM has the code generator for the host's architecture only, so what is made here has one architecture: the other one needs an `llc`, which `compile_cosmopolitan` can be given.)

import Pkg
Pkg.activate(temp = true; io = devnull)
Pkg.develop(path = dirname(dirname(@__DIR__)); io = devnull)
Pkg.add("StaticTools"; io = devnull) # (for the strings of C)
using StaticCompiler, StaticTools

cosmo_main(argc::Int, argv::Ptr{Ptr{UInt8}}) = (println(c"Hello from cosmopolitan"); (argc + 41) % Int)

arch = Sys.ARCH === :aarch64 ? "aarch64" : Sys.ARCH === :x86_64 ? "x86_64" : error("no cosmopolitan executable for $(Sys.ARCH)")
host = string(arch, "-", Sys.iswindows() ? "windows" : Sys.islinux() ? "linux" : Sys.isapple() ? "macos" : string(Sys.KERNEL))
outdir = joinpath(abspath(ARGS[1]), host, arch)
mkpath(outdir)
path = compile_cosmopolitan(cosmo_main, (Int, Ptr{Ptr{UInt8}}), outdir, "hello"; archs = (arch,))
println("made ", path, " (", filesize(path), " bytes)")
haskey(ENV, "GITHUB_STEP_SUMMARY") && open(io -> println(io, "\n### Made on ", host, "\n\n`", basename(path), "`, ", filesize(path), " bytes, for `", arch, "`"), ENV["GITHUB_STEP_SUMMARY"], "a")

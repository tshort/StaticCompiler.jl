## Cosmopolitan executables: one file that runs on Linux, macOS, Windows and the BSDs, on x86-64 and AArch64
#
# A "fat" cosmopolitan executable (an APE, "actually portable executable") is made of one ELF program for each architecture, linked statically with the cosmopolitan libc, and merged by `apelink`.
# The toolchain is the distribution of `cosmocc` (https://cosmo.zip/pub/cosmocc/, https://github.com/jart/cosmopolitan), which the user has: the directory that it was unpacked in.
# Its tools are APEs themselves, so they run on the host that the programs are made on.

"""
```julia
CosmopolitanToolchain(root = cosmocc_root(); flags = ``)
```

Link the objects of one architecture into a static ELF program with the C library of [cosmopolitan](https://justine.lol/cosmopolitan/), using the GNU linker of a `cosmocc` distribution (`root` is the directory it was unpacked in:
see [`cosmocc_root`](@ref)). The architecture is the target's (`x86_64` or `aarch64`, of a `-linux-` triple). Two of these programs are merged into an executable that runs on every system and both architectures by
[`apelink`](@ref), which [`compile_cosmopolitan`](@ref) does.

`flags` are added to the command that links.
"""
struct CosmopolitanToolchain <: Toolchain
    root::String
    flags::Cmd
end
CosmopolitanToolchain(root::AbstractString = cosmocc_root(); flags = ``) = CosmopolitanToolchain(String(root), flags isa Cmd ? flags : `$flags`)
Base.:(==)(a::CosmopolitanToolchain, b::CosmopolitanToolchain) = a.root == b.root && a.flags == b.flags

# the architectures that the executables run on (what `cosmocc` has)
const COSMOPOLITAN_ARCHS = ("x86_64", "aarch64")

# the tool of a `cosmocc` distribution
# (an APE starts with a shell script, which the shell runs where the system would not: `execve` fails with `ENOEXEC` on macOS, Linux without the loader and the BSDs. Windows runs it as the program that it also is)
cosmo_bin(tc::CosmopolitanToolchain, name::AbstractString) = Sys.iswindows() ? `$(joinpath(tc.root, "bin", name))` : `/bin/sh $(joinpath(tc.root, "bin", name))`
cosmo_file(tc::CosmopolitanToolchain, name::AbstractString) = joinpath(tc.root, "bin", name)
cosmo_lib(tc::CosmopolitanToolchain, arch::AbstractString) = joinpath(tc.root, "$arch-linux-cosmo", "lib")

"""
    cosmocc_root(root = nothing) -> String

The directory of a `cosmocc` distribution (the unpacked `cosmocc.zip` of <https://cosmo.zip/pub/cosmocc/>, which has `bin`, `x86_64-linux-cosmo` and `aarch64-linux-cosmo`). It is the first that is found of
1. `root`, if it is given (an error if it is not a distribution),
2. the directory in the environment variable `COSMOCC` (an error if it is not a distribution),
3. the directory that has the `cosmocc` that is on the `PATH`, if it is a distribution that has what is needed to link,
4. the part of `cosmocc` that is needed to link, which is downloaded when it is first needed (a lazy artifact, mirrored at <https://github.com/brenhinkeller/cosmopolitan-artifact-mirror>; about 57 MB, 170 MB unpacked).
"""
function cosmocc_root(root::Union{AbstractString,Nothing} = nothing)
    root === nothing || return checked_cosmocc(root)
    env = get(ENV, "COSMOCC", "")
    isempty(env) || return checked_cosmocc(env)
    cc = Sys.which("cosmocc")
    if cc !== nothing
        dir = dirname(dirname(realpath(cc)))
        isnothing(missing_cosmo_files(dir)) && return dir
    end
    return cosmocc_artifact()
end

# the directory, if it is a `cosmocc` distribution
function checked_cosmocc(dir::AbstractString)
    missing = missing_cosmo_files(dir)
    isnothing(missing) || throw(ArgumentError("`$dir` is not a `cosmocc` distribution: it has no `$missing` (the directory is the unpacked `cosmocc.zip`, which has `bin`, `x86_64-linux-cosmo` and `aarch64-linux-cosmo`)"))
    return String(dir)
end

# the part of `cosmocc` that is a lazy artifact (see `Artifacts.toml`): downloaded by this call, the first time
cosmocc_artifact() = LazyArtifacts.artifact"cosmocc"

# the first file that a `cosmocc` distribution should have and the directory lacks, or `nothing`
function missing_cosmo_files(dir::AbstractString)
    for file in ("bin/apelink", "bin/fixupobj", "bin/ape-x86_64.elf", "bin/ape-aarch64.elf", "bin/ape-m1.c",
                 "bin/x86_64-linux-cosmo-gcc", "bin/aarch64-linux-cosmo-gcc",
                 "x86_64-linux-cosmo/lib/crt.o", "x86_64-linux-cosmo/lib/ape.o", "x86_64-linux-cosmo/lib/ape.lds", "x86_64-linux-cosmo/lib/libcosmo.a",
                 "aarch64-linux-cosmo/lib/crt.o", "aarch64-linux-cosmo/lib/aarch64.lds", "aarch64-linux-cosmo/lib/libcosmo.a")
        ispath(joinpath(dir, file)) || return file
    end
    return nothing
end

# the architecture that a target is linked for, which has to be one that cosmopolitan has
function cosmo_arch(target::StaticTarget)
    triple = target_triple(target)
    arch = triple_arch(triple)
    (arch in COSMOPOLITAN_ARCHS && triple_os(triple) === :linux) ||
        throw(ArgumentError("`CosmopolitanToolchain` links a target of `x86_64` or `aarch64` Linux (`$(first(COSMOPOLITAN_ARCHS))-unknown-linux-gnu`), not `$triple`"))
    return arch
end

output_name(::CosmopolitanToolchain, target, name::AbstractString; kind::Symbol = :executable) =
    kind === :shared ? throw(ArgumentError("`CosmopolitanToolchain` makes executables, not shared libraries")) : "$name.$(cosmo_arch(target)).elf"

# Link one architecture: the objects are made ready by `fixupobj` of the distribution (which edits them in place), and so is the program that is made
function link(tc::CosmopolitanToolchain, target::StaticTarget, inputs::Vector{String}, output::String; kind::Symbol = :executable, entry = nothing, cflags = ``)
    kind === :executable || throw(ArgumentError("`CosmopolitanToolchain` makes executables, not shared libraries"))
    any(endswith(".ll"), inputs) && throw(ArgumentError("`CosmopolitanToolchain` links objects, not LLVM IR: make the objects (an `llc` for the architecture, if Julia's LLVM does not have it: see `StaticTarget`)"))
    isnothing(entry) || throw(ArgumentError("`CosmopolitanToolchain` links objects that have a `main` already (`entry` is not used)"))
    arch = cosmo_arch(target)
    lib = cosmo_lib(tc, arch)
    for input in inputs
        run(`$(cosmo_bin(tc, "fixupobj")) $input`)
    end
    gcc = cosmo_bin(tc, "$arch-linux-cosmo-gcc")
    flags = `-static -nostdlib -no-pie -fuse-ld=bfd -Wl,-z,noexecstack -Wl,-z,norelro -Wl,--gc-sections -L$lib`
    if arch == "x86_64"
        run(`$gcc -o $output $(joinpath(lib, "ape.o")) $(joinpath(lib, "crt.o")) $flags -Wl,-T,$(joinpath(lib, "ape.lds")) -Wl,-z,common-page-size=4096 -Wl,-z,max-page-size=16384 -Os $inputs -lcosmo $(tc.flags) $cflags`)
    else
        run(`$gcc -o $output $(joinpath(lib, "crt.o")) $flags -Wl,-T,$(joinpath(lib, "aarch64.lds")) -Wl,-z,common-page-size=16384 -Wl,-z,max-page-size=16384 -Os $inputs -lcosmo $(tc.flags) $cflags`)
    end
    run(`$(cosmo_bin(tc, "fixupobj")) $output`)
    return output
end

"""
    apelink(toolchain::CosmopolitanToolchain, elfs::Vector{String}, output::String) -> output

Merge the programs that [`link`](@ref) made for the architectures (an `x86_64` and an `aarch64` ELF, or only one of them) into one cosmopolitan executable, which runs on every system that cosmopolitan supports.
The one for macOS on AArch64 is run by the loader that `apelink` embeds, which is compiled by the system's `cc` the first time.
"""
function apelink(tc::CosmopolitanToolchain, elfs::Vector{String}, output::String)
    bin = cosmo_bin(tc, "apelink")
    loaders = String[]
    for elf in elfs
        occursin("x86_64", basename(elf)) && push!(loaders, "-l", cosmo_file(tc, "ape-x86_64.elf"))
        occursin("aarch64", basename(elf)) && push!(loaders, "-l", cosmo_file(tc, "ape-aarch64.elf"))
    end
    run(`$bin -V -1 $(loaders) -M $(cosmo_file(tc, "ape-m1.c")) -o $output $elfs`)
    chmod(output, 0o755)
    return output
end

"""
```julia
compile_cosmopolitan(f, types = (), path = pwd(), name = fix_name(f);
    root = cosmocc_root(),
    archs = ("x86_64", "aarch64"),
    llc = Dict(),
    flags = ``,
    kwargs...
)
```

Compile `f` to a [cosmopolitan](https://justine.lol/cosmopolitan/) executable, `path/name.com`, a single file that runs on Linux, macOS, Windows and the BSDs, on x86-64 and AArch64 (an "actually portable executable").
The program is compiled once for each of the architectures `archs` and linked with the C library of cosmopolitan by the tools of a `cosmocc` distribution (`root`: see [`cosmocc_root`](@ref), and [`CosmopolitanToolchain`](@ref)).

Where Julia's LLVM has no code generator for an architecture (the one that is not the host's), an `llc` of the version of LLVM that Julia has is needed for it: `llc = Dict("x86_64" => `/path/to/llc`)`.
The other keywords are those of [`compile_executable`](@ref).

The executable is a shell script and a program at once, which is how it starts on every system: the shell of a terminal runs it directly, but `run` of Julia (which `exec`s) has to be given the shell: ``run(`sh path/name.com`)``.
"""
compile_cosmopolitan(f::Function, types=(), args...; also_expose::Vector=Tuple[], kwargs...) = compile_cosmopolitan(vcat(entry_list(f, types), also_expose), args...; kwargs...)
function compile_cosmopolitan(funcs::Union{Array,Tuple}, path::String=pwd(), filename::String=fix_name(first(first(funcs)));
        root = nothing,
        archs = COSMOPOLITAN_ARCHS,
        llc = Dict{String,Any}(),
        flags = ``,
        kwargs...
    )
    tc = CosmopolitanToolchain(cosmocc_root(root); flags)
    archs = collect(String, archs)
    all(in(COSMOPOLITAN_ARCHS), archs) && !isempty(archs) || throw(ArgumentError("`archs` are `\"x86_64\"` and `\"aarch64\"`, not $(repr(archs))"))
    mkpath(path)
    elfs = String[]
    for arch in archs
        target = StaticTarget("$arch-unknown-linux-gnu"; toolchain = tc, retarget = true, llc = get(llc, arch, nothing))
        isnothing(target.llc) && !julia_llvm_has(target_triple(target)) &&
            throw(ArgumentError("Julia's LLVM has no code generator for $arch: give an `llc` of the same version of LLVM that has it (`llc = Dict(\"$arch\" => `/path/to/llc`)`), or leave $arch out of `archs`"))
        push!(elfs, generate_executable(funcs, path, filename; target, kwargs...))
    end
    output = joinpath(abspath(path), filename * ".com")
    apelink(tc, elfs, output)
    foreach(rm, elfs)
    rm(joinpath(path, filename * ".o"); force = true) # (the object of the last architecture)
    return output
end

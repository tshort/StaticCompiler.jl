## Cosmopolitan executables: one file that runs on Linux, macOS, Windows and the BSDs, on x86-64 and AArch64
#
# A "fat" cosmopolitan executable (an APE, "actually portable executable") is made of one ELF program for each architecture, linked statically with the cosmopolitan libc, and merged by `apelink`.
# The toolchain is the distribution of `cosmocc` (https://cosmo.zip/pub/cosmocc/, https://github.com/jart/cosmopolitan), which the user has: the directory that it was unpacked in.
# Its tools are APEs themselves, so they run on the host that the programs are made on.
#
# `cosmocc` is a driver that compiles C for both architectures and links. Here the code is Julia's, made by LLVM, so what of the driver's command line matters is what it says about the link and about the machine: the mode of the
# libraries (`-mtiny`), `-Xx86_64` and `-Xaarch64`, the libraries and the objects. `cosmocc_flags` reads those (and says which it did not use).

"""
    CosmoccFlags

What the command line of `cosmocc` says that matters to a program that is made by Julia's compiler: made by [`cosmocc_flags`](@ref).

* `mode`: the libraries of cosmopolitan that are linked: `:default`, `:tiny` (`-mtiny`: smaller programs, with less checking of what the caller does), `:dbg`, `:sysv`, `:optlinux` or `:tinylinux` (the last two are for Linux only)
* `fastmath`: the start file for `-ffast-math`
* `strip`: no symbol table in the executable (`-s`)
* `verbose`: the commands that are run are printed (`-v`)
* `link`: what is given to the linker, for every architecture (`-l`, `-L`, `-Wl,`, `-z`, `-e`, `-u`)
* `objects`: the objects and archives to link (`.o`, `.a`), as `cosmocc` makes them: the one for AArch64 of `dir/name.o` is `dir/.aarch64/name.o`
* `cpu`, `features`: for each architecture, the CPU and the features that the code is made for (`-march=`, `-mcpu=`, `-m<feature>`, `-mno-<feature>`; `-Xx86_64` and `-Xaarch64` before one say which architecture it is for)
* `ignored`: the flags that were not used (those of the compilation of C: Julia's compiler makes the code)
"""
Base.@kwdef struct CosmoccFlags
    mode::Symbol = :default
    fastmath::Bool = false
    strip::Bool = false
    verbose::Bool = false
    link::Vector{String} = String[]
    objects::Vector{String} = String[]
    cpu::Dict{String,String} = Dict{String,String}()
    features::Dict{String,Vector{String}} = Dict{String,Vector{String}}()
    ignored::Vector{String} = String[]
end
# the same flags, with some changed (`CosmoccFlags(flags; strip = true)`)
CosmoccFlags(f::CosmoccFlags; changes...) = CosmoccFlags(; (name => getfield(f, name) for name in fieldnames(CosmoccFlags))..., changes...)
Base.:(==)(a::CosmoccFlags, b::CosmoccFlags) = all(getfield(a, i) == getfield(b, i) for i in 1:fieldcount(CosmoccFlags))

# the architectures that the executables run on (what `cosmocc` has)
const COSMOPOLITAN_ARCHS = ("x86_64", "aarch64")

# the modes of the libraries, by the flag of `cosmocc` that says it
const COSMOCC_MODES = Dict("-mtiny" => :tiny, "-mdbg" => :dbg, "-msysv" => :sysv, "-moptlinux" => :optlinux, "-mtinylinux" => :tinylinux)
# the flags that have a value that is the next argument (`-z noexecstack`, `-I dir`, `-x c`): the value goes with the flag
const COSMOCC_JOINED = ("-e", "-z", "-T", "-L", "-I", "-D", "-U", "-MF", "-MT", "-MQ", "-iquote", "-isystem", "-include", "--param", "-x", "-u")
# the flags of the compilation of C, which Julia's compiler has no use for (not said to be ignored: `-O2`, `-g` and the others are in every command line)
const COSMOCC_COMPILE_ONLY = r"^-(O.?|g.*|W(?!l,).*|f(?!fast-math$|unsafe-math-optimizations$).*|D.*|U.*|I.*|std=.*|pipe|c|m64|mcosmo|mgcc|mclang|MD|MMD|MF.*|MT.*|MQ.*|iquote|isystem|include|x.*|w|pedantic.*|ansi|param|save-temps|no-pie|pie|static|nostdlib|nostdinc)$"

# the arguments of a command line (a `Cmd`, a vector of strings, or a string that is split as a shell does)
cosmocc_arguments(args::Cmd) = String.(args.exec)
cosmocc_arguments(args::AbstractVector) = String.(args)
cosmocc_arguments(args::AbstractString) = String.(Base.shell_split(args))

# a `-m<feature>` flag of a compiler as the feature of LLVM that it names: `-mavx2` is `+avx2`, `-mno-avx2` is `-avx2` (the names that differ between GCC and LLVM are the user's to give as LLVM does)
function cosmocc_feature(flag::AbstractString)
    startswith(flag, "-mno-") && return "-" * flag[6:end]
    return "+" * flag[3:end]
end

"""
    cosmocc_flags(args) -> CosmoccFlags

Parse the command line flags of [`cosmocc`](https://cosmo.zip/pub/cosmocc/), where `args` is a `Cmd`, a vector of strings, or a string,
and separate flags that must be handled by Julia's compiler from those that must be handled by Cosmopolitan.

For example
```julia
cosmocc_flags(`-mtiny -s -Xx86_64-mavx2 -Xx86_64-mfma -lm`)
```
specifies to use the tiny libraries, no symbol table, code for x86-64 that uses AVX2 and FMA, and `-lm` for the linker. The flags of the compilation of C (`-O2`, `-g`, `-I`, `-D`, `-std=`, ...) are silently ignored, and any other flags that cannot be used are ignored with a warning.

See also [`CosmoccFlags`](@ref).
"""
function cosmocc_flags(args)
    args = cosmocc_arguments(args)
    mode, fastmath, strip, verbose = :default, false, false, false
    link, objects, ignored = String[], String[], String[]
    cpu = Dict{String,String}()
    features = Dict{String,Vector{String}}()
    arches = COSMOPOLITAN_ARCHS
    # (what is for an architecture, or for both)
    function machine!(flag, for_arches)
        if startswith(flag, "-march=") || startswith(flag, "-mcpu=")
            for a in for_arches; cpu[a] = split(flag, '='; limit = 2)[2]; end
        elseif startswith(flag, "-mtune=")
            # (what the code is scheduled for: not a feature)
        elseif startswith(flag, "-m")
            for a in for_arches; push!(get!(features, a, String[]), cosmocc_feature(flag)); end
        else
            push!(ignored, flag)
        end
    end
    i = 1
    while i <= length(args)
        x = args[i]
        i += 1
        if x in keys(COSMOCC_MODES)
            m = COSMOCC_MODES[x]
            mode in (:default, m) || throw(ArgumentError("`cosmocc` is given two modes of its libraries: `-m$mode` and `$x`"))
            mode = m
        elseif x == "-s"
            strip = true
        elseif x == "-v"
            verbose = true
        elseif x == "-ffast-math" || x == "-funsafe-math-optimizations"
            fastmath = true
        elseif x == "-o"
            throw(ArgumentError("the output is given as the `path` and the `name` of `compile_cosmopolitan`, and not as `-o`"))
        elseif startswith(x, "-Xx86_64") || startswith(x, "-Xaarch64")
            a = startswith(x, "-Xx86_64") ? "x86_64" : "aarch64"
            rest = x[(a == "x86_64" ? 9 : 10):end]
            isempty(rest) || machine!(rest, (a,))
        elseif x in ("-march=native",)
            throw(ArgumentError("`-march=native` can not be used for an executable that is made for several architectures (`cosmocc` says the same)"))
        elseif startswith(x, "-march=") || startswith(x, "-mcpu=") || startswith(x, "-mtune=") || (startswith(x, "-m") && !occursin(COSMOCC_COMPILE_ONLY, x) && !startswith(x, "-mlinker"))
            machine!(x, arches)
        elseif startswith(x, "-l") || startswith(x, "-L") || startswith(x, "-Wl,") || x == "-pthread" || x == "-rdynamic"
            push!(link, x)
        elseif x in ("-z", "-e", "-u") && i <= length(args)
            push!(link, x, args[i])
            i += 1
        elseif x in COSMOCC_JOINED && i <= length(args)
            i += 1 # (a flag of the compilation, with its value)
        elseif startswith(x, "-")
            occursin(COSMOCC_COMPILE_ONLY, x) || push!(ignored, x)
        elseif endswith(x, ".o") || endswith(x, ".a")
            push!(objects, x)
        elseif any(endswith(x, e) for e in (".c", ".cc", ".cpp", ".cxx", ".C", ".s", ".S"))
            throw(ArgumentError("`$x` is a source file, which is not compiled here (the code is Julia's): compile it with `cosmocc -c` and give the object (`.o`)"))
        else
            push!(ignored, x)
        end
    end
    isempty(ignored) || @warn "Flags of `cosmocc` that are not used for a program that is made by Julia's compiler: $(join(ignored, ' '))" maxlog = 1
    return CosmoccFlags(; mode, fastmath, strip, verbose, link, objects, cpu, features, ignored)
end
cosmocc_flags(flags::CosmoccFlags) = flags

"""
```julia
CosmopolitanToolchain(root = cosmocc_dir(); flags = ``)
```

Link the objects of one architecture into a static ELF program with the [cosmopolitan](https://justine.lol/cosmopolitan/) C library, 
using the GNU linker of a `cosmocc` distribution 
(`root` is the directory it was unpacked in: see [`cosmocc_dir`](@ref)). 

The architecture is the target's (`x86_64` or `aarch64`, of a `-linux-` triple). 

Two such binaries are merged into a single executable that runs on every system and both architectures by [`apelink`](@ref), which [`compile_cosmopolitan`](@ref) does.

`flags` are flags of `cosmocc` (see [`cosmocc_flags`](@ref)): the mode of the libraries (`-mtiny`), what the linker is given, the objects, and `-s`.
"""
struct CosmopolitanToolchain <: Toolchain
    root::String
    flags::CosmoccFlags
end
CosmopolitanToolchain(root::AbstractString = cosmocc_dir(); flags = ``) = CosmopolitanToolchain(String(root), cosmocc_flags(flags))
Base.:(==)(a::CosmopolitanToolchain, b::CosmopolitanToolchain) = a.root == b.root && a.flags == b.flags

"""
    ape_command(path) -> Cmd

The command that runs a cosmopolitan executable (an "APE"/"Actually Portable Executable" including the `cosmocc` tools themselves).

For executables compiled to support Windows, 
on all non-Windows systems these executables must be launched as if they were a shell script,
which the shell runs where the OS would complain about the non-standard binary layout.
"""
ape_command(path::AbstractString) = Sys.iswindows() ? `$path` : `/bin/sh $path`

# the tool of a `cosmocc` distribution
cosmo_bin(tc::CosmopolitanToolchain, name::AbstractString) = ape_command(joinpath(tc.root, "bin", name))
cosmo_file(tc::CosmopolitanToolchain, name::AbstractString) = joinpath(tc.root, "bin", name)

# the directory of the libraries of an architecture, for the mode of the toolchain
function cosmo_lib(tc::CosmopolitanToolchain, arch::AbstractString)
    base = joinpath(tc.root, "$arch-linux-cosmo", "lib")
    tc.flags.mode === :default && return base
    lib = joinpath(base, String(tc.flags.mode))
    isfile(joinpath(lib, "libcosmo.a")) || throw(ArgumentError("the `cosmocc` that is used (`$(tc.root)`) has no libraries for `-m$(tc.flags.mode)`; specify the path of complete `cosmocc` to continue with them"))
    return lib
end

# whether the code of the program may use the red zone (the space below the stack pointer, which a handler of a signal on the stack of the program writes in): not unless the libraries are those of Linux only, which are made with it
cosmo_red_zone(tc::CosmopolitanToolchain) = tc.flags.mode in (:optlinux, :tinylinux)
cosmo_red_zone(::Any) = false

# what `apelink` is told of the systems that the executable runs on (`-V`), by the mode: all of them, except for the modes that are for fewer
cosmo_systems(tc::CosmopolitanToolchain) = tc.flags.mode === :sysv ? "linux+mac+bsd" : tc.flags.mode in (:optlinux, :tinylinux) ? "linux" : "-1"

"""
    cosmocc_dir(cosmocc = nothing) -> String

The directory of a `cosmocc` distribution (the unpacked `cosmocc.zip` of <https://cosmo.zip/pub/cosmocc/>, which has `bin`, `x86_64-linux-cosmo` and `aarch64-linux-cosmo`). It is the first that is found of
1. `cosmocc`, if it is given: the directory, or the `cosmocc` of its `bin` (an error if it is not a distribution),
2. the directory in the environment variable `COSMOCC` (or the `cosmocc` of its `bin`; an error if it is not a distribution),
3. the directory that has the `cosmocc` that is on the `PATH`, if it is a distribution that has what is needed to link,
4. the part of `cosmocc` that is needed to link, which is downloaded when it is first needed (a lazy artifact, mirrored at <https://github.com/brenhinkeller/cosmopolitan-artifact-mirror>; about 64 MB, 200 MB unpacked).
"""
function cosmocc_dir(cosmocc::Union{AbstractString,Nothing} = nothing)
    cosmocc === nothing || return checked_cosmocc(cosmocc)
    env = get(ENV, "COSMOCC", "")
    isempty(env) || return checked_cosmocc(env)
    ccc = Sys.which("cosmocc")
    if ccc !== nothing
        dir = dirname(dirname(realpath(ccc)))
        isnothing(missing_cosmo_files(dir)) && return dir
    end
    return cosmocc_artifact()
end

# the directory, if it is a `cosmocc` distribution: given as it is, or as the `cosmocc` of its `bin` (which is what `Sys.which("cosmocc")` finds)
function checked_cosmocc(path::AbstractString)
    dir = isfile(path) ? dirname(dirname(realpath(path))) : path
    missed = missing_cosmo_files(dir)
    isnothing(missed) || throw(ArgumentError("`$path` is not a complete `cosmocc` distribution: it is missing `$missed`"))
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

# run a tool of the distribution (the command is printed with `-v`)
function cosmo_run(tc::CosmopolitanToolchain, command::Cmd)
    tc.flags.verbose && println(stderr, command)
    run(command)
end

# `cosmocc` makes the objects of AArch64 in a directory `.aarch64` next to the object for x86-64: `dir/name.o` has `dir/.aarch64/name.o`
function cosmo_object(path::AbstractString, arch::AbstractString)
    arch == "x86_64" && return String(path)
    dir, name = splitdir(path)
    mangled = joinpath(dir, ".aarch64", name)
    isfile(mangled) || throw(ArgumentError("`$path` has no object for AArch64: `cosmocc -c` makes it as `$mangled`"))
    return mangled
end

# what differs between the architectures in the link: the start files that come first (x86-64 has the one that makes the file an APE), the linker script, and the size of a page of the program
cosmo_start(::Val{:x86_64}, lib, crt) = [joinpath(lib, "ape.o"), joinpath(lib, crt)]
cosmo_start(::Val{:aarch64}, lib, crt) = [joinpath(lib, crt)]
cosmo_script(::Val{:x86_64}) = "ape.lds"
cosmo_script(::Val{:aarch64}) = "aarch64.lds"
cosmo_page_size(::Val{:x86_64}) = 4096
cosmo_page_size(::Val{:aarch64}) = 16384

# `fixupobj` of the distribution edits a file in place: the objects of the program before it is linked, and the program that is made
fixupobj(tc::CosmopolitanToolchain, path::AbstractString) = cosmo_run(tc, `$(cosmo_bin(tc, "fixupobj")) $path`)

# Link one architecture: the objects are made ready by `fixupobj` (which edits them in place), and so is the program that is made
function link(tc::CosmopolitanToolchain, target::StaticTarget, inputs::Vector{String}, output::String; kind::Symbol = :executable, entry = nothing, cflags = ``)
    kind === :executable || throw(ArgumentError("`CosmopolitanToolchain` makes executables, not shared libraries"))
    any(endswith(".ll"), inputs) && throw(ArgumentError("`CosmopolitanToolchain` links objects, not LLVM IR: make the objects (an `llc` for the architecture, if Julia's LLVM does not have it: see `StaticTarget`)"))
    isnothing(entry) || throw(ArgumentError("`CosmopolitanToolchain` links objects that have a `main` already (`entry` is not used)"))
    arch = cosmo_arch(target)
    arch_type = Val(Symbol(arch))
    lib = cosmo_lib(tc, arch)
    base = joinpath(tc.root, "$arch-linux-cosmo", "lib") # (the libraries of the mode are searched first, and then these: what a mode has not got, as `libm`)
    foreach(input -> fixupobj(tc, input), inputs)
    extra = String[cosmo_object(o, arch) for o in tc.flags.objects]
    crt = tc.flags.fastmath ? "crtfastmath.o" : "crt.o"
    # (the linker script of a mode is the default's if it has none: its files are links to those of the default)
    script = cosmo_script(arch_type)
    script = isfile(joinpath(lib, script)) ? joinpath(lib, script) : joinpath(base, script)
    page = cosmo_page_size(arch_type)
    gcc = cosmo_bin(tc, "$arch-linux-cosmo-gcc")
    cosmo_run(tc, `$gcc -o $output $(cosmo_start(arch_type, lib, crt)) -static -nostdlib -no-pie -fuse-ld=bfd -Wl,-z,noexecstack -Wl,-z,norelro -Wl,--gc-sections -L$lib -L$base
                   -Wl,-T,$script -Wl,-z,common-page-size=$page -Wl,-z,max-page-size=16384 $inputs $extra $(tc.flags.link) -lcosmo $cflags`)
    fixupobj(tc, output)
    return output
end

"""
    apelink(toolchain::CosmopolitanToolchain, elfs::Vector{String}, output::String) -> output

Merge the binaries that [`link`](@ref) made for the architectures (an `x86_64` and an `aarch64` ELF, or only one of them) 
into one cosmopolitan executable, which runs on every system that cosmopolitan supports 
(fewer for the modes that are for fewer: `-msysv` has no Windows, `-moptlinux` and `-mtinylinux` are for Linux only). 
    
The binary for macOS on AArch64 (if any) is run by the loader that `apelink` embeds, 
which is compiled by the system's `cc` the first time.
"""
function apelink(tc::CosmopolitanToolchain, elfs::Vector{String}, output::String)
    bin = cosmo_bin(tc, "apelink")
    loaders = String[]
    for elf in elfs
        occursin("x86_64", basename(elf)) && push!(loaders, "-l", cosmo_file(tc, "ape-x86_64.elf"))
        occursin("aarch64", basename(elf)) && push!(loaders, "-l", cosmo_file(tc, "ape-aarch64.elf"))
    end
    strip = tc.flags.strip ? `-s` : ``
    # (the source of the loader for macOS on AArch64 is embedded where there is a program for AArch64 to be run by it: `apelink` refuses it otherwise)
    m1 = any(occursin("aarch64", basename(elf)) for elf in elfs) ? `-M $(cosmo_file(tc, "ape-m1.c"))` : ``
    cosmo_run(tc, `$bin -V $(cosmo_systems(tc)) $(loaders) $m1 $strip -o $output $elfs`)
    chmod(output, 0o755)
    return output
end

"""
```julia
cosmopolitan_static_target(toolchain::CosmopolitanToolchain, arch; llc = nothing, retarget = true) -> StaticTarget
```

The target of one architecture of a cosmopolitan executable (`"x86_64"` or `"aarch64"`): Linux, linked by `toolchain`, and made for the CPU and the features that its flags say, with what cosmopolitan asks of the code: on AArch64 the registers `x18` (the platform register) and
`x28` (the thread's own data, which the C library keeps in it) are not used by the program. (On x86-64 there is no red zone: see [`cosmopolitan_finalize`](@ref).) `llc` makes the objects of an architecture that Julia's LLVM has not the code generator for.
"""
function cosmopolitan_static_target(tc::CosmopolitanToolchain, arch::AbstractString; llc = nothing, retarget = true)
    arch in COSMOPOLITAN_ARCHS || throw(ArgumentError("`arch` is `\"x86_64\"` or `\"aarch64\"`, not `$(repr(arch))`"))
    features = copy(get(tc.flags.features, arch, String[]))
    arch == "aarch64" && append!(features, ("+reserve-x18", "+reserve-x28"))
    return StaticTarget("$arch-unknown-linux-gnu", get(tc.flags.cpu, arch, "generic"), join(features, ","); toolchain = tc, retarget, llc)
end

"""
    cosmopolitan_finalize(toolchain, arch; llvm_finalize = nothing) -> function

The `llvm_finalize` hook for the code of one architecture of a cosmopolitan executable: on x86-64 the functions have no red zone (the space below the stack pointer, where a handler of a signal that runs on the stack of the program writes: the C library of
cosmopolitan is made without it, and so is what links with it, unless the libraries are those of Linux only). `llvm_finalize`, if given, is called after.
"""
function cosmopolitan_finalize(tc::CosmopolitanToolchain, arch::AbstractString; llvm_finalize = nothing)
    return function (mod)
        arch == "x86_64" && !cosmo_red_zone(tc) && noredzone!(mod)
        isnothing(llvm_finalize) || llvm_finalize(mod)
    end
end

"""
    noredzone!(mod::LLVM.Module) -> mod

Every function that the module defines has no red zone (the attribute `noredzone`): the code does not use the space below the stack pointer without moving it, which a handler of a signal that runs on the stack of the program would write in.
"""
function noredzone!(mod::LLVM.Module)
    for fn in LLVM.functions(mod)
        LLVM.isdeclaration(fn) || push!(LLVM.function_attributes(fn), LLVM.EnumAttribute("noredzone"))
    end
    return mod
end

# the architectures of an executable, checked
function cosmopolitan_archs(archs)
    archs = unique(String[triple_arch(String(a)) for a in archs])
    (!isempty(archs) && all(in(COSMOPOLITAN_ARCHS), archs)) || throw(ArgumentError("the `archs` of cosmopolitan are `\"x86_64\"` and `\"aarch64\"`, not $(repr(collect(archs)))"))
    return archs
end

"""
```julia
cosmopolitan_static_targets(toolchain::CosmopolitanToolchain, archs = ("x86_64", "aarch64"); llc = Dict(), retarget = true) -> Vector{StaticTarget}
```

The [`cosmopolitan_static_target`](@ref) of each of the architectures `archs`, with its `llc` from the `Dict` by architecture. These are the targets of the executable that [`generate_cosmopolitan`](@ref) makes, and a `Vector` of them is what it is given.
"""
function cosmopolitan_static_targets(tc::CosmopolitanToolchain, archs = COSMOPOLITAN_ARCHS; llc = Dict{String,Any}(), retarget = true)
    return StaticTarget[cosmopolitan_static_target(tc, arch; llc = get(llc, arch, nothing), retarget) for arch in cosmopolitan_archs(archs)]
end

# The targets of one executable, checked: each is a target of an architecture that cosmopolitan has, which is linked by a cosmopolitan toolchain, and they all have the same one (what the executable is linked with, and what `apelink` is told, is the toolchain's).
# Where the objects of an architecture can not be made (Julia's LLVM has not the code generator, and no `llc` was given) is said here, and not when the link fails. Gives the toolchain.
function cosmopolitan_toolchain(targets)
    isempty(targets) && throw(ArgumentError("a cosmopolitan executable is made for at least one target"))
    tc = toolchain(first(targets))
    tc isa CosmopolitanToolchain || throw(ArgumentError("a target of a cosmopolitan executable is linked by a `CosmopolitanToolchain` (`cosmopolitan_static_targets` makes them), and the toolchain of `$(target_triple(first(targets)))` is `$(typeof(tc).name.name)`"))
    archs = String[]
    for target in targets
        toolchain(target) == tc || throw(ArgumentError("the targets of one cosmopolitan executable are linked by the same toolchain (root, and flags): `$(target_triple(first(targets)))` and `$(target_triple(target))` are not"))
        arch = cosmo_arch(target)
        arch in archs && throw(ArgumentError("a cosmopolitan executable has one program for each architecture, and there are two for $arch"))
        push!(archs, arch)
        can_emit_object(target) || throw(ArgumentError("Julia's LLVM has no code generator for $arch: give an `llc` of the same version of LLVM that has it (`llc = Dict(\"$arch\" => `/path/to/llc`)`), or leave $arch out"))
    end
    return tc
end

"""
```julia
generate_cosmopolitan(make, targets::Vector{StaticTarget}) -> path
generate_cosmopolitan(f::Function, types = (), path = tempname(), name = fix_name(f); target, cosmocc, archs, llc, cflags, kwargs...)
generate_cosmopolitan(funcs::Array, path = tempname(), filename = fix_name(first(first(funcs))); target, cosmocc, archs, llc, cflags, llvm_finalize, kwargs...)
```

The executable of all the `targets` of a cosmopolitan program, as [`generate_executable`](@ref) makes one for a target: the lower-level interface, without the checks of [`compile_cosmopolitan`](@ref) (which has the arguments of the last two, and is the one to use).

The first method is the one that merges what is made for each target, and is what the others are made of. A target is of one architecture, linked by a [`CosmopolitanToolchain`](@ref) that all of them share (see [`cosmopolitan_static_targets`](@ref)), and `make(target)`
makes the program for it, linked (as an ELF, `name.<arch>.elf`: a `generate_executable`, or what a compiler that is built on this one does), and gives the path of it. The programs are merged by [`apelink`](@ref) into `name.com` next to them,
which is the result, and what was made for it is removed.

In the other two, the targets are `target` (a `StaticTarget`, or a vector of them: to choose the CPU and the features of each architecture, or its `llc`, for example), or, if there is none, those that `cosmocc`, `archs`, `llc` and `cflags` make (see [`compile_cosmopolitan`](@ref)).
"""
function generate_cosmopolitan(make::Function, targets::AbstractVector{<:StaticTarget})
    tc = cosmopolitan_toolchain(targets)
    elfs = String[make(target) for target in targets]
    stem = first(elfs)[1:end-length(".$(cosmo_arch(first(targets))).elf")] # (the path of the program, without what says the architecture)
    exe = stem * ".com"
    apelink(tc, elfs, exe)
    foreach(rm, elfs)
    rm(stem * ".o"; force = true) # (the object of the last architecture)
    return exe
end
generate_cosmopolitan(f::Function, tt = (), args...; also_expose::Vector = Tuple[], kwargs...) = generate_cosmopolitan(vcat(entry_list(f, tt), also_expose), args...; kwargs...)
function generate_cosmopolitan(funcs::Union{Array,Tuple}, path::String = tempname(), filename::String = fix_name(first(first(funcs)));
        target::Union{StaticTarget,AbstractVector{<:StaticTarget},Nothing} = nothing,
        cosmocc = nothing,
        archs = nothing,
        llc = nothing,
        cflags = nothing,
        llvm_finalize = nothing,
        kwargs...
    )
    if target === nothing
        tc = CosmopolitanToolchain(cosmocc_dir(cosmocc); flags = something(cflags, ``))
        targets = cosmopolitan_static_targets(tc, something(archs, COSMOPOLITAN_ARCHS); llc = something(llc, Dict{String,Any}()))
    else
        # (what the targets are made of is in the targets)
        given = [name for (name, value) in (:cosmocc => cosmocc, :archs => archs, :llc => llc, :cflags => cflags) if value !== nothing]
        isempty(given) || throw(ArgumentError("`target` is the targets of the executable, which say what `$(join(given, "`, `"))` would: give one or the other"))
        targets = target isa StaticTarget ? [target] : collect(StaticTarget, target)
    end
    mkpath(path)
    exe = generate_cosmopolitan(targets) do target
        generate_executable(funcs, path, filename; target, llvm_finalize = cosmopolitan_finalize(toolchain(target), cosmo_arch(target); llvm_finalize), kwargs...)
    end
    return abspath(exe)
end

"""
```julia
compile_cosmopolitan(f, types = (), path = pwd(), name = fix_name(f);
    cosmocc = cosmocc_dir(),
    archs = ("x86_64", "aarch64"),
    llc = Dict(),
    cflags = ``,
    target = ...,
    kwargs...
)
```

Compile `f` to a [cosmopolitan](https://justine.lol/cosmopolitan/) executable, `path/name.com`, a single file that runs on Linux, macOS, Windows and the BSDs, on x86-64 and AArch64 (an "actually portable executable").
The program is compiled once for each of the architectures `archs` and linked with the C library of cosmopolitan by the tools of a `cosmocc` distribution (`cosmocc`: see [`cosmocc_dir`](@ref), and [`CosmopolitanToolchain`](@ref)).
As for [`compile_executable`](@ref), the types of the arguments and of the result are checked first.

`cflags` is a command line of [`cosmocc`](https://cosmo.zip/pub/cosmocc/), of which what matters to a program that Julia's compiler makes is used (``cflags = `-mtiny -s` `` makes programs about half the size): see [`cosmocc_flags`](@ref).

Where Julia's LLVM has no code generator for an architecture (the one that is not the host's), an `llc` of the version of LLVM that Julia has is needed for it: `llc = Dict("x86_64" => `/path/to/llc`)`.
`target` is a `StaticTarget`, or a vector of them, that are linked by a [`CosmopolitanToolchain`](@ref) (see [`cosmopolitan_static_targets`](@ref)), in place of `cosmocc`, `archs`, `llc` and `cflags`, which make them:
to choose the CPU and the features of each architecture, for example. The other keywords are those of [`compile_executable`](@ref). The lower-level [`generate_cosmopolitan`](@ref) does not check the signature.

The `name` is also the name of the entry point of the program, so it must not be that of a function of the C library, or `cosmo` (the start of the program of cosmopolitan).

The executable is a shell script and a program at once, which is how it starts on every system: the shell of a terminal runs it directly, but `run` of Julia (which `exec`s) has to be given the shell: ``run(`sh path/name.com`)``, which [`ape_command`](@ref) gives.
"""
compile_cosmopolitan(f::Function, types=(), args...; also_expose::Vector=Tuple[], kwargs...) = compile_cosmopolitan(vcat(entry_list(f, types), also_expose), args...; kwargs...)
function compile_cosmopolitan(funcs::Union{Array,Tuple}, path::String = pwd(), filename::String = fix_name(first(first(funcs))); kwargs...)
    (f, types) = first(funcs)
    tt = check_signature(f, types; allow_void = false)
    tt == Tuple{} || tt == Tuple{Int, Ptr{Ptr{UInt8}}} || @warn "input type signature $types should be either `()` or `(Int, Ptr{Ptr{UInt8}})` for standard executables"
    return generate_cosmopolitan(funcs, path, filename; kwargs...)
end

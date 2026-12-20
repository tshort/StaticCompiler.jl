# StaticCompiler

[![Docs](https://img.shields.io/badge/docs-dev-blue.svg)](https://tshort.github.io/StaticRuntime.jl/dev/)
[![CI](https://github.com/tshort/StaticCompiler.jl/actions/workflows/ci.yml/badge.svg)](https://github.com/tshort/StaticCompiler.jl/actions/workflows/ci.yml)
[![CI (Integration)](https://github.com/tshort/StaticCompiler.jl/actions/workflows/ci-integration.yml/badge.svg)](https://github.com/tshort/StaticCompiler.jl/actions/workflows/ci-integration.yml)
[![CI (Julia nightly)](https://github.com/tshort/StaticCompiler.jl/workflows/CI%20(Julia%20nightly)/badge.svg)](https://github.com/tshort/StaticCompiler.jl/actions/workflows/ci-julia-nightly.yml)
[![CI (Integration nightly)](https://github.com/tshort/StaticCompiler.jl/actions/workflows/ci-integration-nightly.yml/badge.svg)](https://github.com/tshort/StaticCompiler.jl/actions/workflows/ci-integration-nightly.yml)
[![Coverage](https://codecov.io/gh/tshort/StaticCompiler.jl/branch/master/graph/badge.svg)](https://codecov.io/gh/tshort/StaticCompiler.jl)

This is an experimental package to compile Julia code to standalone libraries. A system image is not needed.

## Installation and Usage
Installation via the package manager:
```julia
using Pkg
Pkg.add("StaticCompiler")
```
or
```julia
] add StaticCompiler
```

### Standalone compilation
StaticCompiler.jl provides the functions `compile_executable` and `compile_shlib` for compiling a Julia function to a native executable or shared library for use from outside of Julia:
```julia
julia> using StaticCompiler, StaticTools

julia> hello() = println(c"Hello, world!")
hello (generic function with 1 method)

julia> compile_executable(hello, (), "./")
"/Users/user/hello"

shell> ls -alh hello
-rwxrwxr-x. 1 user user 8.4K Oct 20 20:36 hello

shell> ./hello
Hello, world!
```
This approach comes with substantial limitations compared to regular julia code, as you cannot rely on julia's runtime, `libjulia` (see, e.g., [StaticTools.jl](https://github.com/brenhinkeller/StaticTools.jl) or [StaticRuntime.jl](https://github.com/brenhinkeller/StaticRuntime.jl) for some ways to work around these limitations).

The low-level function `StaticCompiler.generate_obj` (not exported) generates object files, while `StaticCompiler.generate_ir` generates LLVM IR; either may be used for more control of compilation (e.g., to pass to your own compiler or linker). Which backend is used in the compilation process may be controlled with the `llvm_to_clang` keyword argument, though some targets only support the latter route (i.e. via LLVM IR).

### Cross-compilation

For further control of the compilation process, many StaticCompiler functions (including `compile_executable` and `compile_shlib`) accept a `target` as a keyword argument, which allows cross-compilation (i.e., so that a program can be compiled on one system for use on another):

```julia
julia> using StaticCompiler, Glibc_jll, Pkg # (Glibc_jll and Pkg fetch the C library of a Linux target; Mingw_jll does the same for Windows)

julia> target = StaticTarget("aarch64-unknown-linux-gnu"; retarget = true, toolchain = LLDToolchain(:gnu; sysroot = StaticCompiler.glibc_sysroot("aarch64-unknown-linux-gnu")));

julia> compile_executable(hello, (), "./", "hello_aarch64"; target)
```

The toolchain can be either a [`CCToolchain`](@ref) specifying a C compiler, or an [`LLDToolchain`](@ref) object specifying an LLVM `lld` to be used.
For an [`LLDToolchain`](@ref), supported target flavors include:
* `:gnu` for Linux
* `:darwin` for macOS
* `:mingw` for Windows (more experimental)
* `:wasm` for WebAssembly (more experimental)
Julia's LLVM contains the code generators for its own architecture and for WebAssembly only. For any other architecture, the IR can be made (`llvm_to_clang = true` / `generate_ir`), and `StaticTarget(...; llc = "/path/to/llc")` makes the object with an `llc` that has the desired backend for the same LLVM version.

The [`cross-matrix.yml`](.github/workflows/cross-matrix.yml) CI workflow tests cross-compilation to and from Linux (x86-64 and AArch64), macOS, and Windows, and cosmopolitan executables (below) made on each and run on the others.

### Cosmopolitan executables

[`compile_cosmopolitan`](@ref) makes a single file that can potentially run on Linux, macOS, Windows, and the BSDs, on both x86-64 and AArch64, by compiling for both architectures and linking with the C library of [cosmopolitan](https://justine.lol/cosmopolitan/) (an ["Actually Portable Executable"](https://justine.lol/ape.html)):

```julia
julia> using StaticCompiler, StaticTools

julia> hello() = println(c"Hello, world!")

julia> compile_cosmopolitan(hello, (), "./", "hello"; archs = ("x86_64",), cflags = `-mtiny -s`) # cflags are cosmocc flags
"/Users/user/hello.com"

shell> ./hello.com # may require `sh` in front to start as a shell script
Hello, world!
```

The linker and libraries are those of [`cosmocc`](https://cosmo.zip/pub/cosmocc/).
You may specify your own cosmocc with the `cosmocc` keyword argument to `compile_cosmopolitan` (or by setting the environment variable `COSMOCC`, or adding `cosmocc` to your `PATH`), else the necessary parts will be downloaded as a LazyArtifact.

The resulting file should work across major OSes and, by default, attempts to target both x86-64 and AArch64 (see the `archs` keyword argument), but note that such cross-architecture builds require an LLVM installation that can target both archictures, while Julia's LLVM typically only supports the host architecture. 
Consequently, for cross-architecture APEs, you must specify an alternate `llc` that supports the non-native architecture
(e.g. `llc = Dict("x86_64" => `/path/to/llc`)` on an AArch64 host).
This `llc` must be of **the same major LLVM version as Julia's** (`Base.libllvm_version`: 16 for Julia 1.11, 18 for 1.12, ...), and ``llc --version`` lists its backends. Places to get one may include:
* A system LLVM, which usually has all targets: for example the `llvm-N` packages of [apt.llvm.org](https://apt.llvm.org) on Debian and Ubuntu (`llc-N`), or Homebrew's `llvm` (versioned as `llvm@N`) on macOS, with `N` the version of Julia's LLVM
* An LLVM built from source with the targets that you need (`-DLLVM_TARGETS_TO_BUILD="X86;AArch64"`), matching Julia's LLVM version.
* `LLVM_full_jll`, whose artifact for the other architecture has an `llc` (about 2 GB); this is of use mainly on an Apple Silicon Mac, where the x86-64 macOS build runs under Rosetta.

The `.com` binary is started as if it were a shell script on some systems (`sh hello.com`; `./hello.com` from a shell should generally fall back to this, but not every shell does, and from Julia ``run(`sh hello.com`)`` is needed: see `StaticCompiler.ape_command`); a shared library is not possible.

### Method overlays

Sometimes, a julia function you want to statically compile will do things (such as throwing errors) that aren't supported natively by StaticCompiler. One tool provided for working around this is the `@override` macro which lets you swap out a method, but only inside of a StaticCompiler.jl compilation context. For example:

```julia
julia> using Libdl, StaticCompiler

julia> f(x) = g(x) + 1;

julia> g(x) = 2x

julia> @override g(x::Int) = x - 10

julia> f(1) # Gives the expected answer in regular julia
3

julia> dlopen(compile_shlib(f, (Int,), "./")) do lib
           fptr = dlsym(lib, "f")
           # Now use the compiled version where g(x) = 2x is replaced with g(x) = x - 10
           @ccall $fptr(1::Int)::Int 
       end
-8
```
Typically, errors should be overrided and replaced with `@print_and_throw`, which is StaticCompiler friendly, i.e.
we define overrides such as
``` julia
@override @noinline Base.Math.throw_complex_domainerror(f::Symbol, x) =
    @print_and_throw c"This operation requires a complex input to return a complex result"
```

If for some reason, you wish to use a different method table (defined with `Base.Experimental.@MethodTable` and `Base.Experimental.@overlay`) than the default one provided by StaticCompiler.jl, you can provide it to `compile_executable` and `compile_shlib` via a keyword argument `method_table`.

`StaticCompiler.empty_table` is available as a method table with no overrides at all, if you do not wish to use StaticCompiler's `@override`s.Your own overrides can be added to a table of your own, or to this one, with `Base.Experimental.@overlay(StaticCompiler.empty_table, ...)`.

## Approach
This package uses [GPUCompiler](https://github.com/JuliaGPU/GPUCompiler.jl) to generate code.

There are two main routes: 
1. Compile all the way to object files (`.o`) with GPUCompiler, then link into to a single binary with an external compiler or linker; or 
2. Compile only as far as LLVM IR (`.ll` files), then compile the rest of the way with an external LLVM compiler and linker (i.e., `clang` or `lld`). 
The former is the default for native compilation on most targets, while the latter is the default for cross-compilation.

An external compiler amay be specified with a [`CCToolchain`](@ref) passed to [`StaticTarget`](@ref), and must have the ability to compile LLVM IR (e.g., `clang`) if route (2) is intended (i.e., with `llvm_to_clang=true`). Analagously, an external linker may be specified with an [`LLDToolchain`](@ref) passed to [`StaticTarget`](@ref), along with its target flavor and flags. This approach provides the most control, especially for cross compilation, but for convenience one may also pass a compiler and its flags directly to `compile_executable`/`compile_shlib` as keyword arguments.

## Limitations

* GC-tracked allocations and global variables do *not* work with `compile_executable` or `compile_shlib` without some replacement for Julia's GC machinery. This has some interesting consequences, including that all functions _within_ the function you want to compile must generally either be inlined or return only native types (otherwise Julia would have to allocate a place to put the results, which will fail).
* Since error handling relies on libjulia, you can only throw errors from standalone-compiled (`compile_executable` / `compile_shlib`) code if an explicit overload has been defined for that particular error with `@override` (see [overrides.jl](src/overrides.jl)).
* Type instability. Type-unstable code cannot generally be statically compiled via this package.
* Extra experimental on Windows, though tested in CI. Should work in WSL on Windows 10+.

## Guide for Package Authors

To enable code to be statically compiled, consider the following:

* Use type-stable code.

* Use Tuples, NamedTuples, StaticArrays, and other types where appropriate. These allocate on the stack and don't use Julia's heap allocation.

* Avoid Julia's internal allocations. That means don't bake in use of Arrays or Strings or Dicts. Types from StaticTools can help, like StaticStrings and MallocArrays.

* If need be, manage memory manually, using `malloc` and `free` from StaticTools.jl. This works with `StaticTools.MallocString` and `StaticTools.MallocArray`, or use [Bumper.jl](https://github.com/MasonProtter/Bumper.jl). 

* Don't use global variables that need to be allocated and initialized. Instead of global variables, use context structures that have an initialization function. It is okay to use global Tuples or NamedTuples as the use of these should be baked into compiled code.

* Use context variables to store program state, inputs, and outputs. Parameterize these typese as needed, so your code can handle normal types (Arrays) and static-friendly types (StaticArrays, MallocArrays, or StrideArrays). The SciML ecosystem does this well ([example](https://github.com/SciML/OrdinaryDiffEq.jl/blob/e7f045950615352ddfcb126d13d92afd2bad05e4/src/integrators/type.jl#L82)). Use of these context variables also enables allocations and initialization to be centralized, so these could be managed by the calling routines in Julia, Python, JavaScript, or other language.

* Arguments and returned values from `compile_shlib` must be native objects such as `Int`, `Float64`, or `Ptr`. They cannot be things like `Tuple{Int, Int}` because that is not natively sized. Such objects need to be passed by reference instead of by value.

* If your code needs an array as a workspace, instead of directly creating it, create it as a function argument (where it could default to a standard array creation). That code could be statically compiled if that function argument is changed to a MallocArray or another static-friendly alternative. 

## Guide for Statically Compiling Code

If you're trying to statically compile generic code, you may run into issues if that code uses features not supported by StaticCompiler. One option is to change the code you're calling using the tips above. If that is not easy, you may by able to compile it anyway. One option is to use method overlays to change what methods are called.

[Cthulhu](https://github.com/JuliaDebug/Cthulhu.jl) is a great help in digging into code, finding type instabilities, and finding other sources of code that may break static compilation.

## Foreign Function Interfacing

Because Julia objects follow C memory layouts, compiled libraries should be usable from most languages that can interface with C. For example, results should be usable with Python's [CFFI](https://cffi.readthedocs.io/en/latest/) package.

For WebAssembly, interface helpers are available at [WebAssemblyInterfaces](https://github.com/tshort/WebAssemblyInterfaces.jl), and users should also see [WebAssemblyCompiler](https://github.com/tshort/WebAssemblyCompiler.jl) for a package more focused on compilation of WebAssebly in general.

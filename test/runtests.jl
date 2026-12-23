using Test
using StaticCompiler
using Libdl
using LoopVectorization
using StaticTools
using LLVM
using Clang_jll, Glibc_jll, Mingw_jll, Pkg # (extensions of StaticCompiler: the C compiler, and the C libraries of a Linux and a Windows target)
using Bumper

const GROUP = get(ENV, "GROUP", "All")

if GROUP == "Core" || GROUP == "All"
   include("testcore.jl")
   include("testoverrides.jl")
end

if GROUP == "Integration" || GROUP == "All"
    include("testintegration.jl")
end

if GROUP == "Cosmopolitan" || GROUP == "All"
    include("testcosmopolitan.jl")
end

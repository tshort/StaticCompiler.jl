module StaticCompiler
using GPUCompiler: GPUCompiler
using LLVM, LLVM.IR, LLVM.Passes
using Libdl: Libdl
using LazyArtifacts: LazyArtifacts
using LLD_jll: lld
using StaticTools
using StaticTools: @symbolcall, @c_str, println
using Base: BinaryPlatforms.Platform, BinaryPlatforms.HostPlatform
using Base: BinaryPlatforms.arch, BinaryPlatforms.os_str, BinaryPlatforms.libc_str
export compile_shlib, compile_executable, compile_cosmopolitan
export static_code_llvm, static_code_typed, static_code_native, static_llvm_module, compiled_names
export @override, @consistent_override, @device_override, @print_and_throw
export StaticTarget, CCToolchain, LLDToolchain, CosmopolitanToolchain

abstract type Toolchain end # (the field of `StaticTarget`; see toolchain.jl)

include("overrides.jl")
include("target.jl")
include("toolchain.jl")
include("builtins.jl")
include("llvm.jl")

fix_name(f::Function) = fix_name(String(nameof(f)))
fix_name(s) = String(GPUCompiler.safe_name(s))

include("mangling.jl")

# Convert entry into a consistently-typed Vector{Tuple}
entry_list(@nospecialize(f), @nospecialize(tt)) = Tuple[(f, tt)]

# Check that `f(types...)` is compilable to a native entry point, returning the tuple type of `types`
function check_signature(@nospecialize(f), types; target::StaticTarget=StaticTarget(), allow_void::Bool=false, kwargs...)
    tt = Base.to_tuple_type(types)
    isconcretetype(tt) || error("input type signature `$types` is not concrete")

    rt = last(only(static_code_typed(f, tt; target, kwargs...)))
    rt === Union{} && return tt # An `error` or `exit` returns `Union{}`, and any subsequent code is unreachable
    isconcretetype(rt) || error("`$f$types` did not infer to a concrete type. Got `$rt`")
    nativetype = isprimitivetype(rt) || rt <: Ptr || (allow_void && rt === Nothing) # A shlib call may return void, but an executable should not
    nativetype || @warn "Return type `$rt` of `$f$types` does not appear to be a native type. Consider returning only a single value of a native machine type (i.e., a single float, int/uint, bool, or pointer). \n\nIgnoring this warning may result in Undefined Behavior unless you know exactly what you are doing!"
    return tt
end

"""
```julia
compile_executable(f::Function, types=(), args...; also_expose::Vector=Tuple[], kwargs...)
compile_executable(funcs::Union{Array,Tuple}, [path::String=pwd()], [filename::String=fix_name(first(first(funcs)))];
    target = StaticTarget(),                # The target for compilation, including OS and architecture as well as other options
    demangle = true,                        # Whether or not function names should be exactly as they are in Julia
    llvm_to_clang = needs_ir(target),       # If true, compilation is completed by an external compiler given our LLVM IR
    cc = nothing,                           # Compiler, may specify to override defaults
    cflags = ``,                            # Compiler flags, may specify to override defaults
    llvm_postprocess = nothing,             # optional hook: called on the each function's module in turn
    llvm_finalize = nothing,                # optional hook: called on the final combined module when it is complete
    main_prologue = nothing,                # optional hook: adds code that runs first in `main`, into which `f` will then be wrapped
    method_table = StaticCompiler.method_table,
    kwargs...
)
    
```
Attempt to compile a standalone executable that runs function `f` with a type signature given by the tuple of `types`.
If there are extra methods you would like to expose in the produced binary for any reason,
you can provide them as a vector of tuples of functions and types, i.e. `[(f1, types1), (f2, types2), ...]`

There are two hooks that may modify the LLVM code in-place, which differ in when they run:
* `llvm_postprocess(mod)` is called on the `LLVM.Module` of each function as soon as it is generated, before its pointers and runtime calls are located, it is retargeted, and the modules are combined.
* `llvm_finalize(mod)` is called once, on the final combined module when it is complete: after the modules are combined and the `main` (see `main_prologue`) and the builtins of the toolchain are added, and just before the code is emitted.

`main_prologue(builder, mod)` adds code that runs first in the `main` of the program (the object then has its own `main`, also where a C compiler links it). `llvm_finalize` and `main_prologue` work the same for any target
and any toolchain (the host's or another, linked by a C compiler driver or by `lld`). Objects to link with the program can be given in `cflags`.

Other keywords will be forwarded to `static_job`. This may include `params`, which if given, 
is a `GPUCompiler.AbstractCompilerParams` object (default `StaticCompilerParams()`) which
is passed to `GPUCompiler.CompilerConfig`. 

### Examples
```julia
julia> using StaticCompiler

julia> function puts(s::Ptr{UInt8}) # Can't use Base.println because it allocates.
           # Note, this `llvmcall` requires Julia 1.8+
           Base.llvmcall((\"\"\"
           ; External declaration of the puts function
           declare i32 @puts(i8* nocapture) nounwind

           define i32 @main(i8*) {
           entry:
               %call = call i32 (i8*) @puts(i8* %0)
               ret i32 0
           }
           \"\"\", "main"), Int32, Tuple{Ptr{UInt8}}, s)
       end
puts (generic function with 1 method)

julia> function print_args(argc::Int, argv::Ptr{Ptr{UInt8}})
           for i=1:argc
               # Get pointer
               p = unsafe_load(argv, i)
               # Print string at pointer location (which fortunately already exists isn't tracked by the GC)
               puts(p)
           end
           return 0
       end

julia> compile_executable(print_args, (Int, Ptr{Ptr{UInt8}}))
""/Users/user/print_args""

shell> ./print_args 1 2 3 4 Five
./print_args
1
2
3
4
Five
```
```julia
julia> using StaticTools # So you don't have to define `puts` and friends every time

julia> hello() = println(c"Hello, world!") # c"..." makes a stack-allocated StaticString

julia> compile_executable(hello)
"/Users/cbkeller/hello"

shell> ls -alh hello
-rwxr-xr-x  1 user  staff    33K Mar 20 21:11 hello

shell> ./hello
Hello, world!
```
"""
compile_executable(f::Function, types=(), args...; also_expose::Vector=Tuple[], kwargs...) = compile_executable(vcat(entry_list(f, types), also_expose), args...; kwargs...)
function compile_executable(funcs::Union{Array,Tuple}, path::String=pwd(), filename::String=fix_name(first(first(funcs)));
        target::StaticTarget=StaticTarget(),    # The target for compilation, including OS and architecture as well as other options
        demangle::Union{Bool,Symbol} = true,    # `true`: names as they are in Julia; `false`: `julia_` and the types of the arguments; `:itanium`: C++ names
        llvm_to_clang::Bool = needs_ir(target), # If true, compilation is completed by an external compiler given our LLVM IR
        cc = nothing,                           # Compiler, may specify to override defaults
        cflags = ``,                            # Compiler flags, may specify to override defaults
        llvm_postprocess = nothing,             # optional hook: called on the each function's module in turn
        llvm_finalize = nothing,                # optional hook: called on the final combined module when it is complete
        main_prologue = nothing,                # optional hook: adds code that runs first in `main`, into which `f` will then be wrapped
        kwargs...
    )

    (f, types) = first(funcs)
    tt = check_signature(f, types; target, allow_void=false, kwargs...)
    isexecutableargtype = tt == Tuple{} || tt == Tuple{Int, Ptr{Ptr{UInt8}}}
    isexecutableargtype || @warn "input type signature $types should be either `()` or `(Int, Ptr{Ptr{UInt8}})` for standard executables"

    generate_executable(funcs, path, filename; target, demangle, cc, cflags, llvm_to_clang, llvm_postprocess, llvm_finalize, main_prologue, kwargs...)
end

"""
```julia
compile_shlib(f::Function, types::Tuple, [path::String=pwd()], [filename=fix_name(f)]; kwargs...)
compile_shlib(funcs::Union{Array,Tuple}, [path::String=pwd()], [filename::String="lib"];
    target::StaticTarget=StaticTarget(),    # The target for compilation, including OS and architecture as well as other options
    demangle::Union{Bool,Symbol} = true,    # `true`: names as they are in Julia; `false`: `julia_` and the types of the arguments; `:itanium`: C++ names
    llvm_to_clang::Bool = needs_ir(target), # If true, compilation is completed by an external compiler given our LLVM IR
    cc = nothing,                           # Compiler, may specify to override defaults
    cflags = ``,                            # Compiler flags, may specify to override defaults
    llvm_postprocess = nothing,             # optional hook: called on the each function's module in turn
    llvm_finalize = nothing,                # optional hook: called on the final combined module when it is complete
    kwargs...
)
```
Attempt to compile a standalone `.dylib`/`.so` shared library, given a function and its argument types, 
or a vector of tuples thereof (i.e., `[(f1, types1), (f2, types2), ...]`).

Arguments and returned values from compiled functions shoul be native objects such as `Int`, `Float64`, or `Ptr`. 
They should not be things like `Tuple{Int, Int}` that are not natively sized; 
such objects should to be passed by reference instead of by value.

The `demangle` keyword argument determines what the functions are called in the compiled library: 
* `true` (the default) as they are in Julia (`my_add`); 
* `false`, "julia_", the name of the function, and the types of its arguments (`julia_my_add_Int64_Int64`, `julia_main`; numbered for any remaining collisions); 
* `:itanium`, as a C++ compiler would name them (`_Z6my_addll`, which `c++filt` reads as `my_add(long, long)`), with the C and C++ types of the arguments where applicable (`Int32` is `int`, `Ptr{UInt8}` is `unsigned char*`, `Cstring` is `const char*`) and Julia's own types named as classes in the namespace of their module. 
Multiple methods of one function, if compiled together into the same library, require `false` or `:itanium`.

### Examples
```julia
julia> using StaticCompiler, LoopVectorization

julia> function test(n)
                  r = 0.0
                  @turbo for i=1:n
                      r += log(sqrt(i))
                  end
                  return r/n
              end
test (generic function with 1 method)

julia> compile_shlib(test, (Int,))
"/Users/user/test.dylib"

julia> test(100_000)
5.2564961094956075

julia> ccall(("test", "test.dylib"), Float64, (Int64,), 100_000)
5.2564961094956075
```
"""
compile_shlib(f::Function, types=(), path::String=pwd(), filename=fix_name(f); kwargs...) = compile_shlib(entry_list(f, types), path, filename; kwargs...)
function compile_shlib(funcs::Union{Array,Tuple}, path::String=pwd(), filename::String="lib";
        target::StaticTarget=StaticTarget(),    # The target for compilation, including OS and architecture as well as other options
        demangle::Union{Bool,Symbol} = true,    # `true`: names as they are in Julia; `false`: `julia_` and the types of the arguments; `:itanium`: C++ names
        llvm_to_clang::Bool = needs_ir(target), # If true, compilation is completed by an external compiler given our LLVM IR
        cc = nothing,                           # Compiler, may specify to override defaults
        cflags = ``,                            # Compiler flags, may specify to override defaults
        llvm_postprocess = nothing,             # optional hook: called on the each function's module in turn
        llvm_finalize = nothing,                # optional hook: called on the final combined module when it is complete
        kwargs...
    )
    for (f, types) in funcs
        check_signature(f, types; target, allow_void=true, kwargs...)
    end

    generate_shlib(funcs, path, filename; target, demangle, cc, cflags, llvm_to_clang, llvm_postprocess, llvm_finalize, kwargs...)
end


"""
```julia
generate_shlib_fptr(path::String, name)
```
Low level interface for obtaining a function pointer by `dlopen`ing a shared
library given the `path` and `name` of a `.so`/`.dylib` already compiled by
`generate_shlib`.

See also `StaticCompiler.generate_shlib`.

### Examples
```julia
julia> function test(n)
           r = 0.0
           for i=1:n
               r += log(sqrt(i))
           end
           return r/n
       end
test (generic function with 1 method)

julia> path, name = StaticCompiler.generate_shlib(test, Tuple{Int64}, "./test");

julia> test_ptr = StaticCompiler.generate_shlib_fptr(path, name)
Ptr{Nothing} @0x000000015209f600

julia> ccall(test_ptr, Float64, (Int64,), 100_000)
5.256496109495593

julia> @ccall \$test_ptr(100_000::Int64)::Float64 # Equivalently
5.256496109495593

julia> test(100_000)
5.256496109495593
```
"""
function generate_shlib_fptr(path::String, name, filename::String=name)
    lib_path = joinpath(abspath(path), "$filename.$(Libdl.dlext)")
    ptr = Libdl.dlopen(lib_path, Libdl.RTLD_LOCAL)
    fptr = Libdl.dlsym(ptr, name)
    @assert fptr != C_NULL
    fptr
end

"""
```julia
generate_executable(f::Function, tt=(), args...; also_expose::Vector, kwargs...)
generate_executable(funcs::Union{Array,Tuple}, [path=tempname()], [filename=fix_name(first(first(funcs)))];
    target::StaticTarget = StaticTarget(),  # The target for compilation, including OS and architecture as well as other options
    demangle::Union{Bool,Symbol} = true,    # `true`: names as they are in Julia; `false`: `julia_` and the types of the arguments; `:itanium`: C++ names
    llvm_to_clang::Bool = needs_ir(target), # If true, compilation is completed by an external compiler given our LLVM IR
    cc = nothing,                           # Compiler, may specify to override defaults
    cflags = ``,                            # Compiler flags, may specify to override defaults
    llvm_postprocess = nothing,             # optional hook: called on the each function's module in turn
    llvm_finalize = nothing,                # optional hook: called on the final combined module when it is complete
    main_prologue = nothing,                # optional hook: adds code that runs first in `main`, into which `f` will then be wrapped
    kwargs...
)
```
Lower-level interface for standalone executable compilation.
As [`compile_executable`](@ref), but without argument or return type signature checking.
"""
generate_executable(f::Function, tt=(), args...; also_expose::Vector=Tuple{Function, Tuple{DataType}}[], kwargs...) = generate_executable(vcat(entry_list(f, tt), also_expose), args...; kwargs...)
function generate_executable(funcs::Union{Array,Tuple}, path::String=tempname(), filename::String=fix_name(first(first(funcs)));
        target::StaticTarget = StaticTarget(),  # The target for compilation, including OS and architecture as well as other options
        demangle::Union{Bool,Symbol} = true,    # `true`: names as they are in Julia; `false`: `julia_` and the types of the arguments; `:itanium`: C++ names
        llvm_to_clang::Bool = needs_ir(target), # If true, compilation is completed by an external compiler given our LLVM IR
        cc = nothing,                           # Compiler, may specify to override defaults
        cflags = ``,                            # Compiler flags, may specify to override defaults
        llvm_postprocess = nothing,             # optional hook: called on the each function's module in turn
        llvm_finalize = nothing,                # optional hook: called on the final combined module when it is complete
        main_prologue = nothing,                # optional hook: adds code that runs first in `main`, into which `f` will then be wrapped
        kwargs...
    )
    # How it is linked: what `cc` says, or the toolchain of the target
    tc = isnothing(cc) ? toolchain(target) : CCToolchain(cc)

    # Prepare objects or (if llvm_to_clang is set) IR. A linker that is not a compiler driver is given an object that has a `main`, and so is a driver when
    # `main_prologue` asks for code to run first, which the `main` of the object has (the driver would be given a `main` of its own, with nothing before the entry point)
    fn = first(compiled_names(funcs; demangle, target))
    main_wrapper = !(tc isa CCToolchain) || !isnothing(main_prologue) ? fn : nothing
    entry = isnothing(main_wrapper) ? fn : nothing
    obj_or_ir_path = if llvm_to_clang
        generate_ir(funcs, path, filename; demangle, target, main_wrapper, main_prologue, llvm_postprocess, llvm_finalize, kwargs...)
    else
        generate_obj(funcs, path, filename; demangle, target, main_wrapper, main_prologue, llvm_postprocess, llvm_finalize, kwargs...)
    end

    # Compile and/or link executable!
    exec_path = joinpath(path, output_name(tc, target, filename))
    link(tc, target, [obj_or_ir_path], exec_path; entry, cflags, kind = :executable)
    
    return joinpath(abspath(path), output_name(isnothing(cc) ? toolchain(target) : CCToolchain(cc), target, filename))
end


"""
```julia
generate_shlib(f::Function, types::Tuple, [path::String=tempname()], [filename=fix_name(f)]; kwargs...)
generate_shlib(funcs::Array, [path::String=tempname()], [filename::String = "lib"];
    target::StaticTarget=StaticTarget(),    # The target for compilation, including OS and architecture as well as other options
    demangle::Union{Bool,Symbol} = true,    # `true`: names as they are in Julia; `false`: `julia_` and the types of the arguments; `:itanium`: C++ names
    llvm_to_clang::Bool = needs_ir(target), # If true, compilation is completed by an external compiler given our LLVM IR
    cc = nothing,                           # Compiler, may specify to override defaults
    cflags = ``,                            # Compiler flags, may specify to override defaults
    llvm_postprocess = nothing,             # optional hook: called on the each function's module in turn
    llvm_finalize = nothing,                # optional hook: called on the final combined module when it is complete
    kwargs...
)
```
Lower-level interface for compiling a standalone `.dylib`/`.so` shared object.
As [`compile_shlib`](@ref), but without argument or return type signature checking.
```
"""
generate_shlib(f::Function, tt=(), path::String=tempname(), filename=fix_name(f); kwargs...) = generate_shlib(entry_list(f, tt), path, filename; kwargs...)
function generate_shlib(funcs::Union{Array,Tuple}, path::String=tempname(), filename::String="lib";
        target::StaticTarget=StaticTarget(),    # The target for compilation, including OS and architecture as well as other options
        demangle::Union{Bool,Symbol} = true,    # `true`: names as they are in Julia; `false`: `julia_` and the types of the arguments; `:itanium`: C++ names
        llvm_to_clang::Bool = needs_ir(target), # If true, compilation is completed by an external compiler given our LLVM IR
        cc = nothing,                           # Compiler, may specify to override defaults
        cflags = ``,                            # Compiler flags, may specify to override defaults
        llvm_postprocess = nothing,             # optional hook: called on the each function's module in turn
        llvm_finalize = nothing,                # optional hook: called on the final combined module when it is complete
        kwargs...
    )
    # How it is linked: what `cc` says, or the toolchain of the target
    tc = isnothing(cc) ? toolchain(target) : CCToolchain(cc)

    # Prepare objects or (if llvm_to_clang is set) IR. The functions of a DLL are exported (before the hook of the caller, which sees the module as it is linked)
    finalize = function (mod)
        iswindows(target) && add_dllexport!(mod, funcs; demangle, target)
        isnothing(llvm_finalize) || llvm_finalize(mod)
    end
    lib_path = joinpath(path, output_name(tc, target, filename; kind = :shared))
    obj_or_ir_path = if llvm_to_clang
        generate_ir(funcs, path, filename; demangle, target, llvm_postprocess, llvm_finalize=finalize, kwargs...)
    else
        generate_obj(funcs, path, filename; demangle, target, llvm_postprocess, llvm_finalize=finalize, kwargs...)
    end

    # Compile and/or link shlib!
    link(tc, target, [obj_or_ir_path], lib_path; cflags, kind = :shared)

    return joinpath(abspath(path), output_name(isnothing(cc) ? toolchain(target) : CCToolchain(cc), target, filename; kind = :shared))
end

"""
```julia
static_code_llvm(f, tt; target::StaticTarget=StaticTarget(), kwargs...)
```
Print the LLVM IR that `f` compiles to for the argument types `tt`, as the compiler makes it for the
`target`: what [`compile_executable`](@ref) and [`compile_shlib`](@ref) would write, before linking
(with the method overlays of this package, and without the code of libraries that the function calls).
"""
function static_code_llvm(@nospecialize(f), @nospecialize(tt); target::StaticTarget=StaticTarget(), kwargs...)
    job = static_job(f, tt; target, kwargs...)
    GPUCompiler.code_llvm(stdout, job; libraries=false)
end

"""
```julia
static_code_typed(f, tt; target::StaticTarget=StaticTarget(), kwargs...)
```
The typed Julia code of `f` for the argument types `tt`, as `code_typed` of Julia gives it, but as the
compiler for the `target` sees it, with the method overlays of this package: a vector of
`CodeInfo => return type` pairs.
"""
function static_code_typed(@nospecialize(f), @nospecialize(tt); target::StaticTarget=StaticTarget(), kwargs...)
    job = static_job(f, tt; target, kwargs...)
    GPUCompiler.code_typed(job)
end

"""
```julia
static_code_native(f, tt, fname=fix_name(f); target::StaticTarget=StaticTarget(), kwargs...)
```
Print the assembly that `f` compiles to for the argument types `tt` for the `target`, as the code
generator of LLVM makes it.
"""
function static_code_native(@nospecialize(f), @nospecialize(tt), name=fix_name(f); target::StaticTarget=StaticTarget(), kwargs...)
    job = static_job(f, tt, name; target, kwargs...)
    GPUCompiler.code_native(stdout, job; libraries=false)
end


"""
```julia
static_llvm_module(f::Function, tt; demangle=true, target::StaticTarget=StaticTarget(), kwargs...)
static_llvm_module(funcs::Union{Array,Tuple}; demangle=true, target::StaticTarget=StaticTarget(), kwargs...)
```
Compile the method of `f` for the argument types `tt` to an `LLVM.Module`, which the caller
owns.

The module belongs to the active thread-safe context, so call this function in a
`GPUCompiler.JuliaContext() do ctx ... end` block, and dispose of the module (or hand it to an
operation that consumes it, like `LLVM.link!(dst, mod)`) before the block ends. Without an
active thread-safe context, a new one is created for the module, which is never disposed of
(i.e., every such call leaks a context).
"""
static_llvm_module(f::Function, tt; kwargs...) = static_llvm_module(entry_list(f, tt); kwargs...)
function static_llvm_module(funcs::Union{Array,Tuple}; demangle=true, target::StaticTarget=StaticTarget(), kwargs...)
    with_module_context() do
        compile_llvm_module(funcs; demangle, target, kwargs...)
    end
end

# call `f` with the plain context of the active thread-safe context active, or of a new
# thread-safe context that is never disposed of, so that the modules `f` returns stay valid
function with_module_context(f)
    ts_ctx = LLVM.ts_context(; throw_error=false)
    ts_ctx === nothing || return context!(f, LLVM.context(ts_ctx))
    ts_ctx = GPUCompiler.JuliaContext() # activates it
    ret = try
        context!(f, LLVM.context(ts_ctx))
    catch
        # nothing was returned that could use the context
        dispose(ts_ctx)
        rethrow()
    end
    LLVM.deactivate(ts_ctx)
    return ret
end

# Compile to a module in the active (Julia) context, which must outlive the module: of the functions of a list, with the names that `compiled_names` makes of them (as `demangle` says), or of one function, as `name`
function compile_llvm_module(funcs::Union{Array,Tuple}; demangle=true, target::StaticTarget=StaticTarget(), kwargs...)
    names = compiled_names(funcs; demangle, target)
    (f, tt), rest... = funcs
    mod = compile_llvm_module(f, tt, names[1]; target, kwargs...)
    try
        for ((f, tt), name) in zip(rest, names[2:end])
            # consumes the module, also when linking fails
            link!(mod, compile_llvm_module(f, tt, name; target, kwargs...))
        end
        run!(MergeFunctionsPass(), mod)
    catch
        dispose(mod)
        rethrow()
    end
    return mod
end
function compile_llvm_module(@nospecialize(f), tt, name::AbstractString;
        target::StaticTarget=StaticTarget(),
        strip=true,
        only_entry=false,
        validate=false,
        libraries=false,
        llvm_postprocess=nothing,
        kwargs...,
    )
    job = static_job(f, tt; name, target, strip, only_entry, validate, libraries, kwargs...)
    m, _ = GPUCompiler.compile(:llvm, job)
    try
        isnothing(llvm_postprocess) || llvm_postprocess(m)
        locate_pointers_and_runtime_calls(m)
        retarget!(m, target)
    catch
        dispose(m)
        rethrow()
    end
    return m
end


"""
```julia
generate_obj(f::Function, tt, path::String, filenamebase::String="obj"; kwargs...) -> obj_path
generate_obj(funcs::Union{Array,Tuple}, path::String, filenamebase::String="obj";
    target::StaticTarget=StaticTarget(),
    demangle = true,
    main_wrapper = nothing,
    main_prologue = nothing,
    llvm_postprocess = nothing,
    llvm_finalize = nothing,
    kwargs...
) -> obj_path
```
Low level interface for compiling object code (`.o`) for the function `f` given a tuple type `tt` characterizing the types of the arguments for which the function will be compiled,
or for an array of Tuples `(f, tt)` where each function `f` and tuple type `tt` determine the set of methods which will be compiled.
Returns the path of the file that was written.

`target` is the [`StaticTarget`](@ref) that the code is made for, which can be one that the host cannot run (see its documentation: the code is then made for the host, retargeted, and the object is made by Julia's LLVM
if it has the code generator for the target, and else by the target's `llc`; an error says so if neither can). The default is the native target.

`demangle` determines what the functions are called in the compiled library: 
* `true` (the default) as they are in Julia (`my_add`); 
* `false`, "julia_", the name of the function, and the types of its arguments (`julia_my_add_Int64_Int64`, `julia_main`; numbered for any remaining collisions); 
* `:itanium`, as a C++ compiler would name them (`_Z6my_addll`, which `c++filt` reads as `my_add(long, long)`), with the C and C++ types of the arguments where applicable (`Int32` is `int`, `Ptr{UInt8}` is `unsigned char*`, `Cstring` is `const char*`) and Julia's own types named as classes in the namespace of their module. 
Multiple methods of one function, if compiled together into the same library, require `false` or `:itanium`.

If `main_wrapper` is the name of one of the functions, the object will be given a `main` that calls it,
possibly preceded by any code added by `main_prologue(builder, mod)`. 

The builtins that the toolchain of the target asks for (e.g., `__udivti3`, ...) are also added to the module (see [`add_builtins!`](@ref)).

`llvm_postprocess(mod)`, if given, is called on the module of each function as soon as it is generated 
(before its pointers and runtime calls are located, it is retargeted, and the modules are combined). 
Similarly, `llvm_finalize(mod)` is called once on the whole module, when it is complete 
(the modules combined, and the `main` and the builtins added) and just before the code is emitted.

See also: [`generate_ir`](@ref)

### Examples
```
julia> fib(n) = n <= 1 ? n : fib(n - 1) + fib(n - 2)
fib (generic function with 1 method)

julia> obj_path = StaticCompiler.generate_obj(fib, Tuple{Int64}, "./test")
"./test/obj.o"

shell> tree \$path
./test
└── obj.o

0 directories, 1 file
```
"""
generate_obj(f::Function, tt, filenamebase=fix_name(f); kwargs...) = generate_obj(entry_list(f, tt), filenamebase; kwargs...)
function generate_obj(funcs::Union{Array,Tuple}, path::String=tempname(), filenamebase::String="obj";
        target::StaticTarget=StaticTarget(),
        demangle = true,
        main_wrapper = nothing,
        main_prologue = nothing,
        llvm_postprocess = nothing,
        llvm_finalize = nothing,
        kwargs...,
    )
    can_emit_object(target) || throw(ArgumentError("No object files can be made for $(target_triple(target)) here; Julia's LLVM has no code generator for it, and no `llc` is given (`StaticTarget(...; llc)`). Use `llvm_to_clang=true`, or `generate_ir` and give the IR to a compiler that has one."))
    mkpath(path)
    # compile and generate code in one context, which the module can't outlive
    GPUCompiler.JuliaContext() do context
        @dispose mod=compile_llvm_module(funcs; demangle, target, llvm_postprocess, kwargs...) begin
            isnothing(main_wrapper) || add_main_wrapper!(mod, main_wrapper, target; prologue = main_prologue)
            uses_builtins(target.toolchain) && add_builtins!(mod, target_triple(target))
            isnothing(llvm_finalize) || llvm_finalize(mod)
            obj_path = joinpath(path, "$filenamebase.o")
            if !is_retargeted(target)
                # Create object files using GPUCompiler
                f, tt = first(funcs)
                fakejob = static_job(f, tt; target, kwargs...)
                obj, _ = GPUCompiler.emit_asm(fakejob, mod, LLVM.CodeGenFileType.Object)
            else
                # Create object files using LLVM.jl, possibly via an external `llc`
                obj = emit_object(mod, target)
            end
            open(obj_path, "w") do io
                write(io, obj)
            end
            return obj_path
        end
    end
end

"""
```julia
generate_ir(f, tt, [path], [filenamebase]; kwargs...)
generate_ir(funcs::Union{Array,Tuple}, path::String, filenamebase::String; kwargs...) -> ir_path
generate_ir(funcs::Union{Array,Tuple}; 
    target::StaticTarget=StaticTarget(), 
    demangle = true, 
    main_wrapper = nothing, 
    main_prologue = nothing, 
    llvm_postprocess = nothing, 
    llvm_finalize = nothing, 
    kwargs...
) -> String
```
Low level interface for compiling LLVM IR (`.ll`) for the function `f` given a tuple type `tt` characterizing the types of the arguments for which the function will be compiled,
or for an array of Tuples `(f, tt)` where each function `f` and tuple type `tt` determine the set of methods which will be compiled.
Returns the path of the file that was written, or if `path` is not specified, returns the LLVM IR itself as a `String`.
The LLVM module (which cannot outlive its context) is not returned.

`target` is the [`StaticTarget`](@ref) that the code is made for, which can be one that the host cannot run (see its documentation: the code is then made for the host, retargeted, and the object is made by Julia's LLVM
if it has the code generator for the target, and else by the target's `llc`; an error says so if neither can). The default is the native target.

`demangle` determines what the functions are called in the compiled library: 
* `true` (the default) as they are in Julia (`my_add`); 
* `false`, "julia_", the name of the function, and the types of its arguments (`julia_my_add_Int64_Int64`, `julia_main`; numbered for any remaining collisions); 
* `:itanium`, as a C++ compiler would name them (`_Z6my_addll`, which `c++filt` reads as `my_add(long, long)`), with the C and C++ types of the arguments where applicable (`Int32` is `int`, `Ptr{UInt8}` is `unsigned char*`, `Cstring` is `const char*`) and Julia's own types named as classes in the namespace of their module. 
Multiple methods of one function, if compiled together into the same library, require `false` or `:itanium`.

If `main_wrapper` is the name of one of the functions, the object will be given a `main` that calls it,
possibly preceded by any code added by `main_prologue(builder, mod)`. 

The builtins that the toolchain of the target asks for (e.g., `__udivti3`, ...) are also added to the module (see [`add_builtins!`](@ref)).

`llvm_postprocess(mod)`, if given, is called on the module of each function as soon as it is generated 
(before its pointers and runtime calls are located, it is retargeted, and the modules are combined). 
Similarly, `llvm_finalize(mod)` is called once on the whole module, when it is complete 
(the modules combined, and the `main` and the builtins added) and just before the code is emitted.

See also: [`generate_obj`](@ref)
"""
generate_ir(f::Function, tt, path::String, filenamebase::String=fix_name(f); kwargs...) = generate_ir(entry_list(f, tt), path, filenamebase; kwargs...) # -> ir_path
function generate_ir(funcs::Union{Array,Tuple}, path::String, filenamebase::String="ir"; kwargs...)
    mkpath(path)
    ir_path = joinpath(path, "$filenamebase.ll")
    write(ir_path, generate_ir(funcs; kwargs...))
    return ir_path
end
generate_ir(f::Function, tt; kwargs...) = generate_ir(entry_list(f, tt); kwargs...) # -> String
function generate_ir(funcs::Union{Array,Tuple}; 
        target::StaticTarget=StaticTarget(), 
        demangle = true, 
        main_wrapper = nothing, 
        main_prologue = nothing, 
        llvm_postprocess = nothing, 
        llvm_finalize = nothing, 
        kwargs...
    )
    GPUCompiler.JuliaContext() do context
      @dispose mod=compile_llvm_module(funcs; demangle, target, llvm_postprocess, kwargs...) begin
        isnothing(main_wrapper) || add_main_wrapper!(mod, main_wrapper, target; prologue = main_prologue)
        uses_builtins(target.toolchain) && add_builtins!(mod, target_triple(target))
        isnothing(llvm_finalize) || llvm_finalize(mod)
        return string(mod)
      end
    end
end


"""
```julia
link(toolchain, target, inputs::Vector{String}, output::String; entry = nothing, cflags = ``, kind = :executable) -> path
```

Link the `inputs` (object files, or LLVM IR files if the toolchain is a `CCToolchain`) 
into an executable (`kind = :executable`) or shared library (`kind = :shared`), and return its path. 

If given, `entry` is the name of the function that an executable runs (`int f(int argc, char **argv)`); 
with `entry = nothing` the inputs define `main` already, and are linked as they are.
"""
function link(tc::CCToolchain, target::StaticTarget, inputs::Vector{String}, output::String; kind::Symbol = :executable, entry = nothing, cflags = ``)
    # Link using a C compiler driver
    cc = tc.cc
    # (IR, which `clang` compiles itself: it is told what the target is, as it replaces the triple of the IR by the host's)
    ir = any(endswith(".ll"), inputs)
    if ir
        version = match(r"clang version (\d+)", read(ignorestatus(pipeline(`$cc --version`; stderr = devnull)), String))
        if isnothing(version)
            @warn "the C compiler does not appear to be a `clang`, but one is needed to read LLVM IR (`llvm_to_clang = true`). Consider loading `Clang_jll` (`using Clang_jll`), or otherwise specifying a `clang` as `cc`"
        elseif parse(Int, version[1]) < Base.libllvm_version.major
            @warn "`clang` $(version[1]) is older than Julia's LLVM $(Base.libllvm_version.major) and may not read its IR. Consider loading a modern `Clang_jll` (`using Clang_jll`), or otherwise specifying a newer `cc`"
        end
    end
    ir && (cflags = `-Wno-override-module $(clang_target_flags(target)) $cflags`)
    if kind === :shared
        run(`$cc -shared $inputs $cflags -o $output`)
    elseif isnothing(entry)
        run(`$cc $inputs $cflags -o $output`) # (`main` is in the inputs)
    elseif isapple(target) && !ir
        # Apple no longer uses _start, so we can just specify a custom entry
        run(`$cc -e _$entry $inputs $cflags -o $output`)
    else
        # Write a minimal wrapper to avoid having to specify a custom entry
        wrapper_path = joinpath(dirname(output), "wrapper$(rand(UInt)).c")
        write(wrapper_path, """int $entry(int argc, char** argv);
        void* __stack_chk_guard = (void*) $(rand(UInt) >> 1);

        int main(int argc, char** argv)
        {
            return $entry(argc, argv);
        }""")
        try
            # (compiling from LLVM IR, or just linking object files, depending on the inputs)
            run(`$cc $wrapper_path $inputs $cflags -o $output`)
        finally
            rm(wrapper_path; force = true)
        end
    end
    return output
end
function link(tc::LLDToolchain, target::StaticTarget, inputs::Vector{String}, output::String; kind::Symbol = :executable, entry = nothing, cflags = ``)
    # Link using an LLDToolchain driver
    threads = lld_threads()
    any(endswith(".ll"), inputs) && throw(ArgumentError("`LLDToolchain` links objects, not LLVM IR: make the objects (the target has to be one that Julia's LLVM has the code generator for)"))
    libs = ["-l$l" for l in tc.libs]
    if tc.flavor === :gnu
        sysroot = tc.sysroot
        isnothing(sysroot) && throw(ArgumentError("linking for $(target_triple(target)) needs the C library of the target: give `sysroot = ...` to `LLDToolchain(:gnu; ...)`, or load the packages that fetch one: `using Glibc_jll, Pkg`"))
        dir = crt_directory(sysroot)
        if kind === :shared
            run(`$(lld()) -flavor gnu $threads -shared -o $output $inputs -L$dir $libs $(tc.flags) $cflags`)
        else
            loader = something(tc.dynamic_linker, default_dynamic_linker(target))
            run(`$(lld()) -flavor gnu $threads -o $output -dynamic-linker $loader $(joinpath(dir, "crt1.o")) $(joinpath(dir, "crti.o")) $inputs -L$dir $libs $(joinpath(dir, "crtn.o")) $(tc.flags) $cflags`)
        end
    elseif tc.flavor === :darwin
        # Mach-O: the SDK has the libraries (as `.tbd` stubs) and the headers; the minimum version of the system is the triple's
        sdk = tc.sdk === :none ? nothing : isnothing(tc.sysroot) ? find_macos_sdk() : tc.sysroot # (not `something`, which would look for an SDK that a given sysroot makes unneeded)
        triple = target_triple(target)
        arch = first(split(triple, '-'))
        arch = arch in ("aarch64", "arm64") ? "arm64" : arch
        m = match(r"macosx?(\d+(?:\.\d+)*)", triple)
        minimum = m === nothing ? "11.0.0" : m.captures[1]
        shared = kind === :shared ? `-dylib -install_name @rpath/$(basename(output))` : `` # (what a dylib is found by, as is usual: not the path that it was made at)
        if isnothing(sdk)
            kind === :shared || throw(ArgumentError("an executable for macOS needs an SDK" * (tc.sdk === :none ? " (`sdk = :none` is for shared libraries)" : "") * ": give `sysroot = ...` to `LLDToolchain(:darwin)`, or set `SDKROOT`"))
            if tc.sdk !== :none
                @warn "no SDK of macOS is known: the library is linked without one, so the system library is not linked and its symbols are bound when the library is loaded (a symbol that does not exist is found then, not now). Give `sysroot = ...` to `LLDToolchain(:darwin)` or set `SDKROOT` to link with an SDK, or pass `sdk = :none` to link without one and not see this warning." maxlog = 1
            end
            extra = filter(!=("System"), tc.libs)
            isempty(extra) || throw(ArgumentError("linking $(join(extra, ", ")) needs an SDK of macOS: give `sysroot = ...` to `LLDToolchain(:darwin)`, or set `SDKROOT`"))
            run(`$(lld()) -flavor darwin $threads $shared -arch $arch -platform_version macos $minimum $minimum -undefined dynamic_lookup $inputs -o $output $(tc.flags) $cflags`)
        else
            run(`$(lld()) -flavor darwin $threads $shared -arch $arch -platform_version macos $minimum $(sdk_version(sdk)) -syslibroot $sdk $inputs $libs -o $output $(tc.flags) $cflags`)
        end
    elseif tc.flavor === :mingw
        # PE for Windows, with the start files and the libraries of MinGW-w64: the linker of MinGW is `lld` with the machine of PE that the architecture has
        sysroot = tc.sysroot
        isnothing(sysroot) && throw(ArgumentError("linking for $(target_triple(target)) needs the libraries of MinGW-w64: give `sysroot = ...` to `LLDToolchain(:mingw; ...)` (the directory that has `lib`: `mingw_sysroot(triple)`)"))
        dir = mingw_directory(sysroot)
        arch = first(split(target_triple(target), '-'))
        machine = arch in ("x86_64", "amd64") ? "i386pep" : arch in ("i686", "i386") ? "i386pe" : arch in ("aarch64", "arm64") ? "arm64pe" : throw(ArgumentError("no machine of PE is known for $arch"))
        start = kind === :shared ? joinpath(dir, "dllcrt2.o") : joinpath(dir, "crt2.o")
        shared = kind === :shared ? `--shared` : ``
        run(`$(lld()) -flavor gnu -m $machine $threads $shared -o $output $start $inputs -L$dir $libs $(tc.flags) $cflags`)
    else # :wasm
        kind === :shared && throw(ArgumentError("a shared library for WebAssembly is not supported"))
        bits = startswith(target_triple(target), "wasm64") ? "-mwasm64" : "-mwasm32"
        run(`$(lld()) -flavor wasm $threads $bits --no-entry --export=main --export-memory --allow-undefined -o $output $inputs $(tc.flags) $cflags`)
    end
    return output
end

# the directory of a sysroot that has the start files of MinGW-w64 (`crt2.o`)
function mingw_directory(sysroot::AbstractString)
    for d in ("lib", "x86_64-w64-mingw32/lib", "i686-w64-mingw32/lib", "aarch64-w64-mingw32/lib", "mingw/lib", ".")
        isfile(joinpath(sysroot, d, "crt2.o")) && return joinpath(sysroot, d)
    end
    throw(ArgumentError("`$sysroot` has no `crt2.o`: the `sysroot` of a `:mingw` `LLDToolchain` is a directory that has the `lib` of MinGW-w64 (the `Mingw_jll` artifact for the platform of the target is one)"))
end
lld_threads() = Sys.iswindows() ? `--threads=1` : `` # The available `lld` seems to crash when run multithreaded on Windows, so limit it to one thread

include("cosmopolitan.jl")

end # module

module StaticCompiler
using GPUCompiler: GPUCompiler
using LLVM, LLVM.IR, LLVM.Passes
using Libdl: Libdl
using Clang_jll: Clang_jll
using LLD_jll: lld
using StaticTools
using StaticTools: @symbolcall, @c_str, println
using Base: BinaryPlatforms.Platform, BinaryPlatforms.HostPlatform
using Base: BinaryPlatforms.arch, BinaryPlatforms.os_str, BinaryPlatforms.libc_str
export compile_shlib, compile_executable
export static_code_llvm, static_code_typed, static_code_native, static_llvm_module
export @device_override, @print_and_throw
export StaticTarget, CCToolchain, LLDToolchain

abstract type Toolchain end # (the field of `StaticTarget`; see toolchain.jl)

include("quirks.jl")
include("target.jl")
include("toolchain.jl")
include("builtins.jl")
include("llvm.jl")

fix_name(f::Function) = fix_name(string(nameof(f)))
fix_name(s) = String(GPUCompiler.safe_name(s))

# Check that `f(types...)` is compilable to a native entry point, returning the tuple type of `types`
function check_signature(f, types; target::StaticTarget=StaticTarget(), kwargs...)
    tt = Base.to_tuple_type(types)
    isconcretetype(tt) || error("input type signature `$types` is not concrete")

    rt = last(only(static_code_typed(f, tt; target, kwargs...)))
    isconcretetype(rt) || error("`$f$types` did not infer to a concrete type. Got `$rt`")
    nativetype = isprimitivetype(rt) || isa(rt, Ptr)
    nativetype || @warn "Return type `$rt` of `$f$types` does not appear to be a native type. Consider returning only a single value of a native machine type (i.e., a single float, int/uint, bool, or pointer). \n\nIgnoring this warning may result in Undefined Behavior!"
    return tt
end

"""
```julia
compile_executable(f::Function, types::Tuple, [path::String=pwd()], [name::String=string(nameof(f))];
    filename::String = name,
    also_expose = Tuple{Function, Tuple{DataType}}[],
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
If there are extra methods you would like to protect from name mangling in the produced binary for whatever reason,
you can provide them as a vector of tuples of functions and types, i.e. `[(f1, types1), (f2, types2), ...]`

There are two hooks that may modify the LLVM code, which differ in when they run:
* `llvm_postprocess(mod)` is called on the `LLVM.Module` of each function as soon as it is generated, before its pointers and runtime calls are located, it is retargeted, and the modules are combined. It may modify it in place
  (for instance, to define the runtime functions that the code calls).
* `llvm_finalize(mod)` is called once, on the whole module when it is complete: after the modules are combined and the `main` (see `main_prologue`) and the builtins of the toolchain are added, and just before the code is
  emitted. Use it for what has to see all of that (see [`generate_obj`](@ref)).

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
function compile_executable(f::Function, types=(), path::String=pwd(), name=fix_name(f);
        also_expose::Vector = Tuple{Function, Tuple{DataType}}[], 
        kwargs...
    )
    compile_executable(vcat([(f, types)], also_expose), path, name; kwargs...)
end

function compile_executable(funcs::Union{Array,Tuple}, path::String=pwd(), name=fix_name(first(first(funcs)));
        filename::String = name,
        target::StaticTarget=StaticTarget(),    # The target for compilation, including OS and architecture as well as other options
        demangle::Bool = true,                  # Whether or not function names should be exactly as they are in Julia
        llvm_to_clang::Bool = needs_ir(target), # If true, compilation is completed by an external compiler given our LLVM IR
        cc = nothing,                           # Compiler, may specify to override defaults
        cflags = ``,                            # Compiler flags, may specify to override defaults
        llvm_postprocess = nothing,             # optional hook: called on the each function's module in turn
        llvm_finalize = nothing,                # optional hook: called on the final combined module when it is complete
        main_prologue = nothing,                # optional hook: adds code that runs first in `main`, into which `f` will then be wrapped
        kwargs...
    )

    (f, types) = funcs[1]
    tt = check_signature(f, types; target, kwargs...)
    isexecutableargtype = tt == Tuple{} || tt == Tuple{Int, Ptr{Ptr{UInt8}}}
    isexecutableargtype || @warn "input type signature $types should be either `()` or `(Int, Ptr{Ptr{UInt8}})` for standard executables"

    generate_executable(funcs, path, name, filename; target, demangle, cc, cflags, llvm_to_clang, llvm_postprocess, llvm_finalize, main_prologue, kwargs...)
    joinpath(abspath(path), output_name(isnothing(cc) ? toolchain(target) : CCToolchain(cc), target, filename))
end

"""
```julia
compile_shlib(f::Function, types::Tuple, [path::String=pwd()], [name::String=string(nameof(f))]; kwargs...)
compile_shlib(funcs::Array, [path::String=pwd()];
    filename="libfoo",
    target = StaticTarget(),                # The target for compilation, including OS and architecture as well as other options
    demangle = true,                        # Whether or not function names should be exactly as they are in Julia
    llvm_to_clang = needs_ir(target),       # If true, compilation is completed by an external compiler given our LLVM IR
    cc = nothing,                           # Compiler, may specify to override defaults
    cflags = ``,                            # Compiler flags, may specify to override defaults
    llvm_postprocess = nothing,             # optional hook: called on the each function's module in turn
    llvm_finalize = nothing,                # optional hook: called on the final combined module when it is complete
    kwargs...
)
```
As `compile_executable`, but compiling to a standalone `.dylib`/`.so` shared library.

Arguments and returned values from `compile_shlib` must be native objects such as `Int`, `Float64`, or `Ptr`. 
They should not be things like `Tuple{Int, Int}` because that is not natively sized. 
Such objects should to be passed by reference instead of by value.

If `demangle` is set to `false`, compiled function names are prefixed with "julia_", 
and suffixed with their argument types, if any (`julia_f_Int64_Int64`, `julia_f_Float64`, `julia_main`). 
In the event of any remaining collisions, names are further suffixed with a number, in order of method age.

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
function compile_shlib(f::Function, types=(), path::String=pwd(), name=fix_name(f);
        filename = name,
        kwargs...
    )
    compile_shlib(((f, types),), path; filename, kwargs...)
end
# As above, but taking an array of functions and returning a single shlib
function compile_shlib(funcs::Union{Array,Tuple}, path::String=pwd();
        filename = "libfoo",
        target::StaticTarget=StaticTarget(),    # The target for compilation, including OS and architecture as well as other options
        demangle::Bool = true,                  # Whether or not function names should be exactly as they are in Julia
        llvm_to_clang::Bool = needs_ir(target), # If true, compilation is completed by an external compiler given our LLVM IR
        cc = nothing,                           # Compiler, may specify to override defaults
        cflags = ``,                            # Compiler flags, may specify to override defaults
        llvm_postprocess = nothing,             # optional hook: called on the each function's module in turn
        llvm_finalize = nothing,                # optional hook: called on the final combined module when it is complete
        kwargs...
    )
    for (f, types) in funcs
        check_signature(f, types; target, kwargs...)
    end

    generate_shlib(funcs, path, filename; target, demangle, cc, cflags, llvm_to_clang, llvm_postprocess, llvm_finalize, kwargs...)

    joinpath(abspath(path), output_name(isnothing(cc) ? toolchain(target) : CCToolchain(cc), target, filename; kind = :shared))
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
generate_executable(f, tt, path::String, name, filename=string(name);
    target::StaticTarget=StaticTarget(), demangle=true, cc=nothing, cflags=``, llvm_to_clang=needs_ir(target),
    llvm_postprocess=nothing, llvm_finalize=nothing, main_prologue=nothing, kwargs...)
```
Attempt to compile a standalone executable that runs `f`.
Low-level interface; you should generally use `compile_executable` instead. 

The keywords are those of `compile_executable`; the hooks are passed to [`generate_obj`](@ref). 
With a `main_prologue` the object has its own `main`, whichever the toolchain.

### Examples
```julia
julia> using StaticCompiler, StaticTools

julia> hello() = println(c"Hello, world!")

julia> path, name = StaticCompiler.generate_executable(hello, Tuple{}, "./")
("./", "hello")

shell> ./hello
Hello, world!
```
"""
generate_executable(f, tt, args...; kwargs...) = generate_executable(((f, tt),), args...; kwargs...)
function generate_executable(funcs::Union{Array,Tuple}, path=tempname(), name=fix_name(first(first(funcs))), filename=name;
        target::StaticTarget=StaticTarget(),    # The target for compilation, including OS and architecture as well as other options
        demangle::Bool = true,                  # Whether or not function names should be exactly as they are in Julia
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
    fn = demangle ? "$name" : "julia_" * entry_names(funcs; demangle)[1] # (the name of the first function and the types of its arguments)
    main_wrapper = !(tc isa CCToolchain) || !isnothing(main_prologue) ? fn : nothing
    _, obj_or_ir_path = generate_obj(funcs, path, filename; demangle, target, emit_llvm_only=llvm_to_clang, main_wrapper, main_prologue, llvm_postprocess, llvm_finalize, kwargs...)

    # Compile and/or link executable!
    exec_path = joinpath(path, output_name(tc, target, filename))
    link(tc, target, [obj_or_ir_path], exec_path; kind = :executable, entry = isnothing(main_wrapper) ? fn : nothing, cflags)
    return path, name
end


"""
```julia
generate_shlib(f::Function, tt, [path::String], [name], [filename]; kwargs...)
generate_shlib(funcs::Array, [path::String], [filename::String];
    target::StaticTarget=StaticTarget(), 
    demangle=true, 
    llvm_to_clang=needs_ir(target),
    cc=nothing, 
    cflags=``, 
    llvm_postprocess=nothing, l
    lvm_finalize=nothing, 
    kwargs...
)
```
Low level interface for compiling a shared object / dynamically loaded library
 (`.so` / `.dylib`) for function `f` given a tuple type `tt` characterizing
the types of the arguments for which the function will be compiled.

If `demangle` is set to `false`, compiled function names are prefixed with "julia_", 
and suffixed with their argument types, if any (`julia_f_Int64_Int64`, `julia_f_Float64`, `julia_main`). 
In the event of any remaining collisions, names are further suffixed with a number, in order of method age.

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

julia> path, name = StaticCompiler.generate_shlib(test, Tuple{Int64}, true, "./example")
("./example", "test")

shell> tree \$path
./example
|-- test.dylib
`-- test.o
0 directories, 2 files

julia> test(100_000)
5.2564961094956075

julia> ccall(("test", "example/test.dylib"), Float64, (Int64,), 100_000)
5.2564961094956075
```
"""
function generate_shlib(f::Function, tt, path::String=tempname(), name=fix_name(f), filename=name; target=StaticTarget(), kwargs...)
    generate_shlib(((f, tt),), path, filename; target, kwargs...)
end
# As above, but taking an array of functions and returning a single shlib
function generate_shlib(funcs::Union{Array,Tuple}, path::String=tempname(), filename::String="libfoo";
        target::StaticTarget=StaticTarget(),    # The target for compilation, including OS and architecture as well as other options
        demangle::Bool = true,                  # Whether or not function names should be exactly as they are in Julia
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
        iswindows(target) && add_dllexport!(mod, funcs; demangle)
        isnothing(llvm_finalize) || llvm_finalize(mod)
    end
    lib_path = joinpath(path, output_name(tc, target, filename; kind = :shared))
    _, obj_or_ir_path = generate_obj(funcs, path, filename; demangle, target, emit_llvm_only=llvm_to_clang,
                                     llvm_postprocess, llvm_finalize=finalize, kwargs...)

    # Compile and/or link shlib!
    link(tc, target, [obj_or_ir_path], lib_path; kind = :shared, cflags)

    return path, filename
end

"""
```julia
static_code_llvm(f, types; target::StaticTarget=StaticTarget(), kwargs...)
```
Print the LLVM IR that `f` compiles to for the argument types `types`, as the compiler makes it for the
`target`: what [`compile_executable`](@ref) and [`compile_shlib`](@ref) would write, before linking
(with the method overlays of this package, and without the code of libraries that the function calls).
"""
function static_code_llvm(@nospecialize(func), @nospecialize(types); target::StaticTarget=StaticTarget(), llvm_postprocess=nothing, kwargs...)
    job = static_job(func, types; target, kwargs...)
    GPUCompiler.code_llvm(stdout, job; libraries=false)
end

"""
```julia
static_code_typed(f, types; target::StaticTarget=StaticTarget(), kwargs...)
```
The typed Julia code of `f` for the argument types `types`, as `code_typed` of Julia gives it, but as the
compiler for the `target` sees it, with the method overlays of this package: a vector of
`CodeInfo => return type` pairs.
"""
function static_code_typed(@nospecialize(func), @nospecialize(types); target::StaticTarget=StaticTarget(), kwargs...)
    job = static_job(func, types; target, kwargs...)
    GPUCompiler.code_typed(job)
end

"""
```julia
static_code_native(f, tt, fname=fix_name(f); target::StaticTarget=StaticTarget(), kwargs...)
```
Print the assembly that `f` compiles to for the argument types `tt` for the `target`, as the code
generator of LLVM makes it.
"""
function static_code_native(@nospecialize(f), @nospecialize(tt), fname=fix_name(f); target::StaticTarget=StaticTarget(), kwargs...)
    job = static_job(f, tt; name=fname, target, kwargs...)
    GPUCompiler.code_native(stdout, job; libraries=false)
end


"""
```julia
static_llvm_module(f, tt, name=fix_name(f); demangle=true, target::StaticTarget=StaticTarget(), kwargs...)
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
function static_llvm_module(f, tt, name=nothing; demangle=true, target::StaticTarget=StaticTarget(), kwargs...)
    with_module_context() do
        compile_llvm_module(f, tt, name; demangle, target, kwargs...)
    end
end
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

# compile to a module in the active (Julia) context, which must outlive the module
function compile_llvm_module(f, tt, name=nothing; 
        target::StaticTarget=StaticTarget(), 
        demangle=true, 
        strip=true,
        only_entry=false, 
        validate=false, 
        libraries=false, 
        llvm_postprocess=nothing, 
        kwargs...,
    )
    # (without a name of its own: the name of the function, with the types of the arguments after `julia_` if `demangle` is `false`, as `entry_names` has it)
    name === nothing && (name = only(entry_names(((f, tt),); demangle)))
    if !demangle
        name = "julia_"*name
    end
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

# The functions of a module are named by the name of the function (`fix_name`). With `demangle = true` those are the names that Julia has: two methods of one function (or two functions that have one name) would be
# two functions of the same name in the module, which LLVM refuses (as an error of the linker, which does not say which entry points they are), so the entry points are to be given functions of their own.
# With `demangle = false` the name is `julia_`, the name of the function, and the types of the arguments (`julia_my_add_Int64_Int64`, `julia_my_add_hello_struct`, `julia_main`), always, so that it does not
# change when methods are added or redefined; and where that is not enough (the same types from two modules, or a name that is very long) the names are numbered, in the order that the methods were defined (the oldest
# first: `..._1`, `..._2`). This gives the names without `julia_`.
function entry_names(funcs; demangle::Bool = true)
    base = String[fix_name(f) for (f, _) in funcs]
    if demangle
        for name in unique(base)
            group = findall(==(name), base)
            length(group) > 1 || continue
            throw(ArgumentError("more than one entry point is named `$name` ($(describe_entries([funcs[i] for i in group]))): with `demangle = true` the name of an entry point is the name of its function, whatever the types of the arguments, " *
                                "so each needs a function of its own (for example `$(name)_int(a, b) = $name(a, b)` and `$(name)_struct(s) = $name(s)`, and these as the entry points); " *
                                "with `demangle = false` the names have the types of the arguments: `julia_$(name)_Int64_Int64`, ..."))
        end
        return base
    end
    names = String[add_suffix(name, argument_suffix(tt)) for (name, (_, tt)) in zip(base, funcs)]
    # (what the types do not tell apart, or what is too long, is numbered: the oldest method first, and in the order that they are given in for those that are as old)
    for suffixed in unique(names)
        same = findall(==(suffixed), names)
        (length(same) > 1 || length(suffixed) > 120) || continue
        for (rank, i) in enumerate(sort(same; by = i -> (definition_world(funcs[i]...), i)))
            names[i] = string(base[i], "_", rank)
        end
    end
    length(unique(names)) == length(names) || throw(ArgumentError("the names of the entry points made from the types of their arguments are not all different ($(join(names, ", "))): one of the functions has a name like another's with a suffix"))
    return names
end

# the types of the arguments as part of a name: `Int64_Int64`, `Vector_Int64`, `Ptr_Ptr_UInt8`, and nothing for a function that takes none
add_suffix(name, suffix) = isempty(suffix) ? name : string(name, "_", suffix)
function argument_suffix(tt)
    types = Base.to_tuple_type(tt).parameters
    isempty(types) && return ""
    parts = map(types) do T
        text = replace(string(T), r"(?:[A-Za-z_]\w*\.)+" => "") # (without the modules: `Main.hello_struct`)
        text = replace(fix_name(text), r"_+" => "_")
        strip(text, '_')
    end
    return join(parts, "_")
end

describe_entries(entries) = join(("$(nameof(f))$(tt isa Tuple ? tt : (tt,))" for (f, tt) in entries), " and ")

# the world in which the method that is called for these types was defined (later than all that is not a method of Julia code, if there is none)
function definition_world(f, tt)
    try
        return Base.which(f, Base.to_tuple_type(tt)).primary_world
    catch
        return typemax(UInt)
    end
end

function compile_llvm_module(funcs::Union{Array,Tuple}; kwargs...)
    names = entry_names(funcs; demangle = get(kwargs, :demangle, true))
    (f, tt), rest... = funcs
    mod = compile_llvm_module(f, tt, names[1]; kwargs...)
    try
        for ((f, tt), name) in zip(rest, names[2:end])
            # consumes the module, also when linking fails
            link!(mod, compile_llvm_module(f, tt, name; kwargs...))
        end
        run!(MergeFunctionsPass(), mod)
    catch
        dispose(mod)
        rethrow()
    end
    return mod
end

"""
```julia
generate_obj(f, tt, path::String = tempname(), filenamebase::String="obj"; kwargs...) -> (path, obj_path)
generate_obj(funcs::Union{Array,Tuple}, path::String = tempname(), filenamebase::String="obj";
    target::StaticTarget=StaticTarget(),
    demangle = true,
    emit_llvm_only = false,
    main_wrapper = nothing,
    main_prologue = nothing,
    llvm_postprocess = nothing,
    llvm_finalize = nothing,
    kwargs...
) -> (path, obj_path)
```
Low level interface for compiling object code (`.o`) for the function `f` given a tuple type `tt` characterizing the types of the arguments for which the function will be compiled,
or for an array of Tuples `(f, tt)` where each function `f` and tuple type `tt` determine the set of methods which will be compiled.
Returns the directory and the path of the file that was written: `filenamebase.o`, or `filenamebase.ll` with `emit_llvm_only`.

`target` is the [`StaticTarget`](@ref) that the code is made for, which can be one that the host cannot run (see its documentation: the code is then made for the host, retargeted, and the object is made by Julia's LLVM
if it has the code generator for the target, and else by the target's `llc`; an error says so if neither can). The default is the native target.

If `demangle` is set to `false`, compiled function names are prefixed with "julia_", 
and suffixed with their argument types, if any (`julia_f_Int64_Int64`, `julia_f_Float64`, `julia_main`). 
In the event of any remaining collisions, names are further suffixed with a number, in order of method age.

If `emit_llvm_only` is set, the LLVM IR (`.ll` file) is written in place of the object, 
for a compiler that makes the object (see [`generate_ir`](@ref)).

If `main_wrapper` is the name of one of the functions, the object will be given a `main` that calls it,
possibly preceded by any code added by `main_prologue(builder, mod)`. 

The builtins that the toolchain of the target asks for (e.g., `__udivti3`, ...) are also added to the module (see [`add_builtins!`](@ref)).

`llvm_postprocess(mod)`, if given, is called on the module of each function as soon as it is generated 
(before its pointers and runtime calls are located, it is retargeted, and the modules are combined). 
Similarly, `llvm_finalize(mod)` is called once on the whole module, when it is complete 
(the modules combined, and the `main` and the builtins added) and just before the code is emitted.

### Examples
```
julia> fib(n) = n <= 1 ? n : fib(n - 1) + fib(n - 2)
fib (generic function with 1 method)

julia> path, obj_path = StaticCompiler.generate_obj(fib, Tuple{Int64}, "./test")
("./test", "./test/obj.o")

shell> tree \$path
./test
└── obj.o

0 directories, 1 file
```
"""
generate_obj(f, tt, args...; kwargs...) = generate_obj(((f, tt),), args...; kwargs...)
function generate_obj(funcs::Union{Array,Tuple}, path::String = tempname(), filenamebase::String="obj";
                        target::StaticTarget=StaticTarget(),
                        demangle = true,
                        emit_llvm_only = false,
                        main_wrapper = nothing,
                        main_prologue = nothing,
                        llvm_postprocess = nothing,
                        llvm_finalize = nothing,
                        kwargs...)
    f, tt = funcs[1]
    mkpath(path)
    if emit_llvm_only # (Required on Windows)
        ir_path = joinpath(path, "$filenamebase.ll")
        write(ir_path, generate_ir(funcs; demangle, target, main_wrapper, main_prologue, llvm_postprocess, llvm_finalize, kwargs...))
        return path, ir_path
    end
    can_emit_object(target) || throw(ArgumentError("no object can be made for $(target_triple(target)) here: Julia's LLVM has no code generator for it, and no `llc` is given (`StaticTarget(...; llc)`). Use `emit_llvm_only = true` (or `generate_ir`) and give the IR to a compiler that has one"))
    # compile and generate code in one context, which the module can't outlive
    GPUCompiler.JuliaContext() do context
      @dispose mod=compile_llvm_module(funcs; demangle, target, llvm_postprocess, kwargs...) begin
        isnothing(main_wrapper) || add_main_wrapper!(mod, main_wrapper, target; prologue = main_prologue)
        uses_builtins(target.toolchain) && add_builtins!(mod, target_triple(target))
        isnothing(llvm_finalize) || llvm_finalize(mod)
        obj_path = joinpath(path, "$filenamebase.o")
        if !is_retargeted(target)
            fakejob = static_job(f, tt; target, kwargs...)
            obj, _ = GPUCompiler.emit_asm(fakejob, mod, LLVM.CodeGenFileType.Object)
        else
            obj = emit_object(mod, target) # (by the code generator of the target, which is not the host's)
        end
        open(obj_path, "w") do io
            write(io, obj)
        end
        return path, obj_path
      end
    end
end

"""
```julia
generate_ir(funcs::Union{Array,Tuple}; target::StaticTarget=StaticTarget(), demangle=true, llvm_postprocess=nothing, kwargs...) -> String
generate_ir(f, tt; kwargs...) -> String
```
The LLVM IR (as text) of the functions that `generate_obj` would compile to an object file, for tools that take IR instead (a downstream package that makes the object or
the executable of a target by itself, for example): nothing is written to the file system, and the module (which cannot outlive its context) is not returned.
"""
function generate_ir(funcs::Union{Array,Tuple}; target::StaticTarget=StaticTarget(), demangle = true, main_wrapper = nothing, main_prologue = nothing, llvm_postprocess = nothing, llvm_finalize = nothing, kwargs...)
    GPUCompiler.JuliaContext() do context
      @dispose mod=compile_llvm_module(funcs; demangle, target, llvm_postprocess, kwargs...) begin
        isnothing(main_wrapper) || add_main_wrapper!(mod, main_wrapper, target; prologue = main_prologue)
        uses_builtins(target.toolchain) && add_builtins!(mod, target_triple(target))
        isnothing(llvm_finalize) || llvm_finalize(mod)
        return string(mod)
      end
    end
end
generate_ir(f, tt; kwargs...) = generate_ir(((f, tt),); kwargs...)


"""
```julia
link(toolchain, target, inputs::Vector{String}, output::String; kind = :executable, entry = nothing, cflags = ``) -> path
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
        isnothing(sysroot) && throw(ArgumentError("linking for $(target_triple(target)) needs the C library of the target: give `sysroot = ...` to `LLDToolchain(:gnu; ...)`"))
        dir = crt_directory(sysroot)
        if kind === :shared
            run(`$(lld()) -flavor gnu $threads -shared -o $output $inputs -L$dir $libs $(tc.flags) $cflags`)
        else
            loader = something(tc.dynamic_linker, default_dynamic_linker(target))
            run(`$(lld()) -flavor gnu $threads -o $output -dynamic-linker $loader $(joinpath(dir, "crt1.o")) $(joinpath(dir, "crti.o")) $inputs -L$dir $libs $(joinpath(dir, "crtn.o")) $(tc.flags) $cflags`)
        end
    elseif tc.flavor === :darwin
        # Mach-O: the SDK has the libraries (as `.tbd` stubs) and the headers; the minimum version of the system is the triple's
        sdk = something(tc.sysroot, macos_sdk())
        triple = target_triple(target)
        arch = first(split(triple, '-'))
        arch = arch in ("aarch64", "arm64") ? "arm64" : arch
        m = match(r"macosx?(\d+(?:\.\d+)*)", triple)
        minimum = m === nothing ? "11.0.0" : m.captures[1]
        shared = kind === :shared ? `-dylib` : ``
        run(`$(lld()) -flavor darwin $threads $shared -arch $arch -platform_version macos $minimum $(sdk_version(sdk)) -syslibroot $sdk $inputs $libs -o $output $(tc.flags) $cflags`)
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

end # module

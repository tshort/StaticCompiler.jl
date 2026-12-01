# The names of the entry points in the object, which depends on `demangle`: 
# * `true`, the names that Julia has (`fix_name`); 
# * `false`, `julia_`, the name of the function, and the types of its arguments (`julia_my_add_Int64_Int64`, `julia_main`); 
# * `:itanium`, the names that a C++ compiler makes (`_Z6my_addll`, see below).
# Two entry points of one name would be two functions of the same name in the module, which LLVM refuses (as an error of the linker, which does not say which entry points they are). 
function entry_names(funcs; demangle::Union{Bool,Symbol} = true, target = nothing)
    demangle in (true, false, :itanium) || throw(ArgumentError("`demangle` is `true`, `false` or `:itanium`, not `$(repr(demangle))`"))
    base = String[fix_name(f) for (f, _) in funcs]
    if demangle === :itanium
        long64 = !(target isa StaticTarget && iswindows(target)) # (`long` has 32 bits on Windows)
        names = String[itanium_name(f, tt; long64) for (f, tt) in funcs]
        for name in unique(names)
            count(==(name), names) > 1 || continue
            throw(ArgumentError("More than one entry point is named `$name` ($(describe_entries([funcs[i] for i in findall(==(name), names)])))"))
        end
        return names
    elseif demangle === true
        for name in unique(base)
            group = findall(==(name), base)
            length(group) > 1 || continue
            throw(ArgumentError("More than one entry point is named `$name` ($(describe_entries([funcs[i] for i in group]))). " * 
                "With `demangle = true` the name of an entry point is the name of its function, regardless of argument types, " *
                "so each needs a function of its own (for example `$(name)_int(a, b) = $name(a, b)` and `$(name)_struct(s) = $name(s)`); " *
                "with `demangle = false` the names include argument types (e.g., `julia_$(name)_Int64_Int64`) while `demangle = :itanium` follows the Itanium C++ convention"))
        end
        return base
    else
        names = String[add_suffix(name, argument_suffix(tt)) for (name, (_, tt)) in zip(base, funcs)]
        # (what the types do not tell apart, or what is too long, is numbered: the oldest method first, and in the order that they are given in for those that are as old)
        for suffixed in unique(names)
            same = findall(==(suffixed), names)
            (length(same) > 1 || length(suffixed) > 120) || continue
            for (rank, i) in enumerate(sort(same; by = i -> (definition_world(funcs[i]...), i)))
                names[i] = string(base[i], "_", rank)
            end
        end
        for name in unique(names)
            count(==(name), names) > 1 || continue
            throw(ArgumentError("More than one entry point is named `$name` ($(describe_entries([funcs[i] for i in findall(==(name), names)])))"))
        end
        return "julia_" .* names
    end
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
    names = entry_names(funcs; demangle = get(kwargs, :demangle, true), target = get(kwargs, :target, nothing))
    (f, tt), rest... = funcs
    mod = compile_llvm_module(f, tt; kwargs..., symbol = names[1])
    try
        for ((f, tt), name) in zip(rest, names[2:end])
            # consumes the module, also when linking fails
            link!(mod, compile_llvm_module(f, tt; kwargs..., symbol = name))
        end
        run!(MergeFunctionsPass(), mod)
    catch
        dispose(mod)
        rethrow()
    end
    return mod
end


# Itanium C++ ABI names for entry points (`demangle = :itanium`): `my_add(Int, Int)` is `_Z6my_addll`, which `c++filt` reads as `my_add(long, long)` and a C++ program that declares
# `long my_add(long, long)` links to. https://itanium-cxx-abi.github.io/cxx-abi/abi.html#mangling
#
# The types are the C and C++ types that the Julia types have, where there are: the numbers (`Int32` is `int`, `UInt8` is `unsigned char`, `Float64` is `double`, `Bool` is `bool`, `Char` is `char32_t`),
# `Ptr{T}` (`T*`, and `Ptr{Cvoid}` is `void*`), `Cstring` (`const char*`) and `Complex` (C99's `_Complex`). Julia's own types (`Vector{Int}`, structs, tuples, ...) are named as C++ classes are, in the namespace of
# their module (`Main` is the global one): `Array<long, 1l>` for `Vector{Int}`, and the parameters that are not types are values (`Val{3}` is `Val<3l>`), or names where they have none (`Val{:a}` is `Val<Symbol_a>`).
# A Julia type is not a C++ type, so these names are for linking by name and for reading, not for a C++ compiler to check the types of. Not done: the operators of C++ for the functions that Julia has them for
# (`+` is `pl`: here `_`), the return types of functions, and the types that C++ has qualifiers for.
#
# Repeated parts are replaced by the substitutions that the ABI has (`S_`, `S0_`, ...), as a compiler does, so that the names are the same as a C++ compiler's for the types that it has.

# a type, as the ABI writes it
abstract type MType end
struct MBuiltin <: MType; code::String; end
struct MPointer <: MType; to::MType; end
struct MConstant <: MType; of::MType; end
struct MComplex <: MType; of::MType; end
struct MNamed <: MType # `scope::name`, and `<args>` if `args` is not `nothing`
    scope::Vector{String}
    name::String
    args::Union{Nothing,Vector{Any}} # types (`MType`) and values (`MValue`)
end
struct MValue # `L<type><value>E`, for the parameter that is a number
    code::String
    text::String
end
struct MPack # `J...E`, the parameters that a template takes any number of (Julia's `Tuple`)
    items::Vector{Any}
end

mangled_length(s::AbstractString) = string(ncodeunits(s), s)
# the parts of a name as a prefix of the ABI: `3Foo3Bar`
prefix_text(parts) = join(mangled_length.(parts))

# the key by which the ABI finds a part again (its spelling without the substitutions)
key(t::MBuiltin) = t.code
key(t::MPointer) = "P" * key(t.to)
key(t::MConstant) = "K" * key(t.of)
key(t::MComplex) = "C" * key(t.of)
key(t::MNamed) = prefix_text([t.scope; t.name]) * (t.args === nothing ? "" : template_text(t.args))
key(v::MValue) = string("L", v.code, v.text, "E")
key(p::MPack) = string("J", join(key.(p.items)), "E")
template_text(args) = string("I", join(key.(args)), "E")

mutable struct Mangler
    substitutions::Vector{String}
end
Mangler() = Mangler(String[])

# `S_`, `S0_`, `S1_`, ..., `S9_`, `SA_`, ..., `SZ_`, `S10_`, ... (the first is `S_`, and then the number, written in base 36, of the one before)
substitution(i::Int) = i == 0 ? "S_" : string("S", uppercase(string(i - 1; base = 36)), "_")

# the substitution that stands for `k`, if it has been seen
function seen(m::Mangler, k::AbstractString)
    i = findfirst(==(k), m.substitutions)
    return i === nothing ? nothing : substitution(i - 1)
end

emit!(m::Mangler, t::MBuiltin) = t.code
emit!(m::Mangler, v::MValue) = string("L", v.code, v.text, "E")
emit!(m::Mangler, p::MPack) = string("J", join(emit!(m, a) for a in p.items), "E")
function emit!(m::Mangler, t::MType)
    k = key(t)
    s = seen(m, k)
    s === nothing || return s
    out = emit_new!(m, t)
    push!(m.substitutions, k) # (after its parts, which are in the name before it)
    return out
end
emit_new!(m::Mangler, t::MPointer) = "P" * emit!(m, t.to)
emit_new!(m::Mangler, t::MConstant) = "K" * emit!(m, t.of)
emit_new!(m::Mangler, t::MComplex) = "C" * emit!(m, t.of)

# the text of a name (`3Foo`, or `N3Foo3BarE` if it has a scope): the longest prefix of the scope that has been seen is a substitution, and the prefixes that have not are registered. The name itself is registered by the caller, except
# a template's, which is before its parameters (`template` is the list of them)
function emit_name!(m::Mangler, parts::Vector{String}; template::Union{Nothing,Vector{Any}} = nothing)
    n = length(parts)
    out = IOBuffer()
    start = 1
    for j in n-1:-1:1
        s = seen(m, prefix_text(parts[1:j]))
        if s !== nothing
            print(out, s)
            start = j + 1
            break
        end
    end
    for j in start:n-1
        print(out, mangled_length(parts[j]))
        push!(m.substitutions, prefix_text(parts[1:j]))
    end
    if template === nothing
        print(out, mangled_length(parts[n]))
        text = String(take!(out))
        return n == 1 ? text : string("N", text, "E")
    end
    # (a template that has been seen is `S_I...E`: a substitution is not in `N...E`)
    name = seen(m, prefix_text(parts))
    name === nothing || return n == 1 ? string(name, template_arguments!(m, template)) : string("N", name, template_arguments!(m, template), "E")
    push!(m.substitutions, prefix_text(parts))
    arguments = template_arguments!(m, template)
    text = string(String(take!(out)), mangled_length(parts[n]))
    return n == 1 ? string(text, arguments) : string("N", text, arguments, "E")
end

template_arguments!(m::Mangler, args) = string("I", join(emit!(m, a) for a in args), "E")

function emit_new!(m::Mangler, t::MNamed)
    parts = [t.scope; t.name]
    return emit_name!(m, parts; template = t.args)
end

## Julia types as the types of the ABI

# the names of the modules that a type or function is in, without `Main`
function module_scope(mod::Module)
    names = String[string(s) for s in fullname(mod)]
    !isempty(names) && names[1] == "Main" && popfirst!(names)
    return String[identifier(n) for n in names]
end

# a name that C++ has: letters, digits and `_`, and not starting with a digit
function identifier(s::AbstractString)
    t = fix_name(String(s))
    isempty(t) && return "_"
    return isdigit(first(t)) ? "_" * t : t
end

# the name of a type or function: that of the function for the type of a function (`typeof(sin)` is `#sin`), without the `#` of the names that Julia makes
type_identifier(T::DataType) = identifier(lstrip(string(T.name.name), '#'))

function value_argument(p, long64::Bool)
    p isa Bool && return MValue("b", p ? "1" : "0")
    if p isa Integer
        code = builtin_code(typeof(p), long64)
        text = p < 0 ? string("n", -BigInt(p)) : string(p)
        return MValue(code, text)
    end
    p isa Char && return MValue("Di", string(UInt32(p)))
    p isa Symbol && return MNamed(String[], "Symbol_" * identifier(string(p)), nothing)
    return MNamed(String[], "Value_" * identifier(string(p)), nothing) # (a value that has no spelling in C++)
end

const BUILTIN_CODES = Dict{DataType,String}(Bool => "b", Int8 => "a", UInt8 => "h", Int16 => "s", UInt16 => "t", Int32 => "i", UInt32 => "j", Int128 => "n", UInt128 => "o",
                                            Float16 => "Dh", Float32 => "f", Float64 => "d", Char => "Di")
function builtin_code(T::DataType, long64::Bool)
    T === Int64 && return long64 ? "l" : "x" # (`long` is 32 bits on Windows)
    T === UInt64 && return long64 ? "m" : "y"
    return get(BUILTIN_CODES, T, "")
end

# a Julia type as a type of the ABI (`long64`: whether `long` is 64 bits, as it is except on Windows)
function mangled_type(@nospecialize(T), long64::Bool)
    if T isa DataType
        code = builtin_code(T, long64)
        isempty(code) || return MBuiltin(code)
        T === Cstring && return MPointer(MConstant(MBuiltin("c")))
        T === Cwstring && return MPointer(MConstant(MBuiltin("w")))
        if T <: Ptr && length(T.parameters) == 1
            to = T.parameters[1]
            return MPointer(to === Cvoid || to === Nothing ? MBuiltin("v") : mangled_type(to, long64))
        end
        if T <: Complex && length(T.parameters) == 1 && haskey(BUILTIN_CODES, T.parameters[1]) && T.parameters[1] <: AbstractFloat
            return MComplex(mangled_type(T.parameters[1], long64))
        end
        params = T.parameters
        items = Any[p isa Type || p isa TypeVar ? mangled_type(p, long64) : value_argument(p, long64) for p in params]
        args = T <: Tuple ? Any[MPack(items)] : isempty(params) ? nothing : items
        # (a function's type is named by the function, in the module of the function: `typeof(Base.sin)` is `Base::sin`)
        scope = module_scope(parentmodule(T))
        return MNamed(scope, type_identifier(T), args)
    elseif T isa TypeVar
        return MNamed(String[], "TypeVar_" * identifier(string(T.name)), nothing)
    elseif T isa UnionAll
        return mangled_type(Base.unwrap_unionall(T), long64)
    elseif T isa Union
        return MNamed(String[], "Union", Any[mangled_type(t, long64) for t in Base.uniontypes(T)])
    end
    return MNamed(String[], "Type_" * identifier(string(T)), nothing)
end

"""
    itanium_name(f, types; long64 = true) -> String

The name of the entry point `f(types...)` in the Itanium C++ ABI: `_Z`, the name of the function (in the namespace of its module), and the types of the arguments (`v` for none).
`long64` says whether `long` has 64 bits (`Int64` is `l`, and `x`, `long long`, if not: Windows).
"""
function itanium_name(f, types; long64::Bool = true)
    ts = Base.to_tuple_type(types).parameters
    m = Mangler()
    parts = [module_scope(parentmodule(typeof(f))); identifier(string(nameof(f)))]
    # (the name of a function: its scope is substituted and registered as that of a type is, and the name is not)
    name = emit_name!(m, parts)
    params = isempty(ts) ? "v" : join(emit!(m, mangled_type(T, long64)) for T in ts)
    return string("_Z", name, params)
end

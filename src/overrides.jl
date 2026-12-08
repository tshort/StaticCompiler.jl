Base.Experimental.@MethodTable(method_table)
Base.Experimental.@MethodTable(empty_table) # (no overrides: `method_table = StaticCompiler.empty_table` compiles with Julia's own methods)

"""
```julia
@override old_bad_method(arg1::Type1, arg2::Type2) = new_good_method(arg1, arg2)
```
Override a non-static-compilable method (e.g. `old_bad_method(::Type1, ::Type2)`)
with a more compileable replacement.

Implemented via `Base.Experimental.@overlay`, onto the `StaticCompiler.method_table`.
See `Base.Experimental.@overlay` for more information.
### Examples
```
@override @noinline Core.throw_inexacterror(f::Symbol, ::Type{T}, val) where {T} =
    @print_and_throw c"Inexact conversion"
```
"""
macro override(ex)
    code = quote
        $Base.Experimental.@overlay($StaticCompiler.method_table, $ex)
    end
    return esc(code)
end

"""
    @consistent_override old_method(args...) = new_method(args...)

Like [`@override`](@ref), but with the additional promise that your replacement is `:consistent` with the original method,
including that its return values must be egal, and that the manner of termination is the same 
(i.e., if one throws an error, the other must too; only the type of error may differ).

Implemented via `Base.Experimental.@consistent_overlay`, onto the `StaticCompiler.method_table`.
See `Base.Experimental.@consistent_overlay` for more information.
"""
macro consistent_override(ex)
    code = quote
        $Base.Experimental.@consistent_overlay($StaticCompiler.method_table, $ex)
    end
    return esc(code)
end

"""
    @device_override old_bad_method(args...) = new_good_method(args...)

The former name of [`@override`](@ref), kept as an alias so that code that uses it keeps working. It is deprecated: it prints a warning (once) where it is used.
"""
macro device_override(ex)
    @warn "`@device_override` is deprecated: use `@override`" _file = String(__source__.file) _line = __source__.line maxlog = 1
    return esc(Expr(:macrocall, GlobalRef(@__MODULE__, Symbol("@override")), __source__, ex))
end

"""
    @print_and_throw message

Print `message` (a C string, `c"..."`) and stop the program with exit status 1: what the replacements of
the methods that throw (see [`@override`](@ref)) do where a program has no exception to throw.
"""
macro print_and_throw(err)
    quote
        println($err)
        StaticTools.exit(Int32(1)) # Returns exit code `1` to the OS, but infers to `Union{}` in Julia
    end
end

# error.jl
@override @noinline Base.error(::AbstractString) =
    @print_and_throw c"error() called"
@override @noinline Base.error(::Vararg{Any}) =
    @print_and_throw c"error() called"

# tuple.jl and essentials.jl
@override @noinline Base.first(::Tuple{}) =
    @print_and_throw c"Tuple must be non-empty"
@override @noinline Base.tail(::Tuple{}) =
    @print_and_throw c"Cannot call tail on an empty tuple"

# reduce.jl
@override @noinline Base._empty_reduce_error() =
    @print_and_throw c"Reducing over an empty collection is not allowed"

# char.jl
@override @noinline Base.throw_code_point_err(u::Integer) =
    @print_and_throw c"Invalid Unicode code point"
@override @noinline Base.throw_invalid_char(c::AbstractChar) =
    @print_and_throw c"Invalid character"

# math.jl
@override @noinline Base.Math.throw_complex_domainerror(f::Symbol, x) =
    @print_and_throw c"This operation requires a complex input to return a complex result"
@override @noinline Base.Math.throw_exp_domainerror(x) =
    @print_and_throw c"Exponentiation yielding a complex result requires a complex argument"
@override @noinline Base.Math.throw_complex_domainerror_neg1(f::Symbol, x) =
    @print_and_throw c"This operation requires a complex input to return a complex result"

# intfuncs.jl
@override @noinline Base.throw_domerr_powbysq(::Any, p) =
    @print_and_throw c"Cannot raise an integer to a negative power"
@override @noinline Base.__throw_gcd_overflow(a, b) =
    @print_and_throw c"gcd overflow"

# checked.jl
@override @noinline Base.Checked.throw_overflowerr_binaryop(op, x, y) =
    @print_and_throw c"Binary operation overflowed"
@override @noinline Base.Checked.throw_overflowerr_negation(x) =
    @print_and_throw c"Negation overflowed"
@override function Base.Checked.checked_abs(x::Base.Checked.SignedInt)
    r = ifelse(x < 0, -x, x)
    r < 0 && @print_and_throw(c"Checked arithmetic: cannot compute |x|")
    r
end

# boot.jl
@override @noinline Core.throw_inexacterror(f::Symbol, ::Type{T}, val) where {T} =
    @print_and_throw c"Inexact conversion"

# float.jl: conversions of floats to integers throw an `InexactError` if out of range or inexact
for Ti in (Int8, Int16, Int32, Int64, Int128, UInt8, UInt16, UInt32, UInt64, UInt128),
    Tf in (Float16, Float32, Float64)
    # the bounds are checked as in Base
    if Ti <: Unsigned || sizeof(Ti) < sizeof(Tf)
        inrange_round = :($(Tf(typemin(Ti)) - one(Tf)) < x < $(Tf(typemax(Ti)) + one(Tf)))
        inrange = :($(Tf(typemin(Ti))) <= x < $(Tf(typemax(Ti)) + one(Tf)))
    else
        inrange_round = inrange = :($(Tf(typemin(Ti))) <= x < $(Tf(typemax(Ti))))
    end
    @eval begin
        @override function Base.round(::Type{$Ti}, x::$Tf, ::RoundingMode{:ToZero})
            $inrange_round || @print_and_throw c"Inexact conversion"
            unsafe_trunc($Ti, x)
        end
        @override function (::Type{$Ti})(x::$Tf)
            ($inrange && isinteger(x)) || @print_and_throw c"Inexact conversion"
            unsafe_trunc($Ti, x)
        end
    end
end

# array shapes
@override @noinline Base.Broadcast.throwdm(axdest, axsrc) =
    @print_and_throw c"Destination axes are not compatible with source axes"
@override @noinline Base.throw_setindex_mismatch(X, I) =
    @print_and_throw c"Tried to assign the wrong number of elements"
@override @noinline Base.throw_checksize_error(A, sz) =
    @print_and_throw c"Output array is the wrong size"
@override @noinline Base.throw_eachindex_mismatch_indices(::IndexStyle, inds...) =
    @print_and_throw c"All inputs to eachindex must have the same indices"
@override @noinline Base._throw_argerror(s) =
    @print_and_throw c"Invalid argument"
@override @noinline Base.throw_boundserror(A, I) =
    @print_and_throw c"Out-of-bounds array access"

# used by `checkbounds` on recent Julia versions (nightly / 1.15+)
@static if isdefined(Base, :_throw_boundserror_indices)
    @override @noinline Base._throw_boundserror_indices(A) =
        @print_and_throw c"Out-of-bounds array access"
    @override @noinline Base._throw_boundserror_indices(A, i1, I...) =
        @print_and_throw c"Out-of-bounds array access"
end

# trig.jl
@override @noinline Base.Math.sincos_domain_error(x) =
    @print_and_throw c"sincos(x) is only defined for finite x."
# the trig domain error helpers differ between Julia versions
for f in (:sin_domain_error, :cos_domain_error, :tan_domain_error, :throw_finite_domainerror)
    isdefined(Base.Math, f) && @eval @override @noinline Base.Math.$f(x) =
        @print_and_throw c"Trigonometric functions are only defined for finite x."
end
for f in (:asin_domain_error, :acos_domain_error, :acosh_domain_error, :atanh_domain_error)
    isdefined(Base.Math, f) && @eval @override @noinline Base.Math.$f(x) =
        @print_and_throw c"Inverse (hyperbolic) trigonometric function called outside of its domain."
end

# int.jl: the checked integer division intrinsics throw a `DivideError` from the generated
# code, so check the arguments ourselves and use the unchecked intrinsics
@override function Base.div(x::T, y::T) where {T<:Base.BitSigned}
    y == 0 && @print_and_throw c"Integer division error"
    y == -1 && x == typemin(T) && @print_and_throw c"Integer division error"
    Core.Intrinsics.sdiv_int(x, y)
end
@override function Base.div(x::T, y::T) where {T<:Base.BitUnsigned}
    y == 0 && @print_and_throw c"Integer division error"
    Core.Intrinsics.udiv_int(x, y)
end
# (`fld` and `cld` of signed integers, with wrapping arithmetic by the intrinsics (`+%` is syntax of Julia 1.14 only): Julia 1.14 has methods that check the arguments and throw themselves, which do not go through `div` above. The same code, with the error that is ours)
@override function Base.div(x::T, y::T, ::typeof(RoundDown)) where {T<:Base.BitSigned}
    (iszero(y) | ((x == typemin(T)) & (y == -1))) && @print_and_throw c"Integer division error"
    k = 8sizeof(T) - 1
    dsign = y >> k
    nsign = (x | Core.Intrinsics.add_int(x, dsign)) >> k
    return Core.Intrinsics.add_int(Core.Intrinsics.sdiv_int(Core.Intrinsics.add_int(x, dsign - nsign), y), nsign ⊻ dsign)
end
@override function Base.div(x::T, y::T, ::typeof(RoundUp)) where {T<:Base.BitSigned}
    (iszero(y) | ((x == typemin(T)) & (y == -1))) && @print_and_throw c"Integer division error"
    s = ifelse(y < 0, -(x < 0) % T, (x > 0) % T)
    return Core.Intrinsics.add_int(Core.Intrinsics.sdiv_int(Core.Intrinsics.sub_int(x, s), y), T(s != 0))
end
@override function Base.rem(x::T, y::T) where {T<:Base.BitSigned}
    y == 0 && @print_and_throw c"Integer division error"
    y == -1 ? zero(T) : Core.Intrinsics.srem_int(x, y)
end
@override function Base.rem(x::T, y::T) where {T<:Base.BitUnsigned}
    y == 0 && @print_and_throw c"Integer division error"
    Core.Intrinsics.urem_int(x, y)
end

# rational.jl
@override @noinline Base.__throw_rational_argerror_zero(T) =
    @print_and_throw c"Invalid rational: zero//zero"
@override @noinline Base.__throw_negate_unsigned() =
    @print_and_throw c"Cannot negate unsigned number"
@override @noinline Base.__throw_rational_numerator_typemin(T) =
    @print_and_throw c"Rational numerator is typemin"


@static if isdefined(StaticTools, :Bumper)
    Bumper = StaticTools.Bumper
    @override @noinline Bumper.AllocBufferImpl.oom_error() =
        @print_and_throw c"alloc: Buffer out of memory. This might be a sign of a memory leak."
    @override @noinline Bumper.Internals.esc_err() =
        @print_and_throw c"Tried to return a PtrArray from a `no_escape` block. If you really want to do this, evaluate Bumper.allow_ptrarray_to_escape() = true"

    # Just to make the compiler's life a little easier, let's not make it fetch and elide the current task
    # since tasks don't actually exist on-device.
    @override Bumper.Internals.get_task() = 0
end

## Builtins: the LLVM functions that the code generator may calls and that a C runtime library would have supplied

# When an object is linked by `lld` alone, nothing supplies the functions that codegen calls that the CPU has no instruction for.
# For example, `__udivti3` for the division of `i128`, `__extendhfsf2` for `Float16`. 
# They are defined here in IR, `linkonce_odr` and `hidden`: 
# a definition of the program's own, or of a library that is linked, wins, and the module has only those that it uses. 
# A toolchain asks for them with `builtins = true` (`LLDToolchain` does by default; a `CCToolchain` does not, as the compiler driver links its runtime library).

# 128-bit division (`__udivti3` and the others of libgcc and compiler-rt, which a Linux program is not linked with): by shifting and subtracting, with instructions of `i128` that are not calls
# (a division of `i128` in them would be a call of themselves).
const LINUX_INT128_BUILTINS = """
define linkonce_odr hidden i128 @__static_udivmod(i128 %a, i128 %b, i1 %rem) {
entry:
  ; (operands of 64 bits, the usual: the instruction of the CPU; a divisor of zero is left to the loop, which does not trap)
  %ah = lshr i128 %a, 64
  %bh = lshr i128 %b, 64
  %hi = or i128 %ah, %bh
  %nohi = icmp eq i128 %hi, 0
  %bnz = icmp ne i128 %b, 0
  %small = and i1 %nohi, %bnz
  br i1 %small, label %fast, label %loop
fast:
  %a64 = trunc i128 %a to i64
  %b64 = trunc i128 %b to i64
  %fq = udiv i64 %a64, %b64
  %fr = urem i64 %a64, %b64
  %fqx = zext i64 %fq to i128
  %frx = zext i64 %fr to i128
  %fres = select i1 %rem, i128 %frx, i128 %fqx
  ret i128 %fres
loop:
  %i = phi i32 [ 127, %entry ], [ %i1, %loop ]
  %q = phi i128 [ 0, %entry ], [ %q2, %loop ]
  %r = phi i128 [ 0, %entry ], [ %r3, %loop ]
  %i128 = zext i32 %i to i128
  %sh = lshr i128 %a, %i128
  %bit = and i128 %sh, 1
  %r1 = shl i128 %r, 1
  %r2 = or i128 %r1, %bit
  %ge = icmp uge i128 %r2, %b
  %rs = sub i128 %r2, %b
  %r3 = select i1 %ge, i128 %rs, i128 %r2
  %one = shl i128 1, %i128
  %qo = or i128 %q, %one
  %q2 = select i1 %ge, i128 %qo, i128 %q
  %i1 = sub i32 %i, 1
  %done = icmp slt i32 %i1, 0
  br i1 %done, label %exit, label %loop
exit:
  %res = select i1 %rem, i128 %r3, i128 %q2
  ret i128 %res
}
define linkonce_odr hidden i128 @__udivti3(i128 %a, i128 %b) {
  %r = call i128 @__static_udivmod(i128 %a, i128 %b, i1 false)
  ret i128 %r
}
define linkonce_odr hidden i128 @__umodti3(i128 %a, i128 %b) {
  %r = call i128 @__static_udivmod(i128 %a, i128 %b, i1 true)
  ret i128 %r
}
define linkonce_odr hidden i128 @__divti3(i128 %a, i128 %b) {
  %sa = icmp slt i128 %a, 0
  %sb = icmp slt i128 %b, 0
  %na = sub i128 0, %a
  %nb = sub i128 0, %b
  %ua = select i1 %sa, i128 %na, i128 %a
  %ub = select i1 %sb, i128 %nb, i128 %b
  %q = call i128 @__static_udivmod(i128 %ua, i128 %ub, i1 false)
  %neg = xor i1 %sa, %sb
  %nq = sub i128 0, %q
  %r = select i1 %neg, i128 %nq, i128 %q
  ret i128 %r
}
define linkonce_odr hidden i128 @__modti3(i128 %a, i128 %b) {
  %sa = icmp slt i128 %a, 0
  %sb = icmp slt i128 %b, 0
  %na = sub i128 0, %a
  %nb = sub i128 0, %b
  %ua = select i1 %sa, i128 %na, i128 %a
  %ub = select i1 %sb, i128 %nb, i128 %b
  %m = call i128 @__static_udivmod(i128 %ua, i128 %ub, i1 true)
  %nm = sub i128 0, %m
  %r = select i1 %sa, i128 %nm, i128 %m
  ret i128 %r
}
"""

# 128-bit shifts (`__ashlti3`, `__lshrti3`, `__ashrti3`): the code generator calls them for a shift of `i128` in code that is optimized for size (`small = true`; a program that is optimized for speed has the instructions)
# Made of shifts of 64 bits and constant ones, that are not calls (a shift of `i128` in them would be a call of themselves). The amount is that of the C functions, an `int`, taken modulo 128
function int128_shift_builtin(name::String, left::Bool, arithmetic::Bool)
    return """
define linkonce_odr hidden i128 @$name(i128 %a, i32 %n) {
  %b = and i32 %n, 127
  %lo = trunc i128 %a to i64
  %h = lshr i128 %a, 64
  %hi = trunc i128 %h to i64
  %b64 = zext i32 %b to i64
  %big = icmp uge i32 %b, 64
  %s = and i64 %b64, 63
  %zero = icmp eq i64 %s, 0
  %inv = sub i64 64, %s
  %inv63 = and i64 %inv, 63
$(shift_body(left, arithmetic))
  %xl = zext i64 %rlo to i128
  %xh = zext i64 %rhi to i128
  %xhs = shl i128 %xh, 64
  %res = or i128 %xhs, %xl
  ret i128 %res
}
"""
end
function shift_body(left::Bool, arithmetic::Bool)
    left && return """
  %ls = shl i64 %lo, %s
  %hs = shl i64 %hi, %s
  %c0 = lshr i64 %lo, %inv63
  %c = select i1 %zero, i64 0, i64 %c0
  %hsc = or i64 %hs, %c
  %rhi = select i1 %big, i64 %ls, i64 %hsc
  %rlo = select i1 %big, i64 0, i64 %ls"""
    hs = arithmetic ? "ashr" : "lshr"
    fill = arithmetic ? "  %sign = ashr i64 %hi, 63\n" : ""
    return """
  %hs = $hs i64 %hi, %s
  %ls = lshr i64 %lo, %s
  %c0 = shl i64 %hi, %inv63
  %c = select i1 %zero, i64 0, i64 %c0
  %lsc = or i64 %ls, %c
$(fill)  %rlo = select i1 %big, i64 %hs, i64 %lsc
  %rhi = select i1 %big, i64 $(arithmetic ? "%sign" : "0"), i64 %hs"""
end
const LINUX_INT128_SHIFT_BUILTINS = int128_shift_builtin("__ashlti3", true, false) * int128_shift_builtin("__lshrti3", false, false) * int128_shift_builtin("__ashrti3", false, true)

# Conversions between `i128` and `Float64` or `Float32` (`__floattidf`, `__floatuntidf`, `__fixdfti`, `__fixunsdfti`, and for `Float32` `__floattisf`, `__floatuntisf`, `__fixsfti`, `__fixunssfti`): the code
# generator calls them for any `Int128` or `UInt128` that becomes a float or comes from one, at any optimization. By integer arithmetic of the bits, with no conversion of `i128` in them (and with shifts of `i128`, which
# are the ones above). To a float the integer is rounded to nearest, ties to even, as the instruction of the CPU does; from a float it is truncated, and a float that is out of range, or not a number, is the end of the range.
# `float` is the type of the result, `int` the integer of its size, `mant` the bits of its fraction, `expbits` of its exponent, and `sfx` the end of the names.
function int128_float_builtins(float::String, int::String, mant::Int, expbits::Int, sfx::String)
    bias = 2^(expbits - 1) - 1
    emask = 2^expbits - 1
    fmask = 2^mant - 1
    hidden = 2^mant
    return """
define linkonce_odr hidden $float @__floatunti$sfx(i128 %u) {
entry:
  %lz = call i128 @llvm.ctlz.i128(i128 %u, i1 false)
  %n = sub i128 128, %lz
  %round = icmp ugt i128 %n, $(mant + 1)
  br i1 %round, label %rounded, label %exact
exact:
  %low = trunc i128 %u to $int
  %e = uitofp $int %low to $float
  ret $float %e
rounded:
  %s = sub i128 %n, $(mant + 1)
  %m = lshr i128 %u, %s
  %bit = shl i128 1, %s
  %mask = sub i128 %bit, 1
  %rem = and i128 %u, %mask
  %hs = sub i128 %s, 1
  %half = shl i128 1, %hs
  %gt = icmp ugt i128 %rem, %half
  %eq = icmp eq i128 %rem, %half
  %odd1 = and i128 %m, 1
  %odd = icmp ne i128 %odd1, 0
  %tie = and i1 %eq, %odd
  %up = or i1 %gt, %tie
  %upx = zext i1 %up to i128
  %m2 = add i128 %m, %upx
  %mi = trunc i128 %m2 to $int
  %md = uitofp $int %mi to $float
  %si = trunc i128 %s to $int
  %ex = add $int %si, $bias
  %exs = shl $int %ex, $mant
  %p = bitcast $int %exs to $float
  %r = fmul $float %md, %p
  ret $float %r
}
define linkonce_odr hidden $float @__floatti$sfx(i128 %a) {
  %neg = icmp slt i128 %a, 0
  %na = sub i128 0, %a
  %u = select i1 %neg, i128 %na, i128 %a
  %r = call $float @__floatunti$sfx(i128 %u)
  %nr = fneg $float %r
  %res = select i1 %neg, $float %nr, $float %r
  ret $float %res
}
; (the magnitude of a float, truncated: all ones where it is 2^128 or more, or not a number)
define linkonce_odr hidden i128 @__static_fixmag$sfx($float %f) {
  %b = bitcast $float %f to $int
  %e1 = lshr $int %b, $mant
  %e2 = and $int %e1, $emask
  %frac = and $int %b, $fmask
  %sig = or $int %frac, $hidden
  %ex = sub $int %e2, $bias
  %small = icmp slt $int %ex, 0
  %huge = icmp sge $int %ex, 128
  %bad = or i1 %small, %huge
  %exc = select i1 %bad, $int 0, $int %ex
  %sigx = zext $int %sig to i128
  %exw = zext $int %exc to i128
  %le = icmp ule i128 %exw, $mant
  %d1 = sub i128 $mant, %exw
  %d2 = sub i128 %exw, $mant
  %r = lshr i128 %sigx, %d1
  %l = shl i128 %sigx, %d2
  %v = select i1 %le, i128 %r, i128 %l
  %v2 = select i1 %small, i128 0, i128 %v
  %res = select i1 %huge, i128 -1, i128 %v2
  ret i128 %res
}
define linkonce_odr hidden i128 @__fixuns$(sfx)ti($float %f) {
  %b = bitcast $float %f to $int
  %neg = icmp slt $int %b, 0
  %mag = call i128 @__static_fixmag$sfx($float %f)
  %res = select i1 %neg, i128 0, i128 %mag
  ret i128 %res
}
define linkonce_odr hidden i128 @__fix$(sfx)ti($float %f) {
  %b = bitcast $float %f to $int
  %neg = icmp slt $int %b, 0
  %mag = call i128 @__static_fixmag$sfx($float %f)
  %over = icmp uge i128 %mag, 170141183460469231731687303715884105728
  %nm = sub i128 0, %mag
  %pos = select i1 %over, i128 170141183460469231731687303715884105727, i128 %mag
  %negv = select i1 %over, i128 -170141183460469231731687303715884105728, i128 %nm
  %res = select i1 %neg, i128 %negv, i128 %pos
  ret i128 %res
}
"""
end
# `x^n` of a float and an `i32`, by repeated squaring, as compiler-rt has it (`llvm.powi`, which `@fastmath x^n` makes; the code generator calls `__powidf2` and `__powisf2` for an `n` that is not known)
function powi_builtin(float::String, sfx::String)
    return """
define linkonce_odr hidden $float @__powi$(sfx)2($float %a, i32 %b) {
entry:
  %recip = icmp slt i32 %b, 0
  br label %loop
loop:
  %x = phi $float [ %a, %entry ], [ %x2, %next ]
  %n = phi i32 [ %b, %entry ], [ %n2, %next ]
  %r = phi $float [ 1.0, %entry ], [ %r2, %next ]
  %odd = and i32 %n, 1
  %isodd = icmp ne i32 %odd, 0
  %m = fmul $float %r, %x
  %r2 = select i1 %isodd, $float %m, $float %r
  %n2 = sdiv i32 %n, 2
  %done = icmp eq i32 %n2, 0
  br i1 %done, label %exit, label %next
next:
  %x2 = fmul $float %x, %x
  br label %loop
exit:
  %inv = fdiv $float 1.0, %r2
  %res = select i1 %recip, $float %inv, $float %r2
  ret $float %res
}
"""
end
const POWI_BUILTINS = powi_builtin("double", "df") * powi_builtin("float", "sf")

const LINUX_INT128_FLOAT_BUILTINS = int128_float_builtins("double", "i64", 52, 11, "df") * int128_float_builtins("float", "i32", 23, 8, "sf")

# The same, for the convention of x86-64 Windows: the code generator calls `__udivti3` and the others with the addresses of the two operands (in `rcx` and `rdx`, as the C convention of Windows passes what is larger than a
# register), and reads the result from `xmm0`, as a vector of two integers of 64 bits (as libgcc, which has them, returns what `__int128` is). (Checked with `llc` of LLVM 23.)
function windows_int128_builtins(text::AbstractString)
    for name in ("__udivti3", "__umodti3", "__divti3", "__modti3")
        from = "define linkonce_odr hidden i128 @$name(i128 %a, i128 %b) {\n"
        occursin(from, text) || error("the text of the division of 128 bits has changed: `$from` is not in it")
        text = replace(text, from => "define linkonce_odr hidden <2 x i64> @$name(ptr %pa, ptr %pb) {\n  %a = load i128, ptr %pa, align 8\n  %b = load i128, ptr %pb, align 8\n")
    end
    returned = "  ret i128 %r\n"
    count(returned, text) == 4 || error("the text of the division of 128 bits has changed: it has not four functions that return `%r`")
    return replace(text, returned => "  %v = bitcast i128 %r to <2 x i64>\n  ret <2 x i64> %v\n")
end
const WINDOWS_INT128_BUILTINS = windows_int128_builtins(LINUX_INT128_BUILTINS)

# Conversions between `Float16`, `Float32`, and `Float64` that the code generator calls where the CPU has no instruction for them.
# For example: WebAssembly has none, nor has generic/older x86-64 (F16C is from 2012 on, and Rosetta before macOS 15 does not have it)
# Instead, we make the conversion by integer arithmetic, as compiler-rt definitions
# Rounding is to nearest, ties to even
# These are called with the convention of the *library calls* that the code generator makes, which varies by target. 
# (Checked with `llc` of LLVM 23: the caller reads the result of `__truncsfhf2` from `xmm0`, and passes the argument of `__extendhfsf2` there.)
const HALF_BUILTINS = """
define linkonce_odr hidden float @__extendhfsf2(half %a) {
  %h = bitcast half %a to i16
  %hi = zext i16 %h to i32
  %s1 = lshr i32 %hi, 15
  %s2 = shl i32 %s1, 31
  %e1 = lshr i32 %hi, 10
  %e = and i32 %e1, 31
  %m = and i32 %hi, 1023
  %en = add i32 %e, 112
  %en2 = shl i32 %en, 23
  %m13 = shl i32 %m, 13
  %n1 = or i32 %s2, %en2
  %normal = or i32 %n1, %m13
  %i1 = or i32 %s2, 2139095040
  %infnan = or i32 %i1, %m13
  %mf = uitofp i32 %m to float
  %sub = fmul float %mf, 0x3E70000000000000
  %subb = bitcast float %sub to i32
  %subs = or i32 %subb, %s2
  %isz = icmp eq i32 %e, 0
  %isi = icmp eq i32 %e, 31
  %r1 = select i1 %isi, i32 %infnan, i32 %normal
  %r = select i1 %isz, i32 %subs, i32 %r1
  %f = bitcast i32 %r to float
  ret float %f
}
define linkonce_odr hidden half @__truncsfhf2(float %a) {
  %x = bitcast float %a to i32
  %s1 = lshr i32 %x, 16
  %sign = and i32 %s1, 32768
  %e1 = lshr i32 %x, 23
  %e = and i32 %e1, 255
  %m = and i32 %x, 8388607
  %ne = sub i32 %e, 112
  ; infinity and NaN
  %m13 = lshr i32 %m, 13
  %nanm = or i32 %m13, 512
  %hasm = icmp ne i32 %m, 0
  %nanbits = select i1 %hasm, i32 %nanm, i32 0
  %infnan = or i32 %nanbits, 31744
  ; normal
  %ne10 = shl i32 %ne, 10
  %hn = or i32 %ne10, %m13
  %rem = and i32 %m, 8191
  %gt = icmp ugt i32 %rem, 4096
  %eq = icmp eq i32 %rem, 4096
  %odd1 = and i32 %hn, 1
  %odd = icmp ne i32 %odd1, 0
  %tie = and i1 %eq, %odd
  %up = or i1 %gt, %tie
  %upi = zext i1 %up to i32
  %hn2 = add i32 %hn, %upi
  ; subnormal
  %mm = or i32 %m, 8388608
  %shift = sub i32 14, %ne
  %shiftc = call i32 @llvm.umin.i32(i32 %shift, i32 31)
  %hs = lshr i32 %mm, %shiftc
  %one = shl i32 1, %shiftc
  %mask = sub i32 %one, 1
  %rem2 = and i32 %mm, %mask
  %half1 = lshr i32 %one, 1
  %gt2 = icmp ugt i32 %rem2, %half1
  %eq2 = icmp eq i32 %rem2, %half1
  %odd2a = and i32 %hs, 1
  %odd2 = icmp ne i32 %odd2a, 0
  %tie2 = and i1 %eq2, %odd2
  %up2 = or i1 %gt2, %tie2
  %up2i = zext i1 %up2 to i32
  %hs2 = add i32 %hs, %up2i
  ; which
  %isinf = icmp eq i32 %e, 255
  %ovf = icmp sge i32 %ne, 31
  %isnorm = icmp sge i32 %ne, 1
  %issub = icmp sge i32 %ne, -10
  %r1 = select i1 %issub, i32 %hs2, i32 0
  %r2 = select i1 %isnorm, i32 %hn2, i32 %r1
  %r3 = select i1 %ovf, i32 31744, i32 %r2
  %r4 = select i1 %isinf, i32 %infnan, i32 %r3
  %r5 = or i32 %r4, %sign
  %r16 = trunc i32 %r5 to i16
  %h = bitcast i16 %r16 to half
  ret half %h
}
declare i32 @llvm.umin.i32(i32, i32)
; double to half: through float with the rounding to odd (inexact results get an odd last bit: the second rounding is then the one of the double), and half to double
define linkonce_odr hidden half @__truncdfhf2(double %a) {
  %f = fptrunc double %a to float
  %back = fpext float %f to double
  %exact = fcmp oeq double %back, %a
  %isnan = fcmp uno double %a, %a
  %fb = bitcast float %f to i32
  %odd = and i32 %fb, 1
  %isodd = icmp ne i32 %odd, 0
  %nb = fneg double %back
  %bneg = fcmp olt double %back, 0.0
  %ab = select i1 %bneg, double %nb, double %back
  %na = fneg double %a
  %aneg = fcmp olt double %a, 0.0
  %aa = select i1 %aneg, double %na, double %a
  %up = fcmp ogt double %ab, %aa
  %dec = sub i32 %fb, 1
  %inc = add i32 %fb, 1
  %adj = select i1 %up, i32 %dec, i32 %inc
  %isinf = fcmp oeq float %f, 0x7FF0000000000000
  %k1 = or i1 %exact, %isodd
  %k2 = or i1 %k1, %isnan
  %k3 = or i1 %k2, %isinf
  %r = select i1 %k3, i32 %fb, i32 %adj
  %rf = bitcast i32 %r to float
  %h = call half @__truncsfhf2(float %rf)
  ret half %h
}
define linkonce_odr hidden double @__extendhfdf2(half %a) {
  %f = call float @__extendhfsf2(half %a)
  %d = fpext float %f to double
  ret double %d
}
"""

# The same, for the convention of x86-64 macOS, where the library calls pass a `Float16` as an `i16` in an integer register 
# The `half` of the signatures and of the calls is an `i16`, and what is made of it by `bitcast` is the value itself.
# (the argument in `edi`, the result in `ax`). 
function macos_x86_half_builtins(text::AbstractString)
    replacements = [
        "define linkonce_odr hidden float @__extendhfsf2(half %a) {\n  %h = bitcast half %a to i16\n" => "define linkonce_odr hidden float @__extendhfsf2(i16 %h) {\n",
        "define linkonce_odr hidden half @__truncsfhf2(float %a) {" => "define linkonce_odr hidden i16 @__truncsfhf2(float %a) {",
        "  %h = bitcast i16 %r16 to half\n  ret half %h" => "  ret i16 %r16",
        "define linkonce_odr hidden half @__truncdfhf2(double %a) {" => "define linkonce_odr hidden i16 @__truncdfhf2(double %a) {",
        "  %h = call half @__truncsfhf2(float %rf)\n  ret half %h" => "  %h = call i16 @__truncsfhf2(float %rf)\n  ret i16 %h",
        "define linkonce_odr hidden double @__extendhfdf2(half %a) {\n  %f = call float @__extendhfsf2(half %a)" => "define linkonce_odr hidden double @__extendhfdf2(i16 %a) {\n  %f = call float @__extendhfsf2(i16 %a)",
    ]
    for (from, to) in replacements
        occursin(from, text) || error("the text of the conversions of `Float16` has changed: `$from` is not in it")
        text = replace(text, from => to)
    end
    return text
end
const MACOS_X86_HALF_BUILTINS = macos_x86_half_builtins(HALF_BUILTINS)

# The probe of the stack for x86-64 Windows (`___chkstk_ms` of libgcc and compiler-rt): the runtime of MinGW-w64 calls it itself (`pseudo-reloc.o`, which every program has), and the libraries that `Mingw_jll`
# has do not have it. It touches each page of the stack that a function of a large frame is about to use, as the system's guard page needs. It is assembly, which the module has as its own (`module asm`).
const MINGW_X64_BUILTINS = raw"""
module asm ".text"
module asm ".globl ___chkstk_ms"
module asm ".def ___chkstk_ms; .scl 2; .type 32; .endef"
module asm "___chkstk_ms:"
module asm "  pushq %rcx"
module asm "  pushq %rax"
module asm "  cmpq $0x1000, %rax"
module asm "  leaq 24(%rsp), %rcx"
module asm "  jb 2f"
module asm "1:"
module asm "  subq $0x1000, %rcx"
module asm "  orl $0, (%rcx)"
module asm "  subq $0x1000, %rax"
module asm "  cmpq $0x1000, %rax"
module asm "  ja 1b"
module asm "2:"
module asm "  subq %rax, %rcx"
module asm "  orl $0, (%rcx)"
module asm "  popq %rax"
module asm "  popq %rcx"
module asm "  ret"
"""

# The builtins that the IR needs for the target: the names of the constants above. What the IR has that needs them (`Float16`, the division of `i128`) is `has_half` and `has_i128div`; the system and the architecture are the triple's.
function needed_builtins(has_half::Bool, has_i128div::Bool, triple::AbstractString, has_i128shift::Bool = false, has_i128conv::Bool = false, has_powi::Bool = false)
    family = llvm_family(first(split(triple, '-')))
    needed = Symbol[]
    x86_64 = family == "x86" && startswith(triple, "x86_64")
    x86_64 && has_half && push!(needed, occursin(r"apple|darwin|macos", triple) ? :MACOS_X86_HALF_BUILTINS : :HALF_BUILTINS)
    family == "wasm" && has_half && push!(needed, :HALF_BUILTINS)
    occursin("linux", triple) && has_i128div && push!(needed, :LINUX_INT128_BUILTINS)
    # (the division and the conversions have shifts of their own)
    occursin("linux", triple) && (has_i128shift || has_i128div || has_i128conv) && push!(needed, :LINUX_INT128_SHIFT_BUILTINS)
    occursin("linux", triple) && has_i128conv && push!(needed, :LINUX_INT128_FLOAT_BUILTINS)
    # (the C runtime of macOS has `__powidf2`; the others do not, where `lld` is the linker)
    has_powi && !occursin(r"apple|darwin|macos", triple) && push!(needed, :POWI_BUILTINS)
    x86_64 && occursin(r"windows|mingw", triple) && has_i128div && push!(needed, :WINDOWS_INT128_BUILTINS)
    # (the runtime of MinGW-w64 needs the probe of the stack whatever the program is)
    startswith(triple, "x86_64") && occursin(r"windows|mingw", triple) && push!(needed, :MINGW_X64_BUILTINS)
    return needed
end
# (of the text of IR)
needed_builtins(text::AbstractString, triple::AbstractString) =
    needed_builtins(occursin(r"\bhalf\b", text), occursin(r"\b(udiv|sdiv|urem|srem) i128\b", text), triple, occursin(r"\b(shl|lshr|ashr) i128\b", text),
                    occursin(r"\b(sitofp|uitofp) i128\b", text) || occursin(r"\b(fptosi|fptoui) [^\n]* to i128\b", text),
                    occursin("@llvm.powi.", text))
# (of a module: by its instructions, without printing it)
function needed_builtins(mod::LLVM.Module, triple::AbstractString)
    has_half = has_i128div = has_i128shift = has_i128conv = has_powi = false
    for f in LLVM.functions(mod), bb in LLVM.blocks(f), inst in LLVM.instructions(bb)
        has_half = has_half || mentions_half(LLVM.value_type(inst)) || any(op -> mentions_half(LLVM.value_type(op)), LLVM.operands(inst))
        if !has_i128div && LLVM.opcode(inst) in (LLVM.API.LLVMUDiv, LLVM.API.LLVMSDiv, LLVM.API.LLVMURem, LLVM.API.LLVMSRem)
            ty = LLVM.value_type(inst)
            has_i128div = ty isa LLVM.IntegerType && LLVM.width(ty) == 128
        end
        if !has_i128shift && LLVM.opcode(inst) in (LLVM.API.LLVMShl, LLVM.API.LLVMLShr, LLVM.API.LLVMAShr)
            ty = LLVM.value_type(inst)
            has_i128shift = ty isa LLVM.IntegerType && LLVM.width(ty) == 128
        end
        if !has_i128conv && LLVM.opcode(inst) in (LLVM.API.LLVMSIToFP, LLVM.API.LLVMUIToFP, LLVM.API.LLVMFPToSI, LLVM.API.LLVMFPToUI)
            # (the integer is the operand of a conversion to a float, and the result of one from a float)
            ty = LLVM.opcode(inst) in (LLVM.API.LLVMSIToFP, LLVM.API.LLVMUIToFP) ? LLVM.value_type(first(LLVM.operands(inst))) : LLVM.value_type(inst)
            has_i128conv = ty isa LLVM.IntegerType && LLVM.width(ty) == 128
        end
        if !has_powi && inst isa LLVM.CallInst
            callee = LLVM.called_operand(inst)
            has_powi = callee isa LLVM.Function && startswith(LLVM.name(callee), "llvm.powi.")
        end
        has_half && has_i128div && has_i128shift && has_i128conv && has_powi && break
    end
    return needed_builtins(has_half, has_i128div, triple, has_i128shift, has_i128conv, has_powi)
end
# (a `half`, or a vector of them)
mentions_half(ty::LLVM.LLVMType) = ty isa LLVM.HalfType || (ty isa LLVM.VectorType && LLVM.eltype(ty) isa LLVM.HalfType)

"""
    add_builtins(text::AbstractString, triple::AbstractString) -> String

The LLVM IR `text` with the definitions of the builtins that it needs for `triple` (see [`add_builtins!`](@ref)).
"""
function add_builtins(text::AbstractString, triple::AbstractString)
    for name in needed_builtins(text, triple)
        text = string(text, "\n", getfield(@__MODULE__, name))
    end
    return text
end

"""
    add_builtins!(mod::LLVM.Module, triple::AbstractString) -> mod

Define in the module the builtins that it needs for the target `triple`: the functions that the code generator calls for what the CPU has no instruction for, which a C runtime library (libgcc, compiler-rt) has and an object
that is linked by `lld` alone has not. Which are needed is what the module says: `i128` division, shifts and conversions to and from floats on Linux, `Float16` conversions on x86-64 and WebAssembly.
"""
function add_builtins!(mod::LLVM.Module, triple::AbstractString)
    for name in needed_builtins(mod, triple)
        builtins = parse(LLVM.Module, getfield(@__MODULE__, name))
        for f in LLVM.functions(builtins)
            LLVM.isdeclaration(f) || LLVM.linkage!(f, LLVM.API.LLVMWeakODRLinkage)
        end
        LLVM.triple!(builtins, LLVM.triple(mod))
        LLVM.datalayout!(builtins, LLVM.datalayout(mod))
        LLVM.link!(mod, builtins)
    end
    return mod
end

# The C compiler of `Clang_jll` (a large download, so a dependency that is only used when it is loaded), for what `StaticCompiler.clang` links and compiles with: C sources, `cc = ...`, and programs that are made through LLVM IR
# (`llvm_to_clang = true`), which a compiler that is as new as Julia's LLVM reads.
module StaticCompilerClangExt

using StaticCompiler: StaticCompiler
using Clang_jll: Clang_jll

StaticCompiler.jll_clang() = Clang_jll.is_available() ? Clang_jll.clang() : nothing

end

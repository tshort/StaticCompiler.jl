# API reference

## Compiling

```@docs
compile_executable
compile_shlib
compile_cosmopolitan
```

## Inspecting the code

```@docs
static_code_llvm
static_code_typed
static_llvm_module
static_code_native
```

## Method overlays

```@docs
@override
@consistent_override
@print_and_throw
```

## Targets and toolchains

```@docs
StaticTarget
CCToolchain
LLDToolchain
CosmopolitanToolchain
```

## Building blocks

The steps that `compile_executable` and `compile_shlib` are made of, for tools that need part of them.

```@docs
StaticCompiler.generate_obj
StaticCompiler.retarget!
StaticCompiler.generate_ir
StaticCompiler.generate_executable
StaticCompiler.generate_cosmopolitan
StaticCompiler.generate_shlib
StaticCompiler.generate_shlib_fptr
StaticCompiler.emit_object
StaticCompiler.link
StaticCompiler.output_name
StaticCompiler.add_builtins
StaticCompiler.add_builtins!
```

## Toolchains and sysroots

```@docs
StaticCompiler.Toolchain
StaticCompiler.Machine
StaticCompiler.set_toolchain!
StaticCompiler.set_compiler!
StaticCompiler.set_runtime!
StaticCompiler.glibc_sysroot
StaticCompiler.glibc_version
StaticCompiler.macos_sdk
StaticCompiler.mingw_sysroot
StaticCompiler.cosmocc_root
StaticCompiler.cosmocc_flags
StaticCompiler.CosmoccFlags
StaticCompiler.cosmopolitan_static_target
StaticCompiler.cosmopolitan_static_targets
StaticCompiler.cosmopolitan_finalize
StaticCompiler.noredzone!
StaticCompiler.apelink
StaticCompiler.ape_command
```

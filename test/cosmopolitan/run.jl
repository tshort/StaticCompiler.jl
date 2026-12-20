# Runs the cosmopolitan executables that `test/cosmopolitan/make.jl` kept, where they can run: `julia test/cosmopolitan/run.jl dir`.
# `dir/<host>/<arch>/hello.com` was made on `<host>` for `<arch>`. The ones of this machine's architecture are run, on whatever system this is, and each has to print its line and return 42.
# Exits with a status that is not 0 if one that could be run did not do that.

arch = Sys.ARCH === :aarch64 ? "aarch64" : Sys.ARCH === :x86_64 ? "x86_64" : string(Sys.ARCH)
host = string(arch, "-", Sys.iswindows() ? "windows" : Sys.islinux() ? "linux" : Sys.isapple() ? "macos" : string(Sys.KERNEL))

dir = abspath(ARGS[1])
rows = NamedTuple[]
for made_on in sort(readdir(dir))
    exe = joinpath(dir, made_on, arch, "hello.com")
    isfile(exe) || continue
    Sys.iswindows() || chmod(exe, 0o755)
    # (an executable that is also a shell script: the system `exec`s it where it can, and else the shell does it. Julia's `run` execs, so it is given the shell: Windows runs it itself)
    command = Sys.iswindows() ? `$exe` : `/bin/sh $exe`
    out = IOBuffer()
    p = run(pipeline(ignorestatus(command); stdout = out, stderr = devnull))
    # (what Windows says of the exit status of a cosmopolitan executable is the status in the second byte, as the status that `wait` gives (42 is 10752): that is the status)
    status = Sys.iswindows() && p.exitcode >= 256 && p.exitcode % 256 == 0 ? p.exitcode >> 8 : p.exitcode
    output = strip(String(take!(out)))
    result = status == 42 && output == "Hello from cosmopolitan" ? "ok" :
             string(status == 42 ? "" : "exit status $(p.exitcode) (42 wanted)", status == 42 || output == "Hello from cosmopolitan" ? "" : ", ", output == "Hello from cosmopolitan" ? "" : "output $(repr(output))")
    push!(rows, (; made_on, result))
end

table = string("| made on | run on `", host, "` |\n|:--|:--|\n", join(("| $(r.made_on) | $(r.result) |" for r in rows), "\n"), "\n")
println(table)
haskey(ENV, "GITHUB_STEP_SUMMARY") && open(io -> println(io, "\n### Executables run on ", host, "\n\n", isempty(rows) ? "none of those that were made are for this machine" : table), ENV["GITHUB_STEP_SUMMARY"], "a")
isempty(rows) && (println("nothing was made for ", arch); exit(1))
all(r -> r.result == "ok", rows) || exit(1)

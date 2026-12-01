using StaticCompiler
using Documenter

DocMeta.setdocmeta!(StaticCompiler, :DocTestSetup, :(using StaticCompiler); recursive = true)

# The home page is the README (so that the two are one text), with the links to files of the repository made absolute
readme = read(joinpath(@__DIR__, "..", "README.md"), String)
readme = replace(readme, r"\]\((?!https?://|#|mailto:)([^)\s]+)\)" => s"](https://github.com/tshort/StaticCompiler.jl/blob/master/\1)")
write(joinpath(@__DIR__, "src", "index.md"), readme)

makedocs(;
    modules = [StaticCompiler],
    authors = "Tom Short and contributors",
    repo = Documenter.Remotes.GitHub("tshort", "StaticCompiler.jl"),
    sitename = "StaticCompiler.jl",
    format = Documenter.HTML(;
        prettyurls = get(ENV, "CI", nothing) == "true",
        canonical = "https://tshort.github.io/StaticCompiler.jl",
        edit_link = "master",
    ),
    pages = [
        "Home" => "index.md",
        "API reference" => "api.md",
    ],
    # (not every internal function has a docstring, and the README has links that are for GitHub)
    warnonly = [:missing_docs, :cross_references, :autodocs_block],
)

deploydocs(;
    repo = "github.com/tshort/StaticCompiler.jl",
    devbranch = "master",
)

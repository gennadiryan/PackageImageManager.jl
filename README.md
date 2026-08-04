# Package Image Manager

The `PackageImageManager` package provides a high-level API to Julia's lower-level code loading machinery. It sits at a comparable level of abstraction to that of `Base`'s `loading.jl`, above that of the compiler, and below that of `Pkg`.

## Usage

```jl
# # Setup

# Include the file responsible for bootstrapping (producing a compiled image of) the base package
include(abspath(joinpath(@__DIR__, "PackageImageManager.jl", "src", "PackageImageManager.jl")))

# Extend the loading cache (environment stacking) to enable `import` to behave as expected
push!(Base.LOAD_PATH, abspath(joinpath(@__DIR__, "PackageImageManager.jl", "examples", "env")))

# Create the compiled image of the base package
PackageImageManager.create_loader()

# Fetch the compiled image of the base package as a module (used internally)
isa(PackageImageManager.restore_loader(), Module) || error("Failed to create and/or restore base package")


# # Package creation

pkgs = [
    Base.PkgId(Base.UUID("bac558e1-5e72-5ebc-8fee-abe8a469f55d"), "OrderedCollections"),
    Base.PkgId(Base.UUID("864edb3b-99cc-5e75-8d2d-829cb0a9cfe8"), "DataStructures"),
    Base.PkgId(Base.UUID("a2af1166-a08f-5f64-846c-94a0d3cef48c"), "SortingAlgorithms"),
]
inputs = [abspath(joinpath(@__DIR__, "PackageImageManager.jl", "examples", "tmp", "clones", "$(pkg.name).jl", "src", "$(pkg.name).jl")) for pkg = pkgs]
outputs = [abspath(joinpath(@__DIR__, "PackageImageManager.jl", "examples", "tmp", "caches", "$(pkg.name).ji")) for pkg = pkgs]

pkg_srcs, pkg_dests, pkg_entries = PackageImageManager.create_caches(pkgs, inputs, outputs)


# # Package restoration

pkgs = [
    Base.PkgId(Base.UUID("bac558e1-5e72-5ebc-8fee-abe8a469f55d"), "OrderedCollections"),
    Base.PkgId(Base.UUID("864edb3b-99cc-5e75-8d2d-829cb0a9cfe8"), "DataStructures"),
    Base.PkgId(Base.UUID("a2af1166-a08f-5f64-846c-94a0d3cef48c"), "SortingAlgorithms"),
]
paths = [abspath(joinpath(@__DIR__, "PackageImageManager.jl", "examples", "tmp", "caches", "$(pkg.name).ji")) for pkg = pkgs]

pkg_entries = PackageImageManager.restore_caches(pkgs, paths)


# # Cleanup

rm(abspath(joinpath(@__DIR__, "PackageImageManager.jl", "build", "PackageImageManager.ji")); force=false, recursive=false, allow_delayed_delete=false,)


# # Package importability

import SortingAlgorithms
isa(SortingAlgorithms, Module) || error("Failed to import package $(Base._pkg_str(pkgs[end]))")

```

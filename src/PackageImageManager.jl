module PackageImageManager

export create_loader
export restore_loader

export create_caches
export restore_caches

export cache_entry_key
export verify_caches

export load_header_and_module
export load_from_cache

export get_loaded_modules
export get_loaded_precompiles
export get_sysimage_modules
# export get_default_modules


## Configuration


_bootstrap_pkg = Base.PkgId(Base.UUID("20bd25a9-9a7a-458f-8719-9a71c718a6ac"), "PackageImageManager")
_bootstrap_srcpath = abspath(joinpath(@__DIR__, "..", "src", "$(_bootstrap_pkg.name).jl"))
_bootstrap_destpath = abspath(joinpath(@__DIR__, "..", "build", "$(_bootstrap_pkg.name).ji"))


## Internal bootstrap machinery


function setup_cache(
    pkg::Base.PkgId,
    input::String,
    output::String,
    concrete_deps::Vector{Pair{Base.PkgId, UInt128}},
    flags::Cmd=``,
    cacheflags::Base.CacheFlags=Base.CacheFlags(),
    internal_stderr::IO=stderr,
    internal_stdout::IO=stdout,
)
    @nospecialize internal_stderr internal_stdout
    depot_path = String[abspath(x) for x in Base.DEPOT_PATH]
    dl_load_path = String[abspath(x) for x in Base.DL_LOAD_PATH]
    load_path = String[abspath(x) for x in Base.load_path()]

    # # OOICCDDP (use_pkgimages, debug_level, check_bounds, inline, opt_level)
    opts = Base.translate_cache_flags(Base.CacheFlags(cacheflags, opt_level=0), Base.CacheFlags())
    extra_opts = Vector{Pair{String, Union{String, Nothing}}}()
    push!(extra_opts, Pair("--output-ji", output))
    push!(extra_opts, Pair("--output-incremental", "yes"))
    push!(extra_opts, Pair("--startup-file", "no"))
    push!(extra_opts, Pair("--history-file", "no"))
    push!(extra_opts, Pair("--warn-overwrite", "yes"))
    push!(extra_opts, Pair("--color", (isa((Base.have_color), Nothing) ? "auto" : ((Base.have_color) ? "yes" : "no"))))

    env_vars = Vector{Pair{String, Union{String, Nothing}}}()
    push!(env_vars, Pair("OPENBLAS_NUM_THREADS", string(1)))
    push!(env_vars, Pair("JULIA_NUM_THREADS", string(1)))

    cmd = Base.julia_cmd(joinpath(Sys.BINDIR, Base.isdebugbuild() ? "julia-debug" : "julia"); cpu_target=nothing)
    cmd = Cmd([cmd.exec..., flags.exec..., opts..., (String.(vcat((x -> [x...]).(Tuple.(extra_opts))...)))...,])

    cmd_env = addenv(cmd, ((x -> join(x, "=")).(env_vars)))

    cmd_script = "Base.include_package_for_output($(repr(pkg)), $(repr(abspath(input))), $(repr(depot_path)), $(repr(dl_load_path)), $(repr(load_path)), $(repr(concrete_deps)), nothing,)"

    return cmd_env, cmd_script
end


function create_cache(
    pkg::Base.PkgId,
    input::String,
    output::String,
    concrete_deps::Vector{Pair{Base.PkgId, UInt128}},
    prelude::Union{String, Nothing}=nothing,
    flags::Cmd=``,
    cacheflags::Base.CacheFlags=Base.CacheFlags(),
    internal_stderr::IO=stderr,
    internal_stdout::IO=stdout,
)
    cmd_env, cmd_script = setup_cache(pkg, input, output, concrete_deps, flags, cacheflags, internal_stderr, internal_stdout)
    cmd_pipeline = pipeline(cmd_env; stdout=internal_stdout, stderr=internal_stderr,)
    cmd_io = open(cmd_pipeline, "w", stdout)

    # A stdin-fed child exits 0 even when its program throws, and carries on to the next
    # top-level statement (see the note in `verify_caches`), so `success` below can only be
    # trusted if the script sets its own status. `exit(1)` on failure is what makes both the
    # check and the error it raises reachable at all; `exit(0)` on success is safe, because
    # `--output-ji` is written from the atexit hook either way and the produced cache is
    # byte-identical. A failure in `prelude` -- a dependency image that will not restore in
    # the child -- now reports as a precompilation failure instead of surfacing later as a
    # missing output file.
    cmd_script = join([
        "try;",
        (isa(prelude, Nothing) ? [cmd_script] : [prelude, cmd_script])...,
        "exit(0);",
        "catch e;",
        "Base.display_error(stderr, e, catch_backtrace());",
        "exit(1);",
        "end;",
    ], "\n")

    try
        write(cmd_io.in, cmd_script)
    finally
        close(cmd_io)
    end

    if success(cmd_io)
        open(output, "r+") do f
            if iszero(Base.isvalid_cache_header(f)) error("Incompatible header") end
            seekend(f)
            write(f, UInt32(0))
            seekstart(f)
            write(f, Base._crc32c(f))
        end

        return cmd_io
    end

    error("Failed to precompile $(Base._pkg_str(pkg)) from source $(repr(input)) to path $(repr(output))")
end


function expr_restore_cache(
    name::String,
    path::String,
)
    return """
let;
    @lock Base.require_lock let;
        Base.assert_havelock(Base.require_lock);

        depmods = Module[]
        for m = Base.loaded_modules_order
            if Base.in_sysimage(Base.PkgId(m))
                push!(depmods, m)
            end
        end

        unlock(Base.require_lock);

        maybe_sv::Any = nothing;
        try;
            maybe_sv = ccall(:jl_restore_incremental, Any, (Cstring, Any, Cint, Cstring,), $(repr(path)), depmods, false, $(repr(name)));
        finally;
            lock(Base.require_lock);
        end;

        if isa(maybe_sv, Exception);
            maybe_sv;
        else;
            sv::Core.SimpleVector = maybe_sv::Core.SimpleVector;
            inits = sv[2]::Vector{Any};
            edges = sv[3]::Vector{Any};
            ext_ci_list = sv[4]::Union{Nothing, Vector{Any}};
            extext_methods = sv[5]::Vector{Any};
            internal_methods = sv[6]::Vector{Any};
            Base.StaticData.insert_backedges(edges, ext_ci_list, extext_methods, internal_methods);
            unlock(Base.require_lock);
            try;
                for (i, m) = pairs(inits);
                    ccall(:jl_init_restored_module, Cvoid, (Any,), m);
                end;
            finally;
                lock(Base.require_lock);
            end;

            sv;
        end;
    end;
end;
"""
end


## Internal bootstrap create/restore utilities


function _bootstrap_create(
    pkg::Base.PkgId,
    srcpath::String,
    destpath::String,
)
    input = abspath(srcpath)
    output = abspath(destpath)
    concrete_deps = Pair{Base.PkgId, UInt128}[]
    prelude = nothing

    return create_cache(pkg, input, output, concrete_deps, prelude)
end

_bootstrap_create() = _bootstrap_create(_bootstrap_pkg, _bootstrap_srcpath, _bootstrap_destpath)

function _bootstrap_expr_restore(
    pkg::Base.PkgId,
    path::String,
)
    return expr_restore_cache(pkg.name, abspath(path))
end

_bootstrap_expr_restore() = _bootstrap_expr_restore(_bootstrap_pkg, _bootstrap_destpath)


## Bootstrap create/restore utilities 


function create_loader()
    return _bootstrap_create()
end

function restore_loader()
    sv::Core.SimpleVector = Core.eval(@__MODULE__, Meta.parseall(_bootstrap_expr_restore()))

    if (length(sv[1]) == 1) && (isa(sv[1][1], Module))
        loader::Module = sv[1][1]
        return loader
    else
        error("Failed to load compiled $(Base._pkg_str(_bootstrap_pkg))")
    end
end


## Cache inspection and verification


# Validate a cache file and recover its `(pkg, build_id)` key *without* creating any module
# in this process. `build_id.hi` is the header checksum and `build_id.lo` is recorded in the
# header; they are composed here exactly as `Base` composes them when loading a cache, so
# the result equals `Base.module_build_id` of the module the file would produce.
function cache_entry_key(
    cachepath::String,
    ocachepath::Union{String, Nothing}=nothing,
)
    io = open(cachepath, "r")

    try
        checksum = Base.isvalid_cache_header(io)

        if iszero(checksum)
            error("Invalid header in cache file $(repr(cachepath))")
        end

        header = Base.parse_cache_header(io, cachepath)

        if !(isnothing(header))
            if (!(isnothing(ocachepath))) && (!(Base.isvalid_pkgimage_crc(io, ocachepath)))
                error("Invalid image crc for $(repr(ocachepath))")
            end
            if !(Base.isvalid_file_crc(io))
                error("Invalid file crc in cache file $(repr(cachepath))")
            end
        end

        pkg, build_id_lo = header[1][1]

        return Pair{Base.PkgId, UInt128}(pkg, (UInt128(checksum) << 64) | (build_id_lo % UInt64))
    finally
        close(io)
    end
end


# Load-verify a whole chain of caches in a *throwaway child process*, in dependency order.
# A child is the right place for it: loading every freshly built module in the driver appends
# to `Base.loaded_modules_order` and `Base.loaded_precompiles`, collides with anything already
# loaded there (`Replacing module ...`), and leaves duplicate `(PkgId, build_id)` keys that
# `get_loaded_modules` cannot tell apart. Nothing downstream needs those loads -- the build id
# an entry spec carries comes from `cache_entry_key` -- so this is a whole-chain sanity check
# only, and it exercises the restore path a consumer would actually use.
function verify_caches(
    precompiled_deps::Vector{Pair{Pair{Base.PkgId, UInt128}, String}},
    flags::Cmd=``,
    internal_stderr::IO=stderr,
    internal_stdout::IO=stdout,
)
    @nospecialize internal_stderr internal_stdout

    cmd = Base.julia_cmd(joinpath(Sys.BINDIR, Base.isdebugbuild() ? "julia-debug" : "julia"); cpu_target=nothing)
    cmd = Cmd([cmd.exec..., flags.exec..., "--startup-file=no", "--history-file=no",])

    # The child reads its program from stdin, and a stdin-fed Julia **exits 0 even when the
    # program throws** -- it also carries on executing subsequent top-level statements. So
    # `success` is meaningless here unless the script sets the exit status itself: hence the
    # explicit `exit(0)` / `exit(1)`. Errors *do* abort the enclosing `let`, which is what
    # makes the success path unreachable after a failed restore.
    cmd_script = join([
        "try;",
        "let;",
        "sv = $(_bootstrap_expr_restore());",
        "loader = sv[1][1];",
        "deps = Pair{Pair{Base.PkgId, UInt128}, Module}[];",
        ["push!(deps, Base.invokelatest(loader.load_module_entry, $(repr(v)), nothing, Base.invokelatest(loader.get_loaded_modules,)));\nisa(deps[end].second, Module) || error($(repr("Failed to restore $(v)")));" for (k, v) = precompiled_deps]...,
        "end;",
        "exit(0);",
        "catch e;",
        "Base.display_error(stderr, e, catch_backtrace());",
        "exit(1);",
        "end;",
    ], "\n")

    cmd_pipeline = pipeline(cmd; stdout=internal_stdout, stderr=internal_stderr,)
    cmd_io = open(cmd_pipeline, "w", stdout)

    try
        write(cmd_io.in, cmd_script)
    finally
        close(cmd_io)
    end

    return success(cmd_io)
end


## Create/restore utilities


function restore_caches(
    pkgs::Vector{Base.PkgId},
    paths::Vector{String},
)
    loader::Module = restore_loader()
    entries::Vector{Pair{Pair{Base.PkgId, UInt128}, Module}} = Pair{Pair{Base.PkgId, UInt128}, Module}[]

    try
        for (pkg, path) = zip(pkgs, paths)
            push!(entries, Core.invokelatest(loader.load_module_entry, path, nothing, Core.invokelatest(loader.get_loaded_modules)))
        end

        return entries
    catch e
        rethrow(e)
    end
end


function create_cache_with_deps(
    pkg::Base.PkgId,
    input::String,
    output::String,
    concrete_deps::Vector{Pair{Base.PkgId, UInt128}},
    precompiled_deps::Vector{Pair{Pair{Base.PkgId, UInt128}, String}};
    prelude_lines::Vector{String}=String[],
    flags::Cmd=``,
    cacheflags::Base.CacheFlags=Base.CacheFlags(),
    internal_stderr::IO=stderr,
    internal_stdout::IO=stdout,
)
    prelude_parts = String[]
    # User-supplied prelude lines (e.g., objectid patch handler registration) run first
    append!(prelude_parts, prelude_lines)
    # Then the standard dep-restoration prelude
    append!(prelude_parts, [
        "let;",
        "sv = $(_bootstrap_expr_restore());",
        "loader = sv[1][1];",
        "deps = Pair{Pair{Base.PkgId, UInt128}, Module}[];",
        ["push!(deps, Base.invokelatest(loader.load_module_entry, $(repr(v)), nothing, Base.invokelatest(loader.get_loaded_modules,)));\nisa(deps[end].second, Module) || error();" for (k, v) = precompiled_deps]...,
        "end;",
    ])
    prelude = join(prelude_parts, "\n")
    return create_cache(pkg, input, output, concrete_deps, prelude, flags, cacheflags, internal_stderr, internal_stdout,)
end

function create_cache_with_deps_verify(
    pkg::Base.PkgId,
    input::String,
    output::String,
    concrete_deps::Vector{Pair{Base.PkgId, UInt128}},
    precompiled_deps::Vector{Pair{Pair{Base.PkgId, UInt128}, String}};
    prelude_lines::Vector{String}=String[],
    flags::Cmd=``,
    cacheflags::Base.CacheFlags=Base.CacheFlags(),
    internal_stderr::IO=stderr,
    internal_stdout::IO=stdout,
)
    cmd_io = create_cache_with_deps(pkg, input, output, concrete_deps, precompiled_deps; prelude_lines=prelude_lines, flags=flags, cacheflags=cacheflags, internal_stderr=internal_stderr, internal_stdout=internal_stdout,)
    if success(cmd_io)
        # Validate the produced cache and recover its key from the header alone. The module
        # is deliberately *not* loaded here: doing so registers every freshly built module
        # in the driver process. Load-verification of the chain happens once, in a child,
        # via `verify_caches`.
        entry::Pair{Base.PkgId, UInt128} = cache_entry_key(output, nothing)

        return entry
    else
        error("Failed to compile $(Base._pkg_str(pkg)) from source $(repr(input)) to path $(repr(output))")
    end
end


# Like `create_cache_with_deps`, but produces a native object file (.o) alongside
# the .ji via `--output-o`, and supports deps that were linked into .so files.
#
# The `precompiled_deps` type uses `Pair{String, Union{String, Nothing}}` for each
# dep: `(ji_path, so_path_or_nothing)`. When `so_path` is not `nothing`, the dep
# is loaded via `jl_restore_package_image_from_file` (the native code path).
# When `nothing`, the dep is loaded via `jl_restore_incremental` (ji-only path).
#
# The caller is responsible for:
#   1. Linking each .o into a .so (e.g., via scripts/link-pkgimage.sh)
#   2. Patching the .ji with the .so CRC (done by link-pkgimage.sh)
#   3. Passing the linked (ji_path, so_path) pairs as precompiled_deps
#      to downstream packages
#
# This function does NOT perform linking or .ji patching.
function create_cache_with_deps_native(
    pkg::Base.PkgId,
    input::String,
    output::String,
    output_o::String,
    concrete_deps::Vector{Pair{Base.PkgId, UInt128}},
    precompiled_deps::Vector{Pair{Pair{Base.PkgId, UInt128}, Pair{String, Union{String, Nothing}}}};
    prelude_lines::Vector{String}=String[],
    flags::Cmd=``,
    cacheflags::Base.CacheFlags=Base.CacheFlags(),
    internal_stderr::IO=stderr,
    internal_stdout::IO=stdout,
)
    prelude_parts = String[]
    # User-supplied prelude lines run first
    append!(prelude_parts, prelude_lines)
    # Then the standard dep-restoration prelude, with optional .so paths
    append!(prelude_parts, [
        "let;",
        "sv = $(_bootstrap_expr_restore());",
        "loader = sv[1][1];",
        "deps = Pair{Pair{Base.PkgId, UInt128}, Module}[];",
        ["push!(deps, Base.invokelatest(loader.load_module_entry, $(repr(v.first)), $(repr(v.second)), Base.invokelatest(loader.get_loaded_modules,)));\nisa(deps[end].second, Module) || error($(repr("Failed to restore $(k)")));" for (k, v) = precompiled_deps]...,
        "end;",
    ])
    prelude = join(prelude_parts, "\n")
    native_flags = Cmd([flags.exec..., "--output-o", output_o])
    return create_cache(pkg, input, output, concrete_deps, prelude, native_flags, cacheflags, internal_stderr, internal_stdout,)
end


function create_caches(
    pkgs::Vector{Base.PkgId},
    inputs::Vector{String},
    outputs::Vector{String},
    concrete_deps::Vector{Pair{Base.PkgId, UInt128}},
    precompiled_deps::Vector{Pair{Pair{Base.PkgId, UInt128}, String}};
    prelude_lines::Vector{String}=String[],
    flags::Cmd=``,
    cacheflags::Base.CacheFlags=Base.CacheFlags(),
    internal_stderr::IO=stderr,
    internal_stdout::IO=stdout,
    verify::Bool=true,
)
    precompiled_srcs = [Pair{Pair{Base.PkgId, UInt128}, String}(Pair{Base.PkgId, UInt128}(k, UInt128(0)), v) for (k, v) = collect(zip(pkgs, inputs))]
    precompiled_dests = Pair{Pair{Base.PkgId, UInt128}, String}[]
    precompiled_entries = Pair{Base.PkgId, UInt128}[]

    try
        for (srcpair, destpath) = zip(precompiled_srcs, outputs)
            entry = create_cache_with_deps_verify(srcpair.first.first, srcpair.second, destpath, Pair{Base.PkgId, UInt128}[concrete_deps...], Pair{Pair{Base.PkgId, UInt128}, String}[precompiled_deps..., precompiled_dests...,]; prelude_lines=prelude_lines, flags=flags, cacheflags=cacheflags, internal_stderr=internal_stderr, internal_stdout=internal_stdout,)
            push!(precompiled_dests, Pair{Pair{Base.PkgId, UInt128}, String}(entry, destpath))
            push!(precompiled_entries, entry)
        end
    catch e
        rethrow(e)
    end

    # Optional, and cheap relative to what it replaces: one child process load-verifies the
    # whole chain once, instead of the driver loading every link as it is built. The build
    # ids the entry spec carries no longer depend on this running at all.
    if verify
        if !(verify_caches(Pair{Pair{Base.PkgId, UInt128}, String}[precompiled_deps..., precompiled_dests...,], flags, internal_stderr, internal_stdout,))
            error("Failed to verify built caches by restoring them in a child process")
        end
    end

    return precompiled_srcs, precompiled_dests, precompiled_entries
end

create_caches(pkgs::Vector{Base.PkgId}, inputs::Vector{String}, outputs::Vector{String}; prelude_lines::Vector{String}=String[], verify::Bool=true,) = create_caches(pkgs, inputs, outputs, Pair{Base.PkgId, UInt128}[], Pair{Pair{Base.PkgId, UInt128}, String}[]; prelude_lines=prelude_lines, verify=verify,)


## Registration machinery


# # Skeleton code for a replacement for default Base._include_from_serialized (stripping out mandatory module registration and compilation time metadata)
# function include_from_serialized(pkg::Base.PkgId, path::String, ocachepath::Union{Nothing, String}, depmods::Vector{Any}; register=true)
#     assert_havelock(Base.require_lock)
    
#     # depmods = filter(x -> Base.in_sysimage(Base.PkgId(x)), Base.loaded_modules_order)

#     ignore_native = false
#     unlock(Base.require_lock)

#     maybe_sv::Any = nothing
#     try
#         if isa(ocachepath, Nothing)
#             maybe_sv = ccall(:jl_restore_package_image_from_file, Any, (Cstring, Any, Cint, Cstring, Cint,), ocachepath, depmods, false, pkg.name, ignore_native)
#         else
#             maybe_sv = ccall(:jl_restore_incremental, Any, (Cstring, Any, Cint, Cstring,), path, depmods, false, pkg.name)
#         end
#     finally
#         lock(Base.require_lock)
#     end

#     if isa(maybe_sv, Exception)
#         return sv
#     end

#     sv = maybe_sv::Core.SimpleVector
#     inits = sv[2]::Vector{Any}
#     edges = sv[3]::Vector{Any}
#     ext_ci_list = sv[4]::Union{Nothing, Vector{Any}}
#     extext_methods = sv[5]::Vector{Any}
#     internal_methods = sv[6]::Vector{Any}
#     Base.StaticData.insert_backedges(edges, ext_ci_list, extext_methods, internal_methods)

#     if register
#         restored = Base.register_restored_modules(sv, pkg, path)
#     else
#         for m = sv[1]::Vector{Any}
#             nothing # push to Base.Docs.modules
#             if Base.is_root_module(m)
#                 nothing # push to loaded_modules_order
#                 nothing # push to loaded_precompiles
#             end
#         end

#         nothing # set pkgorigins cachepath

#         unlock(Base.require_lock)
#         try
#             for (i, m) = pairs(inits)
#                 nothing # do `Base.run_module_init(m, i=i)`, or for that matter, just `ccall(:jl_init_restored_module, Cvoid, (Any,), mod)`, as we are ignoring `Base.TIMING_IMPORTS`
#             end
#         finally
#             lock(Base.require_lock)
#         end
#     end
# end


function load_header_and_module(cachepath::String, ocachepath::Union{String, Nothing}, deps::Vector{Pair{Pair{Base.PkgId, UInt128}, Module}}; register=true,)
    header::Union{Tuple, Nothing} = nothing

    pkg::Union{Pair{Base.PkgId, UInt128}, Nothing} = nothing
    deppkgs::Union{Vector{Pair{Base.PkgId, UInt128}}, Nothing} = nothing

    depmods::Vector{Module} = Vector{Module}(undef, 0)
    loaded::Union{Module, Nothing} = nothing

    lock(Base.require_lock)

    try
        io = open(cachepath, "r")

        try
            if iszero(Base.isvalid_cache_header(io))
                error("invalid header")
            end

            header = Base.parse_cache_header(io, cachepath)

            if !(isnothing(header))
                if (!(isnothing(ocachepath))) && (!(Base.isvalid_pkgimage_crc(io, ocachepath)))
                    error("invalid image crc")
                end
                if !(Base.isvalid_file_crc(io))
                    error("invalid file crc")
                end
            end
        finally
            close(io)
        end

        pkg = header[1][1]
        deppkgs = header[3]

        for deppkg = deppkgs
            dep_found = false

            for (_deppkg, _depmod) = deps
                if _deppkg === deppkg
                    dep_found = true

                    push!(depmods, _depmod)
                    break
                end
            end

            if !dep_found
                error("Missing dependency $(deppkg)")
            end

            # # fallback to `_tryrequire_from_serialized`
            # pkg_id, build_id = deppkg
            # depmod = _tryrequire_from_serialized(pkg_id, build_id)
            # if !(depmod isa Module)
            #     error()
            # end

            # push!(depmods, depmod)
        end

        result = Base._include_from_serialized(pkg[1], cachepath, ocachepath, Any[depmods...]; register=register)
        if result isa Exception
            throw(result)
        elseif result isa Module
            loaded = result
        else
            error("Failed to deserialize module")
        end
    finally
        unlock(Base.require_lock)
    end

    # return ((pkg, deppkgs, header), (depmods, loaded))
    return (header, Pair(pkg, loaded))
end



function get_loaded_modules()
    loaded_deps = Dict{Pair{Base.PkgId, UInt128}, Vector{Module}}()
    loaded_deps_vec = Vector{Pair{Pair{Base.PkgId, UInt128}, Module}}(undef, 0)
    
    for (pkg, mod) = Base.loaded_modules
        push!(get!(loaded_deps, Pair{Base.PkgId, UInt128}(pkg, Base.module_build_id(mod)), Vector{Module}(undef, 0)), mod)
    end

    for (key, mods) = loaded_deps
        if length(mods) > 1
            error("Duplicate dependencies: $(key)")
        end

        push!(loaded_deps_vec, Pair{Pair{Base.PkgId, UInt128}, Module}(key, mods[1]))
    end

    return loaded_deps_vec
end

function get_loaded_precompiles()
    loaded_deps = Dict{Pair{Base.PkgId, UInt128}, Vector{Module}}()
    loaded_deps_vec = Vector{Pair{Pair{Base.PkgId, UInt128}, Module}}(undef, 0)
    
    for (pkg, mods) = Base.loaded_precompiles
        for mod = mods
            push!(get!(loaded_deps, Pair{Base.PkgId, UInt128}(pkg, Base.module_build_id(mod)), Vector{Module}(undef, 0)), mod)
        end
    end

    for (key, mods) = loaded_deps
        if length(mods) > 1
            error("Duplicate dependencies: $(key)")
        end

        push!(loaded_deps_vec, Pair{Pair{Base.PkgId, UInt128}, Module}(key, mods[1]))
    end

    return loaded_deps_vec
end

function get_sysimage_modules()
    loaded_deps = Dict{Pair{Base.PkgId, UInt128}, Vector{Module}}()
    loaded_deps_vec = Vector{Pair{Pair{Base.PkgId, UInt128}, Module}}(undef, 0)
    
    for (pkg, mod) = Base.loaded_modules
        push!(get!(loaded_deps, Pair{Base.PkgId, UInt128}(pkg, Base.module_build_id(mod)), Vector{Module}(undef, 0)), mod)
    end

    for (key, mods) = loaded_deps
        if length(mods) > 1
            error("Duplicate dependencies: $(key)")
        end

        if in(key.first, Base._sysimage_modules)
            push!(loaded_deps_vec, Pair{Pair{Base.PkgId, UInt128}, Module}(key, mods[1]))
        end
    end

    return loaded_deps_vec
end

# function get_default_modules()
#     loaded_from_precompiles = Dict(get_loaded_precompiles())
#     loaded_from_modules = Dict(get_loaded_modules())

#     loaded_all = Dict([loaded_from_precompiles..., loaded_from_modules...,])
#     for key = keys(loaded_all)
#         if (key in keys(loaded_from_precompiles)) && (key in keys(loaded_from_modules))
#             if loaded_from_precompiles[key] !== loaded_from_modules[key]
#                 error("Dependency mismatch: $(key) ($(loaded_from_precompiles[key]) !== $(loaded_from_modules[key]))")
#             end
#         end
#     end

#     return [loaded_all...]
# end


# Note on `register`: it is threaded to `Base._include_from_serialized`, where it gates only
# `Base.register_root_module` -- i.e. the `Base.loaded_modules` name table, and with it the
# `Replacing module ...` path. `Base.register_restored_modules` still runs unconditionally, so
# `loaded_modules_order`, `loaded_precompiles` and `pkgorigins` are populated either way. Use
# it to avoid clobbering a name binding, not to load a module invisibly. If you only need a
# cache's `(pkg, build_id)` key, use `cache_entry_key` and load nothing.
function load_module_entry(cachepath::String, ocachepath::Union{String, Nothing}, deps::Vector{Pair{Pair{Base.PkgId, UInt128}, Module}}; register::Bool=true,)
    result = load_header_and_module(cachepath, ocachepath, deps; register=register,)
    _, ((key, _), mod) = result
    return Pair(Pair(key, Base.module_build_id(mod)), mod)
end


end # module PackageImageManager

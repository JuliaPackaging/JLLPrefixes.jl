using Pkg, HistoricalStdlibVersions
using Base: UUID

# Pkg.PackageSpec return different types in different Julia versions so...
const PkgSpec = typeof(Pkg.PackageSpec(name="dummy"))
const VersionSpec = Pkg.Types.VersionSpec

# If we don't have `stdlib_version` from Pkg, recreate it ourselves
if !isdefined(Pkg.Types, :stdlib_version)
    function stdlib_version(uuid::Base.UUID, julia_version::Union{VersionNumber,Nothing})::Union{VersionNumber,Nothing}
        last_stdlibs = Pkg.Types.get_last_stdlibs(julia_version)
        if !(uuid in keys(last_stdlibs))
            return nothing
        end
        return last_stdlibs[uuid][2]
    end
else
    const stdlib_version = Pkg.Types.stdlib_version
end

if isdefined(Pkg, :Registry) && isdefined(Pkg.Registry, :registry_info)
    if VERSION >= v"1.13.0-"
        const registry_info = Pkg.Registry.registry_info
    else
        function registry_info(reg, pkg_entry)
            return Pkg.Registry.registry_info(pkg_entry)
        end
    end
elseif isdefined(Pkg, :RegistryHandling) && isdefined(Pkg.RegistryHandling, :registry_info)
    function registry_info(reg, pkg_entry)
        return Pkg.RegistryHandling.registry_info(pkg_entry)
    end
end

if isdefined(Pkg, :respect_sysimage_versions)
    function with_no_pkg_handrails(f::Function)
        old_respect_sysimage_versions = Pkg.RESPECT_SYSIMAGE_VERSIONS[]
        Pkg.respect_sysimage_versions(false)
        try
            return f()
        finally
            Pkg.respect_sysimage_versions(old_respect_sysimage_versions)
        end
    end
else
    function with_no_pkg_handrails(f::Function)
        return f()
    end
end

if isdefined(Pkg, :should_autoprecompile)
    function with_no_auto_precompilation(f::Function)
        withenv("JULIA_PKG_PRECOMPILE_AUTO" => "false") do
            return f()
        end
    end
else
    function with_no_auto_precompilation(f::Function)
        return f()
    end
end

"""
    manifest_version_satisfies(entry_version, requested)

Return `true` if a manifest entry at `entry_version` can stand in for a dependency that
requests `requested` (a `VersionNumber`, a `VersionSpec` or `nothing`).  Build numbers
are ignored, as in `VersionSpec`.  An entry without a version (e.g. one developed by path)
satisfies any request.
"""
function manifest_version_satisfies(entry_version, requested)
    if requested === nothing || entry_version === nothing
        return true
    end
    return entry_version in VersionSpec(requested)
end

"""
    collect_jll_uuids(manifest::Pkg.Types.Manifest, dependencies::Set{UUID})

Return a `Set` of all JLL packages in the `manifest` with `dependencies` being
the list of direct dependencies of the environment.
"""
function collect_jll_uuids(manifest::Pkg.Types.Manifest, dependencies::Set{UUID})
    jlls = copy(dependencies)
    for (uuid, pkg_entry) in manifest
        if uuid in jlls
            for (dep_name, dep_uuid) in pkg_entry.deps
                if endswith(dep_name, "_jll")
                    push!(jlls, dep_uuid)
                end
            end
        end
    end
    # Are we already converged?  If not, recurse with our new jlls list.
    if jlls == dependencies
        return jlls
    else
        return collect_jll_uuids(manifest, jlls)
    end
end

"""
    get_addable_spec(name::AbstractString, version::VersionNumber)

Given a JLL name and registered version, return a `PackageSpec` that, when passed as a
`Dependency`, ensures that exactly that version will be installed.
"""
function get_addable_spec(name::AbstractString, version::VersionNumber;
                          ctx = Pkg.Types.Context(), verbose::Bool = false)
    # First, resolve the UUID
    uuid = first(Pkg.Types.registry_resolve!(ctx.registries, Pkg.Types.PackageSpec(;name))).uuid

    # A version without a build number names either a version registered exactly so
    # (as BinaryBuilder2 registers them), or its `+0` build (as BinaryBuilder registers them).
    candidate_versions = [version]
    if isempty(version.build)
        push!(candidate_versions, VersionNumber(
            version.major,
            version.minor,
            version.patch,
            (),
            (UInt64(0),),
        ))
    end

    # Next, determine the tree hash from the registry
    repo_urls = Set{String}()
    version_infos = Dict{VersionNumber,Vector{Base.SHA1}}()
    for reg in ctx.registries
        if !haskey(reg, uuid)
            continue
        end

        pkg_info = registry_info(reg, reg[uuid])
        if pkg_info.repo !== nothing
            push!(repo_urls, pkg_info.repo)
        end
        if pkg_info.version_info !== nothing
            for v in candidate_versions
                if haskey(pkg_info.version_info, v)
                    push!(get!(version_infos, v, Base.SHA1[]), pkg_info.version_info[v].git_tree_sha1)
                end
            end
        end
    end
    idx = findfirst(v -> haskey(version_infos, v), candidate_versions)
    if idx !== nothing
        version = candidate_versions[idx]
    end
    tree_hashes = Set{Base.SHA1}(get(version_infos, version, Base.SHA1[]))

    if isempty(tree_hashes)
        @error("Unable to find dependency!",
            name,
            version,
            registries=ctx.registries,
        )
        error("Unable to find dependency!")
    end
    if length(tree_hashes) != 1
        @error("Multiple treehashes found!",
            name,
            version,
            tree_hashes,
            registries=ctx.registries,
        )
        error("Multiple treehashes found!")
    end

    tree_hash_sha1 = first(tree_hashes)

    # Once we have a tree hash, turn that into a git commit sha
    git_commit_sha = nothing
    valid_url = nothing
    for url in repo_urls
        git_commit_sha = get_commit_sha(url, tree_hash_sha1; verbose)
        # Stop searching urls as soon as we find one
        if git_commit_sha !== nothing
            valid_url = url
            break
        end
    end

    if git_commit_sha === nothing
        @error("Unable to find revision for specified dependency!",
            name,
            version,
            tree_hash = bytes2hex(tree_hash_sha1.bytes),
            repo_urls,
        )
        error("Unable to find revision for specified dependency!")
    end

    return Pkg.Types.PackageSpec(
        name=name,
        uuid=uuid,
        #version=version,
        tree_hash=tree_hash_sha1,
        repo=Pkg.Types.GitRepo(rev=git_commit_sha, source=valid_url),
    )
end

# We only want to update the registry of each depot once per run
const _updated_depots = Set{String}()
function update_registry(outs = stdout)
    if Pkg.depots1() ∉ _updated_depots
        Pkg.Registry.download_default_registries(outs)
        Pkg.Registry.update(
            [Pkg.RegistrySpec(uuid = "23338594-aafe-5451-b93e-139f81909106")];
            io=outs,
        )
        push!(_updated_depots, Pkg.depots1())
    end
end

function update_pkg_historical_stdlibs()
    # If we're using v1.x, we need to manually install these.
    if !isdefined(HistoricalStdlibVersions, :register!)
        append!(empty!(Pkg.Types.STDLIBS_BY_VERSION), HistoricalStdlibVersions.STDLIBS_BY_VERSION)
        merge!(empty!(Pkg.Types.UNREGISTERED_STDLIBS), HistoricalStdlibVersions.UNREGISTERED_STDLIBS)
    end
    return nothing
end

# Helper function to move our primary depot to a new location
function with_depot_path(f::Function, new_path::String)
    new_depot_path = [
        abspath(new_path),
        abspath(Sys.BINDIR, "..", "local", "share", "julia"),
        abspath(Sys.BINDIR, "..", "share", "julia"),
    ]
    old_depot_path = copy(Base.DEPOT_PATH)
    try
        empty!(Base.DEPOT_PATH)
        append!(Base.DEPOT_PATH, new_depot_path)
        f()
    finally
        empty!(Base.DEPOT_PATH)
        append!(Base.DEPOT_PATH, old_depot_path)
    end
end

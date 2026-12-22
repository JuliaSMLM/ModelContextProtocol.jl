# src/core/init.jl

"""
    normalize_path(path::AbstractString) -> String

Convert a path to absolute form, reading a relative path from the working directory.

Up to 0.7.0 a relative path was joined onto this package's own folder. That folder is
still tried when the path names no directory under the working directory, so a script
that ran beside a development checkout of the package keeps finding its components.

# Arguments
- `path::AbstractString`: The path to normalize

# Returns
- `String`: The absolute path, with `.` and `..` resolved
"""
function normalize_path(path::AbstractString)::String
    isabspath(path) && return abspath(path)
    from_working_directory = abspath(path)
    isdir(from_working_directory) && return from_working_directory
    from_package = abspath(joinpath(dirname(dirname(@__DIR__)), path))
    return isdir(from_package) ? from_package : from_working_directory
end

"""
    scan_mcp_components(dir::String) -> Dict{Symbol,Vector}

Scan a directory recursively for MCP component definitions (tools, resources, prompts).

# Arguments
- `dir::String`: Directory path to scan for component definitions

# Returns
- `Dict{Symbol,Vector}`: Dictionary of found components grouped by type
"""
function scan_mcp_components(dir::String)
    components = Dict(
        :tools => MCPTool[],
        :resources => MCPResource[],
        :prompts => MCPPrompt[]
    )
    
    for (root, _, files) in walkdir(dir)
        for file in files
            endswith(file, ".jl") || continue
            
            path = joinpath(root, file)
            module_name = Symbol("TempModule_", hash(path))
            
            try
                # Create temporary module to evaluate file
                eval(Meta.parse("module $(module_name) using ModelContextProtocol; include(\"$path\") end"))
                
                # Extract components
                mod = getfield(Main, module_name)
                for name in names(mod, all=true)
                    obj = getfield(mod, name)
                    if obj isa MCPTool
                        push!(components[:tools], obj)
                    elseif obj isa MCPResource
                        push!(components[:resources], obj)
                    elseif obj isa MCPPrompt
                        push!(components[:prompts], obj)
                    end
                end
            catch e
                @warn "Error processing $path" exception=(e, catch_backtrace())
            end
        end
    end
    return components
end

# src/core/server.jl

"""
    auto_register!(server::Server, dir::AbstractString) -> Server

Automatically register MCP components found in the specified directory structure.

# Arguments
- `server::Server`: The server to register components with
- `dir::AbstractString`: Root directory containing component subdirectories

# Directory Structure
- `dir/tools/`: Contains tool definition files
- `dir/resources/`: Contains resource definition files
- `dir/prompts/`: Contains prompt definition files

Each subdirectory is optional. Files should be .jl files containing component definitions.
A directory that does not exist, or holds none of the three subdirectories, registers
nothing and logs a warning.

Each file is loaded in a module of its own, where `include` reads a path relative to the
file, so a component can keep helper code in a file beside it (give a helper another
extension than `.jl`, or put it in a subfolder, so that it is not read as a component).

# Component File Format
Component files must have the tool/resource/prompt as the **last expression** in the file.
The return value of `include()` is used to obtain the component.

Example:
```julia
# tools/my_tool.jl
julia_version_tool = MCPTool(
    name = "julia_version",
    description = "Get Julia version",
    handler = params -> Dict("version" => string(VERSION))
)  # ← This must be the last expression
```

# Returns
- `Server`: The updated server instance for method chaining
"""
function auto_register!(server::Server, dir::AbstractString)
    component_dirs = [
        ("tools", MCPTool),
        ("resources", MCPResource),
        ("prompts", MCPPrompt)
    ]
    
    if !isdir(dir)
        @warn "The component directory does not exist; nothing was registered from it" dir
        return server
    elseif !any(isdir(joinpath(dir, subdir)) for (subdir, _) in component_dirs)
        @warn "The component directory has no tools, resources or prompts folder; nothing was registered from it" dir
        return server
    end

    for (subdir, type) in component_dirs
        component_dir = joinpath(dir, subdir)
        if isdir(component_dir)
            for file in readdir(component_dir, join=true)
                if endswith(file, ".jl")
                    try
                        # Create a new module with ModelContextProtocol already imported
                        mod = Module()
                        Core.eval(mod, :(using ModelContextProtocol))
                        # A module made this way does not have an `include` of its
                        # own on every Julia version; a component file may include
                        # a file beside it. `eval` is left as each Julia version
                        # gives it: a component that needs it writes
                        # `Core.eval(@__MODULE__, expression)`.
                        isdefined(mod, :include) ||
                            Core.eval(mod, :(include(path::AbstractString) = Base.include($mod, path)))

                        # Include returns the last expression in the file
                        # Component files should have the tool/resource/prompt as the last expression
                        component = Base.include(mod, file)

                        # Register if it's the expected type. Registration reads
                        # the component (it writes a tool's schema, for one), and
                        # what the file just defined is visible only in the newest
                        # world.
                        if component isa type
                            Base.invokelatest(register!, server, component)
                            @info "Registered $type from $file"
                        else
                            @warn "File $file did not return a $type (got $(typeof(component)))"
                        end
                    catch e
                        @warn "Error processing $file" exception=e stack=stacktrace(catch_backtrace())
                    end
                end
            end
        end
    end
    
    return server
end


"""
    default_capabilities() -> Vector{Capability}

Create the default set of server capabilities for an MCP server.

# Returns
- `Vector{Capability}`: Default capabilities including resources, tools, and prompts
"""
function default_capabilities()
    [
        ResourceCapability(list_changed=true, subscribe=true),
        ToolCapability(list_changed=true),
        PromptCapability(list_changed=true),  # Added prompt capability
        LoggingCapability(),  # Advertise logging + logging/setLevel support
        CompletionCapability(),  # Argument completion via completion/complete
        TaskCapability()  # MCP Tasks (experimental): task-augmented tools/call; only advertised to 2025-11-25 clients
    ]
end

"""
    mcp_server(; name::String, version::String="1.0.0",
             tools::Union{Vector{MCPTool},MCPTool,Nothing}=nothing,
             resources::Union{Vector{MCPResource},MCPResource,Nothing}=nothing,
             prompts::Union{Vector{MCPPrompt},MCPPrompt,Nothing}=nothing,
             skills::Union{Vector{MCPSkill},MCPSkill,Nothing}=nothing,
             description::String="",
             instructions::String="",
             capabilities::Vector{Capability}=default_capabilities(),
             auto_register_dir::Union{String,Nothing}=nothing,
             title::Union{String,Nothing}=nothing,
             icons::Union{Vector{MCPIcon},Nothing}=nothing) -> Server

Primary entry point for creating and configuring a Model Context Protocol (MCP) server.

# Arguments
- `name::String`: Unique identifier for the server instance
- `version::String`: Your server implementation version (defaults to "1.0.0") - YOUR server's version, not the MCP protocol version
- `tools`: Tools to expose to the model
- `resources`: Resources available to the model
- `resource_templates`: Parameterized resource families (RFC 6570 `{var}` URI templates
  with a provider; advertised via `resources/templates/list`)
- `prompts`: Predefined prompts for the model
- `skills`: Agent Skills to serve (Skills extension, `io.modelcontextprotocol/skills`);
  see [`MCPSkill`](@ref)
- `description::String`: Optional server description
- `instructions::String`: Optional natural-language guidance for LLM clients on using
  this server (returned by legacy `initialize` and modern `server/discover`)
- `capabilities::Vector{Capability}`: Server capability configuration
- `auto_register_dir`: Directory to auto-register components from
- `title::Union{String,Nothing}`: Optional human-friendly display name for the server
- `icons::Union{Vector{MCPIcon},Nothing}`: Optional icons for the server
- `mrtr_state_key::Union{Vector{UInt8},Nothing}`: Optional MRTR `requestState`
  signing key (≥32 bytes) shared across replicas so retries survive re-routing;
  defaults to a random per-server key (single-instance safe). Tokens also carry a
  format version: replicas on different package versions that change it reject
  each other's tokens ("unsupported version"), so a rolling upgrade across such a
  change should drain in-flight MRTR exchanges (bounded by the 600s state TTL)

# Returns
- `Server`: A configured server instance ready to handle MCP client connections

# Example
```julia
server = mcp_server(
    name = "my-server",
    version = "1.0.0",  # Your server version
    title = "My MCP Server",
    description = "Demo server with time tool",
    tools = MCPTool(
        name = "get_time",
        description = "Get current time",
        parameters = [],
        handler = args -> Dates.format(now(), "HH:MM:SS")
    )
)
start!(server)
```
"""
function mcp_server(;
    name::String,
    version::String = "1.0.0",
    tools::Union{Vector{MCPTool}, MCPTool, Nothing} = nothing,
    resources::Union{Vector{MCPResource}, MCPResource, Nothing} = nothing,
    resource_templates::Union{Vector{ResourceTemplate}, ResourceTemplate, Nothing} = nothing,
    prompts::Union{Vector{MCPPrompt}, MCPPrompt, Nothing} = nothing,
    skills::Union{Vector{MCPSkill}, MCPSkill, Nothing} = nothing,
    description::String = "",
    instructions::String = "",
    capabilities::Vector{Capability} = default_capabilities(),
    auto_register_dir::Union{String, Nothing} = nothing,
    title::Union{String, Nothing} = nothing,
    icons::Union{Vector{MCPIcon}, Nothing} = nothing,
    mrtr_state_key::Union{Vector{UInt8}, Nothing} = nothing
)
    # Create server config
    config = ServerConfig(
        name = name,
        version = version,
        description = description,
        instructions = instructions,
        capabilities = capabilities,
        title = title,
        icons = icons
    )
    
    # Create server
    server = Server(config; mrtr_state_key = mrtr_state_key)

    # Tasks extension: broadcast notifications/tasks on status transitions to
    # subscribed listen streams (a no-op until a stream subscribes taskIds)
    install_task_notifications!(server)

    # Register tools if provided
    if !isnothing(tools)
        foreach(t -> register!(server, t), tools isa Vector ? tools : [tools])
    end
    
    # Register resources if provided
    if !isnothing(resources)
        foreach(r -> register!(server, r), resources isa Vector ? resources : [resources])
    end

    # Register resource templates if provided
    if !isnothing(resource_templates)
        foreach(t -> register!(server, t),
                resource_templates isa Vector ? resource_templates : [resource_templates])
    end
    
    # Register skills if provided
    if !isnothing(skills)
        foreach(s -> register!(server, s), skills isa Vector ? skills : [skills])
    end

    # Register prompts if provided
    if !isnothing(prompts)
        foreach(p -> register!(server, p), prompts isa Vector ? prompts : [prompts])
    end
    
    # Auto-register components if directory provided
    if !isnothing(auto_register_dir)
        normalized_path = normalize_path(auto_register_dir)
        @info "Auto-registering components from $normalized_path"
        auto_register!(server, normalized_path)
    end
    
    return server
end
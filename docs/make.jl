using Documenter
using ModelContextProtocol

# Set up DocMeta for all files
DocMeta.setdocmeta!(ModelContextProtocol, :DocTestSetup, :(using ModelContextProtocol); recursive=true)

makedocs(;
    modules = [ModelContextProtocol],
    authors = "JuliaSMLM Team",
    repo = "https://github.com/JuliaSMLM/ModelContextProtocol.jl/blob/{commit}{path}#{line}",
    sitename = "ModelContextProtocol.jl",
    format = Documenter.HTML(;
        prettyurls = get(ENV, "CI", "false") == "true",
        canonical = "https://JuliaSMLM.github.io/ModelContextProtocol.jl",
        edit_link = "main",
        assets = String[],
        # api.md aggregates every docstring and outgrew Documenter's default
        # 200 KiB per-page limit; it is a reference page, so exempt it
        size_threshold_ignore = ["api.md"],
    ),
    pages = [
        "Home" => "index.md",
        "Examples" => "examples.md",
        "User Guide" => [
            "Tools" => "tools.md",
            "Resources" => "resources.md",
            "Prompts" => "prompts.md",
            "Skills" => "skills.md",
            "Transports" => "transports.md",
            "The Modern Era (2026-07-28)" => "modern.md",
            "Auto-Registration" => "auto-registration.md",
        ],
        "Integration" => [
            "Claude Desktop" => "claude.md",
        ],
        "Security" => [
            "Authentication" => "oauth.md",
            "Deployment" => "deployment.md",
        ],
        "API Reference" => "api.md",
    ],
    doctest = true,
    linkcheck = true,
    warnonly = true,
    checkdocs = :exports,  # Check that all exported symbols have documentation
)

deploydocs(;
    repo = "github.com/JuliaSMLM/ModelContextProtocol.jl",
    devbranch = "main",
    push_preview = true,
)
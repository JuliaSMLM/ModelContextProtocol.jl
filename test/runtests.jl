using Test
using ModelContextProtocol
using JSON, URIs, DataStructures, Logging, Base64, HTTP, Dates
using Sockets: Sockets
using OrderedCollections: LittleDict
using SHA: sha256  # digest checks in the Skills tests
import YAML  # test-only: a real YAML parser reads the SKILL.md headers the package writes
import MbedTLS  # test-only: RS256 fixture signing (sign_rs256_fixture in test/auth/test_auth.jl)
import StructTypes  # test-only: loads ModelContextProtocolStructTypesExt (test/utils/serialization.jl)

# Only import internals that are actually needed for specific tests
using ModelContextProtocol: ServerState, process_message  # For backward compat tests
using ModelContextProtocol: ServerConfig, ResourceCapability, ToolCapability  # For server config tests
using ModelContextProtocol: handle_initialize, handle_read_resource, handle_list_resources, handle_get_prompt, handle_call_tool, handle_ping, handle_list_tools, handle_list_prompts  # For handler tests
using ModelContextProtocol: RequestContext, CallToolResult, content2dict  # For handler tests
using ModelContextProtocol: InitializeParams, InitializeResult, ClientCapabilities, Implementation  # For integration tests
using ModelContextProtocol: JSONRPCRequest, JSONRPCResponse, JSONRPCError, ReadResourceParams, ReadResourceResult, GetPromptParams, GetPromptResult  # For integration tests
using ModelContextProtocol: HandlerResult, CallToolParams, ListResourcesParams, ListToolsParams, ListPromptsParams  # For integration tests
using ModelContextProtocol: user, assistant  # For role constants
using ModelContextProtocol: PromptCapability  # For server tests
using ModelContextProtocol: MCPLogger  # For logging tests
using ModelContextProtocol: add_token!, decode_jwt_payload, auth_error_response, check_allowlist  # For OAuth Resource Server tests
using ModelContextProtocol: GitHubOAuthValidatorWithOrg, GITHUB_API_URL  # For GitHub validator tests
using ModelContextProtocol: WELL_KNOWN_PATH, handle_well_known_request  # For protected-resource-metadata tests
using ModelContextProtocol: TaskStore, TaskRecord, TaskCapability, create_task!, get_task,
    finish_task!, cancel_task!, task_wire, task_is_terminal,
    encode_task_cursor, decode_task_cursor  # For MCP Tasks tests
using ModelContextProtocol: match_uri_template, handle_list_resource_templates,
    ListResourceTemplatesParams  # For resource template tests

# End-to-end tests spawn the example servers as real subprocesses (slow JIT
# startup), so they run locally by default and are skipped on CI. Force either
# way with MCP_TEST_E2E. GitHub Actions sets CI=true, which Pkg.test inherits.
const ON_CI   = get(ENV, "CI", "false") == "true"
const RUN_E2E = get(ENV, "MCP_TEST_E2E", ON_CI ? "false" : "true") == "true"

# A logger that hands every message to a function and does not swallow what that
# function throws (the Skills registration tests use it to act in mid-registration)
struct CallbackLogger <: Logging.AbstractLogger
    f::Function
end
Logging.min_enabled_level(::CallbackLogger) = Logging.Warn
Logging.shouldlog(::CallbackLogger, args...) = true
Logging.catch_exceptions(::CallbackLogger) = false
Logging.handle_message(logger::CallbackLogger, level, message, args...; kwargs...) = logger.f(string(message))

# A token check that fails with an exception instead of a refusal (the HTTP
# transport tests use it for a request whose handler throws before it answers)
struct ThrowingValidator <: ModelContextProtocol.TokenValidator end
ModelContextProtocol.validate_token(::ThrowingValidator, token::AbstractString,
                                    config::ModelContextProtocol.OAuthConfig) = error("the token check failed")

@testset "ModelContextProtocol.jl" begin
    include("core/types.jl")
    include("core/server.jl")
    include("features/tools.jl") 
    include("features/resources.jl")
    include("features/prompts.jl")
    include("features/auto_register.jl")
    include("features/test_tasks.jl")
    include("features/test_subscriptions.jl")
    include("features/test_skills.jl")
    include("protocol/jsonrpc.jl")
    include("protocol/handlers.jl")
    include("protocol/parameters.jl")
    include("protocol/test_versioning.jl")
    include("protocol/test_modern.jl")
    include("protocol/test_mrtr.jl")
    include("protocol/test_tasks_extension.jl")
    include("protocol/test_completion.jl")
    include("protocol/test_param_headers.jl")
    include("protocol/test_review_defects.jl")
    include("protocol/test_review_defects_2.jl")
    include("protocol/test_failures_and_secrets.jl")
    include("protocol/test_calls_and_results.jl")
    include("protocol/test_handler_values.jl")
    include("protocol/test_message_routes.jl")
    include("utils/serialization.jl")
    include("utils/logging.jl")
    include("transports/test_stdio.jl")
    include("transports/test_http.jl")
    include("transports/test_streamable_http.jl")
    include("transports/test_http_sessions.jl")
    include("integration/full_server.jl")
    include("auth/test_auth.jl")
    include("auth/test_identity_services.jl")
    include("auth/test_identity_and_scopes.jl")

    if RUN_E2E
        include("e2e/test_protocol_e2e.jl")
        include("e2e/test_wire_conformance.jl")
    else
        @info "Skipping E2E protocol tests (local-only; set MCP_TEST_E2E=true to run, e.g. in the nightly CI job)"
    end
end
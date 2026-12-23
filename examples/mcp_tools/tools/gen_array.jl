# Define a tool 

using JSON


function gen_2d_array(name::String, sz::Int)
    arr = zeros(sz, sz)
    Main.storage[name] = arr
    return Dict("status" => "success", "message" => "Array created", "name" => name)
end

julia_gen_array = MCPTool(
    name="gen_2d_array",
    description="Generate a 2D array of Float64",
    parameters=[
        ToolParameter(
            name="name",
            type="string",
            description="The name of the array to store in the workspace",
            required=true
        ),
        ToolParameter(
            name="size",
            type="integer",
            description="The size of the array (size x size)",
            required=true
        )
    ],
    handler = params -> begin
        # Both are given and of the declared types: a call that is not never gets here
        result = gen_2d_array(params["name"], params["size"])
        TextContent(
            type = "text",
            text = JSON.json(result)
        )
    end
    
)


using System.Text.Json;
using System.Text.Json.Serialization;

namespace McpServer.Mcp;

/// <summary>
/// MCP JSON-RPC 2.0 序列化辅助。
/// </summary>
public static class McpJsonRpc
{
    private static readonly JsonSerializerOptions Options = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull
    };

    /// <summary>反序列化 JSON-RPC 请求</summary>
    public static JsonRpcRequest? DeserializeRequest(string json)
    {
        try
        {
            return JsonSerializer.Deserialize<JsonRpcRequest>(json, Options);
        }
        catch
        {
            return null;
        }
    }

    /// <summary>序列化 JSON-RPC 响应</summary>
    public static string SerializeResponse(JsonRpcResponse response)
        => JsonSerializer.Serialize(response, Options);

    /// <summary>创建错误响应</summary>
    public static string ErrorResponse(object? id, int code, string message)
        => SerializeResponse(new JsonRpcResponse
        {
            Id = id,
            Error = new JsonRpcError { Code = code, Message = message }
        });

    /// <summary>创建成功响应</summary>
    public static string SuccessResponse(object? id, object? result)
        => SerializeResponse(new JsonRpcResponse
        {
            Id = id,
            Result = result
        });
}

public class JsonRpcRequest
{
    [JsonPropertyName("jsonrpc")]
    public string JsonRpc { get; set; } = "2.0";

    [JsonPropertyName("id")]
    public object? Id { get; set; }

    [JsonPropertyName("method")]
    public string Method { get; set; } = string.Empty;

    [JsonPropertyName("params")]
    public JsonElement? Params { get; set; }
}

public class JsonRpcResponse
{
    [JsonPropertyName("jsonrpc")]
    public string JsonRpc { get; set; } = "2.0";

    [JsonPropertyName("id")]
    public object? Id { get; set; }

    [JsonPropertyName("result")]
    public object? Result { get; set; }

    [JsonPropertyName("error")]
    public JsonRpcError? Error { get; set; }

    /// <summary>是否为通知（无 id）</summary>
    [JsonIgnore]
    public bool IsNotification => Id == null;
}

public class JsonRpcError
{
    [JsonPropertyName("code")]
    public int Code { get; set; }

    [JsonPropertyName("message")]
    public string Message { get; set; } = string.Empty;
}

/// <summary>
/// JSON-RPC 标准错误码
/// </summary>
public static class JsonRpcErrorCodes
{
    public const int ParseError = -32700;
    public const int InvalidRequest = -32600;
    public const int MethodNotFound = -32601;
    public const int InvalidParams = -32602;
    public const int InternalError = -32603;
}

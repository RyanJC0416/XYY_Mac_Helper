using System.Text.Json;

namespace McpServer.Shared;

/// <summary>
/// 与 Unity Editor 共享的桥接协议模型（Agent Server 侧镜像）。
/// 结构与 Runtime/Core/McpMessage.cs 保持一致。
/// </summary>
public sealed class McpBridgeMessage
{
    public string Type { get; set; } = string.Empty;
    public string? RequestId { get; set; }
    public string? SessionId { get; set; }
    public int RegistrationVersion { get; set; }
    public string? AssemblyHash { get; set; }
    public JsonElement? Payload { get; set; }
    public string? Error { get; set; }
    public string? Token { get; set; }

    public const string TypeHello = "hello";
    public const string TypeRegister = "register";
    public const string TypeToolCall = "tool_call";
    public const string TypeToolResult = "tool_result";
    public const string TypeResourceRead = "resource_read";
    public const string TypeResourceResult = "resource_result";
    public const string TypeDomainReloading = "domain_reloading";
    public const string TypePing = "ping";
    public const string TypePong = "pong";
    public const string TypeQuit = "quit";
    public const string TypeError = "error";

    public static McpBridgeMessage Create(string type, string? requestId = null, string? sessionId = null)
        => new() { Type = type, RequestId = requestId, SessionId = sessionId };

    private static readonly JsonSerializerOptions _options = new()
    {
        PropertyNameCaseInsensitive = true
    };

    public static McpBridgeMessage? Deserialize(string json)
        => JsonSerializer.Deserialize<McpBridgeMessage>(json, _options);

    public string Serialize() => JsonSerializer.Serialize(this);
}

/// <summary>
/// Tool 元数据，由 Unity 注册时发送。
/// </summary>
public sealed class ToolRegistration
{
    public string Name { get; set; } = string.Empty;
    public string Description { get; set; } = string.Empty;
    public string? InputSchema { get; set; }  // JSON Schema string
    public string Group { get; set; } = "core";
    public bool DefaultEnabled { get; set; } = true;
    public bool Idempotent { get; set; }
    public bool CanQueueDuringReload { get; set; }
    public string RiskLevel { get; set; } = "ReadOnly";
}

/// <summary>
/// Resource 元数据，由 Unity 注册时发送。
/// </summary>
public sealed class ResourceRegistration
{
    public string Uri { get; set; } = string.Empty;
    public string Description { get; set; } = string.Empty;
    public string? MimeType { get; set; }
}

/// <summary>
/// Unity 注册消息的 payload：包含完整的 Tool 和 Resource 列表。
/// </summary>
public sealed class RegistrationPayload
{
    public List<ToolRegistration> Tools { get; set; } = new();
    public List<ResourceRegistration> Resources { get; set; } = new();
}

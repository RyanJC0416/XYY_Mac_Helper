using System.Text.Json;
using System.Text.Json.Nodes;
using McpServer.Bridge;
using McpServer.Shared;

namespace McpServer.Mcp;

/// <summary>
/// MCP Host 请求处理器（XYY_Mac_Helper AI-Enhanced 版）。
/// 支持单层 JSON 自动解包、服务端虚拟 batch_execute、Streamable HTTP instructions 注入。
/// </summary>
public sealed class McpHostHandler
{
    public const string ServerName = "unity-mcp-proxy";
    public const string ServerVersion = "0.3.0-mac-ai";

    private const string VirtualBatchToolName = "batch_execute";
    private const int MaxBatchSteps = 20;

    private const string MacAiInstructions =
        "ProjectXYY Unity MCP (macOS AI-enhanced bridge). " +
        "Tips: (1) Prefer mcp_verify_refresh to refresh assets + wait idle + fetch ONLY new console errors in one call; " +
        "(2) On macOS Unity 2022.3, avoid compile='request' right after exiting Play Mode to prevent UnloadDomain freeze; " +
        "(3) Prefer bt_outline_compact over bt_tree/bt_branch for concise token-saving tree inspection; " +
        "(4) Use timeline_patch + timeline_export for safe Timeline editing and official TimeAction export; " +
        "(5) Use batch_execute to combine multiple sequential tool calls in one roundtrip.";

    private readonly ToolRegistry _toolRegistry;
    private readonly ResourceRegistry _resourceRegistry;
    private readonly UnityBridge _unityBridge;
    private readonly SessionStateManager _sessionState;

    public McpHostHandler(ToolRegistry toolRegistry, ResourceRegistry resourceRegistry,
        UnityBridge unityBridge, SessionStateManager sessionState)
    {
        _toolRegistry = toolRegistry;
        _resourceRegistry = resourceRegistry;
        _unityBridge = unityBridge;
        _sessionState = sessionState;
    }

    public async Task RunAsync(CancellationToken ct = default)
    {
        Log("MCP Host handler started, waiting for input on stdin...");

        var stdin = Console.OpenStandardInput();
        var stdout = Console.OpenStandardOutput();
        using var reader = new StreamReader(stdin);
        using var writer = new StreamWriter(stdout) { AutoFlush = true };

        await writer.WriteLineAsync();
        await writer.FlushAsync();

        while (!ct.IsCancellationRequested)
        {
            string? line;
            try
            {
                line = await reader.ReadLineAsync(ct);
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested)
            {
                break;
            }

            if (line == null)
            {
                try { await Task.Delay(1000, ct); }
                catch (OperationCanceledException) { break; }
                continue;
            }
            if (string.IsNullOrWhiteSpace(line)) continue;

            var response = await HandleRequestAsync(line, ct);

            if (!string.IsNullOrEmpty(response))
            {
                await writer.WriteLineAsync(response);
                await writer.FlushAsync();
            }
        }
    }

    public async Task<string?> HandleSingleRequestAsync(string json, CancellationToken ct = default)
    {
        return await HandleRequestAsync(json, ct);
    }

    private async Task<string?> HandleRequestAsync(string json, CancellationToken ct)
    {
        var request = McpJsonRpc.DeserializeRequest(json);
        if (request == null)
        {
            Log("Failed to parse JSON-RPC request");
            return McpJsonRpc.ErrorResponse(null,
                JsonRpcErrorCodes.ParseError, "Failed to parse JSON-RPC request");
        }

        Log($"MCP request: method={request.Method}, id={request.Id}");
        return request.Method switch
        {
            "initialize" => HandleInitialize(request),
            "ping" => McpJsonRpc.SuccessResponse(request.Id, new { }),
            "notifications/initialized" => null,
            "notifications/cancelled" => HandleCancelled(request),
            "tools/list" => HandleToolsList(request),
            "tools/call" => await HandleToolsCallAsync(request, ct),
            "resources/list" => HandleResourcesList(request),
            "resources/read" => await HandleResourcesReadAsync(request, ct),
            _ => McpJsonRpc.ErrorResponse(request.Id,
                JsonRpcErrorCodes.MethodNotFound, $"Method not found: {request.Method}")
        };
    }

    private string HandleInitialize(JsonRpcRequest request)
    {
        var requestedVersion = "2024-11-05";
        if (request.Params.HasValue &&
            request.Params.Value.TryGetProperty("protocolVersion", out var pv) &&
            pv.ValueKind == JsonValueKind.String &&
            !string.IsNullOrWhiteSpace(pv.GetString()))
        {
            var s = pv.GetString()!;
            if (s is "2024-11-05" or "2025-03-26" or "2025-06-18")
                requestedVersion = s;
        }

        var result = new
        {
            protocolVersion = requestedVersion,
            capabilities = new
            {
                tools = new { listChanged = true },
                resources = new { listChanged = true }
            },
            serverInfo = new
            {
                name = ServerName,
                version = ServerVersion
            },
            instructions = MacAiInstructions
        };
        return McpJsonRpc.SuccessResponse(request.Id, result);
    }

    private string? HandleCancelled(JsonRpcRequest request)
    {
        if (request.Params.HasValue &&
            request.Params.Value.TryGetProperty("requestId", out var rid))
        {
            Log($"Request cancelled: {rid}");
        }
        return null;
    }

    public void TrySendListChangedNotifications(StreamWriter writer)
    {
        var (toolsChanged, resourcesChanged) = _sessionState.ConsumeChanges();

        if (toolsChanged)
        {
            var notification = new { jsonrpc = "2.0", method = "notifications/tools/list_changed" };
            writer.WriteLine(JsonSerializer.Serialize(notification));
            writer.Flush();
            Log("Sent tools/list_changed notification");
        }

        if (resourcesChanged)
        {
            var notification = new { jsonrpc = "2.0", method = "notifications/resources/list_changed" };
            writer.WriteLine(JsonSerializer.Serialize(notification));
            writer.Flush();
            Log("Sent resources/list_changed notification");
        }
    }

    private string HandleToolsList(JsonRpcRequest request)
    {
        var tools = new List<object>();

        foreach (var t in _toolRegistry.GetAll().OrderBy(x => x.Name, StringComparer.Ordinal))
        {
            tools.Add(new
            {
                name = t.Name,
                description = t.Description,
                inputSchema = t.InputSchema != null
                    ? JsonSerializer.Deserialize<object>(t.InputSchema)
                    : new { type = "object", properties = new { } }
            });
        }

        // Virtual server-side batch tool (always available, zero Unity roundtrip overhead per step)
        if (!_toolRegistry.Exists(VirtualBatchToolName))
        {
            tools.Add(new
            {
                name = VirtualBatchToolName,
                description = "Execute up to 20 sequential Unity MCP tool calls in one roundtrip (e.g. refresh_unity -> editor_state -> read_console). Each step is { \"tool\": \"<name>\", \"arguments\": { ... } }. Set stop_on_error=true (default) to abort on first failing step.",
                inputSchema = new
                {
                    type = "object",
                    properties = new
                    {
                        steps = new
                        {
                            type = "array",
                            description = "Ordered list of tool calls to execute (max 20).",
                            items = new
                            {
                                type = "object",
                                properties = new
                                {
                                    tool = new { type = "string", description = "Target Unity MCP tool name." },
                                    arguments = new { type = "object", description = "Arguments object for that tool." }
                                },
                                required = new[] { "tool" }
                            }
                        },
                        stop_on_error = new
                        {
                            type = "boolean",
                            description = "Stop executing remaining steps if any step returns an error (default true).",
                            @default = true
                        }
                    },
                    required = new[] { "steps" }
                }
            });
        }

        return McpJsonRpc.SuccessResponse(request.Id, new { tools });
    }

    private async Task<string> HandleToolsCallAsync(JsonRpcRequest request, CancellationToken ct)
    {
        var toolName = request.Params?.TryGetProperty("name", out var nameProp) == true
            ? (nameProp.GetString() ?? string.Empty)
            : string.Empty;
        var arguments = request.Params?.TryGetProperty("arguments", out var rawArgs) == true
            ? (JsonElement?)rawArgs
            : null;

        if (string.Equals(toolName, VirtualBatchToolName, StringComparison.OrdinalIgnoreCase))
            return await HandleBatchExecuteAsync(request.Id, arguments, ct);

        var (text, isError) = await ExecuteUnityToolAsync(toolName, arguments, ct);
        return McpJsonRpc.SuccessResponse(request.Id, new
        {
            content = new[] { new { type = "text", text } },
            isError = isError ? (bool?)true : null
        });
    }

    private async Task<string> HandleBatchExecuteAsync(object? requestId, JsonElement? arguments, CancellationToken ct)
    {
        if (!arguments.HasValue ||
            arguments.Value.ValueKind != JsonValueKind.Object ||
            !arguments.Value.TryGetProperty("steps", out var stepsProp) ||
            stepsProp.ValueKind != JsonValueKind.Array)
        {
            var errJson = JsonSerializer.Serialize(new
            {
                ok = false,
                code = "INVALID_ARGUMENT",
                message = "batch_execute requires 'steps' array: [{\"tool\": \"editor_state\", \"arguments\": {}}]."
            });
            return McpJsonRpc.SuccessResponse(requestId, new
            {
                content = new[] { new { type = "text", text = errJson } },
                isError = true
            });
        }

        var stopOnError = GetBoolArgument(arguments, "stop_on_error", true);
        var stepList = stepsProp.EnumerateArray().ToList();
        if (stepList.Count == 0 || stepList.Count > MaxBatchSteps)
        {
            var errJson = JsonSerializer.Serialize(new
            {
                ok = false,
                code = "INVALID_ARGUMENT",
                message = $"batch_execute supports 1..{MaxBatchSteps} steps (got {stepList.Count})."
            });
            return McpJsonRpc.SuccessResponse(requestId, new
            {
                content = new[] { new { type = "text", text = errJson } },
                isError = true
            });
        }

        var results = new List<object>(stepList.Count);
        var allOk = true;
        var idx = 0;

        foreach (var step in stepList)
        {
            ct.ThrowIfCancellationRequested();
            var stepTool = step.ValueKind == JsonValueKind.Object && step.TryGetProperty("tool", out var tProp)
                ? (tProp.GetString() ?? string.Empty)
                : string.Empty;
            JsonElement? stepArgs = step.ValueKind == JsonValueKind.Object && step.TryGetProperty("arguments", out var aProp)
                ? aProp
                : null;

            if (string.IsNullOrWhiteSpace(stepTool) ||
                string.Equals(stepTool, VirtualBatchToolName, StringComparison.OrdinalIgnoreCase))
            {
                allOk = false;
                results.Add(new { index = idx, tool = stepTool, ok = false, error = "Invalid or recursive tool name in batch_execute." });
                if (stopOnError) break;
                idx++;
                continue;
            }

            var (text, isError) = await ExecuteUnityToolAsync(stepTool, stepArgs, ct);
            object? parsedPayload = TryParseJsonObject(text) ?? (object)text;
            var stepOk = !isError && !IsSemanticFailure(parsedPayload);
            if (!stepOk) allOk = false;

            results.Add(new { index = idx, tool = stepTool, ok = stepOk, result = parsedPayload });
            idx++;
            if (!stepOk && stopOnError) break;
        }

        var batchPayload = JsonSerializer.Serialize(new
        {
            ok = allOk,
            completed = results.Count,
            total = stepList.Count,
            results
        });

        return McpJsonRpc.SuccessResponse(requestId, new
        {
            content = new[] { new { type = "text", text = batchPayload } },
            isError = !allOk ? (bool?)true : null
        });
    }

    private async Task<(string text, bool isError)> ExecuteUnityToolAsync(
        string toolName,
        JsonElement? arguments,
        CancellationToken ct)
    {
        if (!_sessionState.CanForward)
        {
            return (
                "Unity Editor is not connected. Please ensure Unity is running and the MCP Integration panel shows Connected (or run XYY_Mac_Helper -> Unity MCP ensure).",
                true);
        }

        if (!_toolRegistry.Exists(toolName))
        {
            var suggestions = _toolRegistry.GetAll()
                .Select(t => t.Name)
                .Where(n => n.Contains(toolName, StringComparison.OrdinalIgnoreCase) ||
                            toolName.Contains(n, StringComparison.OrdinalIgnoreCase))
                .Take(5)
                .ToArray();
            var hint = suggestions.Length > 0 ? $" Similar tools: {string.Join(", ", suggestions)}." : string.Empty;
            return ($"Tool not found: {toolName}.{hint}", true);
        }

        try
        {
            var shouldBlockRefresh = IsBlockingRefreshCall(toolName, arguments);
            var registrationVersionBeforeCall = _sessionState.RegistrationVersion;
            var refreshStartedAtUtc = DateTime.UtcNow;
            var compileRequested = IsCompileRequest(arguments);
            var forwardedArguments = shouldBlockRefresh
                ? BuildNonBlockingRefreshArguments(arguments)
                : arguments;

            var result = await _unityBridge.SendToolCallAsync(toolName, forwardedArguments,
                Guid.NewGuid().ToString("N"), ct);

            if (shouldBlockRefresh && string.IsNullOrEmpty(result.Error))
            {
                var timeoutSeconds = GetIntArgument(arguments, "timeout_seconds", 60);
                await WaitForUnityReadyAfterRefreshAsync(
                    timeoutSeconds,
                    registrationVersionBeforeCall,
                    refreshStartedAtUtc,
                    compileRequested,
                    ct);
            }

            if (!string.IsNullOrEmpty(result.Error))
                return (result.Error, true);

            return UnwrapOuterMcpResultPayload(result.Payload);
        }
        catch (Exception ex)
        {
            return ($"Error executing tool '{toolName}': {ex.Message}", true);
        }
    }

    /// <summary>
    /// 消除 Unity 侧 McpResult 的双层 JSON 字符串套娃：
    /// 输入 {"success":true,"content":"{\"success\":true,\"data\":{...}}","contentType":"application/json"}
    /// 直接解包返回内层干净单层 JSON，省去 ~25-35% 转义 Token。
    /// </summary>
    private static (string text, bool isError) UnwrapOuterMcpResultPayload(JsonElement? payload)
    {
        if (!payload.HasValue)
            return ("{}", false);

        var root = payload.Value;
        if (root.ValueKind == JsonValueKind.Object)
        {
            var outerSuccess = !root.TryGetProperty("success", out var sp) || sp.ValueKind != JsonValueKind.False;
            if (!outerSuccess)
            {
                var errMsg = root.TryGetProperty("error", out var ep) && ep.ValueKind == JsonValueKind.String
                    ? ep.GetString()
                    : root.GetRawText();
                return (errMsg ?? root.GetRawText(), true);
            }

            if (root.TryGetProperty("content", out var contentProp) &&
                contentProp.ValueKind == JsonValueKind.String)
            {
                var innerText = contentProp.GetString();
                if (!string.IsNullOrWhiteSpace(innerText))
                {
                    var trimmed = innerText.Trim();
                    if ((trimmed.StartsWith('{') && trimmed.EndsWith('}')) ||
                        (trimmed.StartsWith('[') && trimmed.EndsWith(']')))
                    {
                        try
                        {
                            using var _ = JsonDocument.Parse(trimmed);
                            return (trimmed, false);
                        }
                        catch { }
                    }
                    // Plain text McpResult
                    if (root.TryGetProperty("contentType", out var ctProp) &&
                        ctProp.ValueKind == JsonValueKind.String &&
                        string.Equals(ctProp.GetString(), "text/plain", StringComparison.OrdinalIgnoreCase))
                    {
                        return (innerText, false);
                    }
                }
            }
        }

        return (root.GetRawText(), false);
    }

    private static JsonNode? TryParseJsonObject(string text)
    {
        if (string.IsNullOrWhiteSpace(text)) return null;
        var trimmed = text.Trim();
        if (!trimmed.StartsWith('{') && !trimmed.StartsWith('[')) return null;
        try { return JsonNode.Parse(trimmed); }
        catch { return null; }
    }

    private static bool IsSemanticFailure(object? parsed)
    {
        if (parsed is JsonObject obj)
        {
            if (obj.TryGetPropertyValue("success", out var s) && s?.GetValueKind() == JsonValueKind.False)
                return true;
            if (obj.TryGetPropertyValue("ok", out var o) && o?.GetValueKind() == JsonValueKind.False)
                return true;
        }
        return false;
    }

    private static bool IsBlockingRefreshCall(string toolName, JsonElement? arguments)
    {
        if (!string.Equals(toolName, "refresh_unity", StringComparison.OrdinalIgnoreCase))
            return false;

        return GetBoolArgument(arguments, "wait_for_ready", true);
    }

    private static JsonElement? BuildNonBlockingRefreshArguments(JsonElement? arguments)
    {
        JsonObject obj;
        if (arguments.HasValue && arguments.Value.ValueKind == JsonValueKind.Object)
        {
            obj = JsonNode.Parse(arguments.Value.GetRawText())?.AsObject() ?? new JsonObject();
        }
        else
        {
            obj = new JsonObject();
        }

        obj["wait_for_ready"] = false;
        return JsonSerializer.SerializeToElement(obj);
    }

    private static bool IsCompileRequest(JsonElement? arguments)
    {
        if (!arguments.HasValue || arguments.Value.ValueKind != JsonValueKind.Object)
            return false;

        if (!arguments.Value.TryGetProperty("compile", out var value))
            return false;

        return value.ValueKind == JsonValueKind.String &&
               string.Equals(value.GetString(), "request", StringComparison.OrdinalIgnoreCase);
    }

    private static bool GetBoolArgument(JsonElement? arguments, string name, bool defaultValue)
    {
        if (!arguments.HasValue || arguments.Value.ValueKind != JsonValueKind.Object)
            return defaultValue;

        if (!arguments.Value.TryGetProperty(name, out var value))
            return defaultValue;

        return value.ValueKind switch
        {
            JsonValueKind.True => true,
            JsonValueKind.False => false,
            JsonValueKind.String when bool.TryParse(value.GetString(), out var parsed) => parsed,
            _ => defaultValue
        };
    }

    private static int GetIntArgument(JsonElement? arguments, string name, int defaultValue)
    {
        if (!arguments.HasValue || arguments.Value.ValueKind != JsonValueKind.Object)
            return defaultValue;

        if (!arguments.Value.TryGetProperty(name, out var value))
            return defaultValue;

        return value.ValueKind switch
        {
            JsonValueKind.Number when value.TryGetInt32(out var parsed) => parsed,
            JsonValueKind.String when int.TryParse(value.GetString(), out var parsed) => parsed,
            _ => defaultValue
        };
    }

    private async Task WaitForUnityReadyAfterRefreshAsync(
        int timeoutSeconds,
        int registrationVersionBeforeCall,
        DateTime refreshStartedAtUtc,
        bool compileRequested,
        CancellationToken ct)
    {
        var deadline = DateTime.UtcNow.AddSeconds(Math.Clamp(timeoutSeconds, 1, 300));
        var minWaitUntil = refreshStartedAtUtc.AddMilliseconds(1500);
        var observedReload = false;
        var observedEditorBusy = false;
        var readySamples = 0;

        while (DateTime.UtcNow < deadline)
        {
            ct.ThrowIfCancellationRequested();

            var state = _sessionState.State;
            if (state == SessionState.Reloading || state == SessionState.Disconnected)
            {
                observedReload = true;
                readySamples = 0;
            }
            else if (state == SessionState.Connected)
            {
                var hasFreshRegistration = _sessionState.RegistrationVersion > registrationVersionBeforeCall ||
                                           _sessionState.LastRegisteredAtUtc > refreshStartedAtUtc;

                if (observedReload)
                {
                    if (hasFreshRegistration && await IsUnityEditorReadyAsync(ct))
                    {
                        readySamples++;
                        if (readySamples >= 2)
                            return;
                    }
                    else
                    {
                        readySamples = 0;
                    }
                }
                else
                {
                    var editorState = await GetUnityEditorStateAsync(ct);
                    if (editorState.IsBusy)
                        observedEditorBusy = true;

                    var canCompleteWithoutReload = editorState.Ready &&
                                                   (!compileRequested || observedEditorBusy) &&
                                                   DateTime.UtcNow >= minWaitUntil;

                    if (canCompleteWithoutReload)
                    {
                        readySamples++;
                        if (readySamples >= 2)
                            return;
                    }
                    else
                    {
                        readySamples = 0;
                    }
                }
            }
            else
            {
                readySamples = 0;
            }

            await Task.Delay(100, ct);
        }

        throw new TimeoutException("Unity did not become ready after refresh/domain reload in time.");
    }

    private async Task<bool> IsUnityEditorReadyAsync(CancellationToken ct)
    {
        return (await GetUnityEditorStateAsync(ct)).Ready;
    }

    private async Task<EditorStateSnapshot> GetUnityEditorStateAsync(CancellationToken ct)
    {
        if (!_toolRegistry.Exists("editor_state"))
            return new EditorStateSnapshot(_sessionState.State == SessionState.Connected, false);

        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(2));
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(ct, timeout.Token);

        try
        {
            var result = await _unityBridge.SendToolCallAsync(
                "editor_state",
                null,
                Guid.NewGuid().ToString("N"),
                linked.Token);

            if (!string.IsNullOrEmpty(result.Error) || result.Payload == null)
                return new EditorStateSnapshot(false, false);

            var payload = result.Payload.Value;
            if (payload.TryGetProperty("success", out var success) &&
                success.ValueKind == JsonValueKind.False)
                return new EditorStateSnapshot(false, false);

            if (!payload.TryGetProperty("content", out var content) ||
                content.ValueKind != JsonValueKind.String)
                return new EditorStateSnapshot(false, false);

            using var stateDoc = JsonDocument.Parse(content.GetString() ?? "{}");
            var stateRoot = UnwrapToolContentEnvelope(stateDoc.RootElement);
            var ready = stateRoot.TryGetProperty("ready_for_tools", out var readyProp) &&
                        readyProp.ValueKind == JsonValueKind.True;
            var isCompiling = stateRoot.TryGetProperty("is_compiling", out var compilingProp) &&
                              compilingProp.ValueKind == JsonValueKind.True;
            var isUpdating = stateRoot.TryGetProperty("is_updating", out var updatingProp) &&
                             updatingProp.ValueKind == JsonValueKind.True;
            var isPlaymodeChanging = stateRoot.TryGetProperty("is_playing_or_will_change_playmode", out var playmodeProp) &&
                                     playmodeProp.ValueKind == JsonValueKind.True;

            return new EditorStateSnapshot(ready, isCompiling || isUpdating || isPlaymodeChanging);
        }
        catch
        {
            return new EditorStateSnapshot(false, false);
        }
    }

    private static JsonElement UnwrapToolContentEnvelope(JsonElement root)
    {
        if (root.ValueKind == JsonValueKind.Object &&
            root.TryGetProperty("data", out var data) &&
            data.ValueKind == JsonValueKind.Object)
        {
            return data;
        }

        return root;
    }

    private readonly record struct EditorStateSnapshot(bool Ready, bool IsBusy);

    private string HandleResourcesList(JsonRpcRequest request)
    {
        var resources = _resourceRegistry.GetAll().Select(r => new
        {
            uri = r.Uri,
            name = r.Uri,
            description = r.Description,
            mimeType = r.MimeType ?? "text/plain"
        }).ToList();

        return McpJsonRpc.SuccessResponse(request.Id, new { resources });
    }

    private async Task<string> HandleResourcesReadAsync(JsonRpcRequest request, CancellationToken ct)
    {
        if (!_sessionState.CanForward)
        {
            return McpJsonRpc.SuccessResponse(request.Id, new
            {
                contents = new[] { new { uri = "", text = "Unity Editor is not connected.", mimeType = "text/plain" } }
            });
        }

        var uri = request.Params?.GetProperty("uri").GetString() ?? string.Empty;

        if (!_resourceRegistry.Exists(uri))
        {
            return McpJsonRpc.SuccessResponse(request.Id, new
            {
                contents = new[] { new { uri, text = $"Resource not found: {uri}", mimeType = "text/plain" } }
            });
        }

        try
        {
            var result = await _unityBridge.SendResourceReadAsync(uri,
                Guid.NewGuid().ToString("N"), ct);

            return McpJsonRpc.SuccessResponse(request.Id, new
            {
                contents = new[] { new { uri, text = result.Payload?.GetRawText() ?? "", mimeType = "text/plain" } }
            });
        }
        catch (Exception ex)
        {
            return McpJsonRpc.SuccessResponse(request.Id, new
            {
                contents = new[] { new { uri, text = $"Error reading resource: {ex.Message}", mimeType = "text/plain" } }
            });
        }
    }

    private static void Log(string message)
        => Console.Error.WriteLine($"[McpHostHandler] {DateTime.Now:HH:mm:ss} {message}");
}

using System.Collections.Concurrent;
using System.Net;
using System.Text;
using System.Text.Json;
using System.Threading.Channels;
using McpServer.Bridge;

namespace McpServer.Mcp;

public sealed class HttpHostHandler
{
    private readonly McpHostHandler _handler;
    private readonly ToolRegistry _toolRegistry;
    private readonly SessionStateManager _sessionState;
    private readonly int _bridgePort;
    private readonly int _port;
    private readonly Action? _shutdownRequested;
    private readonly ConcurrentDictionary<string, Channel<string>> _sseClients = new();
    private readonly string _httpSessionId = Guid.NewGuid().ToString("N");
    private HttpListener? _listener;

    public HttpHostHandler(
        McpHostHandler handler,
        ToolRegistry toolRegistry,
        SessionStateManager sessionState,
        int bridgePort,
        int port = 7124,
        Action? shutdownRequested = null)
    {
        _handler = handler;
        _toolRegistry = toolRegistry;
        _sessionState = sessionState;
        _bridgePort = bridgePort;
        _port = port;
        _shutdownRequested = shutdownRequested;
    }

    public void Start(CancellationToken ct = default)
    {
        _listener = new HttpListener();
        _listener.Prefixes.Add($"http://127.0.0.1:{_port}/");
        _listener.Start();
        _ = Task.Run(() => AcceptLoopAsync(ct), ct);
    }

    public void Stop() => _listener?.Stop();

    /// <summary>向所有已连接的 SSE/Streamable-HTTP 客户端广播 JSON-RPC 通知（如 notifications/tools/list_changed）。</summary>
    public void BroadcastNotification(string method, object? @params = null)
    {
        if (_sseClients.IsEmpty)
            return;

        string payload;
        if (@params == null)
            payload = JsonSerializer.Serialize(new { jsonrpc = "2.0", method });
        else
            payload = JsonSerializer.Serialize(new { jsonrpc = "2.0", method, @params });

        foreach (var kv in _sseClients)
            kv.Value.Writer.TryWrite(payload);
    }

    private async Task AcceptLoopAsync(CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            try
            {
                var ctx = await _listener!.GetContextAsync().WaitAsync(ct);
                if (!IsAllowedOrigin(ctx.Request))
                {
                    HandleForbidden(ctx);
                    continue;
                }

                var path = (ctx.Request.Url?.AbsolutePath ?? "/").TrimEnd('/');
                if (string.IsNullOrEmpty(path)) path = "/";
                var method = ctx.Request.HttpMethod;

                if (string.Equals(path, "/shutdown", StringComparison.OrdinalIgnoreCase) &&
                    string.Equals(method, "POST", StringComparison.OrdinalIgnoreCase))
                {
                    _ = HandleShutdownAsync(ctx);
                    continue;
                }

                if (string.Equals(path, "/health", StringComparison.OrdinalIgnoreCase) &&
                    string.Equals(method, "GET", StringComparison.OrdinalIgnoreCase))
                {
                    _ = HandleHealthAsync(ctx);
                    continue;
                }

                if (string.Equals(method, "GET", StringComparison.OrdinalIgnoreCase))
                {
                    var isLegacySse = !string.Equals(path, "/mcp", StringComparison.OrdinalIgnoreCase);
                    _ = HandleSseAsync(ctx, isLegacySse, ct);
                }
                else if (string.Equals(method, "POST", StringComparison.OrdinalIgnoreCase))
                {
                    _ = HandlePostAsync(ctx, ct);
                }
                else if (string.Equals(method, "DELETE", StringComparison.OrdinalIgnoreCase) &&
                         string.Equals(path, "/mcp", StringComparison.OrdinalIgnoreCase))
                {
                    HandleDeleteSession(ctx);
                }
                else
                {
                    HandleMethodNotAllowed(ctx, "GET, POST, DELETE");
                }
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested) { break; }
            catch (Exception) { if (!ct.IsCancellationRequested) await Task.Delay(1000, ct); }
        }
    }

    private static bool IsAllowedOrigin(HttpListenerRequest request)
    {
        var origin = request.Headers["Origin"];
        if (string.IsNullOrWhiteSpace(origin))
            return true;

        return Uri.TryCreate(origin, UriKind.Absolute, out var originUri) && originUri.IsLoopback;
    }

    private static void HandleForbidden(HttpListenerContext ctx)
    {
        try
        {
            ctx.Response.StatusCode = (int)HttpStatusCode.Forbidden;
            ctx.Response.ContentLength64 = 0;
            ctx.Response.Close();
        }
        catch
        {
            try { ctx.Response.Close(); } catch { }
        }
    }

    private static void HandleMethodNotAllowed(HttpListenerContext ctx, string allowedMethods)
    {
        try
        {
            ctx.Response.StatusCode = (int)HttpStatusCode.MethodNotAllowed;
            ctx.Response.Headers[HttpResponseHeader.Allow] = allowedMethods;
            ctx.Response.Close();
        }
        catch
        {
            try { ctx.Response.Close(); } catch { }
        }
    }

    private static void HandleDeleteSession(HttpListenerContext ctx)
    {
        try
        {
            ctx.Response.StatusCode = 200;
            ctx.Response.ContentLength64 = 0;
            ctx.Response.Close();
        }
        catch
        {
            try { ctx.Response.Close(); } catch { }
        }
    }

    private async Task HandleHealthAsync(HttpListenerContext ctx)
    {
        var response = ctx.Response;
        try
        {
            var payload = JsonSerializer.Serialize(new
            {
                server_ok = true,
                server_name = McpHostHandler.ServerName,
                server_version = McpHostHandler.ServerVersion,
                unity_connected = _sessionState.CanForward,
                session_state = _sessionState.State.ToString(),
                registration_version = _sessionState.RegistrationVersion,
                tool_count = _toolRegistry.Count + 1, // +1 for virtual batch_execute
                http_port = _port,
                bridge_port = _bridgePort,
                sse_clients = _sseClients.Count,
                pid = Environment.ProcessId
            });
            var buf = Encoding.UTF8.GetBytes(payload);
            response.StatusCode = 200;
            response.ContentType = "application/json; charset=utf-8";
            response.ContentLength64 = buf.Length;
            await response.OutputStream.WriteAsync(buf);
            response.Close();
        }
        catch
        {
            try { response.Close(); } catch { }
        }
    }

    private async Task HandleShutdownAsync(HttpListenerContext ctx)
    {
        var response = ctx.Response;
        try
        {
            var buf = Encoding.UTF8.GetBytes("TZ_UNITY_MCP_SHUTDOWN_OK");
            response.StatusCode = 200;
            response.ContentType = "text/plain";
            response.ContentLength64 = buf.Length;
            await response.OutputStream.WriteAsync(buf);
            response.Close();
        }
        catch
        {
            try { response.Close(); } catch { }
        }

        _ = Task.Run(async () =>
        {
            await Task.Delay(100);
            _shutdownRequested?.Invoke();
        });
    }

    private async Task HandleSseAsync(HttpListenerContext ctx, bool sendLegacyEndpoint, CancellationToken ct)
    {
        var response = ctx.Response;
        response.ContentType = "text/event-stream; charset=utf-8";
        response.Headers["Cache-Control"] = "no-cache";
        response.Headers["Mcp-Session-Id"] = _httpSessionId;
        response.StatusCode = 200;

        var clientId = Guid.NewGuid().ToString("N");
        var channel = Channel.CreateBounded<string>(new BoundedChannelOptions(64)
        {
            FullMode = BoundedChannelFullMode.DropOldest
        });
        _sseClients[clientId] = channel;

        try
        {
            using var writer = new StreamWriter(response.OutputStream, new UTF8Encoding(false)) { AutoFlush = true };

            if (sendLegacyEndpoint)
            {
                await writer.WriteLineAsync("event: endpoint");
                await writer.WriteLineAsync($"data: http://127.0.0.1:{_port}/mcp");
                await writer.WriteLineAsync();
            }
            else
            {
                await writer.WriteLineAsync(": connected");
                await writer.WriteLineAsync();
            }
            await writer.FlushAsync();

            while (!ct.IsCancellationRequested)
            {
                var readTask = channel.Reader.WaitToReadAsync(ct).AsTask();
                var heartbeatTask = Task.Delay(15000, ct);
                var finished = await Task.WhenAny(readTask, heartbeatTask);

                if (finished == readTask)
                {
                    if (!await readTask) break;
                    while (channel.Reader.TryRead(out var msg))
                    {
                        await writer.WriteLineAsync("event: message");
                        await writer.WriteLineAsync($"data: {msg}");
                        await writer.WriteLineAsync();
                    }
                    await writer.FlushAsync();
                }
                else
                {
                    await writer.WriteLineAsync(": heartbeat");
                    await writer.WriteLineAsync();
                    await writer.FlushAsync();
                }
            }
        }
        catch (Exception) { }
        finally
        {
            _sseClients.TryRemove(clientId, out _);
            channel.Writer.TryComplete();
            try { response.Close(); } catch { }
        }
    }

    private async Task HandlePostAsync(HttpListenerContext ctx, CancellationToken ct)
    {
        var response = ctx.Response;
        try
        {
            string body;
            using (var reader = new StreamReader(ctx.Request.InputStream, Encoding.UTF8))
                body = await reader.ReadToEndAsync(ct);

            var jsonRpcResponse = await _handler.HandleSingleRequestAsync(body, ct);
            response.Headers["Mcp-Session-Id"] = _httpSessionId;

            if (!string.IsNullOrEmpty(jsonRpcResponse))
            {
                response.ContentType = "application/json; charset=utf-8";
                response.StatusCode = 200;
                var buf = Encoding.UTF8.GetBytes(jsonRpcResponse);
                response.ContentLength64 = buf.Length;
                await response.OutputStream.WriteAsync(buf, ct);
            }
            else
            {
                response.StatusCode = 202;
                response.ContentLength64 = 0;
            }
        }
        catch (Exception ex)
        {
            try
            {
                response.StatusCode = 500;
                var err = Encoding.UTF8.GetBytes($"{{\"error\":\"{ex.Message.Replace("\"", "\\\"")}\"}}");
                response.ContentType = "application/json";
                response.ContentLength64 = err.Length;
                await response.OutputStream.WriteAsync(err, ct);
            }
            catch { }
        }
        finally
        {
            try { response.Close(); } catch { }
        }
    }
}

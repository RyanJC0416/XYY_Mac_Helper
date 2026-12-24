using System.Collections.Concurrent;
using System.Net;
using System.Net.WebSockets;
using System.Text;
using System.Text.Json;
using McpServer.Mcp;
using McpServer.Shared;

namespace McpServer.Bridge;

/// <summary>
/// WebSocket 服务端，管理 Unity Editor 的连接与消息转发。
/// </summary>
public sealed class UnityBridge
{
    private readonly ToolRegistry _toolRegistry;
    private readonly ResourceRegistry _resourceRegistry;
    private readonly SessionStateManager _sessionState;
    private readonly string _token;
    private readonly int _port;

    private HttpListener? _httpListener;
    private WebSocket? _webSocket;
    private readonly object _connectionLock = new();
    private readonly ConcurrentQueue<McpBridgeMessage> _sendQueue = new();
    private readonly SemaphoreSlim _sendLock = new(1, 1);
    private CancellationTokenSource? _cts;
    private CancellationTokenSource? _connectionCts;
    private int _acceptedConnectionCount;
    private int _activeConnectionId;



    /// <summary>挂起的请求：requestId → TaskCompletionSource</summary>
    private static readonly JsonSerializerOptions CamelCaseOptions = new()
    {
        PropertyNameCaseInsensitive = true
    };

    private readonly ConcurrentDictionary<string, PendingRequest> _pendingRequests = new();

    /// <summary>默认超时时间</summary>
    private static readonly TimeSpan DefaultTimeout = TimeSpan.FromSeconds(120);

    /// <summary>收到 Tool call 请求时触发</summary>
    public event Func<McpBridgeMessage, Task<McpBridgeMessage>>? OnToolCallAsync;

    /// <summary>收到 Resource read 请求时触发</summary>
    public event Func<McpBridgeMessage, Task<McpBridgeMessage>>? OnResourceReadAsync;

    /// <summary>状态变更时触发</summary>
    public event Action<SessionState>? OnStateChanged;

    /// <summary>工具注册表变更时触发（用于 IDE 端 list_changed 通知）</summary>
    public event Action? OnToolsChanged;

    public UnityBridge(ToolRegistry toolRegistry, ResourceRegistry resourceRegistry,
        SessionStateManager sessionState, string token, int port = 7123)
    {
        _toolRegistry = toolRegistry;
        _resourceRegistry = resourceRegistry;
        _sessionState = sessionState;
        _token = token;
        _port = port;
    }

    /// <summary>启动 WebSocket 监听</summary>
    public async Task StartAsync(CancellationToken ct = default)
    {
        _cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        _httpListener = new HttpListener();
        _httpListener.Prefixes.Add($"http://127.0.0.1:{_port}/");
        _httpListener.Start();

        Log($"WebSocket server listening on ws://127.0.0.1:{_port}");

        _ = Task.Run(() => AcceptLoopAsync(_cts.Token), _cts.Token);
        await Task.CompletedTask;
    }

    private async Task AcceptLoopAsync(CancellationToken ct)
    {
        Log("AcceptLoop started");
        while (!ct.IsCancellationRequested)
        {
            try
            {
                var context = await _httpListener!.GetContextAsync().WaitAsync(ct);
                Log($"HTTP context accepted: isWebSocket={context.Request.IsWebSocketRequest}, remote={context.Request.RemoteEndPoint}, currentWsState={GetWebSocketStateText(_webSocket)}, sessionState={_sessionState.State}");

                if (context.Request.IsWebSocketRequest)
                {
                    var connectionId = Interlocked.Increment(ref _acceptedConnectionCount);
                    Log($"AcceptWebSocket starting: connection={connectionId}, currentWsState={GetWebSocketStateText(_webSocket)}, activeConnection={_activeConnectionId}, sessionState={_sessionState.State}");
                    var wsContext = await context.AcceptWebSocketAsync(null);
                    var newWebSocket = wsContext.WebSocket;
                    var newConnectionCts = CancellationTokenSource.CreateLinkedTokenSource(ct);

                    WebSocket? previousWebSocket;
                    CancellationTokenSource? previousConnectionCts;
                    int previousConnectionId;
                    lock (_connectionLock)
                    {
                        previousWebSocket = _webSocket;
                        previousConnectionCts = _connectionCts;
                        previousConnectionId = _activeConnectionId;
                        _webSocket = newWebSocket;
                        _connectionCts = newConnectionCts;
                        _activeConnectionId = connectionId;
                    }

                    Log($"Unity Editor connected: connection={connectionId}, replacedConnection={previousConnectionId}, wsState={GetWebSocketStateText(newWebSocket)}, previousWsState={GetWebSocketStateText(previousWebSocket)}, sessionState={_sessionState.State}");
                    _ = CloseReplacedConnectionAsync(previousWebSocket, previousConnectionCts, previousConnectionId, connectionId);
                    _ = Task.Run(() => ReceiveLoopAsync(newWebSocket, newConnectionCts.Token, connectionId), CancellationToken.None);
                }

                else
                {
                    context.Response.StatusCode = 400;
                    context.Response.Close();
                }
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested)
            {
                Log("AcceptLoop canceled");
                break;
            }
            catch (Exception ex)
            {
                Log($"Accept error: {ex.Message}, currentWsState={GetWebSocketStateText(_webSocket)}, sessionState={_sessionState.State}");
                if (!ct.IsCancellationRequested)
                {
                    await Task.Delay(1000, ct);
                }
            }
        }
        Log("AcceptLoop finished");
    }


    private static async Task CloseReplacedConnectionAsync(WebSocket? previousWebSocket, CancellationTokenSource? previousConnectionCts, int previousConnectionId, int replacementConnectionId)
    {
        if (previousWebSocket == null && previousConnectionCts == null)
            return;

        Log($"Closing replaced connection: previousConnection={previousConnectionId}, replacementConnection={replacementConnectionId}, previousWsState={GetWebSocketStateText(previousWebSocket)}");

        try
        {

            previousConnectionCts?.Cancel();
        }
        catch { }

        try
        {
            if (previousWebSocket?.State == WebSocketState.Open || previousWebSocket?.State == WebSocketState.CloseReceived)
            {
                await previousWebSocket.CloseAsync(WebSocketCloseStatus.NormalClosure,
                    $"Replaced by connection {replacementConnectionId}", CancellationToken.None);
            }
        }
        catch { }
        finally
        {
            try { previousWebSocket?.Dispose(); } catch { }
            try { previousConnectionCts?.Dispose(); } catch { }
        }
    }


    private async Task ReceiveLoopAsync(WebSocket ws, CancellationToken ct, int connectionId)
    {

        var buffer = new byte[4096];
        var messageBuffer = new StringBuilder();
        Log($"ReceiveLoop started: connection={connectionId}, wsState={GetWebSocketStateText(ws)}, sessionState={_sessionState.State}, tokenCanceled={ct.IsCancellationRequested}");

        try
        {
            while (ws.State == WebSocketState.Open && !ct.IsCancellationRequested)
            {
                var result = await ws.ReceiveAsync(new ArraySegment<byte>(buffer), ct);

                if (result.MessageType == WebSocketMessageType.Close)
                {
                    Log($"Unity Editor disconnected (close frame): connection={connectionId}, closeStatus={ws.CloseStatus}, description={ws.CloseStatusDescription}");
                    break;
                }

                messageBuffer.Append(Encoding.UTF8.GetString(buffer, 0, result.Count));

                if (result.EndOfMessage)
                {
                    var json = messageBuffer.ToString();
                    messageBuffer.Clear();
                    await HandleMessageAsync(json, ct, connectionId);
                }
            }
        }
        catch (WebSocketException ex)
        {
            Log($"WebSocket error: connection={connectionId}, error={ex.Message}, wsState={GetWebSocketStateText(ws)}, sessionState={_sessionState.State}");
        }
        catch (ObjectDisposedException ex)
        {
            Log($"WebSocket disposed: connection={connectionId}, error={ex.Message}, sessionState={_sessionState.State}");
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested)
        {
            Log($"ReceiveLoop canceled: connection={connectionId}, wsState={GetWebSocketStateText(ws)}, sessionState={_sessionState.State}");
        }
        catch (Exception ex)
        {
            Log($"ReceiveLoop error: connection={connectionId}, error={ex.Message}, wsState={GetWebSocketStateText(ws)}, sessionState={_sessionState.State}");
        }
        finally
        {
            Log($"ReceiveLoop finished: connection={connectionId}, wsState={GetWebSocketStateText(ws)}, sessionStateBeforeDisconnect={_sessionState.State}, tokenCanceled={ct.IsCancellationRequested}");
        }

        var isActiveConnection = false;
        lock (_connectionLock)
        {
            if (_activeConnectionId == connectionId)
            {
                isActiveConnection = true;
                _activeConnectionId = 0;
                if (ReferenceEquals(_webSocket, ws))
                    _webSocket = null;
                _connectionCts?.Dispose();
                _connectionCts = null;
            }
        }

        if (isActiveConnection)
        {
            _sessionState.SetDisconnected();
            OnStateChanged?.Invoke(SessionState.Disconnected);
            Log($"Session marked disconnected: connection={connectionId}, sessionState={_sessionState.State}");
        }
        else
        {
            Log($"Stale ReceiveLoop finished without changing session state: connection={connectionId}, activeConnection={_activeConnectionId}, sessionState={_sessionState.State}");
        }
    }



    private async Task HandleMessageAsync(string json, CancellationToken ct, int connectionId)
    {
        var msg = McpBridgeMessage.Deserialize(json);
        if (msg == null)
        {
            Log($"Received invalid message: connection={connectionId}, bytes={Encoding.UTF8.GetByteCount(json)}");
            return;
        }

        Log($"Received: connection={connectionId}, type={msg.Type}, request={msg.RequestId ?? "-"}, session={FormatSessionId(msg.SessionId)}, wsState={GetWebSocketStateText(_webSocket)}, sessionState={_sessionState.State}");

        switch (msg.Type)
        {
            case McpBridgeMessage.TypeHello:
                await HandleHelloAsync(msg, ct);
                break;

            case McpBridgeMessage.TypeRegister:
                await HandleRegisterAsync(msg);
                break;

            case McpBridgeMessage.TypeDomainReloading:
                Log($"Domain reload notice received: connection={connectionId}, session={FormatSessionId(msg.SessionId)}, wsState={GetWebSocketStateText(_webSocket)}, sessionStateBefore={_sessionState.State}");
                _sessionState.SetReloading();
                OnStateChanged?.Invoke(SessionState.Reloading);
                Log($"Unity Domain Reloading: connection={connectionId}, sessionStateAfter={_sessionState.State}, wsState={GetWebSocketStateText(_webSocket)}");
                break;


            case McpBridgeMessage.TypePong:
                Log("Pong received");
                break;

            case McpBridgeMessage.TypeQuit:
                _sessionState.SetClosed();
                OnStateChanged?.Invoke(SessionState.Closed);
                Log("Unity requested quit");
                break;

            case McpBridgeMessage.TypeToolResult:
            case McpBridgeMessage.TypeResourceResult:
                CompletePendingRequest(msg.RequestId ?? "", msg);
                break;

            default:
                Log($"Unknown message type: {msg.Type}");
                break;
        }
    }

    private async Task HandleHelloAsync(McpBridgeMessage msg, CancellationToken ct)
    {
        Log($"Hello handling: session={FormatSessionId(msg.SessionId)}, tokenProvided={!string.IsNullOrEmpty(msg.Token)}, serverTokenProvided={!string.IsNullOrEmpty(_token)}, sessionStateBefore={_sessionState.State}, wsState={GetWebSocketStateText(_webSocket)}");
        // Token 校验：仅当双方都提供了 token 且不匹配时才拒绝
        if (!string.IsNullOrEmpty(msg.Token) && !string.IsNullOrEmpty(_token) && msg.Token != _token)
        {
            Log($"Token mismatch, rejecting connection: session={FormatSessionId(msg.SessionId)}");
            var errorMsg = McpBridgeMessage.Create(McpBridgeMessage.TypeError, msg.RequestId);
            errorMsg.Error = "Invalid token";
            await SendAsync(errorMsg, ct);
            return;
        }

        _sessionState.SetConnected(msg.SessionId ?? Guid.NewGuid().ToString("N"));
        OnStateChanged?.Invoke(SessionState.Connected);
        Log($"Session connected: session={FormatSessionId(_sessionState.SessionId)}, sessionState={_sessionState.State}, wsState={GetWebSocketStateText(_webSocket)}");
    }


    private async Task HandleRegisterAsync(McpBridgeMessage msg)
    {
        var payload = msg.Payload;
        if (payload == null)
        {
            Log($"Register skipped: empty payload, session={FormatSessionId(msg.SessionId)}, sessionState={_sessionState.State}");
            return;
        }

        Log($"Register handling: session={FormatSessionId(msg.SessionId)}, version={msg.RegistrationVersion}, assemblyHash={msg.AssemblyHash}, sessionStateBefore={_sessionState.State}");
        try
        {
            var reg = JsonSerializer.Deserialize<RegistrationPayload>(payload.Value.GetRawText(), CamelCaseOptions);
            if (reg == null)
            {
                Log("Register skipped: deserialized payload is null");
                return;
            }

            // 保存旧快照
            var oldTools = _toolRegistry.GetSnapshot();
            var oldResources = _resourceRegistry.GetSnapshot();

            _toolRegistry.ReplaceAll(reg.Tools, msg.RegistrationVersion, msg.AssemblyHash);
            _resourceRegistry.ReplaceAll(reg.Resources);

            // 检测变化并推送给所有连接的 HTTP/SSE 客户端
            var newTools = _toolRegistry.GetSnapshot();
            var newResources = _resourceRegistry.GetSnapshot();
            _sessionState.DetectChanges(newTools, newResources, msg.RegistrationVersion);
            if (_sessionState.ToolsChanged)
            {
                OnToolsChanged?.Invoke();
            }

            // 注册完成后恢复可恢复的 pending 请求
            await RestorePendingRequestsAsync();

            Log($"Registered {reg.Tools.Count} tools and {reg.Resources.Count} resources (v{msg.RegistrationVersion}), sessionState={_sessionState.State}, toolsChanged={_sessionState.ToolsChanged}, resourcesChanged={_sessionState.ResourcesChanged}");

        }
        catch (Exception ex)
        {
            Log($"Register deserialization error: {ex.Message}");
        }
    }

    /// <summary>注册完成后恢复 pending 队列中仍有效的请求</summary>
    private Task RestorePendingRequestsAsync()
    {
        // Phase 8：根据注册表变化恢复/丢弃 pending 请求
        return Task.CompletedTask;
    }

    /// <summary>向 Unity 发送消息（串行化）</summary>
    public async Task SendAsync(McpBridgeMessage msg, CancellationToken ct = default)
    {
        await _sendLock.WaitAsync(ct);
        try
        {
            WebSocket? activeWebSocket;
            int activeConnectionId;
            lock (_connectionLock)
            {
                activeWebSocket = _webSocket;
                activeConnectionId = _activeConnectionId;
            }

            if (activeWebSocket?.State != WebSocketState.Open)
            {
                Log($"Send skipped: type={msg.Type}, request={msg.RequestId ?? "-"}, activeConnection={activeConnectionId}, wsState={GetWebSocketStateText(activeWebSocket)}, sessionState={_sessionState.State}");
                return;
            }

            var json = msg.Serialize();
            var bytes = Encoding.UTF8.GetBytes(json);
            try
            {
                await activeWebSocket.SendAsync(new ArraySegment<byte>(bytes),
                    WebSocketMessageType.Text, true, ct);
                if (msg.Type == McpBridgeMessage.TypePing || msg.Type == McpBridgeMessage.TypeError)
                    Log($"Sent message: type={msg.Type}, request={msg.RequestId ?? "-"}, activeConnection={activeConnectionId}, bytes={bytes.Length}, wsState={GetWebSocketStateText(activeWebSocket)}");
            }
            catch (Exception ex) when (ex is WebSocketException || ex is ObjectDisposedException || ex is InvalidOperationException)
            {
                Log($"Send failed: type={msg.Type}, request={msg.RequestId ?? "-"}, activeConnection={activeConnectionId}, error={ex.Message}, wsState={GetWebSocketStateText(activeWebSocket)}");
            }
        }
        finally

        {
            _sendLock.Release();
        }
    }



    /// <summary>发送 Tool call 到 Unity 并等待结果</summary>
    public async Task<McpBridgeMessage> SendToolCallAsync(string toolName,
        JsonElement? arguments, string requestId, CancellationToken ct = default)
    {
        var tcs = new TaskCompletionSource<McpBridgeMessage>();
        _pendingRequests[requestId] = new PendingRequest(tcs, McpBridgeMessage.TypeToolResult, DateTime.UtcNow);

        var msg = McpBridgeMessage.Create(McpBridgeMessage.TypeToolCall, requestId);
        msg.Payload = JsonSerializer.SerializeToElement(new { name = toolName, arguments });
        await SendAsync(msg, ct);

        using var timeoutCts = new CancellationTokenSource(DefaultTimeout);
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(ct, timeoutCts.Token);

        try
        {
            return await tcs.Task.WaitAsync(linked.Token);
        }
        catch (TimeoutException)
        {
            _pendingRequests.TryRemove(requestId, out _);
            var timeoutMsg = McpBridgeMessage.Create(McpBridgeMessage.TypeToolResult, requestId);
            timeoutMsg.Error = "Request timeout: Unity did not respond in time. Please retry.";
            return timeoutMsg;
        }
    }

    /// <summary>发送 Resource read 到 Unity 并等待结果</summary>
    public async Task<McpBridgeMessage> SendResourceReadAsync(string uri,
        string requestId, CancellationToken ct = default)
    {
        var tcs = new TaskCompletionSource<McpBridgeMessage>();
        _pendingRequests[requestId] = new PendingRequest(tcs, McpBridgeMessage.TypeResourceResult, DateTime.UtcNow);

        var msg = McpBridgeMessage.Create(McpBridgeMessage.TypeResourceRead, requestId);
        msg.Payload = JsonSerializer.SerializeToElement(new { uri });
        await SendAsync(msg, ct);

        using var timeoutCts = new CancellationTokenSource(DefaultTimeout);
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(ct, timeoutCts.Token);

        try
        {
            return await tcs.Task.WaitAsync(linked.Token);
        }
        catch (TimeoutException)
        {
            _pendingRequests.TryRemove(requestId, out _);
            var timeoutMsg = McpBridgeMessage.Create(McpBridgeMessage.TypeResourceResult, requestId);
            timeoutMsg.Error = "Request timeout: Unity did not respond in time. Please retry.";
            return timeoutMsg;
        }
    }

    /// <summary>处理来自 Unity 的 Tool/Resource 结果，匹配到 pending 请求</summary>
    public void CompletePendingRequest(string requestId, McpBridgeMessage result)
    {
        if (_pendingRequests.TryRemove(requestId, out var pending))
        {
            pending.Tcs.TrySetResult(result);
        }
    }

    /// <summary>内部类：挂起的请求</summary>
    private sealed class PendingRequest
    {
        public TaskCompletionSource<McpBridgeMessage> Tcs { get; }
        public string ExpectedType { get; }
        public DateTime CreatedAt { get; }

        public PendingRequest(TaskCompletionSource<McpBridgeMessage> tcs, string expectedType, DateTime createdAt)
        {
            Tcs = tcs;
            ExpectedType = expectedType;
            CreatedAt = createdAt;
        }
    }

    /// <summary>停止 WebSocket 监听</summary>
    public async Task StopAsync()
    {
        _cts?.Cancel();

        WebSocket? activeWebSocket;
        CancellationTokenSource? activeConnectionCts;
        int activeConnectionId;
        lock (_connectionLock)
        {
            activeWebSocket = _webSocket;
            activeConnectionCts = _connectionCts;
            activeConnectionId = _activeConnectionId;
            _webSocket = null;
            _connectionCts = null;
            _activeConnectionId = 0;
        }

        try { activeConnectionCts?.Cancel(); } catch { }
        if (activeWebSocket?.State == WebSocketState.Open || activeWebSocket?.State == WebSocketState.CloseReceived)
        {
            try
            {
                await activeWebSocket.CloseAsync(WebSocketCloseStatus.NormalClosure, "Server stopping", CancellationToken.None);
            }
            catch { }
        }
        try { activeWebSocket?.Dispose(); } catch { }
        try { activeConnectionCts?.Dispose(); } catch { }

        _httpListener?.Stop();
        _sessionState.SetClosed();
        Log($"WebSocket server stopped: closedConnection={activeConnectionId}");
    }


    private static string GetWebSocketStateText(WebSocket? ws)
    {
        try
        {
            return ws?.State.ToString() ?? "null";
        }
        catch (Exception ex)
        {
            return $"<state-error:{ex.GetType().Name}>";
        }
    }

    private static string FormatSessionId(string? sessionId)
    {
        if (string.IsNullOrEmpty(sessionId))
            return "null";
        return sessionId.Length <= 8 ? sessionId : sessionId[..8];
    }

    private static void Log(string message)
        => Console.Error.WriteLine($"[UnityBridge] {DateTime.Now:HH:mm:ss} {message}");
}


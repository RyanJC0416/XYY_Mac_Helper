namespace McpServer.Bridge;

/// <summary>
/// 代理 Server 与 Unity Editor 之间的会话状态。
/// </summary>
public enum SessionState
{
    Idle,
    Connected,
    Reloading,
    Disconnected,
    Closed
}

/// <summary>
/// 会话状态管理器，控制状态转换逻辑。
/// </summary>
public sealed class SessionStateManager
{
    private readonly object _lock = new();
    private SessionState _state = SessionState.Idle;
    private readonly HashSet<string> _previousToolNames = new();
    private readonly HashSet<string> _previousResourceUris = new();

    public string? SessionId { get; private set; }
    public SessionState State { get { lock (_lock) return _state; } }
    public bool CanForward => State == SessionState.Connected;

    /// <summary>Tool 列表是否发生变化</summary>
    public bool ToolsChanged { get; private set; }

    /// <summary>Resource 列表是否发生变化</summary>
    public bool ResourcesChanged { get; private set; }

    /// <summary>最近一次注册表版本号</summary>
    public int RegistrationVersion { get; private set; }

    /// <summary>最近一次成功注册时间</summary>
    public DateTime LastRegisteredAtUtc { get; private set; }

    public void SetConnected(string sessionId)
    {
        lock (_lock)
        {
            SessionId = sessionId;
            _state = SessionState.Connected;
        }
    }

    public void SetReloading()
    {
        lock (_lock)
        {
            if (_state == SessionState.Connected)
                _state = SessionState.Reloading;
        }
    }

    public void SetDisconnected()
    {
        lock (_lock)
        {
            if (_state != SessionState.Closed)
                _state = SessionState.Disconnected;
        }
    }

    public void SetClosed()
    {
        lock (_lock)
        {
            _state = SessionState.Closed;
            _previousToolNames.Clear();
            _previousResourceUris.Clear();
        }
    }

    public void Reset()
    {
        lock (_lock)
        {
            SessionId = null;
            _state = SessionState.Idle;
            _previousToolNames.Clear();
            _previousResourceUris.Clear();
            ToolsChanged = false;
            ResourcesChanged = false;
            RegistrationVersion = 0;
            LastRegisteredAtUtc = default;
        }
    }

    /// <summary>相同 sessionId 重连时检查是否匹配</summary>
    public bool IsSameSession(string? sessionId)
        => sessionId != null && sessionId == SessionId;

    /// <summary>检测注册表变化（注册完成后调用）</summary>
    public void DetectChanges(HashSet<string> newTools, HashSet<string> newResources)
    {
        DetectChanges(newTools, newResources, RegistrationVersion);
    }

    /// <summary>检测注册表变化（注册完成后调用）</summary>
    public void DetectChanges(HashSet<string> newTools, HashSet<string> newResources, int registrationVersion)
    {
        lock (_lock)
        {
            ToolsChanged = !_previousToolNames.SetEquals(newTools);
            ResourcesChanged = !_previousResourceUris.SetEquals(newResources);

            _previousToolNames.Clear();
            _previousToolNames.UnionWith(newTools);
            _previousResourceUris.Clear();
            _previousResourceUris.UnionWith(newResources);
            RegistrationVersion = registrationVersion;
            LastRegisteredAtUtc = DateTime.UtcNow;
        }
    }

    /// <summary>消费变化标志（发送通知后调用）</summary>
    public (bool toolsChanged, bool resourcesChanged) ConsumeChanges()
    {
        lock (_lock)
        {
            var result = (ToolsChanged, ResourcesChanged);
            ToolsChanged = false;
            ResourcesChanged = false;
            return result;
        }
    }
}

using System.Collections.Concurrent;
using McpServer.Shared;

namespace McpServer.Mcp;

/// <summary>
/// Tool 注册表。存储 Unity 注册的所有 Tool 元数据。
/// </summary>
public sealed class ToolRegistry
{
    private readonly ConcurrentDictionary<string, ToolRegistration> _tools = new();

    /// <summary>注册版本号</summary>
    public int RegistrationVersion { get; private set; }

    /// <summary>程序集哈希</summary>
    public string? AssemblyHash { get; private set; }

    /// <summary>Tool 总数</summary>
    public int Count => _tools.Count;

    /// <summary>获取所有 Tool</summary>
    public IReadOnlyCollection<ToolRegistration> GetAll() => _tools.Values.ToList().AsReadOnly();

    /// <summary>按名称查找 Tool</summary>
    public ToolRegistration? Get(string name)
    {
        _tools.TryGetValue(name, out var tool);
        return tool;
    }

    /// <summary>检查 Tool 是否存在</summary>
    public bool Exists(string name) => _tools.ContainsKey(name);

    /// <summary>用新注册表替换旧注册表</summary>
    public void ReplaceAll(IEnumerable<ToolRegistration> tools, int registrationVersion, string? assemblyHash)
    {
        _tools.Clear();
        foreach (var tool in tools)
        {
            _tools[tool.Name] = tool;
        }
        RegistrationVersion = registrationVersion;
        AssemblyHash = assemblyHash;
    }

    /// <summary>获取注册表快照（用于变更检测，包含会影响 tools/list 的全部元数据）</summary>
    public HashSet<string> GetSnapshot()
        => new(_tools.Values.Select(tool => string.Join(
            "\u001f",
            tool.Name,
            tool.Description,
            tool.InputSchema ?? string.Empty,
            tool.Group ?? "core",
            tool.DefaultEnabled,
            tool.Idempotent,
            tool.CanQueueDuringReload,
            tool.RiskLevel)));
}

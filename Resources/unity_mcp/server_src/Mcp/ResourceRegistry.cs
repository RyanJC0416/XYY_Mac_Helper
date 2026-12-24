using System.Collections.Concurrent;
using McpServer.Shared;

namespace McpServer.Mcp;

/// <summary>
/// Resource 注册表。存储 Unity 注册的所有 Resource 元数据。
/// </summary>
public sealed class ResourceRegistry
{
    private readonly ConcurrentDictionary<string, ResourceRegistration> _resources = new();

    /// <summary>Resource 总数</summary>
    public int Count => _resources.Count;

    /// <summary>获取所有 Resource</summary>
    public IReadOnlyCollection<ResourceRegistration> GetAll() => _resources.Values.ToList().AsReadOnly();

    /// <summary>按 URI 查找 Resource</summary>
    public ResourceRegistration? Get(string uri)
    {
        _resources.TryGetValue(uri, out var resource);
        return resource;
    }

    /// <summary>检查 Resource 是否存在</summary>
    public bool Exists(string uri) => _resources.ContainsKey(uri);

    /// <summary>用新注册表替换旧注册表</summary>
    public void ReplaceAll(IEnumerable<ResourceRegistration> resources)
    {
        _resources.Clear();
        foreach (var resource in resources)
        {
            _resources[resource.Uri] = resource;
        }
    }

    /// <summary>获取注册表快照（用于变更检测）</summary>
    public HashSet<string> GetSnapshot()
        => new(_resources.Keys);
}

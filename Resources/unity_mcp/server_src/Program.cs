using McpServer.Bridge;
using McpServer.Mcp;

namespace McpServer;

internal static class Program
{
    private static async Task Main(string[] args)
    {
        try
        {
            var token = GenerateToken();

            // 端口优先从命令行参数读取，未提供时使用默认值（向后兼容）。
            var port = ParsePort(args, "--bridge-port", 7123);
            var httpPort = ParsePort(args, "--http-port", 7124);

            var toolRegistry = new ToolRegistry();
            var resourceRegistry = new ResourceRegistry();
            var sessionState = new SessionStateManager();
            var unityBridge = new UnityBridge(toolRegistry, resourceRegistry, sessionState, token, port);
            var hostHandler = new McpHostHandler(toolRegistry, resourceRegistry, unityBridge, sessionState);

            using var cts = new CancellationTokenSource();

            var pidFile = Environment.GetEnvironmentVariable("TZ_UNITY_MCP_PID_FILE");
            WritePidFile(pidFile);

            // HTTP (+ /health + Streamable HTTP SSE list_changed)
            HttpHostHandler? httpHost = null;
            try
            {
                httpHost = new HttpHostHandler(
                    hostHandler,
                    toolRegistry,
                    sessionState,
                    port,
                    httpPort,
                    () => cts.Cancel());
                unityBridge.OnToolsChanged += () => httpHost.BroadcastNotification("notifications/tools/list_changed");
                httpHost.Start(cts.Token);
            }
            catch (Exception ex)
            {
                Console.Error.WriteLine($"[McpServer] HTTP start failed: {ex.Message}");
            }

            // WebSocket
            _ = Task.Run(() => unityBridge.StartAsync(cts.Token), cts.Token);

            // stdin
            _ = Task.Run(() => hostHandler.RunAsync(cts.Token), cts.Token);

            Console.Error.WriteLine($"[McpServer] Running ({McpHostHandler.ServerVersion}) on ws://127.0.0.1:{port} + http://127.0.0.1:{httpPort}");

            await Task.Delay(Timeout.Infinite, cts.Token);
        }
        catch (OperationCanceledException) { }
        catch (Exception ex)
        {
            Console.Error.WriteLine($"[McpServer] FATAL: {ex}");
        }
        finally
        {
            ClearPidFile(Environment.GetEnvironmentVariable("TZ_UNITY_MCP_PID_FILE"));
        }
    }

    private static void WritePidFile(string? pidFile)
    {
        if (string.IsNullOrWhiteSpace(pidFile))
            return;

        try
        {
            var directory = Path.GetDirectoryName(pidFile);
            if (!string.IsNullOrEmpty(directory))
                Directory.CreateDirectory(directory);
            File.WriteAllText(pidFile, Environment.ProcessId.ToString());
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine($"[McpServer] Failed to write PID file: {ex.Message}");
        }
    }

    private static void ClearPidFile(string? pidFile)
    {
        if (string.IsNullOrWhiteSpace(pidFile))
            return;

        try
        {
            if (File.Exists(pidFile))
                File.Delete(pidFile);
        }
        catch { }
    }

    private static string GenerateToken()
    {
        var bytes = System.Security.Cryptography.RandomNumberGenerator.GetBytes(32);
        return Convert.ToBase64String(bytes).TrimEnd('=');
    }

    private static int ParsePort(string[] args, string name, int defaultValue)
    {
        for (var i = 0; i < args.Length; i++)
        {
            var arg = args[i];
            if (arg == name && i + 1 < args.Length)
            {
                return int.TryParse(args[i + 1], out var p) ? p : defaultValue;
            }

            var prefix = name + "=";
            if (arg.StartsWith(prefix, StringComparison.Ordinal))
            {
                var value = arg[prefix.Length..];
                return int.TryParse(value, out var p) ? p : defaultValue;
            }
        }

        return defaultValue;
    }
}

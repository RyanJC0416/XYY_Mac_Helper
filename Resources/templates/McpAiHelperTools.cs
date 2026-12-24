using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Security.Cryptography;
using System.Text;
using System.Threading.Tasks;
using MCPForUnity.Editor.Helpers;
using MCPForUnity.Editor.Tools;
using Newtonsoft.Json.Linq;
using NodeCanvas.BehaviourTrees;
using NodeCanvas.Framework;
using Summer;
using Summer.Editor.MCPTools.NodeCanvasBT;
using Summer.Framework;
using summer.editor;
using UnityEditor;
using UnityEditor.Compilation;
using UnityEngine;
using UnityEngine.Timeline;

namespace Summer.Editor.MCPTools
{
    /// <summary>
    /// 供 XYY_Mac_Helper 托管的 AI 友好型辅助运行时：
    /// 1) 追踪 Play Mode 退出时间，为 macOS Unity 2022.3 提供域重载防崩冷却护栏；
    /// 2) 维护线程安全的轻量 Console 增量环形缓冲，供 mcp_verify_refresh 只返回「本次刷新后的新增报错」。
    /// </summary>
    [InitializeOnLoad]
    internal static class McpMacAiRuntimeGuard
    {
        internal readonly struct ConsoleEntry
        {
            public readonly long Seq;
            public readonly LogType Type;
            public readonly string Message;
            public readonly string StackTrace;
            public readonly DateTime TimestampUtc;

            public ConsoleEntry(long seq, LogType type, string message, string stackTrace)
            {
                Seq = seq;
                Type = type;
                Message = message ?? string.Empty;
                StackTrace = stackTrace ?? string.Empty;
                TimestampUtc = DateTime.UtcNow;
            }
        }

        private const int MaxBuffer = 512;
        private static readonly object LockObj = new();
        private static readonly Queue<ConsoleEntry> Buffer = new(MaxBuffer);
        private static long _seq;
        private static DateTime _lastExitPlayModeUtc = DateTime.MinValue;

        internal const double DefaultPostPlayCompileCooldownSeconds = 10.0;

        static McpMacAiRuntimeGuard()
        {
            EditorApplication.playModeStateChanged -= OnPlayModeChanged;
            EditorApplication.playModeStateChanged += OnPlayModeChanged;
            Application.logMessageReceivedThreaded -= OnLogMessage;
            Application.logMessageReceivedThreaded += OnLogMessage;
        }

        private static void OnPlayModeChanged(PlayModeStateChange state)
        {
            if (state == PlayModeStateChange.EnteredEditMode)
            {
                lock (LockObj)
                    _lastExitPlayModeUtc = DateTime.UtcNow;
            }
        }

        private static void OnLogMessage(string condition, string stackTrace, LogType type)
        {
            if (type == LogType.Log)
                return;

            lock (LockObj)
            {
                _seq++;
                if (Buffer.Count >= MaxBuffer)
                    Buffer.Dequeue();
                Buffer.Enqueue(new ConsoleEntry(_seq, type, condition, stackTrace));
            }
        }

        internal static long CurrentSeq
        {
            get { lock (LockObj) return _seq; }
        }

        internal static double SecondsSinceExitPlayMode()
        {
            lock (LockObj)
            {
                if (_lastExitPlayModeUtc == DateTime.MinValue)
                    return double.PositiveInfinity;
                return (DateTime.UtcNow - _lastExitPlayModeUtc).TotalSeconds;
            }
        }

        internal static List<ConsoleEntry> GetEntriesSince(long seqExclusive)
        {
            lock (LockObj)
            {
                var list = new List<ConsoleEntry>();
                foreach (var e in Buffer)
                {
                    if (e.Seq > seqExclusive)
                        list.Add(e);
                }
                return list;
            }
        }

        internal static bool IsKnownMacNoise(string message)
        {
            if (string.IsNullOrEmpty(message)) return false;
            return message.Contains("Could not find Houdini Engine library", StringComparison.OrdinalIgnoreCase)
                || message.Contains("HEU_Platform.cs", StringComparison.OrdinalIgnoreCase)
                || message.Contains("because it is in no submenu!", StringComparison.OrdinalIgnoreCase);
        }

        internal static string ComputeFileSha256(string assetPath)
        {
            try
            {
                if (string.IsNullOrEmpty(assetPath) || !File.Exists(assetPath))
                    return string.Empty;
                using var sha = SHA256.Create();
                using var fs = File.OpenRead(assetPath);
                var hash = sha.ComputeHash(fs);
                return BitConverter.ToString(hash).Replace("-", string.Empty).ToLowerInvariant();
            }
            catch
            {
                return string.Empty;
            }
        }
    }

    // =========================================================================
    // Tool 1: mcp_verify_refresh (1 轮完成刷新 + 退 Play 防崩护栏 + 增量报错)
    // =========================================================================
    [McpForUnityTool(
        "mcp_verify_refresh",
        Description = "One-shot AI-friendly refresh & verify: refreshes Unity assets, enforces macOS post-PlayMode compile cooldown to prevent UnloadDomain crashes, waits until idle, and returns ONLY new console errors/warnings emitted since before this refresh (auto-filtering known Mac Houdini noise).",
        Group = "core",
        Tag = "editor/maintenance")]
    public static class McpVerifyRefreshTool
    {
        public sealed class Parameters
        {
            [ToolParameter("Refresh mode: 'if_dirty' (default), 'force', or 'none'.", Required = false, DefaultValue = "if_dirty")]
            public string mode { get; set; }

            [ToolParameter("Script compile: 'none' (default, safe) or 'request'.", Required = false, DefaultValue = "none")]
            public string compile { get; set; }

            [ToolParameter("Include new Warning entries in addition to Error/Exception/Assert (default false).", Required = false, DefaultValue = "false")]
            public bool include_warnings { get; set; }

            [ToolParameter("Include known Mac environment noise such as HEU_Platform Houdini error (default false).", Required = false, DefaultValue = "false")]
            public bool include_known_noise { get; set; }

            [ToolParameter("Bypass macOS 10s post-PlayMode compile cooldown guard (default false).", Required = false, DefaultValue = "false")]
            public bool force_compile_after_play { get; set; }

            [ToolParameter("Timeout seconds waiting for idle (default 45, max 180).", Required = false, DefaultValue = "45")]
            public int timeout_seconds { get; set; }
        }

        public static async System.Threading.Tasks.Task<object> HandleCommand(JObject @params)
        {
            @params ??= new JObject();
            var mode = (@params["mode"]?.ToString() ?? "if_dirty").Trim().ToLowerInvariant();
            var compile = (@params["compile"]?.ToString() ?? "none").Trim().ToLowerInvariant();
            var includeWarnings = ParseBool(@params["include_warnings"], false);
            var includeNoise = ParseBool(@params["include_known_noise"], false);
            var forceAfterPlay = ParseBool(@params["force_compile_after_play"], false);
            var timeoutSec = Math.Clamp(@params["timeout_seconds"]?.Value<int?>() ?? 45, 1, 180);

            if (mode != "if_dirty" && mode != "force" && mode != "none")
                return new ErrorResponse($"Invalid mode '{mode}'. Allowed: if_dirty, force, none.");
            if (compile != "none" && compile != "request")
                return new ErrorResponse($"Invalid compile '{compile}'. Allowed: none, request.");

            if (EditorApplication.isPlaying || EditorApplication.isPlayingOrWillChangePlaymode)
                return new ErrorResponse("Cannot run mcp_verify_refresh during Play Mode. Exit Play Mode first.");

            // macOS post-PlayMode domain reload crash guard
            var sinceExit = McpMacAiRuntimeGuard.SecondsSinceExitPlayMode();
            if (compile == "request" &&
                Application.platform == RuntimePlatform.OSXEditor &&
                !forceAfterPlay &&
                sinceExit < McpMacAiRuntimeGuard.DefaultPostPlayCompileCooldownSeconds)
            {
                var remain = Math.Ceiling(McpMacAiRuntimeGuard.DefaultPostPlayCompileCooldownSeconds - sinceExit);
                return new ErrorResponse(
                    $"Blocked compile='request' on macOS: exited Play Mode {sinceExit:F1}s ago (cooldown {McpMacAiRuntimeGuard.DefaultPostPlayCompileCooldownSeconds:F0}s to prevent Unity 2022.3 UnloadDomain crash). Retry in ~{remain:F0}s, use compile='none', or pass force_compile_after_play=true.",
                    new { seconds_since_exit_play = Math.Round(sinceExit, 1), retry_after_seconds = remain });
            }

            var seqBefore = McpMacAiRuntimeGuard.CurrentSeq;
            var refreshTriggered = false;
            var compileRequested = false;

            try
            {
                if (mode != "none")
                {
                    var opts = mode == "force"
                        ? ImportAssetOptions.ForceUpdate | ImportAssetOptions.ForceSynchronousImport
                        : ImportAssetOptions.ForceSynchronousImport;
                    AssetDatabase.Refresh(opts);
                    refreshTriggered = true;
                }

                if (compile == "request")
                {
                    CompilationPipeline.RequestScriptCompilation();
                    compileRequested = true;
                }
            }
            catch (Exception ex)
            {
                return new ErrorResponse($"mcp_verify_refresh failed: {ex.Message}");
            }

            // Wait until idle (only when not triggering domain reload which reconnects separately)
            var timedOut = false;
            if (!compileRequested)
            {
                var deadline = DateTime.UtcNow.AddSeconds(timeoutSec);
                var quiet = 0;
                while (DateTime.UtcNow < deadline)
                {
                    var busy = EditorApplication.isCompiling || EditorApplication.isUpdating || EditorApplication.isPlayingOrWillChangePlaymode;
                    if (busy) quiet = 0;
                    else if (++quiet >= 2) break;
                    try { EditorApplication.QueuePlayerLoopUpdate(); } catch { }
                    await System.Threading.Tasks.Task.Delay(80);
                }
                timedOut = EditorApplication.isCompiling || EditorApplication.isUpdating;
            }

            var rawEntries = McpMacAiRuntimeGuard.GetEntriesSince(seqBefore);
            var newErrors = new List<object>();
            var newWarnings = new List<object>();
            var filteredNoise = 0;

            foreach (var e in rawEntries)
            {
                if (!includeNoise && McpMacAiRuntimeGuard.IsKnownMacNoise(e.Message))
                {
                    filteredNoise++;
                    continue;
                }

                if (e.Type == LogType.Warning)
                {
                    if (includeWarnings && newWarnings.Count < 30)
                        newWarnings.Add(new { type = "Warning", message = Truncate(e.Message, 320) });
                }
                else
                {
                    if (newErrors.Count < 40)
                        newErrors.Add(new { type = e.Type.ToString(), message = Truncate(e.Message, 400) });
                }
            }

            var ready = !EditorApplication.isCompiling && !EditorApplication.isUpdating && !EditorApplication.isPlayingOrWillChangePlaymode;
            var data = new
            {
                ok = !timedOut && newErrors.Count == 0,
                refresh_triggered = refreshTriggered,
                compile_requested = compileRequested,
                ready_for_tools = ready,
                timed_out = timedOut,
                new_error_count = newErrors.Count,
                new_warning_count = newWarnings.Count,
                filtered_noise_count = filteredNoise,
                new_errors = newErrors,
                new_warnings = includeWarnings ? newWarnings : null
            };

            if (timedOut)
                return new ErrorResponse("mcp_verify_refresh timed out waiting for Unity idle.", data);

            return new SuccessResponse(
                newErrors.Count == 0
                    ? $"Refresh verified OK (0 new errors, filtered {filteredNoise} noise)."
                    : $"Refresh completed with {newErrors.Count} new error(s).",
                data);
        }

        internal static bool ParseBool(JToken token, bool defaultValue)
        {
            if (token == null || token.Type == JTokenType.Null) return defaultValue;
            if (token.Type == JTokenType.Boolean) return token.Value<bool>();
            if (token.Type == JTokenType.Integer) return token.Value<int>() != 0;
            return bool.TryParse(token.ToString(), out var b) ? b : defaultValue;
        }

        internal static string Truncate(string s, int maxLen)
        {
            if (string.IsNullOrEmpty(s) || s.Length <= maxLen) return s ?? string.Empty;
            return s.Substring(0, maxLen) + "...";
        }
    }

    // =========================================================================
    // Tool 2: bt_outline_compact (面向 LLM 的超紧凑行为树结构视图，省 80% Token)
    // =========================================================================
    [McpForUnityTool(
        "bt_outline_compact",
        Description = "Token-efficient BehaviourTree outline inspector (typically <2KB vs ~38KB for bt_branch/bt_tree). Returns an indented text hierarchy with node IDs, types, dynamic flags, names, short UIDs, task types, and key parameters, plus node_count, m_name_clean, and canvas_group_count.",
        Group = "bt",
        Tag = "bt/query")]
    public static class BtOutlineCompactTool
    {
        public sealed class Parameters
        {
            [ToolParameter("BehaviourTree asset path under Assets/ ending with .asset (required unless session_id is provided).", Required = false)]
            public string path { get; set; }

            [ToolParameter("Optional active bt_begin_edit session_id to inspect uncommitted in-memory graph.", Required = false)]
            public string session_id { get; set; }

            [ToolParameter("Optional starting node ID (e.g. '36') or UID prefix (default: root node).", Required = false)]
            public string node { get; set; }

            [ToolParameter("Maximum traversal depth from starting node (default 10, max 30).", Required = false, DefaultValue = "10")]
            public int max_depth { get; set; }
        }

        public static object HandleCommand(JObject @params)
        {
            @params ??= new JObject();
            var path = (@params["path"]?.ToString() ?? string.Empty).Trim().Replace('\\', '/');
            var sessionId = (@params["session_id"]?.ToString() ?? string.Empty).Trim();
            var startNodeKey = (@params["node"]?.ToString() ?? string.Empty).Trim();
            var maxDepth = Math.Clamp(@params["max_depth"]?.Value<int?>() ?? 10, 1, 30);

            BehaviourTree tree = null;
            string source = "disk";
            string resolvedPath = path;

            if (!string.IsNullOrEmpty(sessionId))
            {
                if (!BtEditSessionManager.TryGetSession(sessionId, out var session) || session?.Tree == null)
                    return new ErrorResponse($"Active BT edit session not found: {sessionId}");
                tree = session.Tree;
                resolvedPath = session.AssetPath;
                source = "session";
            }
            else
            {
                if (string.IsNullOrEmpty(path))
                    return new ErrorResponse("Provide either 'path' (Assets/.../*.asset) or 'session_id'.");
                if (BtEditSessionManager.TryGetActiveSessionByPath(path, out var active) && active?.Tree != null)
                {
                    tree = active.Tree;
                    source = "active_session";
                }
                else
                {
                    tree = AssetDatabase.LoadAssetAtPath<BehaviourTree>(path);
                }
            }

            if (tree == null)
                return new ErrorResponse($"BehaviourTree not found at '{resolvedPath}'.");

            var allNodes = tree.allNodes ?? new List<Node>();
            Node root = tree.primeNode ?? (allNodes.Count > 0 ? allNodes[0] : null);

            if (!string.IsNullOrEmpty(startNodeKey))
            {
                Node matched = null;
                if (int.TryParse(startNodeKey, out var targetId))
                    matched = allNodes.FirstOrDefault(n => n != null && n.ID == targetId);
                if (matched == null)
                    matched = allNodes.FirstOrDefault(n => n != null && !string.IsNullOrEmpty(n.UID) &&
                        n.UID.StartsWith(startNodeKey, StringComparison.OrdinalIgnoreCase));
                if (matched == null)
                    return new ErrorResponse($"Node '{startNodeKey}' not found in '{resolvedPath}' (total nodes: {allNodes.Count}).");
                root = matched;
            }

            var sb = new StringBuilder();
            var visited = new HashSet<int>();
            var lineCount = 0;

            void Walk(Node n, int depth)
            {
                if (n == null || depth > maxDepth || lineCount >= 350) return;
                if (!visited.Add(n.ID))
                {
                    sb.Append(' ', depth * 2).AppendLine($"#{n.ID} [CYCLE]");
                    lineCount++;
                    return;
                }

                var typeName = n.GetType().Name;
                var isDyn = TryReadBoolMember(n, "dynamic") || TryReadBoolMember(n, "isDynamic");
                var dynTag = isDyn ? "(DYN)" : string.Empty;
                var uidShort = string.IsNullOrEmpty(n.UID) ? "-" : (n.UID.Length > 8 ? n.UID.Substring(0, 8) : n.UID);
                var customName = string.IsNullOrWhiteSpace(n.name) ? string.Empty : $" '{n.name.Replace('\n', ' ')}'";

                var taskInfo = string.Empty;
                if (n is ITaskAssignable ta && ta.task != null)
                {
                    var t = ta.task;
                    var summary = ExtractCompactTaskSummary(t);
                    taskInfo = string.IsNullOrEmpty(summary)
                        ? $" [{t.GetType().Name}]"
                        : $" [{t.GetType().Name}: {summary}]";
                }
                else if (n is SubTree st)
                {
                    var subName = st.subGraph != null ? st.subGraph.name : "<null>";
                    taskInfo = $" [SubTree -> {subName}]";
                }

                sb.Append(' ', depth * 2)
                  .Append('#').Append(n.ID)
                  .Append(' ').Append(typeName).Append(dynTag)
                  .Append(customName)
                  .Append(" uid=").Append(uidShort)
                  .AppendLine(taskInfo);
                lineCount++;

                if (n.outConnections != null && depth < maxDepth)
                {
                    foreach (var conn in n.outConnections)
                    {
                        if (conn?.targetNode != null)
                            Walk(conn.targetNode, depth + 1);
                    }
                }
            }

            if (root != null)
                Walk(root, 0);

            var expectedName = string.IsNullOrEmpty(resolvedPath) ? tree.name : Path.GetFileNameWithoutExtension(resolvedPath);
            var canvasCount = tree.canvasGroups?.Count ?? 0;

            return new SuccessResponse($"Compact outline generated ({lineCount} lines).", new
            {
                path = resolvedPath,
                source,
                node_count = allNodes.Count,
                shown_nodes = visited.Count,
                truncated = lineCount >= 350,
                m_name = tree.name,
                m_name_clean = string.Equals(tree.name, expectedName, StringComparison.Ordinal),
                canvas_group_count = canvasCount,
                outline = sb.ToString().TrimEnd()
            });
        }

        private static bool TryReadBoolMember(object obj, string memberName)
        {
            var type = obj.GetType();
            var f = type.GetField(memberName, BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance);
            if (f != null && f.FieldType == typeof(bool))
                return (bool)f.GetValue(obj);
            var p = type.GetProperty(memberName, BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance);
            if (p != null && p.PropertyType == typeof(bool) && p.CanRead)
                return (bool)p.GetValue(obj);
            return false;
        }

        private static string ExtractCompactTaskSummary(NodeCanvas.Framework.Task task)
        {
            var interesting = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
            {
                "Rid", "HostRid", "TargetRid", "CasterRid", "BuffTid", "Op", "TimerId",
                "CheckTag", "EpFlowName", "EffectAsset", "AbilityAsset", "valueA", "valueB", "_invert"
            };
            var parts = new List<string>();
            var type = task.GetType();
            foreach (var f in type.GetFields(BindingFlags.Public | BindingFlags.Instance))
            {
                if (!interesting.Contains(f.Name)) continue;
                var val = f.GetValue(task);
                if (val == null) continue;
                string rendered = null;
                if (val is BBParameter bb)
                {
                    rendered = bb.useBlackboard && !string.IsNullOrEmpty(bb.name)
                        ? $"${bb.name}"
                        : (bb.value != null ? bb.value.ToString() : "null");
                }
                else if (val is UnityEngine.Object uo)
                {
                    rendered = uo != null ? uo.name : "null";
                }
                else
                {
                    rendered = val.ToString();
                }

                if (!string.IsNullOrEmpty(rendered) && rendered != "0" && rendered != "False")
                    parts.Add($"{f.Name}={McpVerifyRefreshTool.Truncate(rendered, 42)}");
                if (parts.Count >= 4) break;
            }
            return string.Join(", ", parts);
        }
    }

    // =========================================================================
    // Tool 3: asset_inspect (通用 ScriptableObject/Asset/Prefab 紧凑属性检视)
    // =========================================================================
    [McpForUnityTool(
        "asset_inspect",
        Description = "Compact read-only Unity SerializedObject inspector for any Asset/ScriptableObject/Prefab/Playable under Assets/. Resolves ObjectReference GUIDs to real asset paths without hand-parsing YAML.",
        Group = "core",
        Tag = "asset/query")]
    public static class AssetInspectTool
    {
        public sealed class Parameters
        {
            [ToolParameter("Unity asset path under Assets/ (e.g. Assets/datas/.../GE_Foo.asset).", Required = true)]
            public string path { get; set; }

            [ToolParameter("Optional case-insensitive substring filter applied to serialized property paths.", Required = false)]
            public string filter { get; set; }

            [ToolParameter("Maximum properties returned (default 120, max 500).", Required = false, DefaultValue = "120")]
            public int max_properties { get; set; }
        }

        public static object HandleCommand(JObject @params)
        {
            @params ??= new JObject();
            var path = (@params["path"]?.ToString() ?? string.Empty).Trim().Replace('\\', '/');
            var filter = (@params["filter"]?.ToString() ?? string.Empty).Trim();
            var maxProps = Math.Clamp(@params["max_properties"]?.Value<int?>() ?? 120, 1, 500);

            if (string.IsNullOrEmpty(path) || !path.StartsWith("Assets/", StringComparison.Ordinal))
                return new ErrorResponse("Invalid 'path': must start with 'Assets/'.");

            var asset = AssetDatabase.LoadMainAssetAtPath(path);
            if (asset == null)
                return new ErrorResponse($"Asset not found at '{path}'.");

            var so = new SerializedObject(asset);
            var prop = so.GetIterator();
            var enterChildren = true;
            var props = new List<object>();
            var truncated = false;

            while (prop.NextVisible(enterChildren))
            {
                enterChildren = true;
                var propPath = prop.propertyPath;
                if (propPath == "m_Script") continue;

                // Skip deep iteration into huge arrays
                if (prop.isArray && prop.propertyType != SerializedPropertyType.String && prop.arraySize > 24)
                {
                    if (string.IsNullOrEmpty(filter) || propPath.IndexOf(filter, StringComparison.OrdinalIgnoreCase) >= 0)
                    {
                        props.Add(new { path = propPath, type = "Array", value = $"[{prop.arraySize} items]" });
                    }
                    enterChildren = false;
                    if (props.Count >= maxProps) { truncated = true; break; }
                    continue;
                }

                if (prop.propertyType == SerializedPropertyType.Generic)
                    continue;

                if (!string.IsNullOrEmpty(filter) && propPath.IndexOf(filter, StringComparison.OrdinalIgnoreCase) < 0)
                    continue;

                props.Add(new
                {
                    path = propPath,
                    type = prop.propertyType.ToString(),
                    value = FormatSerializedProperty(prop)
                });

                if (props.Count >= maxProps)
                {
                    truncated = true;
                    break;
                }
            }

            return new SuccessResponse($"Inspected {asset.name} ({props.Count} properties).", new
            {
                path,
                guid = AssetDatabase.AssetPathToGUID(path),
                name = asset.name,
                type = asset.GetType().FullName,
                property_count = props.Count,
                truncated,
                properties = props
            });
        }

        internal static object FormatSerializedProperty(SerializedProperty prop)
        {
            switch (prop.propertyType)
            {
                case SerializedPropertyType.Integer: return prop.longValue;
                case SerializedPropertyType.Boolean: return prop.boolValue;
                case SerializedPropertyType.Float: return Math.Round(prop.doubleValue, 5);
                case SerializedPropertyType.String: return McpVerifyRefreshTool.Truncate(prop.stringValue, 160);
                case SerializedPropertyType.Enum:
                    var names = prop.enumDisplayNames;
                    var idx = prop.enumValueIndex;
                    return (idx >= 0 && idx < names.Length) ? $"{names[idx]} ({prop.intValue})" : prop.intValue.ToString();
                case SerializedPropertyType.Vector2: return new { x = prop.vector2Value.x, y = prop.vector2Value.y };
                case SerializedPropertyType.Vector3: return new { x = prop.vector3Value.x, y = prop.vector3Value.y, z = prop.vector3Value.z };
                case SerializedPropertyType.Color: return new { r = prop.colorValue.r, g = prop.colorValue.g, b = prop.colorValue.b, a = prop.colorValue.a };
                case SerializedPropertyType.ObjectReference:
                    var obj = prop.objectReferenceValue;
                    if (obj == null) return null;
                    var refPath = AssetDatabase.GetAssetPath(obj);
                    return string.IsNullOrEmpty(refPath) ? obj.name : $"{obj.name} ({refPath})";
                default:
                    return prop.propertyType.ToString();
            }
        }
    }

    // =========================================================================
    // Tool 4: timeline_patch (原生 Timeline 安全读写 + 可选一键官方导出闭环)
    // =========================================================================
    [McpForUnityTool(
        "timeline_patch",
        Description = "Safe Unity-native TimelineAsset inspector and patcher via SerializedObject + Undo (zero raw YAML editing). action='inspect' lists all tracks/clips with indices and timings; action='patch' applies ops ('set_track', 'set_clip', 'set_clip_asset_prop') with dry_run support and optional auto_export=true to immediately generate the paired TimeAction .asset.",
        Group = "combat",
        Tag = "combat/graph")]
    public static class TimelinePatchTool
    {
        public sealed class Parameters
        {
            [ToolParameter("Timeline .playable path under Assets/ (required).", Required = true)]
            public string path { get; set; }

            [ToolParameter("Action: 'inspect' (default, read-only) or 'patch'.", Required = false, DefaultValue = "inspect")]
            public string action { get; set; }

            [ToolParameter("Array of patch ops for action='patch': {op:'set_track', track_index, muted?, locked?, name?}, {op:'set_clip', track_index, clip_index, start?, duration?, clip_in?, blend_in?, blend_out?, display_name?}, {op:'set_clip_asset_prop', track_index, clip_index, prop_path, value}.", Required = false)]
            public JArray ops { get; set; }

            [ToolParameter("Validate patch ops without modifying or saving the .playable (default false).", Required = false, DefaultValue = "false")]
            public bool dry_run { get; set; }

            [ToolParameter("When action='patch' and dry_run=false, immediately run EdSpellTimelineExportUtil.ExportTimelines to update the paired .asset (default false).", Required = false, DefaultValue = "false")]
            public bool auto_export { get; set; }
        }

        public static object HandleCommand(JObject @params)
        {
            @params ??= new JObject();
            var path = (@params["path"]?.ToString() ?? string.Empty).Trim().Replace('\\', '/');
            var action = (@params["action"]?.ToString() ?? "inspect").Trim().ToLowerInvariant();
            var dryRun = McpVerifyRefreshTool.ParseBool(@params["dry_run"], false);
            var autoExport = McpVerifyRefreshTool.ParseBool(@params["auto_export"], false);

            if (string.IsNullOrEmpty(path) || !path.StartsWith("Assets/", StringComparison.Ordinal) ||
                !path.EndsWith(".playable", StringComparison.OrdinalIgnoreCase))
                return new ErrorResponse("Invalid 'path': must be under Assets/ and end with .playable.");

            if (action != "inspect" && action != "patch")
                return new ErrorResponse($"Invalid action '{action}'. Allowed: inspect, patch.");

            var timeline = AssetDatabase.LoadAssetAtPath<TimelineAsset>(path);
            if (timeline == null)
                return new ErrorResponse($"TimelineAsset not found at '{path}'.");

            var tracks = timeline.GetOutputTracks().ToList();

            if (action == "inspect")
            {
                var trackSummaries = new List<object>(tracks.Count);
                for (var ti = 0; ti < tracks.Count; ti++)
                {
                    var tr = tracks[ti];
                    var clips = tr.GetClips().ToList();
                    var clipSummaries = new List<object>(clips.Count);
                    for (var ci = 0; ci < clips.Count; ci++)
                    {
                        var c = clips[ci];
                        clipSummaries.Add(new
                        {
                            clip_index = ci,
                            display_name = c.displayName,
                            start = Math.Round(c.start, 4),
                            end = Math.Round(c.end, 4),
                            duration = Math.Round(c.duration, 4),
                            clip_in = Math.Round(c.clipIn, 4),
                            asset_type = c.asset != null ? c.asset.GetType().Name : null
                        });
                    }
                    trackSummaries.Add(new
                    {
                        track_index = ti,
                        name = tr.name,
                        type = tr.GetType().Name,
                        muted = tr.muted,
                        locked = tr.locked,
                        clip_count = clips.Count,
                        clips = clipSummaries
                    });
                }

                return new SuccessResponse($"Inspected {timeline.name} ({tracks.Count} tracks).", new
                {
                    path,
                    name = timeline.name,
                    duration = Math.Round(timeline.duration, 4),
                    track_count = tracks.Count,
                    tracks = trackSummaries
                });
            }

            // action == "patch"
            if (EditorApplication.isPlaying || EditorApplication.isPlayingOrWillChangePlaymode)
                return new ErrorResponse("Cannot patch TimelineAsset during Play Mode. Exit Play Mode first.");

            var ops = @params["ops"] as JArray;
            if (ops == null || ops.Count == 0)
                return new ErrorResponse("action='patch' requires non-empty 'ops' array.");

            var shaBefore = McpMacAiRuntimeGuard.ComputeFileSha256(path);
            var applied = new List<object>();
            var errors = new List<string>();
            var dirtyAssets = new HashSet<UnityEngine.Object>();

            // Two-pass validation so dry_run or partial errors never leave half-applied state
            for (var oi = 0; oi < ops.Count; oi++)
            {
                if (ops[oi] is not JObject opObj)
                {
                    errors.Add($"ops[{oi}]: must be an object.");
                    continue;
                }
                var opKind = (opObj["op"]?.ToString() ?? string.Empty).Trim().ToLowerInvariant();
                var ti = opObj["track_index"]?.Value<int?>() ?? -1;
                if (ti < 0 || ti >= tracks.Count)
                {
                    errors.Add($"ops[{oi}]: track_index {ti} out of range [0..{tracks.Count - 1}].");
                    continue;
                }
                var track = tracks[ti];
                if (opKind == "set_track")
                {
                    applied.Add(new { index = oi, op = opKind, track_index = ti, track_name = track.name });
                }
                else if (opKind == "set_clip" || opKind == "set_clip_asset_prop")
                {
                    var clips = track.GetClips().ToList();
                    var ci = opObj["clip_index"]?.Value<int?>() ?? -1;
                    if (ci < 0 || ci >= clips.Count)
                    {
                        errors.Add($"ops[{oi}]: clip_index {ci} out of range [0..{clips.Count - 1}] on track {ti}.");
                        continue;
                    }
                    if (opKind == "set_clip_asset_prop")
                    {
                        var clipAsset = clips[ci].asset;
                        var propPath = opObj["prop_path"]?.ToString() ?? string.Empty;
                        if (clipAsset == null || string.IsNullOrEmpty(propPath))
                        {
                            errors.Add($"ops[{oi}]: clip has no asset or prop_path is empty.");
                            continue;
                        }
                        var checkSo = new SerializedObject(clipAsset);
                        if (checkSo.FindProperty(propPath) == null)
                        {
                            errors.Add($"ops[{oi}]: SerializedProperty '{propPath}' not found on {clipAsset.GetType().Name}.");
                            continue;
                        }
                    }
                    applied.Add(new { index = oi, op = opKind, track_index = ti, clip_index = ci });
                }
                else
                {
                    errors.Add($"ops[{oi}]: unknown op '{opKind}'. Allowed: set_track, set_clip, set_clip_asset_prop.");
                }
            }

            if (errors.Count > 0)
                return new ErrorResponse($"timeline_patch validation failed ({errors.Count} error(s)).", new { errors });

            if (dryRun)
                return new SuccessResponse($"Dry-run OK ({applied.Count} op(s) validated).", new { dry_run = true, path, validated_ops = applied });

            var undoGroup = Undo.GetCurrentGroup();
            Undo.IncrementCurrentGroup();
            Undo.SetCurrentGroupName($"MCP timeline_patch {timeline.name}");

            try
            {
                for (var oi = 0; oi < ops.Count; oi++)
                {
                    var opObj = (JObject)ops[oi];
                    var opKind = (opObj["op"]?.ToString() ?? string.Empty).Trim().ToLowerInvariant();
                    var track = tracks[opObj["track_index"].Value<int>()];

                    if (opKind == "set_track")
                    {
                        Undo.RecordObject(track, "MCP set_track");
                        if (opObj["muted"] != null) track.muted = opObj["muted"].Value<bool>();
                        if (opObj["locked"] != null) track.locked = opObj["locked"].Value<bool>();
                        if (opObj["name"] != null) track.name = opObj["name"].ToString();
                        dirtyAssets.Add(track);
                    }
                    else if (opKind == "set_clip")
                    {
                        var clip = track.GetClips().ElementAt(opObj["clip_index"].Value<int>());
                        Undo.RecordObject(track, "MCP set_clip");
                        if (opObj["start"] != null) clip.start = opObj["start"].Value<double>();
                        if (opObj["duration"] != null) clip.duration = opObj["duration"].Value<double>();
                        if (opObj["clip_in"] != null) clip.clipIn = opObj["clip_in"].Value<double>();
                        if (opObj["blend_in"] != null) clip.blendInDuration = opObj["blend_in"].Value<double>();
                        if (opObj["blend_out"] != null) clip.blendOutDuration = opObj["blend_out"].Value<double>();
                        if (opObj["display_name"] != null) clip.displayName = opObj["display_name"].ToString();
                        dirtyAssets.Add(track);
                    }
                    else if (opKind == "set_clip_asset_prop")
                    {
                        var clip = track.GetClips().ElementAt(opObj["clip_index"].Value<int>());
                        var clipAsset = clip.asset;
                        var propPath = opObj["prop_path"].ToString();
                        var valToken = opObj["value"];
                        Undo.RecordObject(clipAsset, "MCP set_clip_asset_prop");
                        var so = new SerializedObject(clipAsset);
                        var sp = so.FindProperty(propPath);
                        if (!ApplyPropertyValue(sp, valToken, out var propErr))
                            return new ErrorResponse($"ops[{oi}]: failed to set '{propPath}': {propErr}");
                        so.ApplyModifiedPropertiesWithoutUndo();
                        dirtyAssets.Add(clipAsset);
                    }
                }

                dirtyAssets.Add(timeline);
                foreach (var obj in dirtyAssets)
                    EditorUtility.SetDirty(obj);
                AssetDatabase.SaveAssets();
                Undo.CollapseUndoOperations(undoGroup);
            }
            catch (Exception ex)
            {
                return new ErrorResponse($"timeline_patch apply failed: {ex.Message}");
            }

            var shaAfter = McpMacAiRuntimeGuard.ComputeFileSha256(path);
            object exportInfo = null;

            if (autoExport)
            {
                var validate = timeline.ValidateTimeActionAssets();
                if (!validate.success)
                    return new ErrorResponse($"Patched .playable saved, but auto_export pre-validation failed: {validate.error}", new { sha_changed = shaBefore != shaAfter });
                if (!SpellTimelineUtil.CollectActions(timeline, out _, out var dur) ||
                    !SpellTimelineUtil.CollectSections(timeline, (float)dur, out _))
                    return new ErrorResponse("Patched .playable saved, but CollectActions/CollectSections failed; export skipped.", new { sha_changed = shaBefore != shaAfter });

                EdSpellTimelineExportUtil.ExportTimelines(new List<TimelineAsset> { timeline }, false);
                var groupName = Path.GetFileNameWithoutExtension(path);
                var outPath = TimeActionGroup.GetPath(groupName);
                var savedGroup = AssetDatabase.LoadAssetAtPath<TimeActionGroup>(outPath);
                exportInfo = new
                {
                    output_path = outPath,
                    ok = savedGroup != null && File.Exists(outPath) && savedGroup._name == groupName,
                    action_count = savedGroup?._actions?.Count ?? 0,
                    section_count = savedGroup?._sections?.Count ?? 0
                };
            }

            return new SuccessResponse($"Patched {timeline.name} ({applied.Count} op(s), disk_changed={shaBefore != shaAfter}).", new
            {
                path,
                applied_count = applied.Count,
                disk_verified = !string.IsNullOrEmpty(shaAfter),
                disk_changed = shaBefore != shaAfter,
                auto_exported = exportInfo
            });
        }

        private static bool ApplyPropertyValue(SerializedProperty sp, JToken val, out string error)
        {
            error = null;
            if (sp == null) { error = "property is null"; return false; }
            try
            {
                switch (sp.propertyType)
                {
                    case SerializedPropertyType.Integer:
                        sp.longValue = val.Value<long>();
                        return true;
                    case SerializedPropertyType.Boolean:
                        sp.boolValue = val.Value<bool>();
                        return true;
                    case SerializedPropertyType.Float:
                        sp.doubleValue = val.Value<double>();
                        return true;
                    case SerializedPropertyType.String:
                        sp.stringValue = val?.Type == JTokenType.Null ? string.Empty : val.ToString();
                        return true;
                    case SerializedPropertyType.Enum:
                        if (val.Type == JTokenType.Integer)
                        {
                            sp.intValue = val.Value<int>();
                            return true;
                        }
                        var enumName = val.ToString();
                        var idx = Array.FindIndex(sp.enumNames, n => string.Equals(n, enumName, StringComparison.OrdinalIgnoreCase));
                        if (idx < 0)
                            idx = Array.FindIndex(sp.enumDisplayNames, n => string.Equals(n, enumName, StringComparison.OrdinalIgnoreCase));
                        if (idx < 0)
                        {
                            error = $"unknown enum '{enumName}'. Allowed: {string.Join(", ", sp.enumNames)}";
                            return false;
                        }
                        sp.enumValueIndex = idx;
                        return true;
                    case SerializedPropertyType.Vector2:
                        sp.vector2Value = new Vector2(val["x"]?.Value<float>() ?? 0f, val["y"]?.Value<float>() ?? 0f);
                        return true;
                    case SerializedPropertyType.Vector3:
                        sp.vector3Value = new Vector3(val["x"]?.Value<float>() ?? 0f, val["y"]?.Value<float>() ?? 0f, val["z"]?.Value<float>() ?? 0f);
                        return true;
                    case SerializedPropertyType.ObjectReference:
                        if (val == null || val.Type == JTokenType.Null || string.IsNullOrEmpty(val.ToString()))
                        {
                            sp.objectReferenceValue = null;
                            return true;
                        }
                        var refPath = val.ToString().Trim().Replace('\\', '/');
                        var refObj = AssetDatabase.LoadMainAssetAtPath(refPath);
                        if (refObj == null) { error = $"referenced asset not found: {refPath}"; return false; }
                        sp.objectReferenceValue = refObj;
                        return true;
                    default:
                        error = $"unsupported SerializedPropertyType '{sp.propertyType}'";
                        return false;
                }
            }
            catch (Exception ex)
            {
                error = ex.Message;
                return false;
            }
        }
    }
}

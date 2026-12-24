using System;
using System.Collections.Generic;
using System.IO;
using MCPForUnity.Editor.Helpers;
using MCPForUnity.Editor.Tools;
using Newtonsoft.Json.Linq;
using summer.editor;
using Summer;
using Summer.Framework;
using UnityEditor;
using UnityEngine.Timeline;

namespace Summer.Editor.MCPTools
{
    /// <summary>
    /// 常驻 Timeline -> TimeAction 官方导出 MCP 工具（由 XYY_Mac_Helper 托管）：
    /// 直接在 Unity 主线程复用 <see cref="EdSpellTimelineExportUtil.ExportTimelines"/>（show_tip=false），
    /// 无需投放临时 .cs 脚本或触发域重载，内置 Play Mode 保护、严格路径校验与无弹窗前置校验。
    /// </summary>
    [McpForUnityTool(
        "timeline_export",
        Description = "Export one or more .playable Timelines into paired runtime TimeActionGroup (.asset) files via EdSpellTimelineExportUtil.ExportTimelines(batch, false) without creating temporary .cs scripts or triggering domain reloads. " +
                      "Accepts 'paths' (full Assets/.../*.playable paths or bare timeline names) and/or 'names' (bare timeline names resolved under EdSpellTimelineExportUtil.C_FOLDER), as single string or string array. " +
                      "Supports dry_run=true for modal-free validation and refresh_before_export=true (default) to reimport only requested .playable files first.",
        Group = "combat",
        Tag = "combat/graph")]
    public static class TimelineExportTool
    {
        public sealed class Parameters
        {
            [ToolParameter("One or more .playable paths (Assets/.../*.playable) or bare timeline names (string or string[]).", Required = false)]
            public string[] paths { get; set; }

            [ToolParameter("One or more bare timeline names resolved under EdSpellTimelineExportUtil.C_FOLDER (string or string[]; can be combined with or used instead of 'paths').", Required = false)]
            public string[] names { get; set; }

            [ToolParameter("Reimport each requested .playable before loading so external disk edits are picked up without a full project refresh (default true).", Required = false, DefaultValue = "true")]
            public bool refresh_before_export { get; set; } = true;

            [ToolParameter("Validate timelines only without writing TimeAction .asset outputs (default false).", Required = false, DefaultValue = "false")]
            public bool dry_run { get; set; }
        }

        public static object HandleCommand(JObject @params)
        {
            @params ??= new JObject();
            try
            {
                if (EditorApplication.isPlaying || EditorApplication.isPlayingOrWillChangePlaymode)
                    return new ErrorResponse("timeline_export cannot run during Play Mode. Exit Play Mode first.");

                if (EditorApplication.isCompiling || EditorApplication.isUpdating)
                    return new ErrorResponse("Unity is currently compiling or updating assets. Retry once idle.");

                var rawInputs = new List<(string value, bool bareNameOnly)>();
                var parseErrors = new List<object>();

                CollectInputs(@params["paths"], bareNameOnly: false, rawInputs, parseErrors);
                CollectInputs(@params["path"], bareNameOnly: false, rawInputs, parseErrors);
                CollectInputs(@params["names"], bareNameOnly: true, rawInputs, parseErrors);
                CollectInputs(@params["name"], bareNameOnly: true, rawInputs, parseErrors);

                if (rawInputs.Count == 0 && parseErrors.Count == 0)
                    return new ErrorResponse("At least one .playable path or timeline name must be provided via 'paths' or 'names'.");

                var refreshBeforeExport = ParseBool(@params["refresh_before_export"], defaultValue: true);
                var dryRun = ParseBool(@params["dry_run"], defaultValue: false);

                var validTimelines = new List<(string input, string assetPath, TimelineAsset asset)>();
                var seenPaths = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                var failed = new List<object>(parseErrors);

                foreach (var entry in rawInputs)
                {
                    if (!TryResolvePlayablePath(entry.value, entry.bareNameOnly, out var assetPath, out var resolveError))
                    {
                        failed.Add(new { input = entry.value, reason = resolveError });
                        continue;
                    }

                    if (!seenPaths.Add(assetPath))
                        continue;

                    if (refreshBeforeExport)
                        AssetDatabase.ImportAsset(assetPath, ImportAssetOptions.ForceUpdate);

                    var timeline = AssetDatabase.LoadAssetAtPath<TimelineAsset>(assetPath);
                    if (timeline == null)
                    {
                        failed.Add(new { input = entry.value, playable_path = assetPath, reason = "Failed to load TimelineAsset (check YAML parse errors in Console)." });
                        continue;
                    }

                    if (string.IsNullOrEmpty(AssetDatabase.GetAssetPath(timeline)))
                    {
                        failed.Add(new { input = entry.value, playable_path = assetPath, reason = "Loaded TimelineAsset has no valid AssetDatabase path." });
                        continue;
                    }

                    // Pre-validate before calling EdSpellTimelineExportUtil so invalid clips never pop modal EditorLog.DisplayErrorDialog.
                    var validate = timeline.ValidateTimeActionAssets();
                    if (!validate.success)
                    {
                        failed.Add(new { input = entry.value, playable_path = assetPath, reason = $"ValidateTimeActionAssets failed: {validate.error}" });
                        continue;
                    }

                    if (!SpellTimelineUtil.CollectActions(timeline, out _, out var duration))
                    {
                        failed.Add(new { input = entry.value, playable_path = assetPath, reason = "SpellTimelineUtil.CollectActions failed (invalid clip; see Console)." });
                        continue;
                    }

                    if (!SpellTimelineUtil.CollectSections(timeline, (float)duration, out _))
                    {
                        failed.Add(new { input = entry.value, playable_path = assetPath, reason = "SpellTimelineUtil.CollectSections failed (no valid sections)." });
                        continue;
                    }

                    validTimelines.Add((entry.value, assetPath, timeline));
                }

                var exported = new List<object>();
                if (dryRun)
                {
                    foreach (var item in validTimelines)
                    {
                        var name = Path.GetFileNameWithoutExtension(item.assetPath);
                        exported.Add(new
                        {
                            input = item.input,
                            playable_path = item.assetPath,
                            output_path = TimeActionGroup.GetPath(name),
                            group_name = name,
                            ok = true,
                            dry_run = true
                        });
                    }
                }
                else if (validTimelines.Count > 0)
                {
                    var batch = new List<TimelineAsset>(validTimelines.Count);
                    foreach (var item in validTimelines)
                        batch.Add(item.asset);

                    EdSpellTimelineExportUtil.ExportTimelines(batch, false);

                    foreach (var item in validTimelines)
                    {
                        var name = Path.GetFileNameWithoutExtension(item.assetPath);
                        var outputPath = TimeActionGroup.GetPath(name);
                        var savedGroup = AssetDatabase.LoadAssetAtPath<TimeActionGroup>(outputPath);
                        var ok = savedGroup != null
                            && File.Exists(outputPath)
                            && string.Equals(savedGroup._name, name, StringComparison.Ordinal);

                        if (ok)
                        {
                            exported.Add(new
                            {
                                input = item.input,
                                playable_path = item.assetPath,
                                output_path = outputPath,
                                group_name = savedGroup._name,
                                duration = savedGroup._dura,
                                action_count = savedGroup._actions?.Count ?? 0,
                                section_count = savedGroup._sections?.Count ?? 0,
                                is_dirty = EditorUtility.IsDirty(savedGroup),
                                ok = true
                            });
                        }
                        else
                        {
                            failed.Add(new
                            {
                                input = item.input,
                                playable_path = item.assetPath,
                                output_path = outputPath,
                                reason = "Post-export verification failed (output .asset missing or _name mismatch)."
                            });
                        }
                    }
                }

                var totalUnique = exported.Count + failed.Count;
                var payload = new
                {
                    dry_run = dryRun,
                    requested_count = totalUnique,
                    exported_count = exported.Count,
                    failed_count = failed.Count,
                    exported,
                    failed
                };

                if (failed.Count > 0 && exported.Count == 0)
                    return new ErrorResponse($"timeline_export failed for all {failed.Count} timeline(s).", payload);

                var verb = dryRun ? "Validated" : "Exported";
                return new SuccessResponse($"{verb} {exported.Count}/{totalUnique} timeline(s) (failed: {failed.Count}).", payload);
            }
            catch (Exception ex)
            {
                return new ErrorResponse($"timeline_export failed: {ex.Message}", new { stack_trace = ex.StackTrace });
            }
        }

        private static bool ParseBool(JToken token, bool defaultValue)
        {
            if (token == null || token.Type == JTokenType.Null)
                return defaultValue;
            if (token.Type == JTokenType.Boolean)
                return token.Value<bool>();
            if (token.Type == JTokenType.Integer)
                return token.Value<int>() != 0;
            if (token.Type == JTokenType.String)
            {
                var s = token.ToString().Trim();
                if (bool.TryParse(s, out var b))
                    return b;
                if (s == "1") return true;
                if (s == "0") return false;
            }
            return defaultValue;
        }

        private static void CollectInputs(
            JToken token,
            bool bareNameOnly,
            List<(string value, bool bareNameOnly)> result,
            List<object> errors)
        {
            if (token == null || token.Type == JTokenType.Null)
                return;

            if (token.Type == JTokenType.String)
            {
                var raw = token.ToString().Trim();
                if (string.IsNullOrEmpty(raw))
                    return;

                if (raw.StartsWith("[", StringComparison.Ordinal))
                {
                    try
                    {
                        var parsed = JArray.Parse(raw);
                        foreach (var el in parsed)
                        {
                            var s = el?.ToString()?.Trim();
                            if (!string.IsNullOrEmpty(s))
                                result.Add((s, bareNameOnly));
                        }
                    }
                    catch (Exception ex)
                    {
                        errors.Add(new { input = raw, reason = $"Failed to parse JSON array string: {ex.Message}" });
                    }
                    return;
                }

                result.Add((raw, bareNameOnly));
                return;
            }

            if (token is JArray arr)
            {
                foreach (var el in arr)
                {
                    var s = el?.ToString()?.Trim();
                    if (!string.IsNullOrEmpty(s))
                        result.Add((s, bareNameOnly));
                }
            }
        }

        private static bool HasInvalidPathSegments(string normalized)
        {
            if (string.IsNullOrWhiteSpace(normalized))
                return true;
            if (normalized.IndexOf('\0') >= 0)
                return true;
            foreach (var seg in normalized.Split('/'))
            {
                if (seg == "..")
                    return true;
            }
            return false;
        }

        private static bool TryResolvePlayablePath(string input, bool bareNameOnly, out string assetPath, out string error)
        {
            assetPath = string.Empty;
            error = string.Empty;

            var normalized = (input ?? string.Empty).Replace('\\', '/').Trim();
            if (HasInvalidPathSegments(normalized))
            {
                error = $"Invalid timeline path/name (empty or contains '..'): '{input}'";
                return false;
            }

            // Reject absolute filesystem paths (Unix /... or Windows C:/...)
            if (normalized.StartsWith("/", StringComparison.Ordinal) ||
                (normalized.Length >= 2 && normalized[1] == ':'))
            {
                error = $"Absolute paths are not allowed; pass a project-relative 'Assets/.../*.playable' path or bare timeline name: '{input}'";
                return false;
            }

            if (normalized.StartsWith("Assets/", StringComparison.OrdinalIgnoreCase))
            {
                var ext = Path.GetExtension(normalized);
                if (!string.IsNullOrEmpty(ext) && !ext.Equals(".playable", StringComparison.OrdinalIgnoreCase))
                {
                    error = $"Expected a .playable file, got '{ext}': {normalized}";
                    return false;
                }
                if (string.IsNullOrEmpty(ext))
                    normalized += ".playable";

                if (!File.Exists(normalized))
                {
                    error = $"Playable file not found: {normalized}";
                    return false;
                }
                assetPath = normalized;
                return true;
            }

            if (bareNameOnly && normalized.Contains("/"))
            {
                error = $"Parameter 'names' expects bare timeline names (no '/'); pass full 'Assets/...' paths via 'paths': '{input}'";
                return false;
            }

            if (normalized.Contains("/"))
            {
                error = $"Relative paths must start with 'Assets/': '{input}'";
                return false;
            }

            var extBare = Path.GetExtension(normalized);
            if (!string.IsNullOrEmpty(extBare) && !extBare.Equals(".playable", StringComparison.OrdinalIgnoreCase))
            {
                error = $"Expected a .playable name without non-playable extension '{extBare}': '{input}'";
                return false;
            }

            var targetFileName = string.IsNullOrEmpty(extBare) ? normalized + ".playable" : normalized;

            if (!Directory.Exists(EdSpellTimelineExportUtil.C_FOLDER))
            {
                error = $"Timeline root folder not found: {EdSpellTimelineExportUtil.C_FOLDER}";
                return false;
            }

            var matches = Directory.GetFiles(EdSpellTimelineExportUtil.C_FOLDER, targetFileName, SearchOption.AllDirectories);
            if (matches.Length == 0)
            {
                error = $"No .playable named '{targetFileName}' found under {EdSpellTimelineExportUtil.C_FOLDER}.";
                return false;
            }
            if (matches.Length > 1)
            {
                error = $"Ambiguous timeline name '{targetFileName}' matched {matches.Length} files; pass full Assets/... path.";
                return false;
            }

            var resolved = matches[0].Replace('\\', '/');
            if (!resolved.StartsWith("Assets/", StringComparison.OrdinalIgnoreCase))
            {
                error = $"Resolved path is outside Assets/: {resolved}";
                return false;
            }

            assetPath = resolved;
            return true;
        }
    }
}

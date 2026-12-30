using System;
using System.Collections.Generic;
using System.IO;
using System.Reflection;
using System.Text;
using System.Threading;
using UnityEngine;
using UnityEngine.Rendering;
using EcoEngine.Rendering.Universal;
using UnityEngine.SceneManagement;

// MagicaClothV2 是 autoReferenced 的运行时程序集，Player 与 Editor 都可见，
// 所以放在条件编译外面（v1 把它关在 UNITY_EDITOR 里，Player 构建会编不过）。
using MagicaCloth2;
#if UNITY_EDITOR
using UnityEditor;
#endif

namespace Performance.MacGPU
{
    /// <summary>
    /// macOS / Metal 渲染适配入口（v2）。
    ///
    /// ── v1 的问题（本次重做的原因） ─────────────────────────────────────
    /// 1. 黑名单全降级：SSGI/SSR/体积云/体积光/海面/雾/天空/SSS/GTAO… 十几个 feature 一律
    ///    SetActive(false)，等于把画面砍掉一个世代。
    /// 2. 会落盘：AutoDisableHeavyRendererFeatures 把 m_Active=0 写进 urp_renderer.asset，
    ///    "Save Project" 一次就永久生效（8 月"世界几何全没"事故的成因）。
    /// 3. dummy ComputeBuffer 覆盖式绑定 → 崩溃级花屏（已定位：覆盖了引擎的真 buffer）。
    /// 4. MagicaCloth 一律隔离 → 布料完全不模拟。
    /// 5. 每帧反射扫全部程序集 + Resources.FindObjectsOfTypeAll<GameObject>() → 自己就是卡顿源。
    /// 6. TriggerAutoReduce 会在一个会话里把 renderScale 从 0.9 连降到 0.5。
    /// 7. 关掉全局 OcclusionCulling、关 HiZ、冻结 GPU instancing 的 BoundsCheckCode →
    ///    为了"修卡顿"反而让世界按视角丢物件/多画。
    /// 8. 强行打开项目已经关闭的 [Engine] Virtual Geometry（restoreVirtualGeometryInPlay）。
    ///
    /// ── v2 的做法 ───────────────────────────────────────────────────────
    /// 1. 画质走项目自带的 GraphicQualitySettings 档位（MacQualityProfile），按档降参不关 feature；
    ///    只丢红线允许的粒子类 feature。
    /// 2. 绝不写盘：档位只在内存改，退出 Play 还原。
    /// 3. Metal 丢 draw 按根因修（MacMetalBufferGuard），且只在引擎没绑时兜底。
    /// 4. MagicaCloth 默认保留，用官方 API 限模拟频率/单帧次数；需要时才隔离。
    /// 5. 没有任何每帧反射扫描；相机 hook 只在 BeginCameraRendering 补 buffer。
    /// 6. 自适应只降一档、有下限、有次数上限。
    /// 7. 不碰剔除系统、不碰 instancing、不碰 BigWorld 分块加载。
    /// 8. VG 修复 pass 只在项目真的启用 VG 时注入。
    /// </summary>
    [DisallowMultipleComponent]
    public class MacGPUSafeGuard : MonoBehaviour
    {
        [Header("Config")]
        [Tooltip("留空则用内置默认值（不落盘、不改项目资产）。")]
        public MacGPUConfig config;

        [Header("Runtime Status (read-only)")]
        [SerializeField] private bool _isMac;
        [SerializeField] private bool _isMetal;
        [SerializeField] private bool _applied;
        [SerializeField] private int _adaptiveSteps;
        [SerializeField] private float _currentFrameTimeMs;
        [SerializeField] private float _averageFrameTimeMs;
        [SerializeField] private string _lastLog;

        private static MacGPUSafeGuard s_instance;
        private static bool s_hooked;
        private static Thread s_heartbeatThread;
        private static bool s_heartbeatRunning;

        private readonly Queue<float> _frameTimes = new Queue<float>(120);
        private int _consecutiveSlowFrames;
        private int _consecutiveFastFrames;
        private bool _vgFixInjected;
        private bool _magicaTuned;
        private bool _restored;
        private bool _editorSkipWarned;
        private float _nextMaintain;
        private float _nextFpsReport;
        private readonly List<string> _applyNotes = new List<string>(16);

        // 与 XYY_Mac_Helper.app 的数据目录一致：心跳 / playmode 状态 / apply 报告都写这里，
        // watchdog 从这里读心跳。改名后三方必须同一个目录，否则 watchdog 读不到心跳。
        private const string C_STATE_DIR = "XYY_Mac_Helper";

        // ── 重复日志去重 ─────────────────────────────────────────────────────
        // 项目里有每帧刷几百条的 Debug 断言（实测 DataUnion 类型不匹配 514 条/秒、日志 44MB/分钟）。
        // Debug.Log 的成本大头在"生成调用栈 + 写文件"，这些都在 handler 之前发生，
        // 所以必须换掉 logHandler 才能在源头省掉，Console 的 Collapse 按钮没用。
        private sealed class DedupeLogHandler : ILogHandler
        {
            private struct Entry { public int suppressed; public float nextAllowed; }

            private readonly ILogHandler _inner;
            private readonly float _window;
            private readonly Dictionary<string, Entry> _map = new Dictionary<string, Entry>(128);

            internal static int SuppressedTotal;
            internal static string LastFormat = "";
            internal static object[] LastArgs;

            internal DedupeLogHandler(ILogHandler inner, float windowSeconds)
            {
                _inner = inner;
                _window = Mathf.Max(0.2f, windowSeconds);
            }

            internal static string FormatLastKey()
            {
                string fmt = LastFormat ?? "";
                object[] args = LastArgs;
                if (args == null || args.Length == 0)
                    return fmt;
                if (args.Length == 1 && fmt == "{0}")
                    return args[0]?.ToString() ?? "";
                try { return string.Format(fmt, args); }
                catch { return fmt; }
            }

            public void LogFormat(LogType type, UnityEngine.Object context, string format, params object[] args)
            {
                string key;
                int argLen = args == null ? 0 : args.Length;
                if (argLen == 0)
                    key = ((int)type).ToString() + "|" + format;
                else if (argLen == 1)
                    key = ((int)type).ToString() + "|" + format + "|" + args[0];
                else if (argLen == 2)
                    key = ((int)type).ToString() + "|" + format + "|" + args[0] + "," + args[1];
                else
                    key = ((int)type).ToString() + "|" + format + "|" + args[0] + "," + args[1] + "#" + argLen;

                float now = Time.realtimeSinceStartup;
                Entry e;
                if (_map.TryGetValue(key, out e))
                {
                    if (now < e.nextAllowed)
                    {
                        if (e.suppressed < 1000000) e.suppressed++;
                        _map[key] = e;
                        SuppressedTotal++;
                        LastFormat = format;
                        LastArgs = args;
                        return;
                    }
                    SuppressedTotal += e.suppressed;
                    e.suppressed = 0;
                    e.nextAllowed = now + _window;
                    _map[key] = e;
                }
                else
                {
                    if (_map.Count > 4000) _map.Clear();      // 防止 key 无限膨胀
                    _map[key] = new Entry { nextAllowed = now + _window };
                }
                _inner.LogFormat(type, context, format, args);
            }

            public void LogException(Exception exception, UnityEngine.Object context)
            {
                _inner.LogException(exception, context);
            }
        }

        private static ILogHandler s_originalHandler;
        private static DedupeLogHandler s_dedupeHandler;
        private float _nextSuppressReport;
        private int _lastHitchFrame = -1;

        private void InstallLogFilter()
        {
            if (!config.dedupeRepeatedLogs || s_dedupeHandler != null)
                return;
            s_originalHandler = Debug.unityLogger.logHandler;
            s_dedupeHandler = new DedupeLogHandler(s_originalHandler, config.dedupeWindowSeconds);
            Debug.unityLogger.logHandler = s_dedupeHandler;
        }

        private static void RemoveLogFilter()
        {
            if (s_dedupeHandler == null)
                return;
            if (s_originalHandler != null)
                Debug.unityLogger.logHandler = s_originalHandler;
            s_dedupeHandler = null;
        }

        // ── 生命周期 ─────────────────────────────────────────────────────────

        private static long s_lastMainThreadBeatUnix;
        private static bool s_savedLogStackTraceValid;
        private static StackTraceLogType s_savedLogStackTrace;
        private static bool s_savedWarningStackTraceValid;
        private static StackTraceLogType s_savedWarningStackTrace;
        private static bool s_savedTargetFrameRateValid;
        private static int s_savedTargetFrameRate;
        private static bool s_savedStreamingValid;
        private static bool s_savedStreamingActive;
        private static float s_savedStreamingBudget;

        private float _nextMainThreadBeat;

        private void Awake()
        {
            if (config == null)
                config = ScriptableObject.CreateInstance<MacGPUConfig>();

            _isMac = Application.platform == RuntimePlatform.OSXEditor
                  || Application.platform == RuntimePlatform.OSXPlayer;
            _isMetal = SystemInfo.graphicsDeviceType == GraphicsDeviceType.Metal;

            if (!_isMac || (config.enableOnlyOnMetal && !_isMetal))
            {
                Log($"跳过：platform={Application.platform} graphics={SystemInfo.graphicsDeviceType}");
                enabled = false;
                return;
            }

            s_instance = this;
            DontDestroyOnLoad(gameObject);
            InstallLogFilter();
            UnityEngine.SceneManagement.SceneManager.sceneLoaded += OnSceneLoaded;
            RenderPipelineManager.activeRenderPipelineCreated += ResetCloudState;
            MacQualityProfile.OnProfileApplied += OnProfileAppliedRefreshReport;
            MacQualityProfile.OnUserRenderScaleChanged += OnUserRenderScaleChangedResetAdaptive;
            ApplyAll("Awake");
            HookCameraRendering();
        }

        private void OnUserRenderScaleChangedResetAdaptive()
        {
            _adaptiveSteps = 0;
            _consecutiveSlowFrames = 0;
            _consecutiveFastFrames = 0;
        }

        private void OnSceneLoaded(Scene scene, LoadSceneMode mode)
        {
            MacQualityProfile.NotifySceneChanged();
            ResetCloudTuneHysteresis();
        }

        private void OnProfileAppliedRefreshReport()
        {
            if (config != null && config.writeApplyReport)
                WriteApplyReport("ProfileApplied");
        }

        private void OnEnable()
        {
            if (s_instance == null)
                s_instance = this;
        }

        private void OnDestroy()
        {
            if (s_instance == this)
                s_instance = null;
            UnityEngine.SceneManagement.SceneManager.sceneLoaded -= OnSceneLoaded;
            RenderPipelineManager.activeRenderPipelineCreated -= ResetCloudState;
            MacQualityProfile.OnProfileApplied -= OnProfileAppliedRefreshReport;
            MacQualityProfile.OnUserRenderScaleChanged -= OnUserRenderScaleChangedResetAdaptive;
            UnhookCameraRendering();
            RemoveLogFilter();
        }

        private void OnApplicationQuit()
        {
            RestoreAll();
        }

        private void Update()
        {
            if (!_applied || config == null)
                return;

            ApplyMagicaTuning();
            MaintainClouds();
            ReportSuppressedLogsAndHitches();

            float now = Time.unscaledTime;
            if (now >= _nextMainThreadBeat)
            {
                _nextMainThreadBeat = now + 1f;
                Interlocked.Exchange(ref s_lastMainThreadBeatUnix, DateTimeOffset.UtcNow.ToUnixTimeSeconds());
            }

            // 画质档位漂移检查（玩家设置/热更可能改回去），2s 一次，命中才写
            MacQualityProfile.Maintain(config, now);

            // 相机是运行时陆续创建的（BigWorld 分块/热更），隔一段时间补一次
            if (now >= _nextMaintain)
            {
                _nextMaintain = now + 3f;
                if (!MacQualityProfile.AllowSerializedMutation(config) && !_editorSkipWarned)
                {
                    _editorSkipWarned = true;
                    Log("Editor 下跳过画质封顶 / RenderScale / VSync / 相机 HDR（已在 config 中禁用 allowEditorSerializedMutation）。");
                }
                MacQualityProfile.Apply(config);
            }

            if (!config.enableAdaptiveRenderScale)
                return;

            float frameMs = Time.unscaledDeltaTime * 1000f;
            _currentFrameTimeMs = frameMs;
            _frameTimes.Enqueue(frameMs);
            while (_frameTimes.Count > 120)
                _frameTimes.Dequeue();

            float sum = 0f;
            foreach (float v in _frameTimes) sum += v;
            _averageFrameTimeMs = _frameTimes.Count > 0 ? sum / _frameTimes.Count : 0f;

            if (now >= _nextFpsReport)
            {
                if (_nextFpsReport > 0f && _frameTimes.Count >= 30 && _averageFrameTimeMs > 0.1f)
                {
                    float avgFps = 1000f / _averageFrameTimeMs;
                    var urp = UniversalRenderPipeline.asset;
                    float rs = urp != null ? urp.renderScale : 0f;
                    Log($"帧率统计：均帧 {_averageFrameTimeMs:F1}ms ({avgFps:F1} fps) | RenderScale={rs:F2} | 屏幕 {Screen.width}×{Screen.height}");
                }
                _nextFpsReport = now + 30f;
            }

            float stepUpBudgetMs = config.targetFrameRate > 0
                ? Mathf.Max(12f, (1000f / Mathf.Max(30, config.targetFrameRate)) + 1.2f)
                : 12f;

            if (frameMs > config.frameTimeWarningThresholdMs)
            {
                // 单帧 >250ms 通常是切图/Shader编译/同步IO卡顿而非持续GPU填充率过载，不把 RenderScale 误压到底
                if (frameMs < 250f)
                    _consecutiveSlowFrames++;
                _consecutiveFastFrames = 0;
            }
            else
            {
                if (_consecutiveSlowFrames > 0)
                    _consecutiveSlowFrames--;
                if (config.enableAdaptiveStepUp && _adaptiveSteps > 0
                    && _averageFrameTimeMs > 0f && _averageFrameTimeMs <= stepUpBudgetMs)
                    _consecutiveFastFrames++;
                else
                    _consecutiveFastFrames = 0;
            }

            if (_consecutiveSlowFrames >= config.consecutiveDangerFramesToTrigger)
                StepDownRenderScale();
            else if (config.enableAdaptiveStepUp && _adaptiveSteps > 0 && _consecutiveFastFrames >= 180)
                StepUpRenderScale();
        }

        private float _nextCloudMaintain;

        private void ReportSuppressedLogsAndHitches()
        {
            // 掉帧：单帧超过阈值就记一条（同一帧只记一次），用来对"突然掉帧"归因
            if (config.logFrameHitches)
            {
                float ms = Time.unscaledDeltaTime * 1000f;
                if (ms >= config.hitchThresholdMs && _lastHitchFrame != Time.frameCount)
                {
                    _lastHitchFrame = Time.frameCount;
                    Log($"掉帧：本帧 {ms:F0}ms（帧 {Time.frameCount}）");
                }
            }

            // 被去重抑制的日志，每 30 秒汇总一行，避免"静默丢日志"
            if (config.dedupeRepeatedLogs && Time.unscaledTime >= _nextSuppressReport)
            {
                if (_nextSuppressReport > 0f && DedupeLogHandler.SuppressedTotal > 0)
                {
                    Log($"已抑制重复日志 {DedupeLogHandler.SuppressedTotal} 条（最近一条：{Trunc(DedupeLogHandler.FormatLastKey(), 80)}）");
                    DedupeLogHandler.SuppressedTotal = 0;
                }
                _nextSuppressReport = Time.unscaledTime + 30f;
            }
        }

        private static string Trunc(string s, int max)
        {
            if (string.IsNullOrEmpty(s)) return "";
            return s.Length <= max ? s : s.Substring(0, max) + "…";
        }

        private void MaintainClouds()
        {
            if (config == null) return;
            if (config.disableVolumetricClouds)
            {
                // 项目的画质系统会在 Play 中重新 SetActive(true)，所以定期压回去（字段写入，开销可忽略）
                if (Time.unscaledTime < _nextCloudMaintain) return;
                _nextCloudMaintain = Time.unscaledTime + 1f;
                ApplyCloudDisable();
                return;
            }
            TuneCloudPrecompute();
        }

        // ── 云预计算自适应（带迟滞状态机，根治 2↔1 乒乓震荡）──────────────────
        // 项目把 loadPerFrame 写死成 15/30/60，但实际帧时取决于「每块体素量 × 云实例数 × 地图云密度」。
        // v2.19.3 改为迟滞状态机：
        //   1. 单帧 >250ms 视为加载/切图/Shader 尖峰，独立计数过滤；仅连续 >=3 窗异常才触发保护降档；
        //   2. 普通超预算（>1.5×预算）连续命中 2 个 0.5s 窗才降档，降档后进入 10s 冷却期；
        //   3. 冷却期满且连续 8 个 0.5s 窗稳定低负载（<0.6×预算）才 +1 升档。
        // 只改 loadPerFrame —— PrecomputeWorldVDBChunkTask.Setup() 每帧从 settings 拷贝，不触发 pool 重建。
        private const float C_CLOUD_HITCH_FILTER_MS = 250f;
        private const int C_CLOUD_SLOW_WINDOWS_TO_STEP_DOWN = 2;
        private const int C_CLOUD_HITCH_WINDOWS_TO_STEP_DOWN = 3;
        private const int C_CLOUD_STABLE_WINDOWS_TO_STEP_UP = 8;
        private const float C_CLOUD_STEP_UP_COOLDOWN_SEC = 10f;

        private int _cloudLoad;
        private float _nextCloudTune;
        private int _cloudSlowWindows;
        private int _cloudStableWindows;
        private int _cloudHitchWindows;
        private int _cloudFilteredHitchCount;
        private float _cloudStepUpAllowedAfter;

        private void ResetCloudTuneHysteresis()
        {
            _cloudSlowWindows = 0;
            _cloudStableWindows = 0;
            _cloudHitchWindows = 0;
            _cloudFilteredHitchCount = 0;
            _cloudStepUpAllowedAfter = 0f;
        }

        private void TuneCloudPrecompute()
        {
            if (config == null || !config.cloudAdaptiveLoad || config.cloudPrecomputeTier <= 0)
                return;
            float now = Time.unscaledTime;
            if (now < _nextCloudTune)
                return;
            _nextCloudTune = now + 0.5f;              // 2 次/秒，自己别成为负担

            int cap = Mathf.Max(1, config.cloudLoadPerFrameMax);
            float budget = Mathf.Max(4, config.cloudFrameBudgetMs);
            if (_cloudLoad <= 0) _cloudLoad = Mathf.Clamp(config.cloudInitialLoadPerFrame, 1, cap);

            float frameMs = Time.unscaledDeltaTime * 1000f;
            int next = _cloudLoad;
            string reason = null;

            if (frameMs > C_CLOUD_HITCH_FILTER_MS)
            {
                _cloudFilteredHitchCount++;
                _cloudHitchWindows++;
                _cloudStableWindows = 0;
                if (_cloudHitchWindows >= C_CLOUD_HITCH_WINDOWS_TO_STEP_DOWN)
                {
                    next = Mathf.Max(1, _cloudLoad / 2);
                    _cloudHitchWindows = 0;
                    _cloudSlowWindows = 0;
                    _cloudStepUpAllowedAfter = now + C_CLOUD_STEP_UP_COOLDOWN_SEC;
                    reason = $"连续 {C_CLOUD_HITCH_WINDOWS_TO_STEP_DOWN} 窗长帧异常（当前 {frameMs:F0}ms，累计过滤长帧 {_cloudFilteredHitchCount}）";
                }
            }
            else
            {
                _cloudHitchWindows = 0;
                if (frameMs > budget * 1.5f)
                {
                    _cloudSlowWindows++;
                    _cloudStableWindows = 0;
                    if (_cloudSlowWindows >= C_CLOUD_SLOW_WINDOWS_TO_STEP_DOWN)
                    {
                        next = Mathf.Max(1, _cloudLoad / 2);
                        _cloudSlowWindows = 0;
                        _cloudStepUpAllowedAfter = now + C_CLOUD_STEP_UP_COOLDOWN_SEC;
                        reason = $"连续 {C_CLOUD_SLOW_WINDOWS_TO_STEP_DOWN} 窗超预算（当前 {frameMs:F0}ms，预算 {budget:F0}ms）";
                    }
                }
                else if (frameMs < budget * 0.6f)
                {
                    _cloudSlowWindows = 0;
                    if (now >= _cloudStepUpAllowedAfter)
                    {
                        _cloudStableWindows++;
                        if (_cloudStableWindows >= C_CLOUD_STABLE_WINDOWS_TO_STEP_UP)
                        {
                            next = Mathf.Min(cap, _cloudLoad + 1);
                            _cloudStableWindows = 0;
                            reason = $"冷却后连续 {C_CLOUD_STABLE_WINDOWS_TO_STEP_UP} 窗稳定（当前 {frameMs:F0}ms，预算 {budget:F0}ms）";
                        }
                    }
                    else
                    {
                        _cloudStableWindows = 0;
                    }
                }
                else
                {
                    // 迟滞死区 [0.6×预算, 1.5×预算]：保持现档位不动
                    _cloudSlowWindows = 0;
                    _cloudStableWindows = 0;
                }
            }

            if (next == _cloudLoad) return;

            var pre = GetCloudPrecomputeSettings();
            if (pre != null && pre.loadPerFrame != next)
            {
                pre.loadPerFrame = next;
                Log($"云预计算自适应：每帧块数 {_cloudLoad}→{next}（{reason}）");
            }
            _cloudLoad = next;
        }

        // ── 应用 ─────────────────────────────────────────────────────────────

        private void ApplyAll(string source)
        {
            try
            {
                Log($"========== Mac 渲染适配 v2 应用（{source}）==========");
                Log($"Metal={_isMetal} device={SystemInfo.graphicsDeviceName} shaderLevel={SystemInfo.graphicsShaderLevel}");

#if UNITY_EDITOR
                if (Application.isPlaying && MacQualityProfile.AllowSerializedMutation(config))
                    EnsureRenderAssetSnapshotBeforeMutation();
#endif
                if (!MacQualityProfile.AllowSerializedMutation(config) && !_editorSkipWarned)
                {
                    _editorSkipWarned = true;
                    Log("Editor 下跳过画质封顶 / RenderScale / VSync / 相机 HDR（已在 config 中禁用 allowEditorSerializedMutation）。");
                }
                MacQualityProfile.Apply(config);
                MacMetalBufferGuard.Initialize(config);
                ApplyVirtualGeometryFix();
                ApplyTextureStreaming();
                ApplyRuntimeEditorFluency();
                ApplyMagicaTuning();
                _cloudLoad = Mathf.Clamp(config.cloudInitialLoadPerFrame, 1, Mathf.Max(1, config.cloudLoadPerFrameMax));
                ResetCloudTuneHysteresis();
                if (config.disableVolumetricClouds)
                    ApplyCloudDisable();
                else
                    EnforceCloudBudgetPreRender(config, _cloudLoad);
#if UNITY_EDITOR
                if (Application.isPlaying)
                {
                    Interlocked.Exchange(ref s_lastMainThreadBeatUnix, DateTimeOffset.UtcNow.ToUnixTimeSeconds());
                    StartHeartbeat();
                    if (config.disallowAutoRefreshInPlayMode)
                        LockAutoRefreshForPlayMode();
                    if (SceneView.sceneViews.Count > 0)
                        Log("提示：当前存在已打开的 Scene 视图；若与 Game 视图同屏可见会每帧双倍渲染，测帧率请将 Scene 切到后台标签页或开 Maximize On Play。");
                }
#endif

                _applied = true;
                _applyNotes.Add($"--- {source} @ {DateTime.Now:HH:mm:ss} ---");
                CollectReport();

                if (config.writeApplyReport)
                    WriteApplyReport(source);

                Log("=======================================================");
            }
            catch (Exception e)
            {
                Debug.LogError($"[MacGPUSafeGuard] 应用失败：{e}");
            }
        }

        /// <summary>
        /// VG（Virtual Geometry）在 Metal 上的可见性剔除用 CPU 投影，转镜头会闪/丢。
        /// 项目当前已把 [Engine] Virtual Geometry 关掉，此时不需要也不应该注入。
        /// </summary>
        private void ApplyVirtualGeometryFix()
        {
            if (!config.enableVirtualGeometryGpuProjectionFix)
                return;
            if (_vgFixInjected || !Application.isPlaying)
                return;
            if (!IsFeatureActiveByName("[Engine] Virtual Geometry"))
            {
                Log("VG 未启用，跳过 VG 投影修复（避免无意义 pass）");
                return;
            }

            try
            {
                var cameras = Camera.allCameras;
                for (int i = 0; i < cameras.Length; i++)
                {
                    var cam = cameras[i];
                    if (cam == null || cam.cameraType != CameraType.Game)
                        continue;

                    var additional = FindAdditionalCameraData(cam);
                    if (additional == null)
                        continue;

                    var prop = additional.GetType().GetProperty("scriptableRenderer",
                        BindingFlags.Public | BindingFlags.Instance);
                    var renderer = prop?.GetValue(additional);
                    if (renderer == null)
                        continue;

                    var listField = FindField(renderer.GetType(), "m_RendererFeatures");
                    if (!(listField?.GetValue(renderer) is System.Collections.IList list))
                        continue;

                    bool exists = false;
                    for (int f = 0; f < list.Count; f++)
                    {
                        if (list[f] is MacVgGpuVpFixFeature)
                        {
                            exists = true;
                            break;
                        }
                    }
                    if (exists)
                        continue;

                    var feature = ScriptableObject.CreateInstance<MacVgGpuVpFixFeature>();
                    feature.Create();
                    list.Add(feature);
                    _vgFixInjected = true;
                    Log($"注入 VG 投影修复 pass 到 {cam.name}");
                }
            }
            catch (Exception e)
            {
                Debug.LogWarning($"[MacGPUSafeGuard] VG 投影修复注入失败：{e.Message}");
            }
        }

        /// <summary>
        /// MagicaCloth：v1 一律隔离（布料全不模拟，还把 Process 标脏 dispose）。
        /// v2 默认保留模拟，只用官方 API 限频率/单帧次数削 CPU 尖峰。
        /// 隔离只在 config.quarantineMagicaCloth 打开时做（真遇到布料硬崩再用）。
        /// </summary>
        // ── 贴图 Mip 流式加载 ──────────────────────────────────────────────
        // 实测（M5 Pro / 大世界 / Play 180s）：开着 54.3fps、150ms 以上卡顿 57 次；
        // 关掉 260.3fps、卡顿 4 次。sample 显示渲染线程在 UnityGfxDeviceWorker 上做纹理上传
        // （agxsTwiddleAddressCommon 占 5% 采样），边跑边传 → 一阵一阵卡。
        // 只改运行时 QualitySettings，不碰资产；退出 Play 随进程结束自然还原。
        private void ApplyTextureStreaming()
        {
            if (!config.disableTextureStreamingOnMac)
                return;
            try
            {
                if (!s_savedStreamingValid)
                {
                    s_savedStreamingActive = QualitySettings.streamingMipmapsActive;
                    s_savedStreamingBudget = QualitySettings.streamingMipmapsMemoryBudget;
                    s_savedStreamingValid = true;
                }
                bool was = QualitySettings.streamingMipmapsActive;
                if (was)
                    QualitySettings.streamingMipmapsActive = false;
                if (config.textureStreamingBudgetMB > 0)
                    QualitySettings.streamingMipmapsMemoryBudget = config.textureStreamingBudgetMB;
                if (was)
                    Log($"关闭贴图 Mip 流式加载（budget → {QualitySettings.streamingMipmapsMemoryBudget}MB）："
                        + "Mac 上渲染线程的纹理上传是周期性掉帧的主因。");
            }
            catch (Exception e)
            {
                Log($"设置贴图流式加载失败：{e.Message}");
            }
        }

        private void ApplyRuntimeEditorFluency()
        {
            if (config.disableInfoLogStackTraceOnMac)
            {
                try
                {
                    if (!s_savedLogStackTraceValid)
                    {
                        s_savedLogStackTrace = Application.GetStackTraceLogType(LogType.Log);
                        s_savedLogStackTraceValid = true;
                    }
                    if (Application.GetStackTraceLogType(LogType.Log) != StackTraceLogType.None)
                    {
                        Application.SetStackTraceLogType(LogType.Log, StackTraceLogType.None);
                        Log("已关闭普通日志（LogType.Log）调用栈捕获（保留 Warning/Error/Exception）");
                    }
                }
                catch (Exception e)
                {
                    Log($"设置日志调用栈失败：{e.Message}");
                }
            }

            if (config.disableWarningLogStackTraceOnMac)
            {
                try
                {
                    if (!s_savedWarningStackTraceValid)
                    {
                        s_savedWarningStackTrace = Application.GetStackTraceLogType(LogType.Warning);
                        s_savedWarningStackTraceValid = true;
                    }
                    if (Application.GetStackTraceLogType(LogType.Warning) != StackTraceLogType.None)
                    {
                        Application.SetStackTraceLogType(LogType.Warning, StackTraceLogType.None);
                        Log("已关闭 Warning 日志调用栈捕获（保留 Error/Exception/Assert）");
                    }
                }
                catch (Exception e)
                {
                    Log($"设置 Warning 日志调用栈失败：{e.Message}");
                }
            }

            if (Application.isEditor && config.applyEditorTargetFrameRate && config.targetFrameRate > 0)
            {
                try
                {
                    if (!s_savedTargetFrameRateValid)
                    {
                        s_savedTargetFrameRate = Application.targetFrameRate;
                        s_savedTargetFrameRateValid = true;
                    }
                    if (Application.targetFrameRate != config.targetFrameRate)
                    {
                        Application.targetFrameRate = config.targetFrameRate;
                        Log($"Editor Play 限帧 targetFrameRate → {config.targetFrameRate}（纯运行时，退出还原）");
                    }
                }
                catch (Exception e)
                {
                    Log($"设置 targetFrameRate 失败：{e.Message}");
                }
            }
        }

        private float _nextMagicaScan;
        private float _magicaScanInterval = 5f;

        private void ApplyMagicaTuning()
        {
            // 全局参数只需设一次
            if (!_magicaTuned)
            {
                try
                {
                    if (config.magicaSimulationFrequency > 0)
                        MagicaManager.SetSimulationFrequency(config.magicaSimulationFrequency);
                    if (config.magicaMaxSimulationCountPerFrame > 0)
                        MagicaManager.SetMaxSimulationCountPerFrame(config.magicaMaxSimulationCountPerFrame);
                    _magicaTuned = true;
                }
                catch (Exception e)
                {
                    Log($"MagicaCloth 参数调整跳过：{e.Message}");
                    _magicaTuned = true;
                }
            }

            if (!config.disableMagicaClothOnMac && !config.quarantineMagicaCloth)
                return;

            // 布料是随角色流式生成的，隔一段时间补扫一次；
            // 关的是场景里组件实例的 enabled，属于运行时状态，不是资产序列化字段，退出 Play 自然还原。
            if (Time.unscaledTime < _nextMagicaScan)
                return;
            // 全场景扫描有成本（大世界几万个对象），所以按实测耗时自适应：
            // 平时 3 秒一次，扫一次超过 4ms 就退到 15 秒一次，避免"为了关布料反而自己造成掉帧"。
            float scanStart = Time.realtimeSinceStartup;
            _nextMagicaScan = Time.unscaledTime + Mathf.Max(5f, _magicaScanInterval);

            try
            {
                // 只扫激活中的 MagicaCloth（未激活对象池中的布料不会模拟，用 Exclude 可将 74ms 全场扫描压到 <1ms）
                var cloths = UnityEngine.Object.FindObjectsByType<MagicaCloth>(
                    FindObjectsInactive.Exclude, FindObjectsSortMode.None);
                int n = 0;
                for (int i = 0; i < cloths.Length; i++)
                {
                    var cloth = cloths[i];
                    if (cloth == null || !cloth.enabled)
                        continue;
                    if (!cloth.gameObject.scene.IsValid())
                        continue;
                    cloth.enabled = false;
                    n++;
                }
                if (n > 0)
                    Log($"Mac 屏蔽 MagicaCloth 模拟 {n} 个（disableMagicaClothOnMac）");
            }
            catch (Exception e)
            {
                Log($"MagicaCloth 屏蔽失败：{e.Message}");
            }
            float scanMs = (Time.realtimeSinceStartup - scanStart) * 1000f;
            if (scanMs > 3f && _magicaScanInterval < 20f)
            {
                _magicaScanInterval = 20f;
                Log($"MagicaCloth 扫描耗时 {scanMs:F1}ms，改为 20 秒一次");
            }
        }

        private void StepDownRenderScale()
        {
            _consecutiveSlowFrames = 0;
            _consecutiveFastFrames = 0;

            if (_adaptiveSteps >= config.maxAdaptiveSteps)
                return;

            if (!MacQualityProfile.AllowSerializedMutation(config))
                return;

            var asset = UniversalRenderPipeline.asset;
            if (asset == null)
                return;

            float current = asset.renderScale;
            float next = Mathf.Max(current - config.adaptiveRenderScaleStep, config.renderScaleFloor);
            next = Mathf.Floor(next * 100f) / 100f;
            if (next >= current - 0.005f)
                return;

            asset.renderScale = next;
            _adaptiveSteps++;
            MacQualityProfile.SyncAdaptiveRenderScale(next, _adaptiveSteps * config.adaptiveRenderScaleStep);
            Log($"自适应降档：连续慢帧（均帧 {_averageFrameTimeMs:F1}ms）-> RenderScale {current:F2} -> {next:F2}（第 {_adaptiveSteps}/{config.maxAdaptiveSteps} 档）");
        }

        private void StepUpRenderScale()
        {
            _consecutiveFastFrames = 0;

            if (_adaptiveSteps <= 0)
                return;

            if (!MacQualityProfile.AllowSerializedMutation(config))
                return;

            var asset = UniversalRenderPipeline.asset;
            if (asset == null)
                return;

            float ceiling = MacQualityProfile.ComputeTargetCeiling(config);
            float current = asset.renderScale;
            float next = Mathf.Min(current + config.adaptiveRenderScaleStep, ceiling);
            next = Mathf.Floor(next * 100f) / 100f;
            if (next <= current + 0.005f)
            {
                _adaptiveSteps = 0;
                MacQualityProfile.SyncAdaptiveRenderScale(current, 0f);
                return;
            }

            asset.renderScale = next;
            _adaptiveSteps = Mathf.Max(0, _adaptiveSteps - 1);
            MacQualityProfile.SyncAdaptiveRenderScale(next, _adaptiveSteps * config.adaptiveRenderScaleStep);
            Log($"自适应回升：持续流畅（均帧 {_averageFrameTimeMs:F1}ms）-> RenderScale {current:F2} -> {next:F2}（剩余降档 {_adaptiveSteps}/{config.maxAdaptiveSteps}）");
        }

        // ── 相机 hook ────────────────────────────────────────────────────────

        private static void HookCameraRendering()
        {
            if (s_hooked)
                return;
            RenderPipelineManager.beginCameraRendering += OnBeginCameraRendering;
            s_hooked = true;
        }

        private static void UnhookCameraRendering()
        {
            if (!s_hooked)
                return;
            RenderPipelineManager.beginCameraRendering -= OnBeginCameraRendering;
            s_hooked = false;
        }

        private static void OnBeginCameraRendering(ScriptableRenderContext context, Camera camera)
        {
            if (camera == null || camera.cameraType != CameraType.Game)
                return;
            var inst = s_instance;
            if (inst == null || inst.config == null)
                return;
            MacMetalBufferGuard.ApplyForCamera(inst.config);
            if (inst.config.disableVolumetricClouds)
            {
                ApplyCloudDisable();
            }
            else
            {
                int load = inst._cloudLoad > 0
                    ? inst._cloudLoad
                    : Mathf.Clamp(inst.config.cloudInitialLoadPerFrame, 1, Mathf.Max(1, inst.config.cloudLoadPerFrameMax));
                EnforceCloudBudgetPreRender(inst.config, load);
            }
        }

        // ── 还原 ─────────────────────────────────────────────────────────────

        private void RestoreAll()
        {
            if (_restored)
                return;
            _restored = true;
            ResetCloudState();
            RestoreRuntimeSettings();
            MacQualityProfile.Restore();
            MacMetalBufferGuard.Dispose();
            Log("已还原内存态改动（资产文件未被修改）");
        }

        private static void RestoreRuntimeSettings()
        {
            if (s_savedLogStackTraceValid)
            {
                s_savedLogStackTraceValid = false;
                try { Application.SetStackTraceLogType(LogType.Log, s_savedLogStackTrace); } catch { }
            }
            if (s_savedWarningStackTraceValid)
            {
                s_savedWarningStackTraceValid = false;
                try { Application.SetStackTraceLogType(LogType.Warning, s_savedWarningStackTrace); } catch { }
            }
            if (s_savedTargetFrameRateValid)
            {
                s_savedTargetFrameRateValid = false;
                try { Application.targetFrameRate = s_savedTargetFrameRate; } catch { }
            }
            if (s_savedStreamingValid)
            {
                s_savedStreamingValid = false;
                try
                {
                    QualitySettings.streamingMipmapsActive = s_savedStreamingActive;
                    QualitySettings.streamingMipmapsMemoryBudget = s_savedStreamingBudget;
                }
                catch { }
            }
        }

        // ── 报告 ─────────────────────────────────────────────────────────────

        private void CollectReport()
        {
            _applyNotes.Clear();
            _applyNotes.AddRange(MacQualityProfile.Report);
            var dropped = MacQualityProfile.Dropped;
            if (dropped.Count > 0)
                _applyNotes.Add("dropped: " + string.Join(", ", dropped));
            if (MacMetalBufferGuard.Report.Count > 0)
                _applyNotes.Add("metal-fallback: " + string.Join(", ", MacMetalBufferGuard.Report));
        }

        private void WriteApplyReport(string source)
        {
            try
            {
                CollectReport();
                string dir = Path.Combine(
                    Environment.GetFolderPath(Environment.SpecialFolder.Personal),
                    "Library", "Application Support", C_STATE_DIR);
                Directory.CreateDirectory(dir);

                var sb = new StringBuilder();
                sb.AppendLine($"# Mac render apply report ({source})");
                sb.AppendLine($"time: {DateTime.Now:yyyy-MM-dd HH:mm:ss}");
                sb.AppendLine($"platform: {Application.platform}  device: {SystemInfo.graphicsDeviceName}");
                sb.AppendLine($"graphics: {SystemInfo.graphicsDeviceType}  shaderLevel: {SystemInfo.graphicsShaderLevel}");
                sb.AppendLine($"screen: {Screen.width}x{Screen.height}  targetMaxPixels: {config.targetMaxRenderPixels}  effectiveScale: {MacQualityProfile.EffectiveBaseRenderScale:F2}");
                if (_averageFrameTimeMs > 0.1f)
                    sb.AppendLine($"avgFrameMs: {_averageFrameTimeMs:F1}  avgFps: {(1000f / _averageFrameTimeMs):F1}");
                sb.AppendLine($"unity: {Application.unityVersion}");
                sb.AppendLine();
                sb.AppendLine($"--- {source} @ {DateTime.Now:HH:mm:ss} ---");
                foreach (string line in _applyNotes)
                    sb.AppendLine(line);

                File.WriteAllText(Path.Combine(dir, "last_apply.txt"), sb.ToString());
            }
            catch { }
        }

        // ── 心跳（外部 watchdog 用）───────────────────────────────────────────

        private static string StateDirPath()
        {
            return Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.Personal),
                "Library", "Application Support", C_STATE_DIR);
        }

        private static void StartHeartbeat()
        {
            if (s_heartbeatThread != null)
                return;
            Interlocked.Exchange(ref s_lastMainThreadBeatUnix, DateTimeOffset.UtcNow.ToUnixTimeSeconds());
            s_heartbeatRunning = true;
            s_heartbeatThread = new Thread(() =>
            {
                string dir = StateDirPath();
                try { Directory.CreateDirectory(dir); } catch { }
                string beat = Path.Combine(dir, "heartbeat");
                while (s_heartbeatRunning)
                {
                    try
                    {
                        long ts = Interlocked.Read(ref s_lastMainThreadBeatUnix);
                        File.WriteAllText(beat, ts.ToString());
                    }
                    catch { }
                    Thread.Sleep(2000);
                }
            })
            { IsBackground = true };
            s_heartbeatThread.Start();
        }

        private static void StopHeartbeat()
        {
            s_heartbeatRunning = false;
            s_heartbeatThread = null;
            try
            {
                string beat = Path.Combine(StateDirPath(), "heartbeat");
                if (File.Exists(beat))
                    File.Delete(beat);
            }
            catch { }
        }

        // ── 反射工具（只在初始化时用，不进每帧）─────────────────────────────────

        private static Component FindAdditionalCameraData(Camera cam)
        {
            var comps = cam.GetComponents<Component>();
            for (int i = 0; i < comps.Length; i++)
            {
                var c = comps[i];
                if (c == null)
                    continue;
                if (c.GetType().Name.IndexOf("UniversalAdditionalCameraData", StringComparison.Ordinal) >= 0)
                    return c;
            }
            return null;
        }

        private static FieldInfo FindField(Type type, string name)
        {
            while (type != null)
            {
                var f = type.GetField(name,
                    BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance | BindingFlags.DeclaredOnly);
                if (f != null)
                    return f;
                type = type.BaseType;
            }
            return null;
        }

        private static bool IsFeatureActiveByName(string match)
        {
            try
            {
                var asset = UniversalRenderPipeline.asset;
                if (asset == null)
                    return false;
                var field = typeof(UniversalRenderPipelineAsset).GetField("m_RendererDataList",
                    BindingFlags.NonPublic | BindingFlags.Public | BindingFlags.Instance);
                if (!(field?.GetValue(asset) is ScriptableRendererData[] list))
                    return false;
                for (int i = 0; i < list.Length; i++)
                {
                    var data = list[i];
                    if (data == null)
                        continue;
                    var features = data.rendererFeatures;
                    if (features == null)
                        continue;
                    for (int j = 0; j < features.Count; j++)
                    {
                        var f = features[j];
                        if (f == null || !f.isActive)
                            continue;
                        string n = (f.name ?? string.Empty) + "|" + f.GetType().Name;
                        if (n.IndexOf(match, StringComparison.OrdinalIgnoreCase) >= 0)
                            return true;
                    }
                }
            }
            catch { }
            return false;
        }

        private void Log(string msg)
        {
            _lastLog = msg;
            if (config == null || config.verboseLog)
                Debug.Log($"[MacGPUSafeGuard] {msg}");
        }

        // ── 自动安装 ─────────────────────────────────────────────────────────

        [RuntimeInitializeOnLoadMethod(RuntimeInitializeLoadType.BeforeSceneLoad)]
        private static void AutoInstall()
        {
            var platform = Application.platform;
            if (platform != RuntimePlatform.OSXEditor && platform != RuntimePlatform.OSXPlayer)
                return;

            if (platform == RuntimePlatform.OSXPlayer)
            {
                // 禁止 macOS Development 包在报错时自动弹出内建 Console 面板；完整日志仍写入 Player.log 由 XYY_Mac_Helper 实时读取
                Debug.developerConsoleEnabled = false;
                Debug.developerConsoleVisible = false;
                // 跳过 Windows 3257 条 ShaderVariant 清单自动预热（Metal 下会触发 2 分钟 0.3fps 假死与 1500+ variant not found 刷屏）
                PlayerPrefs.SetInt("SHADER_MANUAL_WARMUP", 1);
            }

            var device = SystemInfo.graphicsDeviceType;
            if (device != GraphicsDeviceType.Metal)
                return;

            if (s_instance != null)
                return;

            var go = new GameObject("[MacGPUSafeGuard]");
            go.AddComponent<MacGPUSafeGuard>();
            Debug.Log("[MacGPUSafeGuard] 已在 Metal 上自动安装");
        }

        // ── 体积云预算与兜底关闭（Mac/Metal）──────────────────────────────────
        // 之前整体关掉体积云是因为：
        //   1. PrecomputeWorldVDBChunk.hlsl / WorldVDBCloudCore.hlsl 越界读在 Metal 返回垃圾值，导致 cloudCount 死循环；
        //   2. ObjectVDBStoreSkyLighting 的 CAS 重试循环在 Metal SIMDgroup 下可能死锁；
        //   3. 旧反射用 BindingFlags.Public 根本拿不到 internal 字段 cloudsPrecomputeSettings，且只在 120/300 帧压档，
        //      第 1 帧仍按 128³×60 + 1GB 池派发把 GPU 干死在 WaitForPendingPresent。
        // 现在通过 HLSL 补丁修掉死循环，并在每帧渲染前（含第 1 帧）用强类型直接锁死低档分块 + 1/4 降采样，
        // 完整保留四层体积云（穹顶 / 铺底 / WorldVDB / ObjectVDB）；退出 Play 由资产快照还原，不写盘。
        private static readonly List<ScriptableRendererFeature> s_cloudFeatures =
            new List<ScriptableRendererFeature>(2);
        private static VolumetricCloudsPrecomputeSettings s_cloudPrecompute;
        private static VolumetricCloudsRayMarchingSettings s_cloudRayMarching;
        private static bool s_cloudDisabledLogged;
        private static bool s_cloudCapLogged;

        private static void ResetCloudState()
        {
            s_cloudFeatures.Clear();
            s_cloudPrecompute = null;
            s_cloudRayMarching = null;
            s_cloudDisabledLogged = false;
            s_cloudCapLogged = false;
            s_instance?.ResetCloudTuneHysteresis();
        }

        private static void EnsureCloudFeatures()
        {
            s_cloudFeatures.Clear();
            s_cloudPrecompute = null;
            s_cloudRayMarching = null;
            var asset = UniversalRenderPipeline.asset;
            if (asset == null) return;
            var field = typeof(UniversalRenderPipelineAsset).GetField("m_RendererDataList",
                BindingFlags.NonPublic | BindingFlags.Public | BindingFlags.Instance);
            if (!(field?.GetValue(asset) is ScriptableRendererData[] datas)) return;
            foreach (var data in datas)
            {
                if (data == null || data.rendererFeatures == null) continue;
                foreach (var f in data.rendererFeatures)
                {
                    if (f == null) continue;
                    if (f is VolumetricCloudsSystemRenderFeature || f.GetType().Name.Contains("VolumetricCloudsSystem"))
                        s_cloudFeatures.Add(f);
                }
            }
        }

        private static VolumetricCloudsPrecomputeSettings GetCloudPrecomputeSettings()
        {
            if (s_cloudPrecompute != null) return s_cloudPrecompute;
            if (s_cloudFeatures.Count == 0) EnsureCloudFeatures();
            for (int i = 0; i < s_cloudFeatures.Count; i++)
            {
                var f = s_cloudFeatures[i];
                if (f == null) continue;
                var field = FindField(f.GetType(), "cloudsPrecomputeSettings");
                if (field?.GetValue(f) is VolumetricCloudsPrecomputeSettings pre)
                {
                    s_cloudPrecompute = pre;
                    return pre;
                }
            }
            return null;
        }

        private static VolumetricCloudsRayMarchingSettings GetCloudRayMarchingSettings()
        {
            if (s_cloudRayMarching != null) return s_cloudRayMarching;
            if (s_cloudFeatures.Count == 0) EnsureCloudFeatures();
            for (int i = 0; i < s_cloudFeatures.Count; i++)
            {
                var f = s_cloudFeatures[i];
                if (f == null) continue;
                var field = FindField(f.GetType(), "cloudsRayMarchingSettings");
                if (field?.GetValue(f) is VolumetricCloudsRayMarchingSettings rm)
                {
                    s_cloudRayMarching = rm;
                    return rm;
                }
            }
            return null;
        }

        /// <summary>关掉体积云 feature 与它的预计算。可重复调用；返回 true 表示这次真的改了状态。</summary>
        internal static bool ApplyCloudDisable()
        {
            if (s_cloudFeatures.Count == 0) EnsureCloudFeatures();
            if (s_cloudFeatures.Count == 0) return false;

            bool changed = false;
            foreach (var f in s_cloudFeatures)
            {
                if (f == null) continue;
                try
                {
                    if (f.isActive) { f.SetActive(false); changed = true; }
                    var pre = FindField(f.GetType(), "cloudsPrecomputeSettings")?.GetValue(f) as VolumetricCloudsPrecomputeSettings;
                    if (pre != null && pre.enable)
                    {
                        pre.enable = false;
                        changed = true;
                    }
                }
                catch (Exception ex)
                {
                    if (!s_cloudDisabledLogged)
                        Debug.LogWarning("[MacGPUSafeGuard] 关闭体积云失败：" + ex.Message);
                }
            }
            if (changed && !s_cloudDisabledLogged)
            {
                s_cloudDisabledLogged = true;
                Debug.Log("[MacGPUSafeGuard] 已按配置关闭体积云（disableVolumetricClouds=true）。");
            }
            return changed;
        }

        /// <summary>
        /// 每帧渲染前（含第 1 帧）强类型压低体积云预计算与 RayMarch 预算，防止 GraphicsSettingsController
        /// 把画质写回高档后首帧按 128³×60 派发到 Metal。
        /// </summary>
        internal static void EnforceCloudBudgetPreRender(MacGPUConfig cfg, int adaptiveLoad)
        {
            if (cfg != null && cfg.disableVolumetricClouds)
            {
                ApplyCloudDisable();
                return;
            }

            if (s_cloudFeatures.Count == 0) EnsureCloudFeatures();
            bool anyActive = false;
            for (int i = 0; i < s_cloudFeatures.Count; i++)
            {
                var f = s_cloudFeatures[i];
                if (f == null) continue;
                if (!f.isActive)
                    f.SetActive(true);
                if (f.isActive)
                    anyActive = true;
            }
            if (VolumetricCloudsSystemRenderFeature.ConfigOff)
                VolumetricCloudsSystemRenderFeature.ConfigOff = false;

            var pre = GetCloudPrecomputeSettings();
            var rm = GetCloudRayMarchingSettings();
            if (pre == null && rm == null) return;

            int tier = cfg != null ? cfg.cloudPrecomputeTier : 1;
            int maxLoad = cfg != null ? Mathf.Max(1, cfg.cloudLoadPerFrameMax) : 8;
            int targetLoad = Mathf.Clamp(adaptiveLoad, 1, maxLoad);
            int maxLightSteps = cfg != null ? Mathf.Clamp(cfg.cloudMaxLightSteps, 2, 16) : 6;
            int maxObjBakes = cfg != null ? Mathf.Clamp(cfg.cloudMaxObjectVdbBakesPerFrame, 1, 10) : 2;
            bool worldVdbOff = cfg != null && cfg.disableWorldVdbOnly;

            int oldLoad = pre != null ? pre.loadPerFrame : 0;
            int oldNode = pre != null ? (int)pre.nodeNumPerChunk : 0;
            var qualField = pre != null ? FindField(pre.GetType(), "qualityLevel") : null;
            var level0NodeSizeField = pre != null ? FindField(pre.GetType(), "level0NodeSize") : null;
            string oldQual = qualField != null ? (qualField.GetValue(pre)?.ToString() ?? "-") : "n/a";
            var oldDs = rm != null ? rm.downSampleMode : CloudsDownSampleMode.Half;

            if (pre != null)
            {
                if (!pre.enable)
                    pre.enable = true;
                if (tier == 1)
                {
                    pre.nodeNumPerChunk = VolumetricCloudsPrecomputeSettings.NODE_NUMS._32;
                    SetFloatFieldIfPresent(pre, level0NodeSizeField, 4f);
                    SetEnumFieldIfPresent(pre, qualField, "Low");
                }
                else if (tier == 2)
                {
                    pre.nodeNumPerChunk = VolumetricCloudsPrecomputeSettings.NODE_NUMS._64;
                    SetFloatFieldIfPresent(pre, level0NodeSizeField, 4f);
                    SetEnumFieldIfPresent(pre, qualField, "Mid");
                }
                if (pre.loadPerFrame > targetLoad)
                    pre.loadPerFrame = targetLoad;
                // 相机旋转时 ObjectVDBGpuManager.SelectInstances 会触发全图集 wordOffset 重排并将所有已烘焙槽位标记未烘焙，
                // 导致可见 3D ObjectVDB 云在预计算烘焙与实时光照间交替闪跳；关闭预计算后统一走实时光照可彻底消除。
                if (pre.objectVdbLightingEnable)
                    pre.objectVdbLightingEnable = false;
                if (pre.objectVdbLightingBakesPerFrame > maxObjBakes)
                    pre.objectVdbLightingBakesPerFrame = maxObjBakes;
            }

            if (rm != null)
            {
                if (worldVdbOff)
                    rm.worldVdbEnable = false;
                // 1/8 降采样每像素 16 帧才重追一次且仅 4 个蓝噪声样本，叠加 ghostingReduction 极易闪烁；
                // M5 Pro GPU 余量充足，统一锁 1/4（4 帧收敛 + 16 蓝噪声样本，对齐高档桌面路径）消除时域闪烁。
                if (rm.downSampleMode != CloudsDownSampleMode.Quarter)
                    rm.downSampleMode = CloudsDownSampleMode.Quarter;
                if (rm.domeNumPrimarySteps > 128) rm.domeNumPrimarySteps = 128;
                if (rm.pavingNumPrimarySteps > 256) rm.pavingNumPrimarySteps = 256;
                if (rm.worldVdbNumPrimarySteps > 256) rm.worldVdbNumPrimarySteps = 256;
                if (rm.objectVdbMaxPrimarySteps > 128) rm.objectVdbMaxPrimarySteps = 128;
                if (rm.domeNumLightSteps > maxLightSteps) rm.domeNumLightSteps = maxLightSteps;
                if (rm.pavingNumLightSteps > maxLightSteps) rm.pavingNumLightSteps = maxLightSteps;
                if (rm.worldVdbNumLightSteps > maxLightSteps) rm.worldVdbNumLightSteps = maxLightSteps;
                int objVdbLightSteps = Mathf.Max(maxLightSteps, 8);
                if (rm.objectVdbMaxLightSteps > objVdbLightSteps) rm.objectVdbMaxLightSteps = objVdbLightSteps;
                if (rm.objectVdbShadowSampleInterval < 2) rm.objectVdbShadowSampleInterval = 2;
            }

            if (!s_cloudCapLogged)
            {
                s_cloudCapLogged = true;
                string newQual = qualField != null ? (qualField.GetValue(pre)?.ToString() ?? "-") : "n/a";
                Debug.Log($"[MacGPUSafeGuard] 已启用 Mac 体积云四层适配（仅内存）："
                          + $"active={anyActive}, 预计算 tier={tier}({oldNode}³→{(pre != null ? (int)pre.nodeNumPerChunk : 0)}³, "
                          + $"qual {oldQual}→{newQual}, "
                          + $"load/frame {oldLoad}→{(pre != null ? pre.loadPerFrame : 0)}, "
                          + $"objVdbPreLight={(pre != null && pre.objectVdbLightingEnable)}), "
                          + $"追踪降采样 {oldDs}→{(rm != null ? rm.downSampleMode.ToString() : "-")}, "
                          + $"光步≤{maxLightSteps}, worldVdbOff={worldVdbOff}");
            }
        }

        private static void SetEnumFieldIfPresent(object target, System.Reflection.FieldInfo field, string enumName)
        {
            if (target == null || field == null || !field.FieldType.IsEnum) return;
            try
            {
                field.SetValue(target, Enum.Parse(field.FieldType, enumName, ignoreCase: true));
            }
            catch { }
        }

        private static void SetFloatFieldIfPresent(object target, System.Reflection.FieldInfo field, float value)
        {
            if (target == null || field == null || field.FieldType != typeof(float)) return;
            try
            {
                field.SetValue(target, value);
            }
            catch { }
        }

#if UNITY_EDITOR
        // ── Editor：进 Play 前后维护生命周期与心跳 ─────────────────────────────

        private const string C_AUTOREFRESH_LOCK_KEY = "XYY_Mac_Helper.AutoRefreshDisallowed";

        private static void WritePlayModeState(string state)
        {
            try
            {
                string dir = StateDirPath();
                Directory.CreateDirectory(dir);
                File.WriteAllText(Path.Combine(dir, "playmode_state"), state);
            }
            catch { }
        }

        private static void LockAutoRefreshForPlayMode()
        {
            if (SessionState.GetBool(C_AUTOREFRESH_LOCK_KEY, false))
                return;
            try
            {
                AssetDatabase.DisallowAutoRefresh();
                SessionState.SetBool(C_AUTOREFRESH_LOCK_KEY, true);
            }
            catch { }
        }

        private static void UnlockAutoRefreshFromPlayMode()
        {
            if (!SessionState.GetBool(C_AUTOREFRESH_LOCK_KEY, false))
                return;
            SessionState.EraseBool(C_AUTOREFRESH_LOCK_KEY);
            try
            {
                AssetDatabase.AllowAutoRefresh();
            }
            catch { }
        }

        private static void OnEditorQuitting()
        {
            StopHeartbeat();
            WritePlayModeState("editmode");
            UnlockAutoRefreshFromPlayMode();
            ResetCloudState();
            RestoreRuntimeSettings();
            RestoreRenderAssets();
        }

        [InitializeOnLoadMethod]
        private static void RegisterEditorHooks()
        {
            if (Application.platform != RuntimePlatform.OSXEditor)
                return;

            EditorApplication.playModeStateChanged -= OnPlayModeChanged;
            EditorApplication.playModeStateChanged += OnPlayModeChanged;
            EditorApplication.quitting -= OnEditorQuitting;
            EditorApplication.quitting += OnEditorQuitting;

            // 退出 Play 后的 domain reload 可能晚于 EnteredEditMode 事件，回调会被错过。
            // 只要已经回到 Edit 且 SessionState 里还有快照，就在这里补做一次还原。
            if (!EditorApplication.isPlayingOrWillChangePlaymode)
            {
                EditorApplication.delayCall += RestoreRenderAssets;
                UnlockAutoRefreshFromPlayMode();
                StopHeartbeat();
                WritePlayModeState("editmode");
            }
        }

        private static void OnPlayModeChanged(PlayModeStateChange change)
        {
            switch (change)
            {
                case PlayModeStateChange.ExitingEditMode:
                    SnapshotRenderAssets();
                    ResetCloudState();
                    try
                    {
                        var cfg = s_instance != null ? s_instance.config : null;
                        bool disable = cfg != null && cfg.disableVolumetricClouds;
                        if (disable)
                            ApplyCloudDisable();
                        else
                            EnforceCloudBudgetPreRender(cfg, cfg != null ? cfg.cloudInitialLoadPerFrame : 2);
                    }
                    catch { }
                    break;
                case PlayModeStateChange.EnteredPlayMode:
                    WritePlayModeState("playmode");
                    StartHeartbeat();
                    if (s_instance == null || s_instance.config == null || s_instance.config.disallowAutoRefreshInPlayMode)
                        LockAutoRefreshForPlayMode();
                    break;
                case PlayModeStateChange.ExitingPlayMode:
                    StopHeartbeat();
                    WritePlayModeState("editmode");
                    UnlockAutoRefreshFromPlayMode();
                    ResetCloudState();
                    RestoreRuntimeSettings();
                    // 退出 Play 时把档位还原，别把编辑器里的内存态带走
                    try { MacQualityProfile.Restore(); } catch { }
                    RestoreRenderAssets(false);
                    break;
                case PlayModeStateChange.EnteredEditMode:
                    StopHeartbeat();
                    WritePlayModeState("editmode");
                    UnlockAutoRefreshFromPlayMode();
                    ResetCloudState();
                    RestoreRuntimeSettings();
                    try { MacQualityProfile.Restore(); } catch { }
                    RestoreRenderAssets(true);
                    break;
            }
        }

        // ── 渲染资产护栏（仅 Mac Editor）────────────────────────────────────
        // 实测：项目自己的画质系统（GraphicsSettingsController → 各 feature 的 ApplyQualityLevel）
        // 在 Play 里按玩家存档档位改 RendererFeature 的序列化字段，Unity 退出 Play 后会把
        // urp_renderer.asset 写回磁盘（一次 52 行：体积云采样步数等），而且会把 P4 只读文件改成可写。
        // 同事会以为是 Mac 适配工具改了工程。这里进 Play 前给 URP asset 与所有 RendererData /
        // RendererFeature 拍 JSON 快照，回到 Edit 后原样写回内存并清掉 dirty 标记——资产不会被写盘。

        // 快照必须放在 SessionState：进/出 Play 都会 domain reload，静态字段会被清空
        // （第一版就是因为存在静态 List 里，退出 Play 时快照已经没了，护栏形同虚设）。
        private const string C_SNAPSHOT_KEY = "XYY_Mac_Helper.RenderAssetSnapshot";

        [Serializable] private class SnapEntry { public string gid; public string json; }
        [Serializable] private class SnapList { public List<SnapEntry> items = new List<SnapEntry>(); }

        private static void EnsureRenderAssetSnapshotBeforeMutation()
        {
            if (string.IsNullOrEmpty(SessionState.GetString(C_SNAPSHOT_KEY, "")))
                SnapshotRenderAssets();
        }

        private static void SnapshotRenderAssets()
        {
            var list = new SnapList();
            try
            {
                foreach (var o in CollectRenderAssets())
                {
                    var gid = GlobalObjectId.GetGlobalObjectIdSlow(o).ToString();
                    list.items.Add(new SnapEntry { gid = gid, json = EditorJsonUtility.ToJson(o) });
                }
            }
            catch (Exception e)
            {
                Debug.LogWarning($"[MacGPUSafeGuard] 渲染资产快照失败：{e.Message}");
            }
            SessionState.SetString(C_SNAPSHOT_KEY, JsonUtility.ToJson(list));
        }

        private static void RestoreRenderAssets()
        {
            RestoreRenderAssets(true);
        }

        private static void RestoreRenderAssets(bool eraseSnapshot)
        {
            string raw = SessionState.GetString(C_SNAPSHOT_KEY, "");
            if (eraseSnapshot)
                SessionState.EraseString(C_SNAPSHOT_KEY);
            if (string.IsNullOrEmpty(raw))
                return;

            SnapList list;
            try { list = JsonUtility.FromJson<SnapList>(raw); }
            catch { return; }
            if (list?.items == null || list.items.Count == 0)
                return;

            int changed = 0;
            foreach (var e in list.items)
            {
                if (!GlobalObjectId.TryParse(e.gid, out var id)) continue;
                var obj = GlobalObjectId.GlobalObjectIdentifierToObjectSlow(id);
                if (obj == null) continue;
                try
                {
                    if (EditorJsonUtility.ToJson(obj) == e.json)
                        continue;
                    EditorJsonUtility.FromJsonOverwrite(e.json, obj);
                    EditorUtility.ClearDirty(obj);
                    changed++;
                }
                catch (Exception ex)
                {
                    Debug.LogWarning($"[MacGPUSafeGuard] 还原 {obj.name} 失败：{ex.Message}");
                }
            }
            if (changed > 0)
                Debug.Log($"[MacGPUSafeGuard] Play 期间有 {changed} 个渲染资产被项目画质系统改动，已还原为进 Play 前的状态，不会写盘。");
        }

        private static IEnumerable<UnityEngine.Object> CollectRenderAssets()
        {
            var asset = UniversalRenderPipeline.asset;
            if (asset == null)
                yield break;
            if (EditorUtility.IsPersistent(asset)) yield return asset;
            var field = typeof(UniversalRenderPipelineAsset).GetField("m_RendererDataList",
                BindingFlags.NonPublic | BindingFlags.Public | BindingFlags.Instance);
            if (!(field?.GetValue(asset) is ScriptableRendererData[] datas))
                yield break;
            foreach (var data in datas)
            {
                if (data == null) continue;
                if (EditorUtility.IsPersistent(data)) yield return data;
                var features = data.rendererFeatures;
                if (features == null) continue;
                foreach (var f in features)
                    if (f != null && EditorUtility.IsPersistent(f)) yield return f;
            }
        }
#endif
    }
}

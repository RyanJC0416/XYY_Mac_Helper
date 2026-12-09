using System;
using System.Collections.Generic;
using UnityEngine;
using UnityEngine.Rendering;
using EcoEngine.Rendering;
using EcoEngine.Rendering.Universal;

namespace Performance.MacGPU
{
    /// <summary>
    /// Mac 画质"封顶"：走项目自带的 GraphicQualitySettings 系统按档位降参，而不是整段关 feature。
    ///
    /// 为什么封顶而不是接管：
    ///   项目里每个重型 RendererFeature 都实现了 IGraphicQualitySetting.ApplyQualityLevel(int)
    ///   （SSGI / SSR / GTAO / 体积云 / 雾 / 接触阴影 / TAA / 景深），档位参数在
    ///   Assets/Settings/GraphicQuality/*.asset。玩家的 GraphicsSettingsController 会随时调它；
    ///   Mac 只保证"不超过 Mac 上限"，玩家选更低档时依然按更低档跑。
    ///
    /// 为什么不做 v1 的黑名单 SetActive(false)：
    ///   v1 把 SSGI/SSR/体积云/体积光/海面/雾/天空 十几个 feature 全关，画面掉一个世代；
    ///   而且 v1 的 AutoDisableHeavyRendererFeatures 会把 m_Active=0 写进 urp_renderer.asset，
    ///   一旦有人 Save Project 就永久落盘（8 月"世界几何全没"事故的来源）。
    ///   本类只在内存里改档位，退出 Play 时还原。
    ///
    /// 注意：引擎这些 feature 基类都是 abstract，GetRendererFeature&lt;T&gt; 用 IsSubclassOf 匹配，
    ///       所以泛型参数传基类即可拿到第一个具体实现。
    /// </summary>
    public static class MacQualityProfile
    {
        private sealed class Ceiling
        {
            public string Name;
            public int Limit;
            public Func<int, bool> Apply;   // 返回是否写成功
            public int Original = -1;
            public int LastApplied = int.MinValue;
        }
        private static readonly List<Ceiling> s_ceilings = new List<Ceiling>(8);
        private static readonly HashSet<string> s_loggedOnce = new HashSet<string>();
        private static readonly List<string> s_report = new List<string>(16);
        private static readonly List<string> s_dropped = new List<string>(4);
        private static readonly HashSet<int> s_camerasDone = new HashSet<int>();

        private static bool s_initialized;
        private static int s_appliedUrpAssetId;
        private static int s_droppedUrpAssetId;

        public static IReadOnlyList<string> Report => s_report;
        public static IReadOnlyList<string> Dropped => s_dropped;

        // ── 入口 ─────────────────────────────────────────────────────────────

        public static void Apply(MacGPUConfig cfg)
        {
            if (cfg == null || !cfg.enableRenderingAdaptation)
                return;

            if (!AllowSerializedMutation(cfg))
                return;

            if (!s_initialized)
                BuildTable(cfg);

            EnsureDroppedForCurrentAsset(cfg);
            EnsureInitialProfileApplied(cfg);
            ApplyCameraSettings(cfg);
        }

        /// <summary>
        /// 画质封顶改的全是**资产里的序列化字段**（feature 的 m_Active / performanceSettings、
        /// URP asset 的 renderScale、QualitySettings 的 vSyncCount、相机组件）。
        /// 在 Editor 的 Play 里改这些，Unity 退出 Play 时会把它们写回磁盘资产
        /// （实测：urp_renderer.asset 被改动 88 行，[Engine]GPU Particle 的 m_Active 变成 0）。
        /// 所以 Editor 下默认只做纯运行时的事，打包版（Player）才完整生效。
        /// </summary>
        public static bool AllowSerializedMutation(MacGPUConfig cfg)
        {
            if (!Application.isEditor)
                return true;
            return cfg != null && cfg.allowEditorSerializedMutation;
        }

        /// <summary>
        /// 帧内轻量维护：仅兜底动态创建的相机设置，不再每 2s 覆盖 F2 画质档位。
        /// </summary>
        public static void Maintain(MacGPUConfig cfg, float now)
        {
            if (!s_initialized || cfg == null || !cfg.enableRenderingAdaptation)
                return;
            if (!AllowSerializedMutation(cfg))
                return;

            EnsureDroppedForCurrentAsset(cfg);
            EnsureInitialProfileApplied(cfg);
            // 相机是运行时建的，必须每帧兜（写同一个值和"已相同"判断都是无开销的）
            ApplyCameraSettings(cfg);
        }

        private static bool HasSavedF2Prefs()
        {
            return !string.IsNullOrEmpty(PlayerPrefs.GetString(GraphicsSettingsController.CustomGraphicsSettingsKey, string.Empty));
        }

        private static void EnsureDroppedForCurrentAsset(MacGPUConfig cfg)
        {
            var asset = UniversalRenderPipeline.asset;
            if (asset == null)
                return;
            int id = asset.GetInstanceID();
            if (id == s_droppedUrpAssetId)
                return;
            s_droppedUrpAssetId = id;
            DropFeature("GPU Particle", cfg);
            DropFeature("ParticleCloud", cfg);
        }

        private static void EnsureInitialProfileApplied(MacGPUConfig cfg)
        {
            var asset = UniversalRenderPipeline.asset;
            if (asset == null || RenderPipelineManager.currentPipeline == null)
                return;

            int id = asset.GetInstanceID();
            if (id == s_appliedUrpAssetId)
                return;
            s_appliedUrpAssetId = id;

            if (HasSavedF2Prefs())
            {
                SanitizeUnsupportedPipelineSettings(GraphicsSettingsController.Ins);
                if (cfg.verboseLog)
                    Log("检测到已有 F2 画质存档，跳过 Mac 初始画质覆盖");
                return;
            }

            ApplyCeilings(cfg);
            ApplyUrpAsset(cfg);
            ApplyFramePacing(cfg);
            SyncInitialProfileToController(cfg);
        }

        private static void SyncInitialProfileToController(MacGPUConfig cfg)
        {
            var ctrl = GraphicsSettingsController.Ins;
            if (ctrl == null || cfg == null)
                return;

            try
            {
                ctrl.SetValue(QualityId.RenderScaleAuto, 0f, out _);
                ctrl.SetValue(QualityId.RenderScale, Mathf.Clamp(cfg.renderScale, 0.5f, 1f), out _);
                ctrl.SetValue(QualityId.Gi, Mathf.Clamp(cfg.maxGIQuality, 0, 3), out _);
                int refl = Mathf.Clamp(cfg.maxReflectionQuality, 0, 3);
                ctrl.SetValue(QualityId.Ssr, refl, out _);
                ctrl.SetValue(QualityId.Sspr, refl, out _);
                ctrl.SetValue(QualityId.Cloud, Mathf.Clamp(cfg.maxCloudQuality, 0, 3), out _);
                ctrl.SetValue(QualityId.DepthOfField, Mathf.Clamp(cfg.maxPostProcessingQuality, 0, 4), out _);
                int shadow = Mathf.Clamp(cfg.maxShadowQuality, 0, 4);
                ctrl.SetValue(QualityId.PerObjectShadow, shadow, out _);
                ctrl.SetValue(QualityId.ContactShadow, shadow, out _);
                ctrl.SetValue(QualityId.MainLightShadow, shadow, out _);
                ctrl.SetValue(QualityId.PunctualLightShadow, shadow, out _);
                ctrl.SetValue(QualityId.AmbientOcclusion, Mathf.Clamp(cfg.maxAmbientOcclusionQuality, 0, 3), out _);
                ctrl.SetValue(QualityId.Fog, Mathf.Clamp(cfg.maxFogQuality, 0, 3), out _);
                ctrl.SetValue(QualityId.AntiAliasing, Mathf.Clamp(cfg.maxAntiAliasingQuality, 0, 3), out _);
                ctrl.SetValue(QualityId.VSync, cfg.enableVSync ? 1f : 0f, out _);
                if (cfg.targetFrameRate == 60)
                    ctrl.SetValue(QualityId.FrameRate, 1f, out _);

                SanitizeUnsupportedPipelineSettings(ctrl);
                // FrameRate 写入可能会重置 vSyncCount；按 Mac 帧率策略恢复一次
                ApplyFramePacing(cfg);
            }
            catch (Exception e)
            {
                LogOnce($"同步初始 Mac 画质到 F2 控制器失败：{e.Message}");
            }
        }

        private static void SanitizeUnsupportedPipelineSettings(GraphicsSettingsController ctrl)
        {
            if (SystemInfo.graphicsDeviceType != GraphicsDeviceType.Metal)
                return;

            var asset = UniversalRenderPipeline.asset;
            if (asset == null)
                return;

            try
            {
                if (asset.upscalingFilter == UpscalingFilterSelection.DLSS)
                {
                    var fallback = FSRUtils.IsSupported()
                        ? UpscalingFilterSelection.FSR
                        : UpscalingFilterSelection.Auto;
                    ctrl?.SetValue(QualityId.Upscaling, (int)fallback, out _);
                    if (asset.upscalingFilter == UpscalingFilterSelection.DLSS)
                        asset.upscalingFilter = fallback;
                }

                var nv = asset.nvidiaSettings;
                bool nvDirty = false;
                if (nv.enableNeuralRender)
                {
                    ctrl?.SetValue(QualityId.NeuralRender, 0f, out _);
                    nv.enableNeuralRender = false;
                    nvDirty = true;
                }
                if (nv.reflexMode != NvidiaReflexMode.Off)
                {
                    ctrl?.SetValue(QualityId.Reflex, (int)NvidiaReflexMode.Off, out _);
                    nv.reflexMode = NvidiaReflexMode.Off;
                    nvDirty = true;
                }
                if (nv.frameGenerationMode != NvidiaFrameGenerationMode.Off)
                {
                    ctrl?.SetValue(QualityId.FrameGeneration, (int)NvidiaFrameGenerationMode.Off, out _);
                    nv.frameGenerationMode = NvidiaFrameGenerationMode.Off;
                    nvDirty = true;
                }
                if (nvDirty)
                    asset.nvidiaSettings = nv;
            }
            catch (Exception e)
            {
                LogOnce($"清理 macOS 不支持的 NVIDIA 画质项失败：{e.Message}");
            }
        }

        /// <summary>退出 Play 时把抓到的原档位写回去，避免污染编辑器里资产的内存态。</summary>
        public static void Restore()
        {
            for (int i = 0; i < s_ceilings.Count; i++)
            {
                var c = s_ceilings[i];
                if (c.Original < 0)
                    continue;
                try { c.Apply(c.Original); } catch { }
            }
            s_ceilings.Clear();
            s_camerasDone.Clear();
            s_report.Clear();
            s_dropped.Clear();
            s_initialized = false;
            s_appliedUrpAssetId = 0;
            s_droppedUrpAssetId = 0;
        }

        // ── 建表 ─────────────────────────────────────────────────────────────

        private static void BuildTable(MacGPUConfig cfg)
        {
            AddCeiling("GI(SSGI)", cfg.maxGIQuality, typeof(ScreenSpaceGlobalIlluminationRendererFeature));
            AddCeiling("Reflection(SSR)", cfg.maxReflectionQuality, typeof(ScreenSpaceReflectionRendererFeature));
            AddCeiling("VolumetricClouds", cfg.maxCloudQuality, typeof(VolumetricCloudsSystemRenderFeature));
            AddCeiling("DepthOfField", cfg.maxPostProcessingQuality, typeof(HighQualityDepthOfFieldRendererFeature));
            AddCeiling("GTAO", cfg.maxAmbientOcclusionQuality, typeof(GTAORendererFeature));
            AddCeiling("Fog(Environments)", cfg.maxFogQuality, typeof(EnvironmentsRendererFeature));
            AddCeiling("TAA", cfg.maxAntiAliasingQuality, typeof(TemporalAntialiasingRendererFeature));
            AddCeiling("ContactShadows", cfg.maxShadowQuality, typeof(ContactShadowsRenderFeature));

            // 红线允许放弃的部分：只丢粒子类 feature（GPU 粒子 / 粒子云）。
            // 它们既是 compute 重载，又是 Metal 上 per-material StructuredBuffer 最容易漏绑的一类
            // （_MPA* / _DrawMatrixRows* / _DrawPositions）。
            DropFeature("GPU Particle", cfg);
            DropFeature("ParticleCloud", cfg);

            s_initialized = true;
        }

        private static void AddCeiling(string name, int limit, Type baseType)
        {
            s_ceilings.Add(new Ceiling
            {
                Name = name,
                Limit = Mathf.Clamp(limit, 0, 4),
                Apply = q => ApplyQualityToFirstFeatureOfType(baseType, name, q),
            });
        }

        // ── 档位写入 ─────────────────────────────────────────────────────────

        private static void ApplyCeilings(MacGPUConfig cfg)
        {
            for (int i = 0; i < s_ceilings.Count; i++)
            {
                var c = s_ceilings[i];
                if (!c.Apply(c.Limit))
                    continue;
                if (c.LastApplied != c.Limit)
                {
                    c.LastApplied = c.Limit;
                    if (cfg.verboseLog)
                        Log($"{c.Name} 档位封顶 -> {c.Limit}");
                    s_report.Add($"{c.Name}={c.Limit}");
                }
            }
        }

        /// <summary>
        /// 找第一个该基类的具体实现。
        /// 引擎的 UniversalRenderPipeline.GetRendererFeature&lt;T&gt; 是公开泛型（内部用 IsSubclassOf 匹配），
        /// 这里用反射调它，避免为每种基类写一份泛型样板。
        /// </summary>
        private static ScriptableRendererFeature FindFeatureByBaseType(Type baseType)
        {
            try
            {
                if (s_getFeatureMethod == null)
                {
                    foreach (var m in typeof(UniversalRenderPipeline).GetMethods(
                                 System.Reflection.BindingFlags.Public | System.Reflection.BindingFlags.Static))
                    {
                        if (m.Name == "GetRendererFeature" && m.IsGenericMethodDefinition)
                        {
                            s_getFeatureMethod = m;
                            break;
                        }
                    }
                    if (s_getFeatureMethod == null)
                        return null;
                }
                var generic = s_getFeatureMethod.MakeGenericMethod(baseType);
                return generic.Invoke(null, null) as ScriptableRendererFeature;
            }
            catch (Exception e)
            {
                LogOnce($"GetRendererFeature<{baseType.Name}> 失败：{e.Message}");
                return null;
            }
        }

        private static System.Reflection.MethodInfo s_getFeatureMethod;

        private static bool ApplyQualityToFirstFeatureOfType(Type baseType, string name, int quality)
        {
            var feature = FindFeatureByBaseType(baseType);
            if (feature == null)
                return false;
            return ApplyQuality(feature, quality);
        }

        private static bool ApplyQuality(ScriptableRendererFeature feature, int quality)
        {
            try
            {
                var method = feature.GetType().GetMethod("ApplyQualityLevel",
                    System.Reflection.BindingFlags.Public | System.Reflection.BindingFlags.Instance);
                if (method == null)
                    return false;
                var ps = method.GetParameters();
                if (ps.Length != 1 || ps[0].ParameterType != typeof(int))
                    return false;
                method.Invoke(feature, new object[] { quality });
                return true;
            }
            catch (Exception e)
            {
                LogOnce($"{feature.GetType().Name}.ApplyQualityLevel({quality}) 失败：{e.Message}");
                return false;
            }
        }

        // ── URP Asset ────────────────────────────────────────────────────────

        private static void ApplyUrpAsset(MacGPUConfig cfg)
        {
            var asset = UniversalRenderPipeline.asset;
            if (asset == null)
                return;

            try
            {
                float scale = Mathf.Clamp(cfg.renderScale, 0.5f, 1f);
                if (!Mathf.Approximately(asset.renderScale, scale))
                {
                    float old = asset.renderScale;
                    asset.renderScale = scale;
                    if (cfg.verboseLog)
                        Log($"RenderScale {old:F2} -> {scale:F2}（上采样走项目 FSR 滤波）");
                    s_report.Add($"RenderScale={scale:F2}");
                }
            }
            catch (Exception e) { LogOnce($"RenderScale 写入失败：{e.Message}"); }

            try
            {
                // 每对象阴影分辨率跟阴影档位走（v1 也动过这个字段，走的是同一套 API）
                int[] presets = { 0, 128, 256, 256, 256 };
                int res = presets[Mathf.Clamp(cfg.maxShadowQuality, 0, 4)];
                if (asset.perObjectShadowResolution != res)
                    asset.perObjectShadowResolution = res;
            }
            catch (Exception e) { LogOnce($"perObjectShadowResolution 写入失败：{e.Message}"); }
        }

        // ── 相机 ─────────────────────────────────────────────────────────────

        private static void ApplyCameraSettings(MacGPUConfig cfg)
        {
            var cameras = Camera.allCameras;
            for (int i = 0; i < cameras.Length; i++)
            {
                var cam = cameras[i];
                if (cam == null)
                    continue;
                var type = cam.cameraType;
                if (type != CameraType.Game && type != CameraType.VR)
                    continue;

                if (cam.allowHDR != cfg.allowHDR)
                    cam.allowHDR = cfg.allowHDR;
                if (cam.allowMSAA != cfg.allowMSAA)
                    cam.allowMSAA = cfg.allowMSAA;

                if (s_camerasDone.Add(cam.GetInstanceID()) && cfg.verboseLog)
                    Log($"相机 {cam.name}: HDR={cfg.allowHDR} MSAA={cfg.allowMSAA}");
            }
        }

        // ── 帧率 / VSync ─────────────────────────────────────────────────────

        private static void ApplyFramePacing(MacGPUConfig cfg)
        {
            try
            {
                int target = cfg.targetFrameRate;
                int refresh = 0;
                try { refresh = Mathf.RoundToInt((float)Screen.currentResolution.refreshRateRatio.value); }
                catch { refresh = Screen.currentResolution.refreshRate; }

                if (!cfg.enableVSync)
                {
                    QualitySettings.vSyncCount = 0;
                }
                else if (target > 0 && refresh > 0 && target * 2 == refresh)
                {
                    // 120Hz 屏 + 60fps 目标：Metal 支持半刷新率 VSync（vSyncCount=2），
                    // 这比关 VSync 开限帧更稳（不会出现撕裂，也不会让 GPU 跑满到超时）
                    QualitySettings.vSyncCount = 2;
                }
                else
                {
                    QualitySettings.vSyncCount = 1;
                }

                if (target > 0 && Application.targetFrameRate != target)
                    Application.targetFrameRate = target;

                // report 只记一次（Apply/维护会被反复调用，别把同一个值刷几十条）
                string pace = $"VSync={QualitySettings.vSyncCount} target={target}";
                if (!s_report.Contains(pace))
                    s_report.Add(pace);
            }
            catch (Exception e) { LogOnce($"帧率/VSync 设置异常：{e.Message}"); }
        }

        // ── 丢弃（红线允许的 feature）────────────────────────────────────────

        /// <summary>
        /// URP Asset 的 m_RendererDataList 是 internal 字段（跨程序集不可见），只能反射取。
        /// 拿到 List&lt;ScriptableRendererFeature&gt; 后其余都是公开 API。
        /// </summary>
        private static IList<ScriptableRendererFeature> GetAllRendererFeatures()
        {
            var asset = UniversalRenderPipeline.asset;
            if (asset == null)
                return null;

            if (s_dataListField == null)
            {
                s_dataListField = typeof(UniversalRenderPipelineAsset).GetField("m_RendererDataList",
                    System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Instance
                    | System.Reflection.BindingFlags.Public);
                if (s_dataListField == null)
                    return null;
            }

            var list = s_dataListField.GetValue(asset) as ScriptableRendererData[];
            if (list == null)
                return null;

            var all = new List<ScriptableRendererFeature>(48);
            for (int i = 0; i < list.Length; i++)
            {
                var data = list[i];
                if (data == null)
                    continue;
                var features = data.rendererFeatures;
                if (features == null)
                    continue;
                all.AddRange(features);
            }
            return all;
        }

        private static System.Reflection.FieldInfo s_dataListField;

        private static void DropFeature(string match, MacGPUConfig cfg)
        {
            try
            {
                var all = GetAllRendererFeatures();
                if (all == null)
                    return;
                for (int i = 0; i < all.Count; i++)
                {
                    var f = all[i];
                    if (f == null || !f.isActive)
                        continue;
                    string t = f.GetType().Name;
                    string n = f.name ?? string.Empty;
                    if (t.IndexOf(match, StringComparison.OrdinalIgnoreCase) < 0
                        && n.IndexOf(match, StringComparison.OrdinalIgnoreCase) < 0)
                        continue;
                    f.SetActive(false);
                    s_dropped.Add(n.Length > 0 ? $"{n} [{t}]" : t);
                    if (cfg.verboseLog)
                        Log($"丢弃 feature（红线允许）：{(n.Length > 0 ? n : t)} [{t}]");
                }
            }
            catch (Exception e) { LogOnce($"丢弃 {match} 失败：{e.Message}"); }
        }

        // ── 日志 ─────────────────────────────────────────────────────────────

        private static void LogOnce(string msg)
        {
            if (s_loggedOnce.Add(msg))
                Debug.LogWarning($"[MacGPUSafeGuard][Quality] {msg}");
        }

        private static void Log(string msg)
        {
            Debug.Log($"[MacGPUSafeGuard][Quality] {msg}");
        }
    }
}

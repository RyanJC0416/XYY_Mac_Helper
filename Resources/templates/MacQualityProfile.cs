using System;
using System.Collections.Generic;
using System.Reflection;
using UnityEngine;
using UnityEngine.Rendering;
using EcoEngine.BigWorld;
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
        private static Camera[] s_cameraBuf = new Camera[8];

        private static bool s_initialized;
        private static int s_appliedUrpAssetId;
        private static int s_appliedControllerUrpId;
        private static int s_droppedUrpAssetId;
        private static int s_lastScreenPixels;
        private static float s_nextResolutionCheck;
        private static float s_nextRecheckAfterController;
        private static bool s_didDelayedRecheck;
        private static float s_effectiveBaseRenderScale = 0.85f;
        private static float s_pixelCapScale = 0.85f;
        private static float s_userTargetRenderScale = -1f;
        private static bool s_userTargetCapturedFromController;
        private static float s_adaptiveRenderScaleOffset;
        private static float s_lastHelperAppliedScale = -1f;
        private static bool s_savedRenderScaleAutoValid;
        private static float s_savedRenderScaleAuto;
        private static bool s_loggedFloorConflict;
        private static bool s_pipelineHooked;

        // CPU 渲染优化项快照（退出 Play / 应用退出时精确还原，不写盘）
        private static bool s_savedLodBiasValid;
        private static float s_savedLodBias;
        private static bool s_savedRealtimeProbesValid;
        private static bool s_savedRealtimeProbes;
        private static bool s_savedBigWorldLodValid;
        private static float s_savedBigWorldLodScale;
        private static int s_appliedBigWorldSceneHash;
        private static readonly Dictionary<int, float> s_savedCameraFarClip = new Dictionary<int, float>(4);
        private static readonly HashSet<int> s_grassScaledFeatures = new HashSet<int>();

        public static IReadOnlyList<string> Report => s_report;
        public static IReadOnlyList<string> Dropped => s_dropped;
        public static float EffectiveBaseRenderScale => s_effectiveBaseRenderScale;
        public static float UserTargetRenderScale => s_userTargetRenderScale > 0.1f ? s_userTargetRenderScale : s_effectiveBaseRenderScale;
        public static event Action OnProfileApplied;
        public static event Action OnUserRenderScaleChanged;

        // ── 入口 ─────────────────────────────────────────────────────────────

        public static void Apply(MacGPUConfig cfg)
        {
            if (cfg == null || !cfg.enableRenderingAdaptation)
                return;

            if (!AllowSerializedMutation(cfg))
                return;

            if (!s_initialized)
                BuildTable(cfg);

            EnsurePipelineHook();
            EnsureDroppedForCurrentAsset(cfg);
            EnsureInitialProfileApplied(cfg);
            ApplyBigWorldCpuBudget(cfg);
            ApplyCameraSettings(cfg);
        }

        private static void EnsurePipelineHook()
        {
            if (s_pipelineHooked)
                return;
            s_pipelineHooked = true;
            RenderPipelineManager.activeRenderPipelineCreated += OnActiveRenderPipelineCreated;
        }

        private static void OnActiveRenderPipelineCreated()
        {
            // 管线新建/切换时允许重新应用封顶与控制器钳制
            s_appliedUrpAssetId = 0;
            s_appliedControllerUrpId = 0;
            s_droppedUrpAssetId = 0;
            s_didDelayedRecheck = false;
            s_userTargetCapturedFromController = false;
        }

        /// <summary>切图或进入大世界时调用，允许在游戏画质逻辑刷完后再补做一次封顶核验。</summary>
        public static void NotifySceneChanged()
        {
            s_appliedControllerUrpId = 0;
            s_didDelayedRecheck = false;
            s_nextRecheckAfterController = Time.unscaledTime + 1.5f;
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
            EnsureControllerClamped(cfg, now);
            ApplyBigWorldCpuBudget(cfg);
            DetectManualRenderScaleChange(cfg);
            if (now >= s_nextResolutionCheck)
            {
                s_nextResolutionCheck = now + 2f;
                CheckResolutionChange(cfg);
            }
            // 相机是运行时建的，必须每帧兜（写同一个值和"已相同"判断都是无开销的）
            ApplyCameraSettings(cfg);
        }

        /// <summary>
        /// 按当前渲染目标像素数与 targetMaxRenderPixels 计算 Mac 像素预算渲染比例上限。
        /// 在 Retina 2×（例如 2880×1620 / 3456×2234）下自动将渲染像素压回 1080p 预算内，走 FSR 上采样。
        /// </summary>
        public static float ComputeEffectiveRenderScale(MacGPUConfig cfg)
        {
            if (cfg == null)
                return 0.85f;
            float baseScale = Mathf.Clamp(cfg.renderScale, 0.5f, 1f);
            float rawFloor = Mathf.Clamp(cfg.renderScaleFloor, 0.4f, 1f);
            float floor = Mathf.Min(rawFloor, baseScale);
            if (rawFloor > baseScale + 0.001f && !s_loggedFloorConflict)
            {
                s_loggedFloorConflict = true;
                Log($"RenderScale 配置冲突：renderScale 上限 ({baseScale:F2}) 低于 renderScaleFloor ({rawFloor:F2})，已按上限 {floor:F2} 对齐。");
            }
            if (cfg.targetMaxRenderPixels <= 0)
                return baseScale;

            int pixels = Mathf.Max(1, Screen.width) * Mathf.Max(1, Screen.height);
            if (pixels <= cfg.targetMaxRenderPixels)
                return baseScale;

            float rawBudgetScale = Mathf.Sqrt((float)cfg.targetMaxRenderPixels / pixels);
            // 保留两位小数避免浮点抖动导致频繁重建 RT
            float budgetScale = Mathf.Floor(rawBudgetScale * 100f) / 100f;
            float capped = Mathf.Min(baseScale, budgetScale);
            if (capped < floor - 0.001f && !s_loggedFloorConflict)
            {
                s_loggedFloorConflict = true;
                Log($"RenderScale 软上限与下限冲突：屏幕 {Screen.width}×{Screen.height} 按像素预算 {cfg.targetMaxRenderPixels} 需压至 {capped:F2}，低于 renderScaleFloor ({floor:F2})，已钳位在下限 {floor:F2}。");
            }
            return Mathf.Clamp(capped, floor, 1f);
        }

        /// <summary>当前有效目标缩放上限（永不超过用户自身目标，也不超过像素预算上限）。</summary>
        public static float ComputeTargetCeiling(MacGPUConfig cfg)
        {
            float cap = s_pixelCapScale > 0.1f ? s_pixelCapScale : ComputeEffectiveRenderScale(cfg);
            if (s_userTargetRenderScale > 0.1f)
                return Mathf.Min(s_userTargetRenderScale, cap);
            return cap;
        }

        /// <summary>由 MacGPUSafeGuard 在慢帧自适应降档/回升时同步当前降幅与已写入值。</summary>
        public static void SyncAdaptiveRenderScale(float appliedScale, float adaptiveOffset)
        {
            s_lastHelperAppliedScale = appliedScale;
            s_adaptiveRenderScaleOffset = Mathf.Max(0f, adaptiveOffset);
        }

        private static void DetectManualRenderScaleChange(MacGPUConfig cfg)
        {
            var asset = UniversalRenderPipeline.asset;
            if (asset == null || s_lastHelperAppliedScale < 0.1f)
                return;

            float cur = asset.renderScale;
            if (Mathf.Abs(cur - s_lastHelperAppliedScale) <= 0.015f)
                return;

            float prevTarget = s_userTargetRenderScale;
            s_userTargetRenderScale = Mathf.Clamp(cur, 0.4f, 1f);
            s_lastHelperAppliedScale = cur;
            bool hadAdaptive = s_adaptiveRenderScaleOffset > 0.001f;
            s_adaptiveRenderScaleOffset = 0f;
            if (hadAdaptive)
                OnUserRenderScaleChanged?.Invoke();

            if (cfg != null && cfg.verboseLog)
                Log($"检测到运行中手动调整 RenderScale：{prevTarget:F2} -> {s_userTargetRenderScale:F2}（已更新用户目标并重置自适应降档）");
        }

        private static void CheckResolutionChange(MacGPUConfig cfg)
        {
            if (cfg.targetMaxRenderPixels <= 0)
                return;
            int pixels = Mathf.Max(1, Screen.width) * Mathf.Max(1, Screen.height);
            if (s_lastScreenPixels <= 0)
            {
                s_lastScreenPixels = pixels;
                return;
            }
            float ratio = (float)pixels / s_lastScreenPixels;
            if (ratio > 0.85f && ratio < 1.18f)
                return;

            s_lastScreenPixels = pixels;
            float nextPixelCap = ComputeEffectiveRenderScale(cfg);
            s_pixelCapScale = nextPixelCap;
            s_effectiveBaseRenderScale = nextPixelCap;

            var asset = UniversalRenderPipeline.asset;
            if (asset == null)
                return;

            if (s_userTargetRenderScale < 0.1f)
                s_userTargetRenderScale = Mathf.Clamp(asset.renderScale, 0.4f, 1f);

            float floor = Mathf.Clamp(cfg.renderScaleFloor, 0.4f, Mathf.Clamp(cfg.renderScale, 0.5f, 1f));
            float ceiling = Mathf.Min(s_userTargetRenderScale, nextPixelCap);
            float desired = s_adaptiveRenderScaleOffset > 0.001f
                ? Mathf.Max(floor, ceiling - s_adaptiveRenderScaleOffset)
                : ceiling;
            desired = Mathf.Floor(desired * 100f) / 100f;
            // 不越权抬高用户目标（如用户/资产为 0.75，像素上限恢复至 0.85 时仅回收到 0.75）
            desired = Mathf.Min(desired, s_userTargetRenderScale);

            if (Mathf.Abs(asset.renderScale - desired) > 0.015f)
            {
                float old = asset.renderScale;
                asset.renderScale = desired;
                s_lastHelperAppliedScale = desired;
                EnsureFsrUpscalingIfScaled(asset, GraphicsSettingsController.Ins, desired);
                if (cfg.verboseLog)
                {
                    string dir = desired > old ? "回收像素封顶降幅" : "像素预算封顶";
                    Log($"分辨率变化（{Screen.width}×{Screen.height}，{dir}）：RenderScale {old:F2} -> {desired:F2}（用户目标 {s_userTargetRenderScale:F2} / 像素上限 {nextPixelCap:F2} / 自适应扣减 {s_adaptiveRenderScaleOffset:F2}）");
                }
            }
        }

        private static bool HasSavedF2Prefs()
        {
            return !string.IsNullOrEmpty(PlayerPrefs.GetString(GraphicsSettingsController.CustomGraphicsSettingsKey, string.Empty));
        }

        private static void ApplyFeatureDrops(MacGPUConfig cfg)
        {
            if (cfg == null)
                return;

            // 第三梯队（高危 Metal Compute，默认保守关闭，支持独立开关专项验证）
            if (cfg.disableGpuParticlesOnMac)
                DropFeature("GPU Particle", cfg);
            if (cfg.disableParticleCloudOnMac)
                DropFeature("ParticleCloud", cfg);

            // 第二梯队（高带宽/高算力，disableSsgiFeatureOnMac 与 maxGIQuality 独立判别）
            if (cfg.disableSsgiFeatureOnMac || cfg.maxGIQuality <= 0)
                DropFeature("ScreenSpaceGlobalIllumination", cfg);
            if (cfg.disableRedundantAoOnMac)
                DropFeature("HorizonBasedAmbientOcclusion", cfg);
            if (cfg.disablePlanarReflectionOnMac)
                DropFeature("SsprRendererFeature", cfg);

            // 第一梯队（修饰 Pass，兼容旧聚合开关 disableHeavySecondaryPassesOnMac 且支持单项放开对比）
            if (cfg.disableHeavySecondaryPassesOnMac)
            {
                if (cfg.disableWindSimulationOnMac)
                    DropFeature("WindSimulationRendererFeature", cfg);
                if (cfg.disableSceneInteractionOnMac)
                    DropFeature("SceneInteractionRendererFeature", cfg);
                if (cfg.disableProjectedCloudShadowsOnMac)
                {
                    DropFeature("CloudShadowRendererFeature", cfg);
                    DropFeature("ProjectedCloudShadowsRendererFeature", cfg);
                }
            }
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
            ApplyFeatureDrops(cfg);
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
            s_lastScreenPixels = Mathf.Max(1, Screen.width) * Mathf.Max(1, Screen.height);
            s_pixelCapScale = ComputeEffectiveRenderScale(cfg);
            s_effectiveBaseRenderScale = s_pixelCapScale;
            if (s_userTargetRenderScale < 0.1f)
                s_userTargetRenderScale = Mathf.Clamp(asset.renderScale, 0.4f, 1f);

            if (HasSavedF2Prefs() && !cfg.enforceMacCeilingsOverSavedPrefs)
            {
                SanitizeUnsupportedPipelineSettings(GraphicsSettingsController.Ins);
                if (cfg.verboseLog)
                    Log("检测到已有 F2 画质存档，跳过 Mac 初始画质覆盖");
                OnProfileApplied?.Invoke();
                return;
            }

            ApplyCeilings(cfg);
            ApplyUrpAsset(cfg);
            ApplyFramePacing(cfg);
            EnsureDroppedForCurrentAsset(cfg);

            // 若此时 GraphicsSettingsController.Ins 已就绪，立刻同步/钳制；
            // 否则留给 EnsureControllerClamped 在 AppMain.StartUp 初始化控制器后立即补跑（不再提前锁死）。
            if (GraphicsSettingsController.Ins != null)
            {
                s_appliedControllerUrpId = id;
                s_nextRecheckAfterController = Time.unscaledTime + 2.5f;
                ApplyControllerCeilings(cfg);
            }
            OnProfileApplied?.Invoke();
        }

        private static void EnsureControllerClamped(MacGPUConfig cfg, float now)
        {
            var asset = UniversalRenderPipeline.asset;
            var ctrl = GraphicsSettingsController.Ins;
            if (asset == null || ctrl == null)
                return;
            if (HasSavedF2Prefs() && !cfg.enforceMacCeilingsOverSavedPrefs)
                return;

            int id = asset.GetInstanceID();
            if (s_appliedControllerUrpId != id)
            {
                s_appliedControllerUrpId = id;
                s_nextRecheckAfterController = now + 2.5f;
                s_didDelayedRecheck = false;
                ApplyControllerCeilings(cfg);
                OnProfileApplied?.Invoke();
                return;
            }

            // 游戏初始化/登录进图后可能再写一次画质，2.5s 后补核一次（仅一次，后续不与用户手动 F2 打架）
            if (!s_didDelayedRecheck && s_nextRecheckAfterController > 0f && now >= s_nextRecheckAfterController)
            {
                s_didDelayedRecheck = true;
                ApplyControllerCeilings(cfg);
                OnProfileApplied?.Invoke();
            }
        }

        private static void ApplyControllerCeilings(MacGPUConfig cfg)
        {
            if (HasSavedF2Prefs())
            {
                ClampSavedProfileToController(cfg);
                if (cfg.verboseLog)
                    Log("已按 Mac 封顶档位压低 F2 控制器超限项（低于上限的项保持不变）");
            }
            else
            {
                SyncInitialProfileToController(cfg);
            }
            // 控制器写入可能会重新打开 SSGI/平面反射/阴影或重置 URP 字段，立即复压一次
            ApplyCeilings(cfg);
            ApplyUrpAsset(cfg);
            s_droppedUrpAssetId = 0;
            EnsureDroppedForCurrentAsset(cfg);
        }

        private static void ClampControllerQuality(GraphicsSettingsController ctrl, QualityId id, float maxVal)
        {
            if (ctrl == null)
                return;
            float cur = ctrl.GetValue(id);
            if (cur > maxVal)
                ctrl.SetValue(id, maxVal, out _);
        }

        private static void ClampSavedProfileToController(MacGPUConfig cfg)
        {
            var ctrl = GraphicsSettingsController.Ins;
            if (ctrl == null || cfg == null)
                return;

            try
            {
                if (!s_savedRenderScaleAutoValid)
                {
                    s_savedRenderScaleAuto = ctrl.GetValue(QualityId.RenderScaleAuto);
                    s_savedRenderScaleAutoValid = true;
                }
                float ctrlScale = ctrl.GetValue(QualityId.RenderScale);
                if (ctrlScale >= 0.4f && ctrlScale <= 1.0f
                    && (!s_userTargetCapturedFromController
                        || (s_lastHelperAppliedScale >= 0.1f && Mathf.Abs(ctrlScale - s_lastHelperAppliedScale) > 0.015f)))
                {
                    s_userTargetRenderScale = ctrlScale;
                }
                s_userTargetCapturedFromController = true;

                float targetScale = ComputeTargetCeiling(cfg);
                ctrl.SetValue(QualityId.RenderScaleAuto, 0f, out _);
                ClampControllerQuality(ctrl, QualityId.RenderScale, targetScale);
                int giCap = cfg.disableSsgiFeatureOnMac ? 0 : Mathf.Clamp(cfg.maxGIQuality, 0, 3);
                ClampControllerQuality(ctrl, QualityId.Gi, giCap);
                int refl = Mathf.Clamp(cfg.maxReflectionQuality, 0, 3);
                ClampControllerQuality(ctrl, QualityId.Ssr, refl);
                ClampControllerQuality(ctrl, QualityId.Sspr, cfg.disablePlanarReflectionOnMac ? 0 : refl);
                ClampControllerQuality(ctrl, QualityId.Cloud, Mathf.Clamp(cfg.maxCloudQuality, 0, 3));
                ClampControllerQuality(ctrl, QualityId.DepthOfField, Mathf.Clamp(cfg.maxPostProcessingQuality, 0, 4));
                int shadow = Mathf.Clamp(cfg.maxShadowQuality, 0, 4);
                ClampControllerQuality(ctrl, QualityId.PerObjectShadow, shadow);
                ClampControllerQuality(ctrl, QualityId.ContactShadow, shadow);
                ClampControllerQuality(ctrl, QualityId.MainLightShadow, shadow);
                ClampControllerQuality(ctrl, QualityId.PunctualLightShadow, shadow);
                ClampControllerQuality(ctrl, QualityId.AmbientOcclusion, Mathf.Clamp(cfg.maxAmbientOcclusionQuality, 0, 3));
                ClampControllerQuality(ctrl, QualityId.Fog, Mathf.Clamp(cfg.maxFogQuality, 0, 3));
                ClampControllerQuality(ctrl, QualityId.AntiAliasing, Mathf.Clamp(cfg.maxAntiAliasingQuality, 0, 3));
                ClampControllerQuality(ctrl, QualityId.VegetationWindQuality, Mathf.Clamp(cfg.maxWorldWindQuality, 0, 4));
                if (!Application.isEditor)
                {
                    ctrl.SetValue(QualityId.VSync, (cfg.enableVSync && cfg.targetFrameRate <= 0) ? 1f : 0f, out _);
                    if (cfg.targetFrameRate == 60)
                        ctrl.SetValue(QualityId.FrameRate, 1f, out _);
                }

                SanitizeUnsupportedPipelineSettings(ctrl);
                // 控制器写入可能重设 URP 阴影/缩放参数，最后按 Mac 预算兜底一次
                ApplyUrpAsset(cfg);
                ApplyFramePacing(cfg);
            }
            catch (Exception e)
            {
                LogOnce($"按 Mac 封顶压低 F2 存档失败：{e.Message}");
            }
        }

        private static void SyncInitialProfileToController(MacGPUConfig cfg)
        {
            var ctrl = GraphicsSettingsController.Ins;
            if (ctrl == null || cfg == null)
                return;

            try
            {
                if (!s_savedRenderScaleAutoValid)
                {
                    s_savedRenderScaleAuto = ctrl.GetValue(QualityId.RenderScaleAuto);
                    s_savedRenderScaleAutoValid = true;
                }
                float ctrlScale = ctrl.GetValue(QualityId.RenderScale);
                if (ctrlScale >= 0.4f && ctrlScale <= 1.0f
                    && (!s_userTargetCapturedFromController
                        || (s_lastHelperAppliedScale >= 0.1f && Mathf.Abs(ctrlScale - s_lastHelperAppliedScale) > 0.015f)))
                {
                    s_userTargetRenderScale = ctrlScale;
                }
                s_userTargetCapturedFromController = true;

                float targetScale = ComputeTargetCeiling(cfg);
                ctrl.SetValue(QualityId.RenderScaleAuto, 0f, out _);
                ClampControllerQuality(ctrl, QualityId.RenderScale, targetScale);
                int giCap = cfg.disableSsgiFeatureOnMac ? 0 : Mathf.Clamp(cfg.maxGIQuality, 0, 3);
                ctrl.SetValue(QualityId.Gi, giCap, out _);
                int refl = Mathf.Clamp(cfg.maxReflectionQuality, 0, 3);
                ctrl.SetValue(QualityId.Ssr, refl, out _);
                ctrl.SetValue(QualityId.Sspr, cfg.disablePlanarReflectionOnMac ? 0 : refl, out _);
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
                ctrl.SetValue(QualityId.VegetationWindQuality, Mathf.Clamp(cfg.maxWorldWindQuality, 0, 4), out _);
                if (!Application.isEditor)
                {
                    ctrl.SetValue(QualityId.VSync, (cfg.enableVSync && cfg.targetFrameRate <= 0) ? 1f : 0f, out _);
                    if (cfg.targetFrameRate == 60)
                        ctrl.SetValue(QualityId.FrameRate, 1f, out _);
                }

                SanitizeUnsupportedPipelineSettings(ctrl);
                // FrameRate / 档位写入可能会重置 URP 字段或 vSyncCount；按 Mac 策略兜底一次
                ApplyUrpAsset(cfg);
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
            if (s_pipelineHooked)
            {
                RenderPipelineManager.activeRenderPipelineCreated -= OnActiveRenderPipelineCreated;
                s_pipelineHooked = false;
            }
            for (int i = 0; i < s_ceilings.Count; i++)
            {
                var c = s_ceilings[i];
                if (c.Original < 0)
                    continue;
                try { c.Apply(c.Original); } catch { }
            }
            RestoreCpuBudgets();
            if (s_savedRenderScaleAutoValid)
            {
                s_savedRenderScaleAutoValid = false;
                try
                {
                    var ctrl = GraphicsSettingsController.Ins;
                    ctrl?.SetValue(QualityId.RenderScaleAuto, s_savedRenderScaleAuto, out _);
                }
                catch { }
            }
            s_ceilings.Clear();
            s_camerasDone.Clear();
            s_report.Clear();
            s_dropped.Clear();
            s_grassScaledFeatures.Clear();
            s_initialized = false;
            s_appliedUrpAssetId = 0;
            s_appliedControllerUrpId = 0;
            s_droppedUrpAssetId = 0;
            s_lastScreenPixels = 0;
            s_nextResolutionCheck = 0f;
            s_nextRecheckAfterController = 0f;
            s_didDelayedRecheck = false;
            s_effectiveBaseRenderScale = 0.85f;
            s_pixelCapScale = 0.85f;
            s_userTargetRenderScale = -1f;
            s_userTargetCapturedFromController = false;
            s_adaptiveRenderScaleOffset = 0f;
            s_lastHelperAppliedScale = -1f;
            s_loggedFloorConflict = false;
        }

        private static void RestoreCpuBudgets()
        {
            if (s_savedLodBiasValid)
            {
                s_savedLodBiasValid = false;
                try { QualitySettings.lodBias = s_savedLodBias; } catch { }
            }
            if (s_savedRealtimeProbesValid)
            {
                s_savedRealtimeProbesValid = false;
                try { QualitySettings.realtimeReflectionProbes = s_savedRealtimeProbes; } catch { }
            }
            if (s_savedBigWorldLodValid)
            {
                s_savedBigWorldLodValid = false;
                try
                {
                    LODManager.LODDisScale = s_savedBigWorldLodScale;
                    var sc = EcoEngine.BigWorld.SceneManager.GetActiveScene();
                    if (sc != null)
                        sc.ResetState();
                }
                catch { }
            }
            s_appliedBigWorldSceneHash = 0;
            if (s_savedCameraFarClip.Count > 0)
            {
                try
                {
                    var cams = Camera.allCameras;
                    for (int i = 0; i < cams.Length; i++)
                    {
                        var cam = cams[i];
                        if (cam != null && s_savedCameraFarClip.TryGetValue(cam.GetInstanceID(), out float origFar))
                            cam.farClipPlane = origFar;
                    }
                }
                catch { }
                s_savedCameraFarClip.Clear();
            }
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
            AddCeiling("WorldWindField", cfg.maxWorldWindQuality, typeof(WorldWindFieldRendererFeature));

            // 细粒度特性禁用（按三梯队保守开关，统一走 ApplyFeatureDrops 避免双份漂移）
            ApplyFeatureDrops(cfg);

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
        /// 直接从当前 URP Asset 的 m_RendererDataList 遍历匹配所有该基类（含 CodeBridge 子类）的 Feature。
        /// 旧版反射查 UniversalRenderPipeline.GetRendererFeature 在 EcoEngine.Runtime 中不存在（实际为 TryGetRendererFeature），
        /// 导致全部 9 个画质封顶从未生效；直接遍历 m_RendererDataList 零版本脆弱性且覆盖全部 RendererData。
        /// </summary>
        private static bool ApplyQualityToFirstFeatureOfType(Type baseType, string name, int quality)
        {
            var all = GetAllRendererFeatures();
            if (all == null || all.Count == 0)
                return false;

            bool anyApplied = false;
            for (int i = 0; i < all.Count; i++)
            {
                var f = all[i];
                if (f == null)
                    continue;
                if (!baseType.IsInstanceOfType(f))
                    continue;
                if (ApplyQuality(f, quality))
                    anyApplied = true;
            }
            return anyApplied;
        }

        private static bool ApplyQuality(ScriptableRendererFeature feature, int quality)
        {
            try
            {
                var method = feature.GetType().GetMethod("ApplyQualityLevel",
                    BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance);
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

        private static void EnsureFsrUpscalingIfScaled(UniversalRenderPipelineAsset asset, GraphicsSettingsController ctrl, float scale)
        {
            if (asset == null || scale >= 0.99f)
                return;
            if (!FSRUtils.IsSupported())
                return;
            if (asset.upscalingFilter != UpscalingFilterSelection.FSR)
            {
                ctrl?.SetValue(QualityId.Upscaling, (int)UpscalingFilterSelection.FSR, out _);
                if (asset.upscalingFilter != UpscalingFilterSelection.FSR)
                    asset.upscalingFilter = UpscalingFilterSelection.FSR;
            }
        }

        private static void TrySetEnumPropertyByInt(object target, string propName, int enumValue, string reportTag)
        {
            if (target == null)
                return;
            try
            {
                var prop = target.GetType().GetProperty(propName,
                    System.Reflection.BindingFlags.Public | System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Instance);
                if (prop == null || !prop.CanWrite)
                    return;
                object boxed = prop.PropertyType.IsEnum
                    ? Enum.ToObject(prop.PropertyType, enumValue)
                    : Convert.ChangeType(enumValue, prop.PropertyType);
                object cur = prop.CanRead ? prop.GetValue(target) : null;
                if (cur != null && cur.Equals(boxed))
                    return;
                prop.SetValue(target, boxed);
                if (!string.IsNullOrEmpty(reportTag) && !s_report.Contains(reportTag))
                    s_report.Add(reportTag);
            }
            catch (Exception e) { LogOnce($"设置 {propName} 失败：{e.Message}"); }
        }

        private static void ApplyUrpAsset(MacGPUConfig cfg)
        {
            var asset = UniversalRenderPipeline.asset;
            if (asset == null)
                return;

            try
            {
                if (s_userTargetRenderScale < 0.1f)
                    s_userTargetRenderScale = Mathf.Clamp(asset.renderScale, 0.4f, 1f);

                float ceiling = ComputeTargetCeiling(cfg);
                // 只压高不抬低：绝不越权把用户/urp.asset 的 0.75 抬高；同时记录 lastHelperAppliedScale 供缩放回收与手动 F2 识别
                if (asset.renderScale > ceiling + 0.001f)
                {
                    float old = asset.renderScale;
                    asset.renderScale = ceiling;
                    if (cfg.verboseLog)
                        Log($"RenderScale {old:F2} -> {ceiling:F2}（屏幕 {Screen.width}×{Screen.height}，像素上限 {s_pixelCapScale:F2} / 用户目标 {s_userTargetRenderScale:F2}，上采样走 FSR）");
                }
                s_lastHelperAppliedScale = asset.renderScale;
                string rsTag = $"RenderScale={asset.renderScale:F2} ({Screen.width}x{Screen.height})";
                if (!s_report.Contains(rsTag))
                    s_report.Add(rsTag);
                EnsureFsrUpscalingIfScaled(asset, GraphicsSettingsController.Ins, asset.renderScale);
            }
            catch (Exception e) { LogOnce($"RenderScale 写入失败：{e.Message}"); }

            if (cfg.optimizeMetalStoreActions)
            {
                // StoreActionsOptimization.Discard = 1（Apple Silicon TBDR 瓦片内存带宽优化）
                TrySetEnumPropertyByInt(asset, "storeActionsOptimization", 1, "StoreActions=Discard");
            }

            try
            {
                int shadow = Mathf.Clamp(cfg.maxShadowQuality, 0, 4);
                int[] presets = { 0, 128, 256, 256, 256 };
                int res = presets[shadow];
                if (asset.perObjectShadowResolution > res)
                    asset.perObjectShadowResolution = res;

                if (shadow <= 1)
                {
                    // 压缩角色阴影图集（4096×2 -> 2048×1）与阴影覆盖距离，大幅降低 Metal 阴影 pass 带宽
                    if (asset.perObjectShadowAtlasMaxSize > 2048)
                        asset.perObjectShadowAtlasMaxSize = 2048;
                    if (asset.perObjectShadowAtlasMaxPages > 1)
                        asset.perObjectShadowAtlasMaxPages = 1;
                    if (asset.perObjectMaxDistance > 28f)
                        asset.perObjectMaxDistance = 28f;
                    // SoftShadowQuality.Low = 1（相比 High=3 的大核 PCF 显著省片元算力）
                    TrySetEnumPropertyByInt(asset, "softShadowQuality", 1, "SoftShadow=Low");
                }

                if (cfg.enableCpuRenderBudgetOnMac)
                {
                    // ── CPU 渲染大头：阴影投射体剔除 + 远光剔除（参照 DevRenderModeApplier 实测结论）──
                    TryCapIntField(asset, "m_ClipmapMaxPollingCascadeCount", Mathf.Clamp(cfg.clipmapMaxPollingCascades, 1, 3), "ClipmapPoll");
                    TryFloorIntField(asset, "m_ClipmapIntervalFrames", Mathf.Clamp(cfg.clipmapIntervalFrames, 1, 4), "ClipmapInterval");
                    TryCapFloatPropertyOrField(asset, "clipmapCascadeMaxDistance", "m_ClipmapCascadeMaxDistance", Mathf.Clamp(cfg.clipmapMaxDistance, 80f, 512f));
                    if (cfg.disableAdditionalLightShadowsOnMac)
                        TrySetBoolField(asset, "m_AdditionalLightShadowsSupported", false, "AddLightShadow=Off");

                    float pCull = Mathf.Clamp(cfg.punctualCullDistanceCap, 40f, 500f);
                    if (asset.punctualCullDistance <= 0f || asset.punctualCullDistance > pCull)
                        asset.punctualCullDistance = pCull;
                    if (asset.punctualCullShadowDistance <= 0f || asset.punctualCullShadowDistance > 40f)
                        asset.punctualCullShadowDistance = 40f;

                    // 全局 LOD 偏置与实时反射探针（退出时在 RestoreCpuBudgets 还原）
                    if (cfg.lodBiasScaleFactor > 0.1f && cfg.lodBiasScaleFactor < 0.99f)
                    {
                        if (!s_savedLodBiasValid)
                        {
                            s_savedLodBias = QualitySettings.lodBias;
                            s_savedLodBiasValid = true;
                        }
                        float targetBias = Mathf.Max(0.4f, s_savedLodBias * cfg.lodBiasScaleFactor);
                        if (!Mathf.Approximately(QualitySettings.lodBias, targetBias))
                        {
                            QualitySettings.lodBias = targetBias;
                            AddReportOnce($"lodBias={targetBias:F2}");
                        }
                    }
                    if (!s_savedRealtimeProbesValid)
                    {
                        s_savedRealtimeProbes = QualitySettings.realtimeReflectionProbes;
                        s_savedRealtimeProbesValid = true;
                    }
                    if (QualitySettings.realtimeReflectionProbes)
                    {
                        QualitySettings.realtimeReflectionProbes = false;
                        AddReportOnce("RealtimeProbes=Off");
                    }

                    // 压缩草绘制距离（直接改 GPUBatcherRendererFeature.m_GrassDisScale，只触发一次 ResetState，避免每帧重算）
                    if (cfg.grassDistanceScaleFactor > 0.1f && cfg.grassDistanceScaleFactor < 0.99f)
                        ApplyGrassDistanceScale(cfg.grassDistanceScaleFactor);
                }
                else if (shadow <= 1)
                {
                    TryCapFloatPropertyOrField(asset, "clipmapCascadeMaxDistance", "m_ClipmapCascadeMaxDistance", 256f);
                    if (asset.punctualCullShadowDistance > 64f)
                        asset.punctualCullShadowDistance = 64f;
                }
            }
            catch (Exception e) { LogOnce($"阴影/CPU预算写入失败：{e.Message}"); }
        }

        private static void AddReportOnce(string entry)
        {
            if (!string.IsNullOrEmpty(entry) && !s_report.Contains(entry))
                s_report.Add(entry);
        }

        private static void TryCapIntField(object target, string fieldName, int cap, string reportPrefix)
        {
            if (target == null) return;
            try
            {
                const BindingFlags flags = BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance;
                var field = FindFieldInHierarchy(target.GetType(), fieldName, flags);
                if (field != null && field.FieldType == typeof(int))
                {
                    int cur = (int)field.GetValue(target);
                    if (cur > cap)
                    {
                        field.SetValue(target, cap);
                        AddReportOnce($"{reportPrefix}={cur}->{cap}");
                    }
                }
            }
            catch (Exception e) { LogOnce($"设置 {fieldName} 失败：{e.Message}"); }
        }

        private static void TryFloorIntField(object target, string fieldName, int floorVal, string reportPrefix)
        {
            if (target == null) return;
            try
            {
                const BindingFlags flags = BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance;
                var field = FindFieldInHierarchy(target.GetType(), fieldName, flags);
                if (field != null && field.FieldType == typeof(int))
                {
                    int cur = (int)field.GetValue(target);
                    if (cur < floorVal)
                    {
                        field.SetValue(target, floorVal);
                        AddReportOnce($"{reportPrefix}={cur}->{floorVal}");
                    }
                }
            }
            catch (Exception e) { LogOnce($"设置 {fieldName} 失败：{e.Message}"); }
        }

        private static void TrySetBoolField(object target, string fieldName, bool value, string reportTag)
        {
            if (target == null) return;
            try
            {
                const BindingFlags flags = BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance;
                var field = FindFieldInHierarchy(target.GetType(), fieldName, flags);
                if (field != null && field.FieldType == typeof(bool))
                {
                    bool cur = (bool)field.GetValue(target);
                    if (cur != value)
                    {
                        field.SetValue(target, value);
                        AddReportOnce(reportTag);
                    }
                }
            }
            catch (Exception e) { LogOnce($"设置 {fieldName} 失败：{e.Message}"); }
        }

        private static void ApplyGrassDistanceScale(float factor)
        {
            var all = GetAllRendererFeatures();
            if (all == null) return;
            const BindingFlags flags = BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance;
            for (int i = 0; i < all.Count; i++)
            {
                var f = all[i];
                if (f == null || !s_grassScaledFeatures.Add(f.GetInstanceID()))
                    continue;
                if (f.GetType().Name.IndexOf("GPUBatcher", StringComparison.OrdinalIgnoreCase) < 0)
                    continue;
                var field = FindFieldInHierarchy(f.GetType(), "m_GrassDisScale", flags);
                if (field != null && field.FieldType == typeof(float))
                {
                    float cur = (float)field.GetValue(f);
                    if (cur > 0.05f)
                    {
                        float next = Mathf.Max(0.25f, cur * factor);
                        field.SetValue(f, next);
                        AddReportOnce($"GrassDisScale={cur:F2}->{next:F2}");
                    }
                }
            }
        }

        private static FieldInfo FindFieldInHierarchy(Type t, string name, BindingFlags flags)
        {
            while (t != null)
            {
                var f = t.GetField(name, flags | BindingFlags.DeclaredOnly);
                if (f != null) return f;
                t = t.BaseType;
            }
            return null;
        }

        private static void ApplyBigWorldCpuBudget(MacGPUConfig cfg)
        {
            if (cfg == null || !cfg.enableCpuRenderBudgetOnMac)
                return;
            if (cfg.bigWorldLodDisScaleFactor <= 0.1f || cfg.bigWorldLodDisScaleFactor >= 0.99f)
                return;
            try
            {
                var scene = EcoEngine.BigWorld.SceneManager.GetActiveScene();
                if (scene == null)
                    return;
                int hash = scene.GetHashCode();
                if (hash == s_appliedBigWorldSceneHash)
                    return;
                s_appliedBigWorldSceneHash = hash;

                if (!s_savedBigWorldLodValid)
                {
                    s_savedBigWorldLodScale = LODManager.LODDisScale;
                    s_savedBigWorldLodValid = true;
                }
                float target = Mathf.Max(0.4f, s_savedBigWorldLodScale * cfg.bigWorldLodDisScaleFactor);
                if (!Mathf.Approximately(LODManager.LODDisScale, target))
                {
                    LODManager.LODDisScale = target;
                    scene.ResetState();
                    AddReportOnce($"BigWorldLOD={s_savedBigWorldLodScale:F2}->{target:F2}");
                    if (cfg.verboseLog)
                        Log($"大世界 LOD 距离缩放：{s_savedBigWorldLodScale:F2} -> {target:F2}（仅重置一次）");
                }
            }
            catch (Exception e) { LogOnce($"大世界 LOD 优化跳过：{e.Message}"); }
        }

        private static void TryCapFloatPropertyOrField(object target, string propName, string fieldName, float cap)
        {
            if (target == null)
                return;
            try
            {
                const System.Reflection.BindingFlags flags =
                    System.Reflection.BindingFlags.Public | System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Instance;
                var prop = target.GetType().GetProperty(propName, flags);
                if (prop != null && prop.CanRead && prop.CanWrite && prop.PropertyType == typeof(float))
                {
                    float cur = (float)prop.GetValue(target);
                    if (cur > cap)
                        prop.SetValue(target, cap);
                    return;
                }
                var field = FindFieldInHierarchy(target.GetType(), fieldName, flags);
                if (field != null && field.FieldType == typeof(float))
                {
                    float cur = (float)field.GetValue(target);
                    if (cur > cap)
                    {
                        field.SetValue(target, cap);
                        AddReportOnce($"{propName}={cur:F0}->{cap:F0}");
                    }
                }
            }
            catch (Exception e) { LogOnce($"设置 {propName} 失败：{e.Message}"); }
        }

        // ── 相机 ─────────────────────────────────────────────────────────────

        private static void ApplyCameraSettings(MacGPUConfig cfg)
        {
            int count = Camera.allCamerasCount;
            if (count <= 0)
                return;
            if (s_cameraBuf.Length < count)
                s_cameraBuf = new Camera[Mathf.Max(count, s_cameraBuf.Length * 2)];
            int fetched = Camera.GetAllCameras(s_cameraBuf);
            var mainCam = Camera.main;
            for (int i = 0; i < fetched; i++)
            {
                var cam = s_cameraBuf[i];
                s_cameraBuf[i] = null;
                if (cam == null)
                    continue;
                var type = cam.cameraType;
                if (type != CameraType.Game && type != CameraType.VR)
                    continue;

                if (cam.allowHDR != cfg.allowHDR)
                    cam.allowHDR = cfg.allowHDR;
                if (cam.allowMSAA != cfg.allowMSAA)
                    cam.allowMSAA = cfg.allowMSAA;

                if (cfg.enableCpuRenderBudgetOnMac && cfg.cameraFarClipCap > 50f
                    && cam == mainCam && cam.farClipPlane > cfg.cameraFarClipCap)
                {
                    int cid = cam.GetInstanceID();
                    if (!s_savedCameraFarClip.ContainsKey(cid))
                        s_savedCameraFarClip[cid] = cam.farClipPlane;
                    cam.farClipPlane = cfg.cameraFarClipCap;
                    AddReportOnce($"FarClip={cfg.cameraFarClipCap:F0}m");
                }

                if (s_camerasDone.Add(cam.GetInstanceID()) && cfg.verboseLog)
                    Log($"相机 {cam.name}: HDR={cfg.allowHDR} MSAA={cfg.allowMSAA} far={cam.farClipPlane:F0}");
            }
        }

        // ── 帧率 / VSync ─────────────────────────────────────────────────────

        private static void ApplyFramePacing(MacGPUConfig cfg)
        {
            try
            {
                int target = cfg.targetFrameRate;

                // Editor 下绝不写 QualitySettings.vSyncCount，避免脏改 ProjectSettings/QualitySettings.asset；
                // Editor 限帧由纯运行时的 Application.targetFrameRate 承担并在退出 Play 时还原。
                if (!Application.isEditor)
                {
                    // macOS 窗口合成器原生无撕裂；120Hz ProMotion 下 vSyncCount=2 会把略超 16.67ms 的帧
                    // 硬量化到 3 VBlank (25.0ms / 40.0fps) 甚至 4 VBlank (30fps)，即使降 RenderScale 也无法回升。
                    // 指定 targetFrameRate 时统一走 vSyncCount=0 + Application.targetFrameRate 平滑限帧；
                    // 仅在未指定 targetFrameRate 时保留 vSyncCount=1 防止 GPU 无上限跑满。
                    if (!cfg.enableVSync || target > 0)
                    {
                        QualitySettings.vSyncCount = 0;
                    }
                    else
                    {
                        QualitySettings.vSyncCount = 1;
                    }
                }

                if (target > 0 && Application.targetFrameRate != target)
                    Application.targetFrameRate = target;

                // report 只记一次（Apply/维护会被反复调用，别把同一个值刷几十条）
                string pace = Application.isEditor
                    ? $"EditorTargetFPS={target}"
                    : $"VSync={QualitySettings.vSyncCount} target={target}";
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
                    bool matched = t.IndexOf(match, StringComparison.OrdinalIgnoreCase) >= 0
                        || n.IndexOf(match, StringComparison.OrdinalIgnoreCase) >= 0;
                    if (!matched)
                    {
                        for (var bt = f.GetType().BaseType; bt != null && bt != typeof(ScriptableRendererFeature); bt = bt.BaseType)
                        {
                            if (bt.Name.IndexOf(match, StringComparison.OrdinalIgnoreCase) >= 0)
                            {
                                matched = true;
                                break;
                            }
                        }
                    }
                    if (!matched)
                        continue;
                    f.SetActive(false);
                    string label = n.Length > 0 ? $"{n} [{t}]" : t;
                    if (!s_dropped.Contains(label))
                        s_dropped.Add(label);
                    if (cfg.verboseLog)
                        Log($"丢弃 feature（红线允许）：{label}");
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

using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using UnityEngine;
using UnityEngine.Rendering;

namespace Performance.MacGPU
{
    /// <summary>
    /// Metal 的 "requires a ComputeBuffer ... Skipping draw calls" 修复。
    ///
    /// ── 已验证的 Metal 行为 ────────────────────────────────────────────────
    /// DX11：shader 声明了 StructuredBuffer / ByteAddressBuffer 但槽位为空 → 读 0，照画。
    /// Metal：同一个槽位为空 → 整段 draw 被引擎丢弃（Unity 原生保护，避免 GPU 崩）。
    /// 结果就是场景里"地形/石头/草按视角消失、角色和特效还在"。
    ///
    /// ── 根因（反编译 EcoEngine.Runtime 2026-11-30 版确认） ────────────────
    /// ReflectionProbesProcessCore.UploadProbesBufferData():
    ///     AllocPipelineCB(ReflectionProbeVoxelIndex, m_LastVoxelCount, 4)
    ///   AllocPipelineCB 在 count &lt;= 0 时直接 throw ArgumentOutOfRangeException；
    ///   体素探针数组为空（场景无反射探针 / 探针全被裁掉）时本函数抛异常，
    ///   BindProbesGlobals() 没跑到 → g_VoxelProbeBuffer 全局从未绑定。
    ///   而 ReflectionProbe.hlsl 里该 buffer 是无条件声明，被所有 TC 光照 shader 引用，
    ///   于是 Metal 把所有走 TC 光照的 draw 全丢。
    ///
    /// ── 本类的做法（v2.19.3 加固） ─────────────────────────────────────────
    /// 1. 按槽位建立显式元数据表（类型 / stride / 元素数）：
    ///    - VG 3 槽（VGCommon.hlsl:127-130 声明为 ByteAddressBuffer + Load4 16B）用 ComputeBufferType.Raw，
    ///      总字节数 16B 对齐；
    ///    - _GrassRenderingIds 扩至 16384（64 KiB），_GrassBladeState*（stride=64B）扩至 32768（每槽 2 MiB），
    ///      缓解 instanceID * _GrassBladeCount 第二条索引链的越界压力。
    /// 2. 全部兜底缓冲构造后一律通过 SetData 显式零填充（Unity/Metal 下 new ComputeBuffer 不保证清零），
    ///    构造或 SetData 异常时立刻释放临时对象。
    /// 3. 绑定 g_VoxelProbeBuffer 兜底时同步 Shader.SetGlobalFloat("urp_ReflProbes_Count", 0f)
    ///    （对齐 Input.hlsl:166 float 声明），从源头阻止 ReflectionProbe.hlsl / SSPR.compute 进入体素索引计算。
    /// 4. 单槽隔离失败状态与限频重试（不再单槽连坐全局），绑定前校验 IsValid()，Dispose() 全量复位。
    /// </summary>
    public static class MacMetalBufferGuard
    {
        private readonly struct SlotSpec
        {
            public readonly string Name;
            public readonly ComputeBufferType Type;
            public readonly int Stride;
            public readonly int ElementCount;
            public readonly bool ZeroReflProbesCount;

            public int ByteSize => ElementCount * Stride;

            public SlotSpec(string name, ComputeBufferType type, int stride, int elementCount, bool zeroReflProbesCount = false)
            {
                Name = name;
                Type = type;
                Stride = stride;
                ElementCount = elementCount;
                ZeroReflProbesCount = zeroReflProbesCount;
            }
        }

        private sealed class SlotRuntime
        {
            public SlotSpec Spec;
            public ComputeBuffer Buffer;
            public bool BoundFallback;
            public bool LoggedBind;
            public int FailCount;
            public float NextRetryTime;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct ZeroBlock64
        {
            public Vector4 a, b, c, d;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct ZeroBlock128
        {
            public ZeroBlock64 a, b;
        }

        private const int C_MAX_SLOT_RETRIES = 3;
        private const float C_RETRY_BASE_COOLDOWN_SEC = 5f;
        private const int C_GRASS_RENDERING_IDS_MIN_COUNT = 16384;    // 16384 * 4B = 64 KiB
        private const int C_GRASS_BLADE_STATE_MIN_COUNT = 16384;      // 16384 * 64B = 1 MiB
        private const int C_GRASS_BLADE_STATE_MAX_COUNT = 32768;      // 32768 * 64B = 2 MiB (Main+Prev 合计 4 MiB)
        private const int C_VG_RAW_MIN_WORDS = 16384;                 // 16384 * 4B = 64 KiB (4096 * 16B Load4 槽，16B 对齐)

        private static readonly int s_reflProbesCountId = Shader.PropertyToID("urp_ReflProbes_Count");

        private static readonly Dictionary<int, SlotRuntime> s_slots =
            new Dictionary<int, SlotRuntime>(16);
        private static readonly List<string> s_report = new List<string>(16);

        private static int s_baseElementCount = 4096;
        private static bool s_initialized;

        /// <summary>本次会话里被兜底过的 buffer 名（给 apply report / 诊断用）。</summary>
        public static IReadOnlyList<string> Report => s_report;

        /// <summary>每个名字的"引擎真 buffer"解析器。返回 null 表示引擎当前没有，需要兜底。</summary>
        private static readonly Dictionary<int, Func<ComputeBuffer>> s_resolvers =
            new Dictionary<int, Func<ComputeBuffer>>(8);

        public static void Initialize(MacGPUConfig config)
        {
            if (s_initialized)
                return;
            if (config == null || !config.enableMetalBufferFallback)
                return;
            if (!IsMetal())
                return;

            s_baseElementCount = Mathf.Clamp(config.metalFallbackElementCount, 256, 16384);
            s_initialized = true;

            // 引擎真 buffer 解析器（能拿到就用引擎的，避免兜底值参与实际渲染）
            s_resolvers[Shader.PropertyToID("g_VoxelProbeBuffer")] = ResolveVoxelProbeBuffer;

            var names = config.metalFallbackBuffers;
            if (names == null)
                return;

            int created = 0;
            int failed = 0;
            long totalBytes = 0;

            for (int i = 0; i < names.Length; i++)
            {
                string name = names[i];
                if (string.IsNullOrEmpty(name))
                    continue;
                int id = Shader.PropertyToID(name);
                if (s_slots.ContainsKey(id))
                    continue;

                var slot = new SlotRuntime
                {
                    Spec = ResolveSlotSpec(name, s_baseElementCount),
                };
                s_slots[id] = slot;

                if (TryEnsureSlotBuffer(slot, Time.realtimeSinceStartup))
                {
                    created++;
                    totalBytes += slot.Spec.ByteSize;
                }
                else
                {
                    failed++;
                }
            }

            string failNote = failed > 0 ? $"，单槽失败 {failed} 个（已隔离，其余槽位正常启用）" : string.Empty;
            Log($"Metal buffer fallback 就绪：{created}/{s_slots.Count} 个槽位，显式清零总计 {totalBytes / 1024f:F0} KiB{failNote}");
        }

        /// <summary>
        /// 每帧相机开始渲染前调用。只补"引擎没绑/引擎那边已经失效"的槽位。
        /// 非探针 8 槽采用“仅首次/失效重建后绑定一次”契约，避免每帧覆盖引擎真数据。
        /// </summary>
        public static void ApplyForCamera(MacGPUConfig config)
        {
            if (!s_initialized || s_slots.Count == 0)
                return;

            float now = Time.realtimeSinceStartup;

            foreach (var pair in s_slots)
            {
                int id = pair.Key;
                SlotRuntime slot = pair.Value;
                if (slot == null)
                    continue;

                ComputeBuffer real = null;
                if (s_resolvers.TryGetValue(id, out var resolver))
                {
                    try { real = resolver(); }
                    catch { real = null; }
                }

                if (real != null && real.IsValid())
                {
                    // 引擎有真数据：如果之前挂的是兜底，切回真 buffer 并让出。
                    // 引擎从没绑过 → 它自己的 BindProbesGlobals 会绑，这里不要抢。
                    if (slot.BoundFallback)
                    {
                        slot.BoundFallback = false;
                        Shader.SetGlobalBuffer(id, real);
                    }
                    continue;
                }

                // 绑定前核查兜底缓冲有效性；设备重建或外部释放导致失效时清理旧标记并限频重建
                if (slot.Buffer == null || !slot.Buffer.IsValid())
                {
                    ReleaseInvalidSlotBuffer(slot);
                    if (!TryEnsureSlotBuffer(slot, now))
                        continue;
                }

                // g_VoxelProbeBuffer 处于兜底态时同步清零 float urp_ReflProbes_Count，
                // 确保 ReflectionProbe.hlsl:32 与 SSPR.compute:419 直接跳过体素寻址，不发生 4096 越界
                if (slot.Spec.ZeroReflProbesCount)
                    Shader.SetGlobalFloat(s_reflProbesCountId, 0f);

                if (slot.BoundFallback)
                    continue;

                Shader.SetGlobalBuffer(id, slot.Buffer);
                slot.BoundFallback = true;

                if (!slot.LoggedBind && s_report.Count < 64)
                {
                    slot.LoggedBind = true;
                    s_report.Add(slot.Spec.Name);
                    Log($"兜底绑定 {slot.Spec.Name}（{slot.Spec.Type}, {slot.Spec.ElementCount}×{slot.Spec.Stride}B = {slot.Spec.ByteSize / 1024f:F0} KiB）");
                }
            }
        }

        public static void Dispose()
        {
            foreach (var pair in s_slots)
            {
                var slot = pair.Value;
                if (slot != null && slot.Buffer != null)
                {
                    try { slot.Buffer.Release(); } catch { }
                    slot.Buffer = null;
                    slot.BoundFallback = false;
                    slot.LoggedBind = false;
                    slot.FailCount = 0;
                    slot.NextRetryTime = 0f;
                }
            }
            s_slots.Clear();
            s_resolvers.Clear();
            s_report.Clear();
            s_initialized = false;
        }

        // ── 内部 ─────────────────────────────────────────────────────────────

        private static void ReleaseInvalidSlotBuffer(SlotRuntime slot)
        {
            if (slot.Buffer != null)
            {
                try { slot.Buffer.Release(); } catch { }
                slot.Buffer = null;
            }
            slot.BoundFallback = false;
        }

        private static bool TryEnsureSlotBuffer(SlotRuntime slot, float now)
        {
            if (slot.Buffer != null && slot.Buffer.IsValid())
                return true;
            if (slot.FailCount >= C_MAX_SLOT_RETRIES || now < slot.NextRetryTime)
                return false;

            ComputeBuffer buffer = null;
            try
            {
                buffer = new ComputeBuffer(slot.Spec.ElementCount, slot.Spec.Stride, slot.Spec.Type);
                buffer.name = slot.Spec.Name;
                ZeroFillBuffer(buffer, slot.Spec);
                slot.Buffer = buffer;
                slot.FailCount = 0;
                slot.NextRetryTime = 0f;
                return true;
            }
            catch (Exception e)
            {
                if (buffer != null)
                {
                    try { buffer.Release(); } catch { }
                }
                slot.Buffer = null;
                slot.BoundFallback = false;
                slot.FailCount++;
                float backoff = C_RETRY_BASE_COOLDOWN_SEC * slot.FailCount;
                slot.NextRetryTime = now + backoff;
                Debug.LogWarning(
                    $"[MacGPUSafeGuard] 创建/清零兜底 buffer {slot.Spec.Name}（{slot.Spec.Type}, {slot.Spec.ElementCount}×{slot.Spec.Stride}B）"
                    + $"失败（第 {slot.FailCount}/{C_MAX_SLOT_RETRIES} 次，仅隔离本槽）：{e.GetType().Name}: {e.Message}");
                return false;
            }
        }

        /// <summary>
        /// 按精确 stride 显式零填充，避免 Metal 显存池复用带入脏数据；
        /// 对常见 4B / 64B / 128B stride 使用同尺寸 struct/uint 数组，保证全平台 SetData 零校验隐患。
        /// </summary>
        private static void ZeroFillBuffer(ComputeBuffer buffer, SlotSpec spec)
        {
            switch (spec.Stride)
            {
                case 4:
                    buffer.SetData(new uint[spec.ElementCount]);
                    break;
                case 64:
                    buffer.SetData(new ZeroBlock64[spec.ElementCount]);
                    break;
                case 128:
                    buffer.SetData(new ZeroBlock128[spec.ElementCount]);
                    break;
                default:
                    buffer.SetData(new byte[spec.ByteSize]);
                    break;
            }
        }

        private static ComputeBuffer ResolveVoxelProbeBuffer()
        {
            try
            {
                return EcoEngine.Rendering.Universal.PipelineData.GetPipelineCB(
                    EcoEngine.Rendering.Universal.PipelineCB.ReflectionProbeVoxelIndex);
            }
            catch
            {
                return null;
            }
        }

        private static int AlignUp4(int value)
        {
            return (value + 3) & ~3;
        }

        /// <summary>
        /// 各槽位类型、stride 与容量定义。
        /// 必须与 ShaderLibrary 中对应的 HLSL 声明严格一致：
        /// - VGCommon.hlsl:127-130：GlobalGroupDataBuffer / GlobalInstanceDataBuffer / GlobalVisibleInstanceDataBufferSRV 为 ByteAddressBuffer（Raw）
        /// - TCLineGrassBladeCore.hlsl:30：GrassBladeStateStride = 64B；TCLineGrassVertexWind.hlsl:18：slot = drawInstance * _GrassBladeCount + bladeIndex
        /// - ReflectionProbe.hlsl:23 &amp; Input.hlsl:166：g_VoxelProbeBuffer (Structured uint) + float urp_ReflProbes_Count 守卫
        /// </summary>
        private static SlotSpec ResolveSlotSpec(string name, int baseCount)
        {
            switch (name)
            {
                case "g_VoxelProbeBuffer":
                    return new SlotSpec(name, ComputeBufferType.Structured, 4, Mathf.Max(baseCount, 4096), zeroReflProbesCount: true);

                // GrassInstanceMatrixPair { float4x4 objectToWorld; float4x4 worldToObject; }
                case "_GrassWorldMatrix":
                    return new SlotSpec(name, ComputeBufferType.Structured, 128, baseCount);

                // uint（渲染 id）：TCPass.hlsl:44,90 按 instanceID 索引，扩至 16384 (64 KiB)
                case "_GrassRenderingIds":
                    return new SlotSpec(name, ComputeBufferType.Structured, 4, Mathf.Max(baseCount, C_GRASS_RENDERING_IDS_MIN_COUNT));

                // GrassBladeState (64B)：slot = instanceID * _GrassBladeCount + bladeIndex，扩至 32768 (每槽 2 MiB，合计 4 MiB)
                case "_GrassBladeStateMain":
                case "_GrassBladeStateMainPrev":
                {
                    int bladeCount = Mathf.Clamp(baseCount * 8, C_GRASS_BLADE_STATE_MIN_COUNT, C_GRASS_BLADE_STATE_MAX_COUNT);
                    return new SlotSpec(name, ComputeBufferType.Structured, 64, bladeCount);
                }

                // StructuredBuffer<float4x4>（VGCommon.hlsl:125）
                case "GlobalDrawIndexMatrixBuffer":
                    return new SlotSpec(name, ComputeBufferType.Structured, 64, baseCount);

                // ByteAddressBuffer（VGCommon.hlsl:127-130, 695 Load4 16B）：Raw buffer stride 固定 4B，元素数 4 对齐确保总字节数 16B 对齐
                case "GlobalInstanceDataBuffer":
                case "GlobalGroupDataBuffer":
                case "GlobalVisibleInstanceDataBufferSRV":
                {
                    int rawWords = AlignUp4(Mathf.Max(baseCount * 4, C_VG_RAW_MIN_WORDS));
                    return new SlotSpec(name, ComputeBufferType.Raw, 4, rawWords);
                }

                default:
                    return new SlotSpec(name, ComputeBufferType.Structured, 4, baseCount);
            }
        }

        private static bool IsMetal()
        {
            return SystemInfo.graphicsDeviceType == GraphicsDeviceType.Metal;
        }

        private static void Log(string msg)
        {
            Debug.Log($"[MacGPUSafeGuard][MetalFix] {msg}");
        }
    }
}

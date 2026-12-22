// UI 单管线着色器公共主体(HLSL) —— 与 ui_renderer.zig 内嵌 MSL 语义一致:
//   - aux.x > 0:  SDF 圆角矩形/描边(纯白纹理上绘制形状)
//   - 其它:       普通纹理采样(RGBA8; 字形图集为白色字形 + 覆盖率 alpha)
// 资源槽位(SDL_GPU D3D12/Vulkan 后端约定, 详见 SDL_gpu_d3d12.c / SDL_gpu_vulkan.c):
//   - 片段采样器:  space2, s0
//   - 片段纹理:    D3D12 → space2 t0; Vulkan → space2 t1(绑定号 = numSamplers + i)
// 由 ui_d3d12.hlsl / ui_vulkan.hlsl 通过 UI_TEX_REGISTER 宏选择, 见 build/compile-shaders.ps1。

struct VSIn {
    float2 pos : TEXCOORD0;   // attribute(0) float2
    float2 uv : TEXCOORD1;    // attribute(1) float2
    float4 color : TEXCOORD2; // attribute(2) ubyte4_norm
    float4 aux : TEXCOORD3;   // attribute(3) float4
};

struct VSOut {
    float4 position : SV_Position;
    float2 uv : TEXCOORD0;
    float4 color : TEXCOORD1;
    float4 aux : TEXCOORD2;
};

VSOut vs_main(VSIn input) {
    VSOut output;
    output.position = float4(input.pos.x, input.pos.y, 0.0, 1.0);
    output.uv = input.uv;
    output.color = input.color;
    output.aux = input.aux;
    return output;
}

Texture2D tex : register(UI_TEX_REGISTER, space2);
SamplerState smp : register(s0, space2);

float sdRoundBox(float2 p, float2 halfSize, float r) {
    float2 q = abs(p) - halfSize + r;
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}

float4 fs_main(VSOut input) : SV_Target {
    float4 t = tex.Sample(smp, input.uv);
    if (input.aux.x > 0.0) {
        float2 halfSize = input.aux.xy * 0.5;
        float r = input.aux.z;
        float stroke = input.aux.w;
        float2 local = (input.uv - 0.5) * input.aux.xy;
        float d = sdRoundBox(local, halfSize, r);
        float aa = max(fwidth(d), 0.5);
        float cov;
        if (stroke > 0.0) {
            cov = clamp(0.5 + (stroke * 0.5 - abs(d)) / aa, 0.0, 1.0);
        } else {
            cov = 1.0 - smoothstep(-aa, aa, d);
        }
        t = float4(1.0, 1.0, 1.0, cov);
    }
    return t * input.color;
}

// D3D12 变体: 片段纹理在 space2 t0(SDL d3d12 后端根签名约定)。
// 编译: dxc -T vs_6_0/ps_6_0 -E vs_main/fs_main(见 build/compile-shaders.ps1)。
#define UI_TEX_REGISTER t0
#include "ui_common.hlsl"

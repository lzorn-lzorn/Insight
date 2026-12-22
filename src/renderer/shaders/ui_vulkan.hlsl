// Vulkan 变体: 片段纹理在 space2 t1(SDL vulkan 后端: set2 里 sampler 占 binding 0,
// 纹理绑定号 = numSamplers + i = 1)。
// 编译: dxc -spirv -T vs_6_0/ps_6_0 -E vs_main/fs_main(见 build/compile-shaders.ps1)。
#define UI_TEX_REGISTER t1
#include "ui_common.hlsl"

// Insight SDL3 binding surface — 只翻译本阶段需要的 SDL3 头文件。
// 随 external/SDL 版本固定(当前 release-3.4.22)。
// 生成方式（Zig 0.17 已移除 @cImport）：
//   zig translate-c -I external/SDL/include -target aarch64-macos src/generic/sdl/bindings.h > src/generic/sdl/bindings.zig
// (跨平台目标各自翻译: -target x86_64-windows 等; 一目标一份 bindings)
#include <SDL3/SDL_init.h>
#include <SDL3/SDL_version.h>
#include <SDL3/SDL_video.h>
#include <SDL3/SDL_events.h>
#include <SDL3/SDL_keyboard.h>
#include <SDL3/SDL_keycode.h>
#include <SDL3/SDL_scancode.h>
#include <SDL3/SDL_gpu.h>
#include <SDL3/SDL_timer.h>
#include <SDL3/SDL_log.h>
#include <SDL3/SDL_audio.h>

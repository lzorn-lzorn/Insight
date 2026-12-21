// Insight SDL3 binding surface — 只翻译本阶段需要的 SDL3 头文件。
// 生成方式（Zig 0.17 已移除 @cImport）：
//   zig translate-c -I external/SDL/include src/platform/insight_sdl.h > src/platform/sdl3_bindings.zig
#include <SDL3/SDL_init.h>
#include <SDL3/SDL_version.h>
#include <SDL3/SDL_video.h>
#include <SDL3/SDL_events.h>
#include <SDL3/SDL_keyboard.h>
#include <SDL3/SDL_keycode.h>
#include <SDL3/SDL_gpu.h>
#include <SDL3/SDL_timer.h>
#include <SDL3/SDL_log.h>

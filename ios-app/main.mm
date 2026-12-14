#import "background_shaders.h"
#import <Foundation/Foundation.h>

#include <chrono>
#include <cstdint>
#include <cstdlib>
#include <format>
#include <string>
#include <vector>

#include <rex/app/title_app.h>
#include <rex/apu/audio_system.h>
#include <rex/logging/log_category.h>
#include <rex/ui/ui_system.h>

#include "l4d2_init.h"
#include "renderer_options.h"
#include "shader_store_seed.h"
#include "game_overlay.h"
#include "game_settings.h"

#include <SDL3/SDL_hints.h>
#include <SDL3/SDL_main.h>

namespace {

class L4d2App final : public rex::app::TitleApp {
 public:
  // What installing the shipped shader store did, logged once logging is up.
  // A member, not a namespace-scope object: under LiveContainer the guest
  // executable is dlopened into the host process, and a global C++ object in
  // it is one more thing whose construction can be disturbed by that load.
  std::vector<std::string> shader_store_seeding;

  L4d2App() : TitleApp("l4d2", kPPCImageConfig) {
    l4d2::ConfigureShaders(background_shaders::Enabled(l4d2::kBackgroundByDefault));
  }

 protected:
  rex::Result<void> OnTitleLaunch(rex::kernel::TitleRuntime& title) override {
    for (const std::string& line : shader_store_seeding) {
      REXLOG_INFO("Shader store: {}", line);
    }
    return TitleApp::OnTitleLaunch(title);
  }
};

// The direct Metal driver when the app bundles it, otherwise Vulkan on MoltenVK. Setting
// L4D2_GPU=vulkan in the environment selects Vulkan either way.
void AppendGraphicsDriver(std::vector<std::string>& settings) {
  NSString* metal = [NSBundle.mainBundle.privateFrameworksPath
      stringByAppendingPathComponent:@"librexgpu-xenos-metal.dylib"];
  const char* choice = std::getenv("L4D2_GPU");
  const bool vulkan = choice && std::string(choice) == "vulkan";
  if (!vulkan && [NSFileManager.defaultManager fileExistsAtPath:metal]) {
    settings.emplace_back("--gpu.driver=metal");
    return;
  }
  for (const char* setting : {
           "--gpu.driver=vulkan",
           "--gpu.vulkan.async_skip_incomplete_frames=false",
           "--gpu.anisotropic_override=-1",
       }) {
    settings.emplace_back(setting);
  }
}

}  // namespace

// LiveContainer build (L4D2_LIVECONTAINER, SDL_MAIN_HANDLED): the executable
// exports its own main and hands control to SDL through SDL_RunApp, instead of
// relying on libSDL3's main setting up forward_argc/forward_argv before
// UIApplicationMain. LiveContainer dlopens the guest executable and jumps to
// its entry point inside the host process; with SDL's main living in a dylib,
// postFinishLaunch reached SDL_main with that setup disturbed and the first
// std::string appends in here aborted (POINTER_BEING_FREED_WAS_NOT_ALLOCATED,
// ~0.14 s after launch, LiveContainer 3.8.11 / iOS 27.2.1; the same IPA
// sideloaded normally runs). The normal build keeps SDL's main: SDL_main.h
// renames the wrapper below to SDL_main.
int L4d2Main(int argc, char** argv) {
#ifdef L4D2_LIVECONTAINER
  NSLog(@"L4D2-LC: main entered, argc=%d", argc);
#endif
  @autoreleasepool {
    NSURL* documents = [[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory
                                                            inDomains:NSUserDomainMask].firstObject;
    const char* path = documents.fileSystemRepresentation;
    if (!path) {
      NSLog(@"Left 4 Dead 2 could not find the app's Documents directory.");
      return 1;
    }

    const std::string root(path);
    // Prefer an extracted disc in Documents/game; fall back to the ISO.
    const std::string folder = root + "/game";
    NSString* folder_xex =
        [NSString stringWithUTF8String:(folder + "/default.xex").c_str()];
    const bool has_folder =
        [NSFileManager.defaultManager fileExistsAtPath:folder_xex];
    const std::string game_root =
        has_folder ? folder : root + "/Left 4 Dead 2.iso";
    std::vector<std::string> settings{
        "--app.root=" + root,
        "--title.game_root=" + game_root,
        "--ui.sdl.high_pixel_density=false",
        "--apu.driver=remoteio",
        "--hid.shared_pads=true",
        // XAM system dialogs (storage device, save prompts) take their default answer; the
        // runtime draws them as ImGui windows that touch and pad input do not reach.
        "--kernel.headless=true",
        // The runtime caps title memory at 480 MiB. Left 4 Dead 2 settles at 455-468 MiB counted
        // after its first map (the 22 module images count too) and goes over the cap during map
        // loads, which ended the title on the second campaign load (with 512 MiB, the fourth).
        // Reloading the same map returns to the same level, so it does not grow without bound.
        "--runtime.title_memory_mb=0",
    };
    AppendGraphicsDriver(settings);
    AppendGraphicsPreferences(settings);
#ifdef L4D2_LIVECONTAINER
    // argv here belongs to the LiveContainer host process, not to this app:
    // never feed it into the title settings.
    (void)argv;
    NSLog(@"L4D2-LC: settings built (%lu), root=%s", (unsigned long)settings.size(),
          root.c_str());
#else
    for (int i = 1; i < argc; ++i) {
      settings.emplace_back(argv[i]);
    }
#endif
#ifdef L4D2_LIVECONTAINER
    NSLog(@"L4D2-LC: constructing app (ConfigureShaders string append)");
#endif
    L4d2App game;
#ifdef L4D2_LIVECONTAINER
    NSLog(@"L4D2-LC: app constructed");
#endif
#ifdef L4D2_LIVECONTAINER
    // Skip shader-store seeding on this build: it walks the bundle and the
    // caches before anything is on screen, and the driver records its own
    // store while playing. One less early path to disturb the launch.
    game.shader_store_seeding.push_back("seeding skipped (LiveContainer build)");
    NSLog(@"L4D2-LC: seeding skipped, initializing");
#else
    {
      const auto start = std::chrono::steady_clock::now();
      game.shader_store_seeding = shader_store::SeedFromBundle();
      game.shader_store_seeding.push_back(std::format(
          "seeding took {} ms", std::chrono::duration_cast<std::chrono::milliseconds>(
                                    std::chrono::steady_clock::now() - start)
                                    .count()));
    }
#endif
    SDL_SetHint(SDL_HINT_ORIENTATIONS, "LandscapeLeft LandscapeRight");
    const bool initialized = static_cast<bool>(game.Init(rex::CLIArgList::Parse(settings)));
#ifdef L4D2_LIVECONTAINER
    NSLog(@"L4D2-LC: Init returned %d", initialized ? 1 : 0);
#endif
    if (initialized) {
      GameOverlay* overlay = nil;
      if (const auto window = game.GetUI().GetNativeWindow();
          window && window->type == rex::NativeWindow::Type::kUIKit) {
        UIWindow* uiWindow = (__bridge UIWindow*)window->window;
        overlay = [[GameOverlay alloc] initWithGraphics:game.GetGraphics()];
        overlay.frame = uiWindow.bounds;
        [uiWindow addSubview:overlay];
      }
      if (game.LaunchTitle()) {
        auto audioReport = std::chrono::steady_clock::now();
        uint64_t audioUnderruns = 0;
        while (game.RunFrame()) {
          @autoreleasepool {
            [overlay refresh];
          }
          // Every 5 s, log mix periods in which a game audio stream had nothing queued.
          if (const auto now = std::chrono::steady_clock::now();
              now - audioReport >= std::chrono::seconds(5)) {
            const rex::apu::AudioStats stats = game.GetAudio().GetStats();
            if (stats.underruns != audioUnderruns) {
              REXLOG_INFO("Audio: {} empty stream periods in the last 5 s; {} streams, {} frames "
                          "queued, latency {} us",
                          stats.underruns - audioUnderruns, stats.open_streams,
                          stats.queued_frames, stats.latency_us);
              audioUnderruns = stats.underruns;
            }
            audioReport = now;
          }
        }
      }
      [overlay disconnect];
    }
    return game.Shutdown();
  }
}

int main(int argc, char** argv) {
#ifdef L4D2_LIVECONTAINER
  return SDL_RunApp(argc, argv, L4d2Main, nullptr);
#else
  return L4d2Main(argc, argv);
#endif
}

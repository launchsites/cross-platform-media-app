// Pinned OBS 33.0.3 public ABI: libobs/obs.h and media-io/video-io.h.
// Dynamic loading avoids shipping/importing another OBS engine in the UI process.
// This helper is its own process and never receives credentials or footage.
#include <windows.h>
#include <objbase.h>
#include <shellapi.h>
#include <cstdint>
#include <cstdarg>
#include <cstdio>
#include <filesystem>
#include <iostream>
#include <stdexcept>
#include <string>
#include <vector>

struct ObsVideoInfo33 {
  const char* graphics_module;
  uint32_t fps_num, fps_den, base_width, base_height, output_width, output_height;
  int output_format;
  uint32_t adapter;
  bool gpu_conversion;
  int colorspace, range, scale_type;
};
static_assert(sizeof(ObsVideoInfo33) == 56, "Pinned x64 OBS video ABI changed");

static std::string utf8(const std::wstring& text) {
  if (text.empty()) return {};
  const int size = WideCharToMultiByte(CP_UTF8, 0, text.data(), static_cast<int>(text.size()), nullptr, 0, nullptr, nullptr);
  std::string result(size, '\0');
  WideCharToMultiByte(CP_UTF8, 0, text.data(), static_cast<int>(text.size()), result.data(), size, nullptr, nullptr);
  return result;
}
static std::string quote(const char* text) {
  std::string value = "\"";
  for (const unsigned char c : std::string(text ? text : "")) {
    if (c == '"' || c == '\\') { value += '\\'; value += c; }
    else if (c < 0x20) { char escaped[7]; sprintf_s(escaped, "\\u%04x", c); value += escaped; }
    else value += c;
  }
  return value + '"';
}
template<typename T> T api(HMODULE library, const char* name) {
  auto symbol = GetProcAddress(library, name);
  if (!symbol) throw std::runtime_error("Pinned OBS API is unavailable");
  return reinterpret_cast<T>(symbol);
}
using ObsLogHandler = void(*)(int, const char*, va_list, void*);
// libobs's default logger writes every message to stdout. Keep the helper's
// stdout exclusively JSON; no credentials or recording paths enter this probe.
static void quietObsLog(int, const char*, va_list, void*) {}
class ComScope {
 public:
  ComScope() : result_(CoInitializeEx(nullptr, COINIT_MULTITHREADED)) {}
  ~ComScope() { if (SUCCEEDED(result_)) CoUninitialize(); }
  bool ready() const { return SUCCEEDED(result_); }
 private:
  HRESULT result_;
};

int WINAPI wWinMain(HINSTANCE, HINSTANCE, PWSTR, int) {
  int argc = 0;
  auto argv = CommandLineToArgvW(GetCommandLineW(), &argc);
  if (!argv || argc != 2) { if (argv) LocalFree(argv); return 2; }
  if (std::wstring(argv[1]) == L"--version") {
    LocalFree(argv);
    std::cout << "{\"schemaVersion\":1,\"helperVersion\":\"1\",\"obsVersion\":\"33.0.3\"}" << std::endl;
    return 0;
  }
  ComScope com;
  if (!com.ready()) { LocalFree(argv); return 3; }
  const std::filesystem::path root = std::filesystem::absolute(argv[1]);
  LocalFree(argv);
  const auto bin = root / L"bin" / L"64bit";
  if (!std::filesystem::is_regular_file(bin / L"obs.dll")) return 3;
  SetDefaultDllDirectories(LOAD_LIBRARY_SEARCH_DEFAULT_DIRS | LOAD_LIBRARY_SEARCH_USER_DIRS);
  AddDllDirectory(bin.c_str());
  SetCurrentDirectoryW(bin.c_str());
  auto library = LoadLibraryExW((bin / L"obs.dll").c_str(), nullptr,
    LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_DEFAULT_DIRS);
  if (!library) return 4;
  bool started = false;
  try {
    api<void(*)(ObsLogHandler, void*)>(library, "base_set_log_handler")(quietObsLog, nullptr);
    const auto version = api<const char*(*)()>(library, "obs_get_version_string");
    if (std::string(version()) != "33.0.3") throw std::runtime_error("Unexpected OBS ABI version");
    auto startup = api<bool(*)(const char*, const char*, void*)>(library, "obs_startup");
    auto shutdown = api<void(*)()>(library, "obs_shutdown");
    const std::string data = utf8((root / L"data" / L"libobs").wstring());
    api<void(*)(const char*)>(library, "obs_add_data_path")(data.c_str());
    if (!startup("en-US", nullptr, nullptr)) throw std::runtime_error("OBS startup failed");
    started = true;
    const std::string graphics = utf8((bin / L"libobs-d3d11.dll").wstring());
    // enum values inspected in pinned headers: NV12=2, BT709=2, PARTIAL=1,
    // BILINEAR=3. Adapter0 is a capability probe, not a performance qualification.
    ObsVideoInfo33 video{graphics.c_str(), 30, 1, 1920, 1080, 1920, 1080, 2, 0, true, 2, 1, 3};
    if (api<int(*)(ObsVideoInfo33*)>(library, "obs_reset_video")(&video) != 0) {
      throw std::runtime_error("OBS graphics initialization failed");
    }
    auto open = api<int(*)(void**, const char*, const char*)>(library, "obs_open_module");
    auto init = api<bool(*)(void*)>(library, "obs_init_module");
    for (const auto* name : {L"obs-x264", L"obs-ffmpeg", L"obs-qsv11", L"obs-nvenc"}) {
      const auto module = root / L"obs-plugins" / L"64bit" / (std::wstring(name) + L".dll");
      if (!std::filesystem::is_regular_file(module)) continue;
      const auto moduleData = root / L"data" / L"obs-plugins" / name;
      const auto path = utf8(module.wstring()), resource = utf8(moduleData.wstring());
      void* handle = nullptr;
      if (open(&handle, path.c_str(), resource.c_str()) == 0 && handle) init(handle);
    }
    api<void(*)()>(library, "obs_post_load_modules")();
    auto enumerate = api<bool(*)(size_t, const char**)>(library, "obs_enum_encoder_types");
    auto codec = api<const char*(*)(const char*)>(library, "obs_get_encoder_codec");
    auto display = api<const char*(*)(const char*)>(library, "obs_encoder_get_display_name");
    std::string result = "{\"schemaVersion\":1,\"obsVersion\":\"33.0.3\",\"performanceVerified\":false,\"encoders\":[";
    bool first = true;
    const char* id = nullptr;
    for (size_t index = 0; enumerate(index, &id); ++index) {
      const auto type = codec(id);
      if (!type || std::string(type) != "h264") continue;
      if (!first) result += ',';
      first = false;
      result += "{\"id\":" + quote(id) + ",\"displayName\":" + quote(display(id)) + ",\"codec\":\"h264\"}";
    }
    result += "]}";
    shutdown(); started = false;
    FreeLibrary(library);
    std::cout << result << std::endl;
    return 0;
  } catch (...) {
    if (started) { try { api<void(*)()>(library, "obs_shutdown")(); } catch (...) {} }
    FreeLibrary(library);
    return 5;
  }
}

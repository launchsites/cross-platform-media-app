// Stable native launcher. No runtime outside ordinary Windows APIs is needed.
#include <windows.h>
#include <filesystem>
#include <fstream>
#include <regex>
#include <string>

int APIENTRY wWinMain(HINSTANCE, HINSTANCE, wchar_t*, int) {
  HANDLE lifecycle = CreateMutexW(nullptr, FALSE, L"Local\\MediaWorkspaceLifecycle");
  if (!lifecycle) return 1;
  DWORD wait = WaitForSingleObject(lifecycle, 0);
  if (wait != WAIT_OBJECT_0 && wait != WAIT_ABANDONED) {
    MessageBoxW(nullptr, L"The application is open or maintenance is in progress.", L"Recording application", MB_OK | MB_ICONINFORMATION);
    CloseHandle(lifecycle); return 1;
  }
  int result = 1;
  try {
    wchar_t module[32768];
    DWORD size = GetModuleFileNameW(nullptr, module, 32768);
    if (!size || size == 32768) throw 1;
    const auto root = std::filesystem::path(module).parent_path();
    std::ifstream input(root / L"current.version", std::ios::binary);
    std::string version;
    std::getline(input, version);
    if (!input && version.empty()) throw 1;
    if (!std::regex_match(version, std::regex(R"(^\d{1,4}\.\d{1,4}\.\d{1,4}(\.\d{1,4})?$)"))) throw 1;
    const auto directory = root / L"versions" / std::filesystem::path(version);
    const auto target = directory / L"studio_app.exe";
    if (!std::filesystem::is_regular_file(target)) throw 1;
    std::wstring command = L"\"" + target.wstring() + L"\"";
    STARTUPINFOW startup{}; startup.cb = sizeof(startup);
    PROCESS_INFORMATION process{};
    if (!CreateProcessW(target.c_str(), command.data(), nullptr, nullptr, FALSE, 0, nullptr, directory.c_str(), &startup, &process)) throw 1;
    CloseHandle(process.hThread);
    // Holding the mutex until the UI exits prevents cooperating maintenance.
    WaitForSingleObject(process.hProcess, INFINITE);
    DWORD exitCode = 1;
    if (GetExitCodeProcess(process.hProcess, &exitCode)) result = static_cast<int>(exitCode);
    CloseHandle(process.hProcess);
  } catch (...) {
    MessageBoxW(nullptr, L"The application installation needs repair. Reinstall a trusted release. Your recordings have not been changed.", L"Recording application", MB_OK | MB_ICONERROR);
  }
  ReleaseMutex(lifecycle);
  CloseHandle(lifecycle);
  return result;
}

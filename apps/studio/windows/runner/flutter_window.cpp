#include "flutter_window.h"
#include "highlight_shortcuts.h"

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <xinput.h>

#include <array>
#include <cstdlib>
#include <cstring>
#include <optional>
#include <string>

#include "flutter/generated_plugin_registrant.h"

namespace {

constexpr UINT_PTR kControllerTimerId = 0x53544301;
constexpr UINT kControllerPollIntervalMs = 16;
constexpr ULONGLONG kDisconnectedPollIntervalMs = 500;
constexpr int kStickPress = 16000;
constexpr int kStickRelease = 12000;

struct ControllerAction {
  WORD button;
  const char* name;
};

constexpr ControllerAction kControllerActions[] = {
    {XINPUT_GAMEPAD_DPAD_LEFT, "left"},
    {XINPUT_GAMEPAD_DPAD_RIGHT, "right"},
    {XINPUT_GAMEPAD_DPAD_UP, "up"},
    {XINPUT_GAMEPAD_DPAD_DOWN, "down"},
    {XINPUT_GAMEPAD_A, "accept"},
    {XINPUT_GAMEPAD_B, "back"},
    {XINPUT_GAMEPAD_RIGHT_SHOULDER, "nextTab"},
    {XINPUT_GAMEPAD_LEFT_SHOULDER, "previousTab"},
};

bool CanReadController(HWND window) {
  return GetForegroundWindow() == window && IsWindowVisible(window) &&
         !IsIconic(window);
}

HMODULE LoadSystemXInput() {
  wchar_t directory[MAX_PATH];
  const UINT length = GetSystemDirectoryW(directory, MAX_PATH);
  if (length == 0 || length >= MAX_PATH) return nullptr;
  const std::wstring path = std::wstring(directory, length) + L"\\XInput1_4.dll";
  return LoadLibraryExW(path.c_str(), nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
}

WORD StickDirection(const XINPUT_GAMEPAD& gamepad, WORD previous) {
  const int x = gamepad.sThumbLX;
  const int y = gamepad.sThumbLY;
  // Keep the current direction until it crosses a separate release threshold
  // to avoid repeated presses near an edge or diagonal.
  if ((previous == XINPUT_GAMEPAD_DPAD_LEFT && x <= -kStickRelease) ||
      (previous == XINPUT_GAMEPAD_DPAD_RIGHT && x >= kStickRelease) ||
      (previous == XINPUT_GAMEPAD_DPAD_UP && y >= kStickRelease) ||
      (previous == XINPUT_GAMEPAD_DPAD_DOWN && y <= -kStickRelease)) {
    return previous;
  }
  if (std::abs(x) >= std::abs(y)) {
    if (x <= -kStickPress) return XINPUT_GAMEPAD_DPAD_LEFT;
    if (x >= kStickPress) return XINPUT_GAMEPAD_DPAD_RIGHT;
  } else {
    if (y <= -kStickPress) return XINPUT_GAMEPAD_DPAD_DOWN;
    if (y >= kStickPress) return XINPUT_GAMEPAD_DPAD_UP;
  }
  return 0;
}

}  // namespace

class FlutterWindow::ControllerInput {
 public:
  explicit ControllerInput(flutter::BinaryMessenger* messenger)
      : channel_(messenger, "media_workspace/controller",
                 &flutter::StandardMethodCodec::GetInstance()),
        xinput_(LoadSystemXInput()) {
    // XInput 1.4 is a Windows system component. Resolve the documented ABI
    // without adding an import library or an application-local DLL search.
    if (xinput_) {
      const FARPROC address = GetProcAddress(xinput_, "XInputGetState");
      if (address) {
        static_assert(sizeof(get_state_) == sizeof(address));
        std::memcpy(&get_state_, &address, sizeof(get_state_));
      }
    }
  }

  ~ControllerInput() {
    Stop();
    if (xinput_) FreeLibrary(xinput_);
  }

  void Start(HWND window) {
    if (get_state_ && !timer_window_ &&
        SetTimer(window, kControllerTimerId, kControllerPollIntervalMs,
                 nullptr)) {
      timer_window_ = window;
    }
  }

  bool HandleWindowMessage(HWND window, UINT message, WPARAM wparam) {
    switch (message) {
      case WM_TIMER:
        if (wparam != kControllerTimerId) return false;
        if (timer_window_ == window) Poll(window);
        return true;
      case WM_ACTIVATE:
        Stop();
        if (LOWORD(wparam) != WA_INACTIVE && !HIWORD(wparam)) Start(window);
        break;
      case WM_ACTIVATEAPP:
      case WM_SHOWWINDOW:
        if (!wparam) {
          Stop();
        } else if (CanReadController(window)) {
          Start(window);
        }
        break;
      case WM_SIZE:
        if (wparam == SIZE_MINIMIZED) {
          Stop();
        } else if (CanReadController(window)) {
          Start(window);
        }
        break;
      case WM_DESTROY:
        Stop();
        break;
    }
    return false;
  }

 private:
  struct ControllerSlot {
    bool sampled = false;
    WORD buttons = 0;
    WORD stick = 0;
    ULONGLONG next_probe = 0;
  };

  void Stop() {
    if (timer_window_) {
      KillTimer(timer_window_, kControllerTimerId);
      timer_window_ = nullptr;
    }
    slots_ = {};
  }

  void Poll(HWND window) {
    if (!CanReadController(window)) {
      Stop();
      return;
    }
    const ULONGLONG now = GetTickCount64();
    for (DWORD index = 0; index < XUSER_MAX_COUNT; ++index) {
      auto& slot = slots_[index];
      if (now < slot.next_probe) continue;
      XINPUT_STATE state{};
      if (get_state_(index, &state) != ERROR_SUCCESS) {
        slot = {};
        slot.next_probe = now + kDisconnectedPollIntervalMs;
        continue;
      }

      slot.stick = StickDirection(state.Gamepad, slot.stick);
      const auto buttons = static_cast<WORD>(state.Gamepad.wButtons | slot.stick);
      // Connecting or returning to Studio establishes the baseline. Actions
      // already held at that point must be released before they can fire.
      const int pressed = slot.sampled ? buttons & ~slot.buttons : 0;
      slot.sampled = true;
      slot.buttons = buttons;
      for (const auto& action : kControllerActions) {
        if (!(pressed & action.button)) continue;
        if (!CanReadController(window)) {
          Stop();
          return;
        }
        channel_.InvokeMethod(
            "input", std::make_unique<flutter::EncodableValue>(
                         std::string(action.name)));
      }
    }
  }

  flutter::MethodChannel<flutter::EncodableValue> channel_;
  HMODULE xinput_ = nullptr;
  decltype(&XInputGetState) get_state_ = nullptr;
  HWND timer_window_ = nullptr;
  std::array<ControllerSlot, XUSER_MAX_COUNT> slots_{};
};

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());
  highlight_shortcuts_ = std::make_unique<HighlightShortcuts>(
      GetHandle(), flutter_controller_->engine()->messenger());
  controller_input_ = std::make_unique<ControllerInput>(
      flutter_controller_->engine()->messenger());
  if (CanReadController(GetHandle())) controller_input_->Start(GetHandle());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  highlight_shortcuts_.reset();
  controller_input_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (message == WM_HOTKEY && highlight_shortcuts_ &&
      highlight_shortcuts_->Handle(wparam, lparam)) {
    return 0;
  }
  if (controller_input_ &&
      controller_input_->HandleWindowMessage(hwnd, message, wparam)) {
    return 0;
  }

  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}

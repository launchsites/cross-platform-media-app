#ifndef RUNNER_HIGHLIGHT_SHORTCUTS_H_
#define RUNNER_HIGHLIGHT_SHORTCUTS_H_

#include <windows.h>

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <cstdint>
#include <memory>
#include <variant>

class HighlightShortcuts {
 public:
  HighlightShortcuts(HWND window, flutter::BinaryMessenger* messenger)
      : window_(window),
        channel_(messenger, "media_workspace/highlights",
                 &flutter::StandardMethodCodec::GetInstance()) {
    channel_.SetMethodCallHandler(
        [this](const flutter::MethodCall<Value>& call,
               std::unique_ptr<flutter::MethodResult<Value>> result) {
          if (call.method_name() != "configure") {
            result->NotImplemented();
            return;
          }
          const auto* epoch = std::get_if<int32_t>(call.arguments());
          if (!epoch || *epoch < 0) {
            result->Error("argument", "Invalid session");
            return;
          }
          Configure(*epoch);
          result->Success(Value(mask_));
        });
  }

  ~HighlightShortcuts() {
    channel_.SetMethodCallHandler(nullptr);
    Configure(0);
  }

  bool Handle(WPARAM id, LPARAM chord) {
    // Verify both the ID and the chord. Never consume another plugin's keys.
    for (int key = 0; key < 4; ++key) {
      if (!(mask_ & (1 << key)) || id != static_cast<WPARAM>(base_ + key) ||
          HIWORD(chord) != VK_F5 + key ||
          (LOWORD(chord) & ~MOD_NOREPEAT) != (MOD_CONTROL | MOD_SHIFT)) {
        continue;
      }
      channel_.InvokeMethod("mark", std::make_unique<Value>(
          flutter::EncodableList{Value(epoch_), Value(key)}));
      return true;
    }
    return false;
  }

 private:
  using Value = flutter::EncodableValue;

  void Configure(int32_t epoch) {
    for (int key = 0; key < 4; ++key) {
      if (mask_ & (1 << key)) UnregisterHotKey(window_, base_ + key);
    }
    mask_ = 0;
    epoch_ = epoch;
    if (!epoch_) return;
    // Rotate application-local IDs so queued WM_HOTKEY messages from a
    // previous recording cannot mark a new one. Never take over a busy chord.
    base_ = 0x5000 + (epoch % 4096) * 4;
    for (int key = 0; key < 4; ++key) {
      if (RegisterHotKey(window_, base_ + key,
                         MOD_CONTROL | MOD_SHIFT | MOD_NOREPEAT,
                         static_cast<UINT>(VK_F5 + key))) {
        mask_ |= 1 << key;
      }
    }
  }

  HWND window_;
  flutter::MethodChannel<Value> channel_;
  int32_t epoch_ = 0;
  int base_ = 0;
  int32_t mask_ = 0;
};

#endif  // RUNNER_HIGHLIGHT_SHORTCUTS_H_

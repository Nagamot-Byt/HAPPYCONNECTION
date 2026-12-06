/// Physical keyboard mapping for the embedded RDP session.
///
/// Logical keys depend on the layout configured in the local OS, which is why
/// the old US-only table missed shortcuts on an es-ES keyboard (ñ, dead keys,
/// `<>`, AltGr combinations). USB HID usages describe the *position* of the
/// key and are layout independent: the remote desktop applies its own layout.
///
/// The result is a PS/2 set 1 scancode, which is what the RDP keyboard event
/// expects.
library;

/// A scancode plus whether the extended (0xE0) prefix is required.
typedef RdpScancode = ({int code, bool extended});

const int _hidA = 0x04;
const int _hid1 = 0x1E;
const int _hidF1 = 0x3A;
const int _hidInsert = 0x49;
const int _hidRight = 0x4F;
const int _hidNumLock = 0x53;
const int _hidKeypadSlash = 0x54;
const int _hidKeypad1 = 0x59;
const int _hidKeypad0 = 0x62;
const int _hidKeypadPeriod = 0x63;
const int _hidLeftControl = 0xE0;

/// Scancodes for letters A–Z, in HID order.
const List<int> _letters = [
  0x1E, 0x30, 0x2E, 0x20, 0x12, 0x21, 0x22, 0x23, 0x17, 0x24, 0x25, 0x26, //
  0x32, 0x31, 0x18, 0x19, 0x10, 0x13, 0x1F, 0x14, 0x16, 0x2F, 0x11, 0x2D, //
  0x15, 0x2C,
];

/// Scancodes for 1–9 and 0, in HID order.
const List<int> _digits = [
  0x02,
  0x03,
  0x04,
  0x05,
  0x06,
  0x07,
  0x08,
  0x09,
  0x0A,
  0x0B,
];

/// Scancodes for F1–F12, in HID order (F11/F12 are not consecutive in set 1).
const List<int> _functionKeys = [
  0x3B,
  0x3C,
  0x3D,
  0x3E,
  0x3F,
  0x40,
  0x41,
  0x42,
  0x43,
  0x44,
  0x57,
  0x58,
];

/// Scancodes for the numeric keypad, in HID order from Keypad 1 to Keypad 0.
const List<int> _keypadDigits = [
  0x4F,
  0x50,
  0x51,
  0x4B,
  0x4C,
  0x4D,
  0x47,
  0x48,
  0x49,
  0x52,
];

/// Returns the PS/2 set 1 scancode for a USB HID usage, or `null` when the key
/// has no RDP equivalent (media keys, browser keys, etc.).
RdpScancode? scancodeForHidUsage(int usage) {
  if (usage >= _hidA && usage <= _hidA + 25) {
    return (code: _letters[usage - _hidA], extended: false);
  }
  if (usage >= _hid1 && usage <= _hid1 + 9) {
    return (code: _digits[usage - _hid1], extended: false);
  }
  if (usage >= _hidF1 && usage <= _hidF1 + 11) {
    return (code: _functionKeys[usage - _hidF1], extended: false);
  }
  if (usage >= _hidKeypad1 && usage <= _hidKeypad1 + 8) {
    return (code: _keypadDigits[usage - _hidKeypad1], extended: false);
  }
  if (usage >= _hidLeftControl && usage <= _hidLeftControl + 7) {
    return switch (usage) {
      0xE0 => (code: 0x1D, extended: false), // Left Ctrl
      0xE1 => (code: 0x2A, extended: false), // Left Shift
      0xE2 => (code: 0x38, extended: false), // Left Alt
      0xE3 => (code: 0x5B, extended: true), // Left GUI
      0xE4 => (code: 0x1D, extended: true), // Right Ctrl
      0xE5 => (code: 0x36, extended: false), // Right Shift
      0xE6 => (code: 0x38, extended: true), // Right Alt / AltGr
      _ => (code: 0x5C, extended: true), // Right GUI
    };
  }

  return switch (usage) {
    0x28 => (code: 0x1C, extended: false), // Enter
    0x29 => (code: 0x01, extended: false), // Escape
    0x2A => (code: 0x0E, extended: false), // Backspace
    0x2B => (code: 0x0F, extended: false), // Tab
    0x2C => (code: 0x39, extended: false), // Space
    0x2D => (code: 0x0C, extended: false), // -
    0x2E => (code: 0x0D, extended: false), // =
    0x2F => (code: 0x1A, extended: false), // [
    0x30 => (code: 0x1B, extended: false), // ]
    0x31 => (code: 0x2B, extended: false), // backslash
    0x33 => (code: 0x27, extended: false), // ;
    0x34 => (code: 0x28, extended: false), // '
    0x35 => (code: 0x29, extended: false), // `
    0x36 => (code: 0x33, extended: false), // ,
    0x37 => (code: 0x34, extended: false), // .
    0x38 => (code: 0x35, extended: false), // /
    0x39 => (code: 0x3A, extended: false), // Caps Lock
    0x46 => (code: 0x37, extended: false), // Print Screen
    0x47 => (code: 0x46, extended: false), // Scroll Lock
    0x48 => (code: 0x1D, extended: false), // Pause
    _hidInsert => (code: 0x52, extended: true),
    0x4A => (code: 0x47, extended: true), // Home
    0x4B => (code: 0x49, extended: true), // Page Up
    0x4C => (code: 0x53, extended: true), // Delete
    0x4D => (code: 0x4F, extended: true), // End
    0x4E => (code: 0x51, extended: true), // Page Down
    _hidRight => (code: 0x4D, extended: true),
    0x50 => (code: 0x4B, extended: true), // Left
    0x51 => (code: 0x50, extended: true), // Down
    0x52 => (code: 0x48, extended: true), // Up
    _hidNumLock => (code: 0x45, extended: false),
    _hidKeypadSlash => (code: 0x35, extended: true),
    0x55 => (code: 0x37, extended: false), // Keypad *
    0x56 => (code: 0x4A, extended: false), // Keypad -
    0x57 => (code: 0x4E, extended: false), // Keypad +
    0x58 => (code: 0x1C, extended: true), // Keypad Enter
    _hidKeypad0 => (code: 0x52, extended: false),
    _hidKeypadPeriod => (code: 0x53, extended: true),
    _ => null,
  };
}

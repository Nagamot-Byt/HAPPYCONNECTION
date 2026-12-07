import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medlink_connect/features/rdp_session/keyboard_mapping.dart';

void main() {
  group('scancodeForHidUsage', () {
    test('mapea letras por posición física', () {
      expect(scancodeForHidUsage(0x04), (code: 0x1E, extended: false)); // A
      expect(scancodeForHidUsage(0x1D), (code: 0x2C, extended: false)); // Z
      expect(scancodeForHidUsage(0x17), (code: 0x14, extended: false)); // T
    });

    test('mapea dígitos, F1–F12 y teclado numérico', () {
      expect(scancodeForHidUsage(0x1E), (code: 0x02, extended: false)); // 1
      expect(scancodeForHidUsage(0x27), (code: 0x0B, extended: false)); // 0
      expect(scancodeForHidUsage(0x3A), (code: 0x3B, extended: false)); // F1
      expect(scancodeForHidUsage(0x45), (code: 0x58, extended: false)); // F12
      expect(scancodeForHidUsage(0x62), (code: 0x52, extended: false)); // 0 num
      expect(scancodeForHidUsage(0x63), (code: 0x53, extended: true));
    });

    test('marca las teclas extendidas', () {
      expect(scancodeForHidUsage(0x4F), (code: 0x4D, extended: true)); // Right
      expect(scancodeForHidUsage(0x4C), (code: 0x53, extended: true)); // Delete
      expect(scancodeForHidUsage(0xE4), (code: 0x1D, extended: true)); // RCtrl
      expect(scancodeForHidUsage(0xE6), (code: 0x38, extended: true)); // AltGr
    });

    test('devuelve null para teclas sin equivalente RDP', () {
      expect(scancodeForHidUsage(0x00), isNull);
      expect(scancodeForHidUsage(0x6F), isNull); // brillo
    });
  });

  group('scancodeForLogicalKey & printableScancodeForLogicalKey', () {
    test('mapea teclas de control, flechas, modificadores y F1-F12', () {
      expect(scancodeForLogicalKey(LogicalKeyboardKey.enter),
          (code: 0x1C, extended: false));
      expect(scancodeForLogicalKey(LogicalKeyboardKey.numpadEnter),
          (code: 0x1C, extended: true));
      expect(scancodeForLogicalKey(LogicalKeyboardKey.arrowUp),
          (code: 0x48, extended: true));
      expect(scancodeForLogicalKey(LogicalKeyboardKey.controlRight),
          (code: 0x1D, extended: true));
      expect(scancodeForLogicalKey(LogicalKeyboardKey.f11),
          (code: 0x57, extended: false));
      expect(scancodeForLogicalKey(LogicalKeyboardKey.keyA), isNull);
    });

    test('mapea teclas imprimibles US de respaldo', () {
      expect(printableScancodeForLogicalKey(LogicalKeyboardKey.keyC),
          (code: 0x2E, extended: false));
      expect(printableScancodeForLogicalKey(LogicalKeyboardKey.slash),
          (code: 0x35, extended: false));
      expect(printableScancodeForLogicalKey(LogicalKeyboardKey.escape), isNull);
    });
  });
}

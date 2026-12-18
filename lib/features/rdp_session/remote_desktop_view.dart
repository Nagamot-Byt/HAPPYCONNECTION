import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:medlink_connect/core/rdp_session.dart';
import 'package:medlink_connect/features/rdp_session/keyboard_mapping.dart';

/// Renders the remote RDP texture and forwards pointer and keyboard input.
class RemoteDesktopView extends StatefulWidget {
  const RemoteDesktopView({
    super.key,
    required this.focusNode,
    required this.session,
    required this.sessionId,
    required this.textureId,
    required this.desktopWidth,
    required this.desktopHeight,
    this.onViewportSize,
  });

  final FocusNode focusNode;
  final RdpSession session;
  final int sessionId;
  final int textureId;
  final int desktopWidth;
  final int desktopHeight;

  /// Reports the available view area in physical pixels (logical size times
  /// the device pixel ratio), so the remote desktop can match it 1:1.
  final void Function(Size size)? onViewportSize;

  @override
  State<RemoteDesktopView> createState() => _RemoteDesktopViewState();
}

class _RemoteDesktopViewState extends State<RemoteDesktopView> {
  final Map<PhysicalKeyboardKey, RdpScancode> _pressedScancodes = {};
  int _activeButton = 0;
  int _lastX = 0;
  int _lastY = 0;
  Size? _lastReportedSize;

  void _releasePressedKeys() {
    if (_pressedScancodes.isEmpty) return;
    final pressed = _pressedScancodes.values.toList(growable: false);
    _pressedScancodes.clear();
    for (final scancode in pressed) {
      final flags = 0x8000 | (scancode.extended ? 0x0100 : 0);
      unawaited(widget.session.sendKey(
        sessionId: widget.sessionId,
        flags: flags,
        scancode: scancode.code,
      ));
    }
  }

  int? _buttonFlag(int buttons) {
    if (buttons & kPrimaryButton != 0) return 0x1000;
    if (buttons & kSecondaryButton != 0) return 0x2000;
    if (buttons & kMiddleMouseButton != 0) return 0x4000;
    return null;
  }

  void _sendMouse(PointerEvent event, Size size, int flags) {
    if (size.isEmpty) return;
    final x = ((event.localPosition.dx / size.width) * widget.desktopWidth)
        .clamp(0, widget.desktopWidth - 1)
        .round();
    final y = ((event.localPosition.dy / size.height) * widget.desktopHeight)
        .clamp(0, widget.desktopHeight - 1)
        .round();
    _lastX = x;
    _lastY = y;
    unawaited(widget.session.sendMouse(
      sessionId: widget.sessionId,
      flags: flags,
      x: x,
      y: y,
    ));
  }

  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    final isDown = event is KeyDownEvent;
    final isRepeat = event is KeyRepeatEvent;
    final isUp = event is KeyUpEvent;
    if (!isDown && !isRepeat && !isUp) {
      return KeyEventResult.ignored;
    }

    if (isUp) {
      final tracked = _pressedScancodes.remove(event.physicalKey);
      if (tracked != null) {
        final flags = 0x8000 | (tracked.extended ? 0x0100 : 0);
        unawaited(widget.session.sendKey(
          sessionId: widget.sessionId,
          flags: flags,
          scancode: tracked.code,
        ));
        return KeyEventResult.handled;
      }
    }

    final keyboard = HardwareKeyboard.instance;
    final hasCommandModifier = keyboard.isControlPressed ||
        keyboard.isAltPressed ||
        keyboard.isMetaPressed;
    // Shortcuts must follow the physical key position: a logical key is
    // layout-dependent, so Ctrl+Z on an es-ES keyboard could otherwise send
    // the wrong scancode. Plain text still uses Unicode events, which is what
    // makes accents and ñ work with the remote layout.
    final physicalScancode = hasCommandModifier
        ? scancodeForHidUsage(event.physicalKey.usbHidUsage)
        : null;
    var scancode = scancodeForLogicalKey(event.logicalKey) ?? physicalScancode;
    if (scancode == null && hasCommandModifier) {
      scancode = printableScancodeForLogicalKey(event.logicalKey);
    }
    if (scancode != null) {
      if (isDown || isRepeat) {
        _pressedScancodes[event.physicalKey] = scancode;
      }
      final flags = (isUp ? 0x8000 : 0) | (scancode.extended ? 0x0100 : 0);
      unawaited(widget.session.sendKey(
        sessionId: widget.sessionId,
        flags: flags,
        scancode: scancode.code,
      ));
      return KeyEventResult.handled;
    }

    if (isDown || isRepeat) {
      final character = event.character;
      if (character != null && character.isNotEmpty) {
        var sent = false;
        for (final rune in character.runes) {
          if (rune >= 0x20 && rune != 0x7F && rune <= 0xFFFF) {
            unawaited(widget.session.sendUnicode(
              sessionId: widget.sessionId,
              flags: 0,
              codepoint: rune,
            ));
            unawaited(widget.session.sendUnicode(
              sessionId: widget.sessionId,
              flags: 0x8000,
              codepoint: rune,
            ));
            sent = true;
          }
        }
        if (sent) return KeyEventResult.handled;
      }
    }

    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final aspectRatio = widget.desktopWidth / widget.desktopHeight;
    final pixelRatio = View.maybeOf(context)?.devicePixelRatio ?? 1.0;

    return ColoredBox(
      color: Colors.black,
      child: LayoutBuilder(
        builder: (context, availableConstraints) {
          // The available area excludes the app bar and any system insets.
          // Sizing the remote desktop to this area avoids non-integer
          // downscaling, which is what made text look jagged and distorted.
          final available = Size(
            availableConstraints.maxWidth * pixelRatio,
            availableConstraints.maxHeight * pixelRatio,
          );
          final onViewportSize = widget.onViewportSize;
          if (onViewportSize != null &&
              !available.isEmpty &&
              available != _lastReportedSize) {
            _lastReportedSize = available;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              onViewportSize(available);
            });
          }
          return Center(
            child: AspectRatio(
              aspectRatio: aspectRatio,
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final size =
                      Size(constraints.maxWidth, constraints.maxHeight);
                  return Listener(
                    onPointerDown: (event) {
                      widget.focusNode.requestFocus();
                      final button = _buttonFlag(event.buttons) ?? 0x1000;
                      _activeButton = button;
                      _sendMouse(event, size, 0x8000 | button);
                    },
                    onPointerHover: (event) {
                      _sendMouse(event, size, 0x0800);
                    },
                    onPointerMove: (event) {
                      final flags =
                          _activeButton != 0 ? 0x0800 | _activeButton : 0x0800;
                      _sendMouse(event, size, flags);
                    },
                    onPointerUp: (event) {
                      _sendMouse(event, size,
                          _activeButton != 0 ? _activeButton : 0x1000);
                      _activeButton = 0;
                    },
                    onPointerCancel: (event) {
                      if (_activeButton != 0) {
                        _sendMouse(event, size, _activeButton);
                        _activeButton = 0;
                      }
                    },
                    onPointerSignal: (event) {
                      if (event is PointerScrollEvent) {
                        final scrollingUp = event.scrollDelta.dy < 0;
                        // 9-bit signed wheel delta in RDP TS_POINTER_EVENT:
                        // +120 = 0x0078, -120 = 0x0188 (PTR_FLAGS_WHEEL_NEGATIVE | (-120 & 0xFF)).
                        final rotation =
                            scrollingUp ? 120 : (0x0100 | ((-120) & 0xFF));
                        unawaited(widget.session.sendMouse(
                          sessionId: widget.sessionId,
                          flags: 0x0200 | rotation,
                          x: _lastX,
                          y: _lastY,
                        ));
                      }
                    },
                    child: Focus(
                      focusNode: widget.focusNode,
                      autofocus: true,
                      onFocusChange: (hasFocus) {
                        if (!hasFocus) {
                          _releasePressedKeys();
                        }
                      },
                      onKeyEvent: _onKeyEvent,
                      // Bilinear filtering keeps text crisp at 1:1 and smooths any
                      // residual scaling (for example while the window resizes).
                      child: Texture(
                        textureId: widget.textureId,
                        filterQuality: FilterQuality.medium,
                      ),
                    ),
                  );
                },
              ),
            ),
          );
        },
      ),
    );
  }
}

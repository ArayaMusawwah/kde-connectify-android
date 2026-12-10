import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/platform.dart';
import '../../app/scope.dart';
import '../../core/models.dart';
import '../../ui/components.dart';
import '../../ui/l10n.dart';
import '../../ui/sig.dart';
import '../remote/remote_screen.dart';

/// A computer's screen full screen in landscape: this phone as its second
/// display (`display`), or its screen watched from here (`screen`, `control`
/// asked by the phone). With `display` and `control`, touches go back as
/// pointer input: one finger is the mouse with its left button held, two
/// fingers scroll (or pinch to zoom/pan), a two-finger tap right-clicks, a
/// three-finger tap middle-clicks, and one finger along the right edge scrolls.
/// In `control` mode a draggable RustDesk-style floating handle expands a
/// control dock with Touch/Mouse mode, L/M/R + Drag Lock, quick shortcuts,
/// zoom reset, screen switcher, and an on-screen keyboard.
class DisplayScreen extends StatefulWidget {
  const DisplayScreen({super.key, required this.session});

  final SessionStarted session;

  @override
  State<DisplayScreen> createState() => _DisplayScreenState();
}

/// How a `control` session reads touches: absolute puts the pointer where
/// the finger is; relative moves it by the finger's drag (a touchpad).
enum _ControlMode { absolute, relative }

class _DisplayScreenState extends State<DisplayScreen> {
  int? _texture;
  double _aspect = 16 / 9;
  final _subs = <StreamSubscription<Object?>>[];
  final _pointers = <int, Offset>{};
  bool _pressed = false;
  bool _dragLock = false;
  Offset? _scrollFrom;
  bool _closing = false;
  bool _hint = true;

  String get _id => widget.session.session;

  /// Touches drive the computer (not when only watching).
  bool get _input => widget.session.kind != SessionKind.screen;

  /// A full keyboard and mouse, not just touches on the picture.
  bool get _isControl => widget.session.kind == SessionKind.control;

  // Touch & pointer tracking.
  int _maxFingers = 0;
  DateTime _downAt = DateTime.now();
  double _travel = 0;
  Offset _pending = Offset.zero;
  Timer? _flush;

  // Pinch-to-zoom & pan state (RustDesk mobile style).
  double _zoom = 1.0;
  Offset _pan = Offset.zero;
  double? _pinchStartDist;
  double _pinchStartZoom = 1.0;
  Offset _pinchStartFocal = Offset.zero;
  Offset _pinchStartPan = Offset.zero;
  bool _isPinching = false;

  /// The right-edge scroll strip is this wide.
  static const _edgeStrip = 28.0;

  /// Whether this touch began on that strip.
  bool _edge = false;

  // Control session dock & keyboard state.
  _ControlMode _controlMode = _ControlMode.relative;
  final Set<int> _mods = {};
  bool _dockOpen = true;
  bool _showActions = false;
  bool _showKeys = false;
  bool _landscape = false;
  Offset? _fabPos;
  final _keyboardFocus = FocusNode();
  VoidCallback? _toggleKeyboard;
  Timer? _longPressTimer;
  bool _longPressed = false;
  DateTime? _lastMouseTap;
  bool _mouseDragging = false;

  // Brief tap ripple feedback at click position.
  Offset? _tapAt;
  Color _tapColor = Sig.cyan;
  Timer? _tapTimer;

  @override
  void initState() {
    super.initState();
    LinksyPlatform.highRefresh(on: true);
    if (!_isControl) {
      _landscape = true;
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    } else {
      SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    }
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    LinksyPlatform.startDisplay(_id).then((t) {
      if (mounted) setState(() => _texture = t);
    });
    _subs
      ..add(
        LinksyPlatform.displaySizes.listen((size) {
          final (id, w, h) = size;
          if (id == _id && w > 0 && h > 0) setState(() => _aspect = w / h);
        }),
      )
      ..add(
        LinksyPlatform.displaysEnded.listen((id) {
          if (id == _id) _close();
        }),
      );
    Timer(const Duration(seconds: 4), () {
      if (mounted) setState(() => _hint = false);
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // The computer stopped: the controller no longer lists this display.
    final c = LinksyScope.of(context);
    if (!c.displays.containsKey(_id)) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _close());
    }
  }

  @override
  void dispose() {
    LinksyPlatform.highRefresh(on: false);
    for (final s in _subs) {
      s.cancel();
    }
    _flush?.cancel();
    _tapTimer?.cancel();
    _longPressTimer?.cancel();
    // Never leave the computer's button held down.
    if (_pressed || _dragLock || _mouseDragging) {
      _send([_button('left', false)]);
    }
    SystemChrome.setPreferredOrientations([]);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    _keyboardFocus.dispose();
    super.dispose();
  }

  void _close() {
    if (_closing || !mounted) return;
    _closing = true;
    LinksyScope.read(context).stopDisplay(_id);
    Navigator.of(context).maybePop();
  }

  /// Another of the computer's screens: this one closes, and its user picks
  /// again there; the new one opens like this one did.
  void _choose() {
    if (_closing) return;
    _closing = true;
    final peer = widget.session.peer;
    showMessage(context, context.l10n.displayChooseOn(peer.name));
    report(
      context,
      LinksyScope.read(context).chooseScreen(
        _id,
        peer.id,
        control: widget.session.kind == SessionKind.control,
      ),
    );
    Navigator.of(context).maybePop();
  }

  // Input: u32 big-endian length + JSON per message (docs/protocol.md §4.8).

  void _send(List<Map<String, Object>> messages) {
    final out = BytesBuilder(copy: false);
    for (final m in messages) {
      final body = utf8.encode(jsonEncode(m));
      out
        ..add((ByteData(4)..setUint32(0, body.length)).buffer.asUint8List())
        ..add(body);
    }
    LinksyPlatform.displayInput(_id, out.takeBytes());
  }

  /// Computes the centered video rectangle inside [screenSize].
  Rect _videoRect(Size screenSize) {
    if (screenSize == Size.zero) return Rect.zero;
    final screenAspect = screenSize.width / screenSize.height;
    if (screenAspect > _aspect) {
      final h = screenSize.height;
      final w = h * _aspect;
      return Rect.fromLTWH((screenSize.width - w) / 2, 0, w, h);
    }
    final w = screenSize.width;
    final h = w / _aspect;
    return Rect.fromLTWH(0, (screenSize.height - h) / 2, w, h);
  }

  /// Maps a touch inside the rendered desktop box through the active zoom/pan.
  Offset _untransform(Offset localPos) => (localPos - _pan) / _zoom;

  Map<String, Object> _pointer(Offset screenPos, Rect videoRect) {
    final p = _untransform(screenPos - videoRect.topLeft);
    return {
      'type': 'pointer',
      'x': (p.dx / videoRect.width).clamp(0.0, 1.0),
      'y': (p.dy / videoRect.height).clamp(0.0, 1.0),
    };
  }

  Map<String, Object> _button(String button, bool pressed) => {
    'type': 'button',
    'button': button,
    'pressed': pressed,
  };

  Offset _centroid() =>
      _pointers.values.reduce((a, b) => a + b) / _pointers.length.toDouble();

  double _twoFingerDist() {
    final pts = _pointers.values.toList();
    return (pts[0] - pts[1]).distance;
  }

  Offset _clampPan(Offset pan, double zoom, Size size) {
    if (zoom <= 1.0 || size == Size.zero) return Offset.zero;
    final minDx = size.width * (1.0 - zoom);
    final minDy = size.height * (1.0 - zoom);
    return Offset(pan.dx.clamp(minDx, 0.0), pan.dy.clamp(minDy, 0.0));
  }

  void _resetZoom() {
    setState(() {
      _zoom = 1.0;
      _pan = Offset.zero;
    });
  }

  void _showTapFeedback(Offset pos, String button) {
    _tapTimer?.cancel();
    setState(() {
      _tapAt = pos;
      _tapColor = switch (button) {
        'right' => const Color(0xFFF5C451),
        'middle' => const Color(0xFFC77DFF),
        _ => Sig.cyan,
      };
    });
    _tapTimer = Timer(const Duration(milliseconds: 260), () {
      if (mounted) setState(() => _tapAt = null);
    });
  }

  /// A whole click: down, then up, in one frame.
  void _click(String button, {Offset? feedbackAt}) {
    HapticFeedback.selectionClick();
    _send([_button(button, true), _button(button, false)]);
    if (feedbackAt != null) _showTapFeedback(feedbackAt, button);
  }

  void _toggleDragLock() {
    final next = !_dragLock;
    HapticFeedback.selectionClick();
    setState(() => _dragLock = next);
    _send([_button('left', next)]);
  }

  /// The pointer moved by [pending], at most every 12 ms, so a fast drag
  /// doesn't flood the stream with a message a frame.
  void _flushMove() {
    _flush = null;
    if (_pending == Offset.zero) return;
    _send([
      {'type': 'pointer_by', 'dx': _pending.dx, 'dy': _pending.dy},
    ]);
    _pending = Offset.zero;
  }

  /// [keysym] pressed and let go, with the modifiers tapped before it.
  void _key(int keysym) {
    final mods = [
      for (final (m, _) in controlModifiers)
        if (_mods.contains(m)) m,
    ];
    if (mods.isNotEmpty) setState(_mods.clear);
    _chord(mods, keysym);
  }

  /// [keysym] with [mods] held around it (Alt+Left, Ctrl+T).
  void _chord(List<int> mods, int keysym) {
    HapticFeedback.lightImpact();
    _send([
      for (final m in mods) {'type': 'key', 'keysym': m, 'pressed': true},
      {'type': 'key', 'keysym': keysym, 'pressed': true},
      {'type': 'key', 'keysym': keysym, 'pressed': false},
      for (final m in mods.reversed)
        {'type': 'key', 'keysym': m, 'pressed': false},
    ]);
  }

  void _toggleMod(int keysym) => setState(
    () => _mods.contains(keysym) ? _mods.remove(keysym) : _mods.add(keysym),
  );

  void _toggleOrientation() {
    final next = !_landscape;
    setState(() {
      _landscape = next;
      _zoom = 1.0;
      _pan = Offset.zero;
      _fabPos = null;
    });
    SystemChrome.setPreferredOrientations(
      next
          ? [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]
          : [DeviceOrientation.portraitUp],
    );
  }

  void _down(PointerDownEvent e, Rect videoRect) {
    if (_pointers.isEmpty) {
      _downAt = DateTime.now();
      _travel = 0;
      _maxFingers = 0;
      _isPinching = false;
      _longPressed = false;
      _longPressTimer?.cancel();
      // A touch on the right edge scrolls, not moves the mouse (only in
      // control mode: a second display's own scroll is the computer's).
      _edge =
          _isControl &&
          _controlMode == _ControlMode.absolute &&
          LinksyScope.read(context).edgeScroll &&
          videoRect.width > 4 * _edgeStrip &&
          e.localPosition.dx >= videoRect.right - _edgeStrip;
    }
    _pointers[e.pointer] = e.localPosition;
    _maxFingers = _pointers.length > _maxFingers
        ? _pointers.length
        : _maxFingers;
    if (_pointers.length == 1) {
      if (_edge) return;
      if (_controlMode == _ControlMode.relative) {
        final pos = e.localPosition;
        final isDouble =
            _lastMouseTap != null &&
            _downAt.difference(_lastMouseTap!) <
                const Duration(milliseconds: 280);
        if (isDouble) {
          _lastMouseTap = null;
          _mouseDragging = true;
          _send([_button('left', true)]);
          return;
        }
        _longPressTimer = Timer(const Duration(milliseconds: 450), () {
          if (!mounted ||
              _pointers.length != 1 ||
              _maxFingers != 1 ||
              _travel >= 12) {
            return;
          }
          _longPressed = true;
          HapticFeedback.mediumImpact();
          _click('right', feedbackAt: pos);
        });
        return;
      }
      _pressed = true;
      _send([_pointer(e.localPosition, videoRect), _button('left', true)]);
    } else {
      _longPressTimer?.cancel();
      // A second finger cancels left-press and starts scroll or pinch-zoom.
      if (_pressed) {
        _pressed = false;
        _send([_button('left', false)]);
      }
      _scrollFrom = _centroid();
      if (_pointers.length == 2 && _isControl) {
        _pinchStartDist = _twoFingerDist();
        _pinchStartZoom = _zoom;
        _pinchStartFocal = _centroid() - videoRect.topLeft;
        _pinchStartPan = _pan;
      }
    }
  }

  void _move(PointerMoveEvent e, Rect videoRect) {
    if (!_pointers.containsKey(e.pointer)) return;
    _travel += e.delta.distance;
    if (_travel >= 12) _longPressTimer?.cancel();
    _pointers[e.pointer] = e.localPosition;
    if (_edge && _pointers.length == 1 && _maxFingers == 1) {
      // Down the strip scrolls down, as a scroll bar does.
      final sign = LinksyScope.read(context).scrollReversed ? -1 : 1;
      _send([
        {
          'type': 'scroll',
          'dx': 0.0,
          'dy': sign * e.delta.dy * 2,
          'discrete': false,
        },
      ]);
    } else if (_pointers.length == 1 && _maxFingers == 1) {
      if (_controlMode == _ControlMode.relative) {
        // Faster swipes go further, as on a laptop's touchpad.
        final gain =
            (1.4 + (e.delta.distance / 12).clamp(0.0, 1.6)) *
            LinksyScope.read(context).pointerSpeed;
        _pending += e.delta * gain;
        _flush ??= Timer(const Duration(milliseconds: 12), _flushMove);
      } else if (_pressed) {
        _send([_pointer(e.localPosition, videoRect)]);
      }
    } else if (_pointers.length == 2 && _isControl && _pinchStartDist != null) {
      final dist = _twoFingerDist();
      final ratio = _pinchStartDist! > 1 ? dist / _pinchStartDist! : 1.0;
      if (!_isPinching && ((ratio - 1.0).abs() > 0.08 || _zoom > 1.02)) {
        _isPinching = true;
      }
      if (_isPinching) {
        final nextZoom = (_pinchStartZoom * ratio).clamp(1.0, 4.0);
        final focal = _centroid() - videoRect.topLeft;
        final worldFocal =
            (_pinchStartFocal - _pinchStartPan) / _pinchStartZoom;
        final rawPan = focal - worldFocal * nextZoom;
        setState(() {
          _zoom = nextZoom;
          _pan = _clampPan(rawPan, nextZoom, videoRect.size);
        });
      } else if (_scrollFrom != null) {
        final now = _centroid();
        final delta = now - _scrollFrom!;
        _scrollFrom = now;
        final sign = LinksyScope.read(context).scrollReversed ? 1 : -1;
        _send([
          {
            'type': 'scroll',
            'dx': sign * delta.dx,
            'dy': sign * delta.dy,
            'discrete': false,
          },
        ]);
      }
    } else if (_pointers.length >= 2 && _scrollFrom != null) {
      final now = _centroid();
      final delta = now - _scrollFrom!;
      _scrollFrom = now;
      final sign = LinksyScope.read(context).scrollReversed ? 1 : -1;
      _send([
        {
          'type': 'scroll',
          'dx': sign * delta.dx,
          'dy': sign * delta.dy,
          'discrete': false,
        },
      ]);
    }
  }

  void _up(PointerEvent e) {
    final lastPos = _pointers[e.pointer] ?? e.localPosition;
    _pointers.remove(e.pointer);
    _longPressTimer?.cancel();
    if (_pointers.isNotEmpty) {
      if (_pointers.length >= 2) _scrollFrom = _centroid();
      return;
    }
    _scrollFrom = null;
    _pinchStartDist = null;
    if (_longPressed) {
      _longPressed = false;
      return;
    }
    if (_mouseDragging) {
      _mouseDragging = false;
      if (_pending != Offset.zero) _flushMove();
      _send([_button('left', false)]);
      return;
    }
    final quick =
        DateTime.now().difference(_downAt) < const Duration(milliseconds: 220);
    final tapped = quick && _travel < 12;
    if (_pressed) {
      // Absolute: the finger going up is the click's end.
      _pressed = false;
      _send([_button('left', false)]);
      if (tapped) _showTapFeedback(lastPos, 'left');
      return;
    }
    if (!tapped) {
      _lastMouseTap = null;
      if (_pending != Offset.zero) _flushMove();
      return;
    }
    if (_edge || _isPinching) return;
    if (_maxFingers >= 2) {
      // Two fingers right-click, three middle-click (as on the touchpad).
      final btn = _maxFingers == 2 ? 'right' : 'middle';
      _click(btn, feedbackAt: lastPos);
    } else if (_controlMode == _ControlMode.relative) {
      if (_dragLock) _toggleDragLock();
      _lastMouseTap = DateTime.now();
      _click('left', feedbackAt: lastPos);
    }
  }

  /// Draggable collapsed RustDesk handle (never blocks the desktop).
  Widget _floatingHandle(BoxConstraints constraints) {
    final maxX = (constraints.maxWidth - 64).clamp(8.0, double.infinity);
    final maxY = (constraints.maxHeight - 64).clamp(8.0, double.infinity);
    final pos = _fabPos ?? Offset(maxX - 8, maxY - 12);
    final clamped = Offset(pos.dx.clamp(8.0, maxX), pos.dy.clamp(8.0, maxY));

    return Positioned(
      left: clamped.dx,
      top: clamped.dy,
      child: GestureDetector(
        onPanUpdate: (d) {
          setState(() {
            final next = clamped + d.delta;
            _fabPos = Offset(
              next.dx.clamp(8.0, maxX),
              next.dy.clamp(8.0, maxY),
            );
          });
        },
        onTap: () => setState(() => _dockOpen = true),
        child: Container(
          width: 48,
          height: 48,
          decoration: BoxDecoration(
            color: Sig.deep.withValues(alpha: 0.9),
            shape: BoxShape.circle,
            border: Border.all(
              color: _dragLock ? Sig.cyan : Sig.blue.withValues(alpha: 0.7),
              width: 1.5,
            ),
            boxShadow: const [
              BoxShadow(
                color: Colors.black54,
                blurRadius: 10,
                offset: Offset(0, 3),
              ),
            ],
          ),
          child: Icon(
            _controlMode == _ControlMode.absolute
                ? Ph.handPointing
                : Ph.mouseSimple,
            color: Colors.white,
            size: 22,
          ),
        ),
      ),
    );
  }

  /// Expanded RustDesk-style control dock: mode, clicks + drag lock, keyboard,
  /// quick shortcuts, zoom reset, screen switcher, and disconnect.
  Widget _controlDock() {
    final s = Sig.of(context);
    Widget iconBtn(
      IconData icon,
      String label,
      VoidCallback onTap, {
      bool active = false,
      Color? tint,
    }) => Pressable(
      onTap: onTap,
      scale: 0.9,
      semanticLabel: label,
      child: Container(
        margin: const EdgeInsets.symmetric(horizontal: 2),
        padding: const EdgeInsets.all(9),
        decoration: active
            ? BoxDecoration(
                color: Sig.blue.withValues(alpha: 0.35),
                borderRadius: BorderRadius.circular(12),
              )
            : null,
        child: Icon(icon, size: 19, color: tint ?? Colors.white),
      ),
    );

    Widget shortcutChip(String label, List<int> mods, int keysym) => Padding(
      padding: const EdgeInsets.only(right: 6),
      child: Pressable(
        onTap: () => _chord(mods, keysym),
        scale: 0.92,
        semanticLabel: label,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.1),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Text(
            label,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 12,
              fontWeight: FontWeight.w600,
              fontFamily: 'monospace',
            ),
          ),
        ),
      ),
    );

    return Container(
      margin: const EdgeInsets.only(bottom: 10, left: 12, right: 12),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: Sig.deep.withValues(alpha: 0.92),
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: Colors.white.withValues(alpha: 0.12)),
        boxShadow: const [
          BoxShadow(
            color: Colors.black54,
            blurRadius: 14,
            offset: Offset(0, 4),
          ),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: 192,
                  child: Segments(
                    labels: [
                      context.l10n.controlDirect,
                      context.l10n.controlMouse,
                    ],
                    selected: _controlMode.index,
                    onChanged: (i) {
                      final next = _ControlMode.values[i];
                      if (_dragLock) _toggleDragLock();
                      setState(() => _controlMode = next);
                    },
                    height: 34,
                    builder: (context, i, on) => Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          i == 0 ? Ph.handPointing : Ph.mouseSimple,
                          size: 15,
                          color: Color.lerp(s.muted, Colors.white, on),
                        ),
                        const SizedBox(width: 4),
                        Text(
                          i == 0
                              ? context.l10n.controlDirect
                              : context.l10n.controlMouse,
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: Color.lerp(s.muted, Colors.white, on),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                for (final (label, name, button) in [
                  ('L', context.l10n.remoteLeftClick, 'left'),
                  ('M', context.l10n.remoteMiddleClick, 'middle'),
                  ('R', context.l10n.remoteRightClick, 'right'),
                ])
                  Pressable(
                    onTap: () => _click(button),
                    scale: 0.9,
                    semanticLabel: name,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 9,
                        vertical: 8,
                      ),
                      child: Text(
                        label,
                        style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.w700,
                          fontSize: 13.5,
                        ),
                      ),
                    ),
                  ),
                if (_controlMode == _ControlMode.relative)
                  iconBtn(
                    Ph.lockSimple,
                    'Drag lock',
                    _toggleDragLock,
                    active: _dragLock,
                    tint: _dragLock ? Sig.cyan : Colors.white,
                  ),
                iconBtn(Ph.keyboard, context.l10n.controlKeys, () {
                  _toggleKeyboard?.call();
                  setState(() => _showKeys = !_showKeys);
                }, active: _showKeys),
                iconBtn(
                  Ph.dotsThree,
                  'Actions',
                  () => setState(() => _showActions = !_showActions),
                  active: _showActions,
                ),
                if (_zoom > 1.02)
                  Pressable(
                    onTap: _resetZoom,
                    scale: 0.9,
                    semanticLabel: 'Reset zoom',
                    child: Container(
                      margin: const EdgeInsets.symmetric(horizontal: 2),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 5,
                      ),
                      decoration: BoxDecoration(
                        color: Sig.cyan.withValues(alpha: 0.25),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        '${_zoom.toStringAsFixed(1)}x',
                        style: const TextStyle(
                          color: Sig.cyan,
                          fontSize: 11.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),
                iconBtn(
                  Ph.caretDown,
                  'Hide toolbar',
                  () => setState(() {
                    _dockOpen = false;
                    _showActions = false;
                  }),
                ),
              ],
            ),
          ),
          if (_showActions)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    shortcutChip('Ctrl+C', [
                      Keysym.controlLeft,
                    ], Keysym.ofChar('c')),
                    shortcutChip('Ctrl+V', [
                      Keysym.controlLeft,
                    ], Keysym.ofChar('v')),
                    shortcutChip('Ctrl+Z', [
                      Keysym.controlLeft,
                    ], Keysym.ofChar('z')),
                    shortcutChip('Alt+Tab', [Keysym.altLeft], Keysym.tab),
                    shortcutChip('Super', const [], Keysym.superLeft),
                    shortcutChip('Ctrl+Alt+Del', [
                      Keysym.controlLeft,
                      Keysym.altLeft,
                    ], Keysym.delete),
                    iconBtn(
                      Ph.deviceRotate,
                      'Rotate',
                      _toggleOrientation,
                      active: _landscape,
                    ),
                    iconBtn(
                      Ph.monitor,
                      context.l10n.displayChooseScreen,
                      _choose,
                    ),
                    iconBtn(
                      Ph.x,
                      context.l10n.terminalClose,
                      _close,
                      tint: const Color(0xFFFF8A9A),
                    ),
                  ],
                ),
              ),
            ),
          SizedBox(
            height: _showKeys ? 48 : 1,
            width: _showKeys ? 520 : 1,
            child: RemoteKeyboard(
              send: _send,
              onKey: _key,
              modded: _mods.isNotEmpty,
              focus: _keyboardFocus,
              builder: (context, toggle) {
                _toggleKeyboard = toggle;
                if (!_showKeys) return const SizedBox.shrink();
                return Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: KeyRow(
                    mods: _mods,
                    onMod: _toggleMod,
                    onModAlone: (m) => _chord(const [], m),
                    onKey: _key,
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final texture = _texture;
    return PopScope(
      onPopInvokedWithResult: (didPop, _) {
        if (didPop && !_closing) {
          _closing = true;
          LinksyScope.read(context).stopDisplay(_id);
        }
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Stack(
          children: [
            Positioned.fill(
              child: LayoutBuilder(
                builder: (context, box) {
                  final screenSize = box.biggest;
                  final videoRect = _videoRect(screenSize);
                  final content = Stack(
                    children: [
                      if (texture != null)
                        Positioned.fromRect(
                          rect: videoRect,
                          child: ClipRect(
                            child: Transform(
                              transform: Matrix4.identity()
                                ..translateByDouble(_pan.dx, _pan.dy, 0, 1)
                                ..scaleByDouble(_zoom, _zoom, 1, 1),
                              child: Texture(textureId: texture),
                            ),
                          ),
                        ),
                      if (_tapAt case final tap?)
                        Positioned(
                          left: tap.dx - 16,
                          top: tap.dy - 16,
                          child: IgnorePointer(
                            child: Container(
                              width: 32,
                              height: 32,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: _tapColor,
                                  width: 2.5,
                                ),
                                color: _tapColor.withValues(alpha: 0.18),
                              ),
                            ),
                          ),
                        ),
                    ],
                  );
                  if (!_input) return content;
                  return Listener(
                    behavior: HitTestBehavior.opaque,
                    onPointerDown: (e) => _down(e, videoRect),
                    onPointerMove: (e) => _move(e, videoRect),
                    onPointerUp: _up,
                    onPointerCancel: _up,
                    child: content,
                  );
                },
              ),
            ),
            IgnorePointer(
              child: AnimatedOpacity(
                opacity: _hint ? 1 : 0,
                duration: motion(context, 250),
                child: Align(
                  alignment: Alignment.topCenter,
                  child: Container(
                    margin: const EdgeInsets.only(top: 16),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: Sig.deep,
                      borderRadius: BorderRadius.circular(99),
                    ),
                    child: Text(
                      switch (widget.session.kind) {
                        SessionKind.display => context.l10n.displaySecondHint(
                          widget.session.peer.name,
                        ),
                        SessionKind.control => context.l10n.displayControlHint(
                          widget.session.peer.name,
                        ),
                        _ => context.l10n.displayWatchHint(
                          widget.session.peer.name,
                        ),
                      },
                      style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
              ),
            ),
            if (_isControl)
              SafeArea(
                child: LayoutBuilder(
                  builder: (context, constraints) => Stack(
                    children: [
                      if (_dockOpen)
                        Align(
                          alignment: Alignment.bottomCenter,
                          child: _controlDock(),
                        )
                      else
                        _floatingHandle(constraints),
                    ],
                  ),
                ),
              ),
            if (widget.session.kind != SessionKind.display &&
                (!_isControl || !_dockOpen))
              SafeArea(
                child: Align(
                  alignment: Alignment.topRight,
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: _ChooseButton(label: _hint, onTap: _choose),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Choose Screen, in a corner: with its name at first, then just the icon,
/// so it covers as little of the computer's screen as it can.
class _ChooseButton extends StatelessWidget {
  const _ChooseButton({required this.label, required this.onTap});

  final bool label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final name = context.l10n.displayChooseScreen;
    return Pressable(
      onTap: onTap,
      scale: 0.92,
      semanticLabel: name,
      child: ExcludeSemantics(
        child: DecoratedBox(
          decoration: ShapeDecoration(
            color: Sig.deep.withValues(alpha: 0.8),
            shape: const StadiumBorder(),
          ),
          child: Padding(
            padding: const EdgeInsets.all(10),
            child: AnimatedSize(
              duration: motion(context, 220),
              curve: Curves.easeOutCubic,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Ph.monitor, color: Colors.white, size: 20),
                  if (label) ...[
                    const SizedBox(width: 8),
                    Text(
                      name,
                      style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

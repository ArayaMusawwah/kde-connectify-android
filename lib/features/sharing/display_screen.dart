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
/// fingers scroll, a two-finger tap right-clicks, a three-finger tap
/// middle-clicks, and one finger along the right edge scrolls. In `control`
/// mode a floating toolbar adds a relative mouse (drag moves the pointer),
/// clicks and an on-screen keyboard.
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
  Offset? _scrollFrom;
  bool _closing = false;
  bool _hint = true;

  String get _id => widget.session.session;

  /// Touches drive the computer (not when only watching).
  bool get _input => widget.session.kind != SessionKind.screen;

  /// A full keyboard and mouse, not just touches on the picture.
  bool get _isControl => widget.session.kind == SessionKind.control;

  // What every kind shares, and where the touched buttons go.
  double _width = 0;
  int _maxFingers = 0;
  DateTime _downAt = DateTime.now();
  double _travel = 0;
  DateTime? _lastTap;
  Offset _pending = Offset.zero;
  Timer? _flush;

  /// The right-edge scroll strip is this wide.
  static const _edgeStrip = 28.0;

  /// Whether this touch began on that strip.
  bool _edge = false;

  // The control session's own state.
  _ControlMode _controlMode = _ControlMode.absolute;
  final Set<int> _mods = {};
  bool _showKeys = false;
  final _keyboardFocus = FocusNode();

  /// Where the relative pointer is thought to be, for the drawn cursor.
  Offset _cursor = Offset.zero;
  bool _cursorReady = false;
  VoidCallback? _toggleKeyboard;

  @override
  void initState() {
    super.initState();
    LinksyPlatform.highRefresh(on: true);
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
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
    // Never leave the computer's button held down.
    if (_pressed) _send([_button('left', false)]);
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

  Map<String, Object> _pointer(Offset at, Size size) => {
    'type': 'pointer',
    'x': (at.dx / size.width).clamp(0.0, 1.0),
    'y': (at.dy / size.height).clamp(0.0, 1.0),
  };

  Map<String, Object> _button(String button, bool pressed) => {
    'type': 'button',
    'button': button,
    'pressed': pressed,
  };

  Offset _centroid() =>
      _pointers.values.reduce((a, b) => a + b) / _pointers.length.toDouble();

  /// A whole click: down, then up, in one frame.
  void _click(String button) {
    HapticFeedback.selectionClick();
    _send([_button(button, true), _button(button, false)]);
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
  void _chord(List<int> mods, int keysym) => _send([
    for (final m in mods) {'type': 'key', 'keysym': m, 'pressed': true},
    {'type': 'key', 'keysym': keysym, 'pressed': true},
    {'type': 'key', 'keysym': keysym, 'pressed': false},
    for (final m in mods.reversed)
      {'type': 'key', 'keysym': m, 'pressed': false},
  ]);

  void _toggleMod(int keysym) => setState(
    () => _mods.contains(keysym) ? _mods.remove(keysym) : _mods.add(keysym),
  );

  void _down(PointerDownEvent e, Size size) {
    if (_pointers.isEmpty) {
      _downAt = DateTime.now();
      _travel = 0;
      _maxFingers = 0;
      // A touch on the right edge scrolls, not moves the mouse (only in
      // control mode: a second display's own scroll is the computer's).
      _edge =
          _isControl &&
          _controlMode == _ControlMode.absolute &&
          LinksyScope.read(context).edgeScroll &&
          _width > 4 * _edgeStrip &&
          e.localPosition.dx >= _width - _edgeStrip;
    }
    _pointers[e.pointer] = e.localPosition;
    _maxFingers = _pointers.length > _maxFingers
        ? _pointers.length
        : _maxFingers;
    if (_pointers.length == 1) {
      if (_edge) return;
      if (_controlMode == _ControlMode.relative) {
        // Dragging moves the pointer: nothing goes out until it does.
        return;
      }
      _pressed = true;
      _send([_pointer(e.localPosition, size), _button('left', true)]);
    } else {
      // A second finger turns the touch into scrolling.
      if (_pressed) {
        _pressed = false;
        _send([_button('left', false)]);
      }
      _scrollFrom = _centroid();
    }
  }

  void _move(PointerMoveEvent e, Size size) {
    if (!_pointers.containsKey(e.pointer)) return;
    _travel += e.delta.distance;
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
        if (!_cursorReady) {
          _cursor = e.localPosition;
          _cursorReady = true;
        }
        // Faster swipes go further, as on a laptop's touchpad.
        final gain =
            (1.4 + (e.delta.distance / 12).clamp(0.0, 1.6)) *
            LinksyScope.read(context).pointerSpeed;
        _pending += e.delta * gain;
        setState(() => _cursor += e.delta * gain);
        _flush ??= Timer(const Duration(milliseconds: 12), _flushMove);
      } else if (_pressed) {
        _send([_pointer(e.localPosition, size)]);
      }
    } else if (_pointers.length >= 2 && _scrollFrom != null) {
      final now = _centroid();
      final delta = now - _scrollFrom!;
      _scrollFrom = now;
      // The content follows the fingers, unless turned the other way
      // (Settings, as on the touchpad).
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
    _pointers.remove(e.pointer);
    if (_pointers.isNotEmpty) {
      if (_pointers.length >= 2) _scrollFrom = _centroid();
      return;
    }
    _scrollFrom = null;
    final quick =
        DateTime.now().difference(_downAt) < const Duration(milliseconds: 220);
    final tapped = quick && _travel < 12;
    // A tap right after another is a double-tap (a second click).
    final again =
        _lastTap != null &&
        _downAt.difference(_lastTap!) < const Duration(milliseconds: 300);
    _lastTap = tapped && !again && _maxFingers == 1 ? DateTime.now() : null;
    if (_pressed) {
      // Absolute: the finger going up is the click's end.
      _pressed = false;
      _send([_button('left', false)]);
      return;
    }
    if (!tapped) {
      if (_pending != Offset.zero) _flushMove();
      return;
    }
    if (_edge) return;
    if (_maxFingers >= 2) {
      // Two fingers right-click, three middle-click (as on the touchpad).
      _click(_maxFingers == 2 ? 'right' : 'middle');
    } else if (_controlMode == _ControlMode.relative) {
      _click('left');
    }
  }

  /// Floating controls: absolute/relative, three mouse buttons, keyboard.
  Widget _toolbar() {
    final s = Sig.of(context);
    Widget btn(IconData icon, String label, VoidCallback onTap) => Pressable(
      onTap: onTap,
      scale: 0.9,
      semanticLabel: label,
      child: Padding(
        padding: const EdgeInsets.all(10),
        child: Icon(icon, size: 20, color: Colors.white),
      ),
    );
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: Sig.deep.withValues(alpha: 0.85),
        borderRadius: BorderRadius.circular(24),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 190,
                child: Segments(
                  labels: [
                    context.l10n.controlDirect,
                    context.l10n.controlMouse,
                  ],
                  selected: _controlMode.index,
                  onChanged: (i) => setState(() {
                    _controlMode = _ControlMode.values[i];
                    _cursorReady = false;
                  }),
                  height: 36,
                  builder: (context, i, on) => Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        i == 0 ? Ph.handPointing : Ph.mouseSimple,
                        size: 16,
                        color: Color.lerp(s.muted, Colors.white, on),
                      ),
                      const SizedBox(width: 5),
                      Text(
                        i == 0
                            ? context.l10n.controlDirect
                            : context.l10n.controlMouse,
                        style: TextStyle(
                          fontSize: 12,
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
                    padding: const EdgeInsets.all(10),
                    child: Text(
                      label,
                      style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
              btn(Ph.keyboard, context.l10n.controlKeys, () {
                _toggleKeyboard?.call();
                setState(() => _showKeys = !_showKeys);
              }),
            ],
          ),
          RemoteKeyboard(
            send: _send,
            onKey: _key,
            modded: _mods.isNotEmpty,
            focus: _keyboardFocus,
            builder: (context, toggle) {
              _toggleKeyboard = toggle;
              return Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_showKeys)
                    SizedBox(
                      height: 44,
                      child: KeyRow(
                        mods: _mods,
                        onMod: _toggleMod,
                        onModAlone: (m) => _chord(const [], m),
                        onKey: _key,
                      ),
                    ),
                ],
              );
            },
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
            Center(
              child: AspectRatio(
                aspectRatio: _aspect,
                child: texture == null
                    ? const SizedBox.shrink()
                    : LayoutBuilder(
                        builder: (context, box) {
                          final size = box.biggest;
                          _width = size.width;
                          if (!_input) return Texture(textureId: texture);
                          return Listener(
                            behavior: HitTestBehavior.opaque,
                            onPointerDown: (e) => _down(e, size),
                            onPointerMove: (e) => _move(e, size),
                            onPointerUp: _up,
                            onPointerCancel: _up,
                            child: Texture(textureId: texture),
                          );
                        },
                      ),
              ),
            ),
            if (_isControl &&
                _controlMode == _ControlMode.relative &&
                _cursorReady)
              IgnorePointer(
                child: Positioned(
                  left: _cursor.dx - 14,
                  top: _cursor.dy - 14,
                  child: Container(
                    width: 28,
                    height: 28,
                    decoration: BoxDecoration(
                      border: Border.all(color: Sig.blue, width: 2),
                      borderRadius: BorderRadius.circular(14),
                      boxShadow: const [
                        BoxShadow(color: Colors.black54, blurRadius: 4),
                      ],
                    ),
                  ),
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
                child: Align(
                  alignment: Alignment.bottomCenter,
                  child: _toolbar(),
                ),
              ),
            if (widget.session.kind != SessionKind.display)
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

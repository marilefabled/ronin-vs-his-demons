import 'dart:math' as math;

import 'package:flame/components.dart' show Vector2;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../audio/sfx.dart';
import '../audio/voice.dart';
import '../components/demon.dart';

// ══════════════════════════════════════════════════════════════════════════════
// Public widget
// ══════════════════════════════════════════════════════════════════════════════

class CorridorView extends StatefulWidget {
  const CorridorView({
    super.key,
    required this.path,
    required this.demons,
    required this.onComplete,
    required this.voice,
    required this.sfx,
  });

  final List<Vector2> path;
  final List<Demon> demons;
  final void Function(int killedCount) onComplete;
  final Voice voice;
  final SfxBank sfx;

  @override
  State<CorridorView> createState() => _CorridorViewState();
}

// ══════════════════════════════════════════════════════════════════════════════
// State
// ══════════════════════════════════════════════════════════════════════════════

class _CorridorViewState extends State<CorridorView>
    with TickerProviderStateMixin {

  // ── scene ──────────────────────────────────────────────────────────────────
  late _Curve3 _curve;
  late List<_DemonData> _demons;
  late _Camera _camera;

  // ── animation ──────────────────────────────────────────────────────────────
  late final AnimationController _wipeCtrl;
  Ticker? _ticker;
  Duration _lastTick = Duration.zero;

  // ── camera state ───────────────────────────────────────────────────────────
  double _t = 0;
  static const _speed = 0.09; // curve-t per second
  static const _tubeR = 130.0;
  static const _eyeH = 55.0;
  static const _fovV = 70.0 * math.pi / 180;

  // ── frame state ────────────────────────────────────────────────────────────
  List<_VisibleDemon> _visible = [];
  bool _sceneReady = false;
  bool _done = false;
  bool _wipingOut = false;

  // ── VFX ────────────────────────────────────────────────────────────────────
  final List<_SlashEffect> _slashEffects = [];
  double _flashOpacity = 0;
  int _killedCount = 0;

  // ── screen ─────────────────────────────────────────────────────────────────
  Size _screen = Size.zero;

  // ── Lifecycle ──────────────────────────────────────────────────────────────

  @override
  void initState() {
    super.initState();
    _wipeCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 550),
      value: 1.0,
    )..addListener(() { if (mounted) setState(() {}); });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_screen == Size.zero) {
      _screen = MediaQuery.of(context).size;
      _buildScene();
    }
  }

  void _buildScene() {
    var pts = widget.path.map((p) => _V3(p.x - 540, 0, p.y - 960)).toList();
    if (pts.isEmpty) {
      pts = [_V3(0, 0, 400), _V3(0, 0, -400)];
    } else if (pts.length < 2) {
      pts = [...pts, _V3(pts.first.x, 0, pts.first.z - 400)];
    }
    _curve = _Curve3(pts);

    final rng = math.Random(42);
    _demons = widget.demons.where((d) => !d.dead).map((d) {
      final tp = _V3(d.position.x - 540, 0, d.position.y - 960);
      final t = _curve.closestT(tp);
      final xOff = rng.nextDouble() * 80 - 40;
      return _DemonData(demon: d, t: t, xOffset: xOff);
    }).toList();

    _updateCamera();
    _sceneReady = true;

    _ticker = createTicker(_onTick)..start();

    Future.delayed(const Duration(milliseconds: 100), () {
      if (mounted) _wipeCtrl.reverse();
    });
  }

  void _updateCamera() {
    final cp = _curve.at(_t);
    final camPos = _V3(cp.x, cp.y + _eyeH, cp.z);
    final fwd = _curve.tangent(_t);
    _camera = _Camera(camPos, fwd);
  }

  void _onTick(Duration elapsed) {
    if (_done) return;
    final dt = (_lastTick == Duration.zero)
        ? 0.016
        : (elapsed - _lastTick).inMicroseconds / 1e6;
    _lastTick = elapsed;

    if (!_wipingOut) {
      _t = (_t + dt * _speed).clamp(0.0, 1.0);
      _updateCamera();
      _refreshVisible();
    }
    _tickVfx(dt);

    if (mounted) setState(() {});

    if (_t >= 1.0 && !_wipingOut) {
      _wipingOut = true;
      _wipeCtrl.forward().then((_) {
        if (mounted && !_done) _finish();
      });
    }
  }

  double get _fl => (_screen.height / 2) / math.tan(_fovV / 2);

  void _refreshVisible() {
    final fl = _fl;
    _visible = [];
    for (final d in _demons) {
      if (d.dead) continue;
      final cp = _curve.at(d.t);
      final wp = _V3(cp.x + d.xOffset, cp.y + 42, cp.z);
      final z = _camera.zOf(wp);
      if (z < 20 || z > 3500) continue;
      final sp = _camera.project(wp, fl, _screen);
      if (sp == null) continue;
      final r = (42 * fl / z).clamp(16.0, 220.0);
      _visible.add(_VisibleDemon(data: d, screenPos: sp, screenRadius: r, depth: z));
    }
    _visible.sort((a, b) => b.depth.compareTo(a.depth));
  }

  void _tickVfx(double dt) {
    if (_flashOpacity > 0) {
      _flashOpacity = (_flashOpacity - dt * 4.5).clamp(0.0, 1.0);
    }
    _slashEffects.removeWhere((e) => e.life <= 0);
    for (final e in _slashEffects) {
      e.life -= dt * 2.2;
      for (final p in e.particles) {
        if (p.life <= 0) continue;
        p.life -= dt * 1.8;
        p.pos = p.pos + p.vel * dt;
        p.vel = p.vel * 0.88;
      }
    }
  }

  @override
  void dispose() {
    _wipeCtrl.dispose();
    _ticker?.dispose();
    super.dispose();
  }

  // ── Hit detection ──────────────────────────────────────────────────────────

  void _onTap(TapDownDetails d) {
    if (!_sceneReady || _done || _wipingOut) return;
    if (_wipeCtrl.isAnimating) return;

    final tap = d.localPosition;
    for (final v in _visible.reversed) {
      if ((tap - v.screenPos).distance <= v.screenRadius * 1.25) {
        if (v.data.demon.isNumbered && _killedCount < v.data.demon.requiredNumber) {
          _addSlash(tap, hit: false, rejected: true);
          widget.sfx.play(Sfx.hurt);
          return;
        }
        _slayDemon(v, tap);
        return;
      }
    }
    _addSlash(tap, hit: false);
  }

  void _slayDemon(_VisibleDemon v, Offset tapPos) {
    v.data.dead = true;
    _killedCount++;
    _addSlash(tapPos, hit: true);
    _flashOpacity = 0.55;
    widget.sfx.play(Sfx.slash);
    widget.voice.playCombo(_killedCount);
    _refreshVisible();
    if (mounted) setState(() {});
  }

  void _addSlash(Offset pos, {required bool hit, bool rejected = false}) {
    final rng = math.Random();
    final angle = -math.pi / 4 + rng.nextDouble() * math.pi / 2;
    final base = rejected
        ? const Color(0xFFE5392B)
        : hit ? const Color(0xFFEFE7D6) : const Color(0x88EFE7D6);
    final n = hit ? 14 : 6;
    final particles = List<_Particle>.generate(n, (i) {
      final a = i * math.pi * 2 / n + rng.nextDouble() * 0.6;
      final spd = hit ? 90 + rng.nextDouble() * 160 : 40 + rng.nextDouble() * 60;
      return _Particle(
        vel: Offset(math.cos(a) * spd, math.sin(a) * spd),
        color: (i % 3 == 0 && hit) ? const Color(0xFFE5392B) : base,
      );
    });
    _slashEffects.add(_SlashEffect(screenPos: pos, angle: angle, color: base, particles: particles));
  }

  void _finish() {
    _done = true;
    widget.onComplete(_killedCount);
  }

  // ── Build ──────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    if (!_sceneReady) return const ColoredBox(color: Color(0xFF1A1612));

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: _onTap,
      child: Stack(
        children: [
          SizedBox.expand(
            child: CustomPaint(
              painter: _CorridorPainter(
                camera: _camera,
                curve: _curve,
                t: _t,
                fl: _fl,
                screen: _screen,
                visible: List.unmodifiable(_visible),
                time: _lastTick.inMilliseconds / 1000.0,
              ),
            ),
          ),
          IgnorePointer(
            child: SizedBox.expand(
              child: CustomPaint(
                painter: _VfxPainter(
                  effects: List.unmodifiable(_slashEffects),
                  flashOpacity: _flashOpacity,
                ),
              ),
            ),
          ),
          ..._buildLabels(),
          IgnorePointer(
            child: SizedBox.expand(
              child: CustomPaint(painter: _InkWipePainter(_wipeCtrl.value)),
            ),
          ),
        ],
      ),
    );
  }

  List<Widget> _buildLabels() => _visible.map((v) {
    final locked = v.data.demon.isNumbered && _killedCount < v.data.demon.requiredNumber;
    return Positioned(
      left: v.screenPos.dx - 30,
      top: v.screenPos.dy - v.screenRadius - 48,
      child: _DemonLabel(
        number: v.data.demon.requiredNumber,
        locked: locked,
        killedSoFar: _killedCount,
      ),
    );
  }).toList();
}

// ══════════════════════════════════════════════════════════════════════════════
// Software 3D renderer
// ══════════════════════════════════════════════════════════════════════════════

class _CorridorPainter extends CustomPainter {
  const _CorridorPainter({
    required this.camera,
    required this.curve,
    required this.t,
    required this.fl,
    required this.screen,
    required this.visible,
    required this.time,
  });

  final _Camera camera;
  final _Curve3 curve;
  final double t, fl, time;
  final Size screen;
  final List<_VisibleDemon> visible;

  static const _tubeR = 130.0;
  static const _sides = 8;
  static const _slices = 26;
  static const _up = _V3(0, 1, 0);

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = const Color(0xFF1A1612));

    final tEnd = (t + 0.5).clamp(0.0, 1.0);
    final rings = <_Ring>[];

    for (int i = _slices; i >= 0; i--) {
      final frac = math.pow(i / _slices, 0.72).toDouble();
      final rt = t + frac * (tEnd - t);
      if (rt < 0 || rt > 1) continue;
      final center = curve.at(rt);
      final tang = curve.tangent(rt);
      final z = camera.zOf(center);
      if (z < 8) continue;
      rings.add(_Ring(center: center, tangent: tang, z: z));
    }

    for (int i = 0; i < rings.length - 1; i++) {
      _drawSegment(canvas, size, rings[i], rings[i + 1]);
    }
    for (final r in rings) {
      _drawEdge(canvas, size, r);
    }
    _drawLanterns(canvas, size);
    for (final v in visible) {
      _drawDemon(canvas, v);
    }
  }

  List<Offset> _pts(_Ring r, Size size) {
    final right = r.tangent.cross(_up).normalized;
    final up2 = right.cross(r.tangent).normalized;
    return List.generate(_sides, (i) {
      final a = i * 2 * math.pi / _sides;
      final pt = r.center
          + right.scaled(_tubeR * math.cos(a))
          + up2.scaled(_tubeR * math.sin(a));
      return camera.project(pt, fl, size) ?? const Offset(-99999, -99999);
    });
  }

  void _drawSegment(Canvas canvas, Size size, _Ring far, _Ring near) {
    final fp = _pts(far, size);
    final np = _pts(near, size);
    final fade = 1.0 - (far.z / 3000.0).clamp(0.0, 1.0);

    for (int s = 0; s < _sides; s++) {
      final ns = (s + 1) % _sides;
      final p0 = fp[s], p1 = fp[ns], p2 = np[ns], p3 = np[s];
      if (_bad(p0) || _bad(p1) || _bad(p2) || _bad(p3)) continue;

      final sy = math.sin((s + 0.5) * 2 * math.pi / _sides);
      final mix = sy * 0.5 + 0.5; // 0=bottom, 1=top

      final rc = _mix(0x12, 0x22, mix);
      final gc = _mix(0x09, 0x16, mix);
      final bc = _mix(0x05, 0x10, mix);
      final ac = (fade * 218 + 37).round().clamp(0, 255);

      canvas.drawPath(
        Path()
          ..moveTo(p0.dx, p0.dy)
          ..lineTo(p1.dx, p1.dy)
          ..lineTo(p2.dx, p2.dy)
          ..lineTo(p3.dx, p3.dy)
          ..close(),
        Paint()
          ..color = Color.fromARGB(ac, rc, gc, bc)
          ..style = PaintingStyle.fill,
      );
    }
  }

  void _drawEdge(Canvas canvas, Size size, _Ring r) {
    final fade = 1.0 - (r.z / 2000.0).clamp(0.0, 1.0);
    final ac = (fade * 65).round().clamp(0, 255);
    if (ac == 0) return;
    final pts = _pts(r, size);
    final path = Path();
    bool first = true;
    for (final p in pts) {
      if (_bad(p)) { first = true; continue; }
      if (first) { path.moveTo(p.dx, p.dy); first = false; }
      else path.lineTo(p.dx, p.dy);
    }
    path.close();
    canvas.drawPath(path,
        Paint()
          ..color = Color.fromARGB(ac, 0x44, 0x2C, 0x18)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.1);
  }

  void _drawLanterns(Canvas canvas, Size size) {
    const count = 7;
    for (int i = 1; i <= count; i++) {
      final lt = i / (count + 1);
      if (lt < t - 0.05) continue;
      final center = curve.at(lt);
      final tang = curve.tangent(lt);
      final right = tang.cross(_up).normalized;
      final up2 = right.cross(tang).normalized;

      for (final side in [-1.0, 1.0]) {
        final wp = center
            + right.scaled(side * _tubeR * 0.76)
            + up2.scaled(_tubeR * 0.60);
        final z = camera.zOf(wp);
        if (z < 1) continue;
        final sp = camera.project(wp, fl, size);
        if (sp == null) continue;

        final pulse = 0.7 + math.sin(time * 2.8 + lt * 22) * 0.3;
        final r = (14.0 * fl / z * pulse).clamp(2.0, 28.0);

        canvas.drawCircle(sp, r * 2.4,
            Paint()
              ..color = Color.fromARGB((50 * pulse).round().clamp(0, 255), 0xFF, 0x88, 0x22)
              ..maskFilter = MaskFilter.blur(BlurStyle.normal, r * 1.8));
        canvas.drawCircle(sp, r, Paint()..color = const Color(0xFFFBAA44));
      }
    }
  }

  void _drawDemon(Canvas canvas, _VisibleDemon v) {
    final sp = v.screenPos;
    final r = v.screenRadius;
    final pulse = 0.85 + math.sin(time * 1.8 + v.data.t * 10) * 0.15;

    canvas.drawCircle(sp, r * 1.9 * pulse,
        Paint()
          ..color = const Color(0x44E5392B)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 14));
    canvas.drawCircle(sp, r, Paint()..color = const Color(0xFF1A1612));
    canvas.drawCircle(sp, r,
        Paint()
          ..color = const Color(0xCCE5392B)
          ..style = PaintingStyle.stroke
          ..strokeWidth = (3.5 * fl / v.depth).clamp(1.0, 5.5));

    final eyeY = sp.dy - r * 0.15;
    final eyeR = r * 0.15;
    final eyeOff = r * 0.30;
    for (final sx in [-1.0, 1.0]) {
      canvas.drawCircle(Offset(sp.dx + sx * eyeOff, eyeY), eyeR,
          Paint()..color = const Color(0xFFFF2200));
      canvas.drawCircle(Offset(sp.dx + sx * eyeOff, eyeY), eyeR * 0.45,
          Paint()..color = const Color(0xFFFFCC00));
    }
  }

  bool _bad(Offset o) => o.dx == -99999 || !o.dx.isFinite || !o.dy.isFinite;
  int _mix(int a, int b, double t) => (a + (b - a) * t).round().clamp(0, 255);

  @override
  bool shouldRepaint(_CorridorPainter o) => true;
}

// ══════════════════════════════════════════════════════════════════════════════
// Pure-Dart 3D math
// ══════════════════════════════════════════════════════════════════════════════

class _V3 {
  const _V3(this.x, this.y, this.z);
  final double x, y, z;

  _V3 operator +(_V3 o) => _V3(x + o.x, y + o.y, z + o.z);
  _V3 operator -(_V3 o) => _V3(x - o.x, y - o.y, z - o.z);
  _V3 scaled(double s) => _V3(x * s, y * s, z * s);

  double dot(_V3 o) => x * o.x + y * o.y + z * o.z;
  _V3 cross(_V3 o) =>
      _V3(y * o.z - z * o.y, z * o.x - x * o.z, x * o.y - y * o.x);
  double get length => math.sqrt(x * x + y * y + z * z);
  _V3 get normalized {
    final l = length;
    return l < 1e-8 ? this : scaled(1 / l);
  }
  double distanceTo(_V3 o) => (this - o).length;
}

class _Curve3 {
  _Curve3(this._pts);
  final List<_V3> _pts;

  _V3 at(double t) {
    final n = _pts.length - 1;
    final p = (t * n).clamp(0.0, n.toDouble());
    final i = p.floor().clamp(0, n - 1);
    final f = p - i;
    final p0 = _pts[(i - 1).clamp(0, n)];
    final p1 = _pts[i];
    final p2 = _pts[(i + 1).clamp(0, n)];
    final p3 = _pts[(i + 2).clamp(0, n)];
    return _cr(p0, p1, p2, p3, f);
  }

  _V3 _cr(_V3 p0, _V3 p1, _V3 p2, _V3 p3, double t) {
    final t2 = t * t, t3 = t2 * t;
    double cm(double a, double b, double c, double d) =>
        0.5 * ((2 * b) + (-a + c) * t + (2 * a - 5 * b + 4 * c - d) * t2 +
            (-a + 3 * b - 3 * c + d) * t3);
    return _V3(
      cm(p0.x, p1.x, p2.x, p3.x),
      cm(p0.y, p1.y, p2.y, p3.y),
      cm(p0.z, p1.z, p2.z, p3.z),
    );
  }

  _V3 tangent(double t) {
    const dt = 0.005;
    return (at((t + dt).clamp(0, 1)) - at((t - dt).clamp(0, 1))).normalized;
  }

  double closestT(_V3 target) {
    double lo = 0, hi = 1;
    for (int i = 0; i < 24; i++) {
      final m1 = lo + (hi - lo) / 3;
      final m2 = hi - (hi - lo) / 3;
      if (at(m1).distanceTo(target) < at(m2).distanceTo(target)) hi = m2;
      else lo = m1;
    }
    return (lo + hi) / 2;
  }
}

class _Camera {
  _Camera(this.pos, _V3 fwd) {
    forward = fwd.normalized;
    right = forward.cross(const _V3(0, 1, 0)).normalized;
    up = right.cross(forward).normalized;
  }
  final _V3 pos;
  late final _V3 forward, right, up;

  Offset? project(_V3 world, double fl, Size screen) {
    final rel = world - pos;
    final z = rel.dot(forward);
    if (z < 0.5) return null;
    return Offset(
      screen.width / 2 + rel.dot(right) * fl / z,
      screen.height / 2 - rel.dot(up) * fl / z,
    );
  }

  double zOf(_V3 world) => (world - pos).dot(forward);
}

// ══════════════════════════════════════════════════════════════════════════════
// Ink-wipe transition
// ══════════════════════════════════════════════════════════════════════════════

class _InkWipePainter extends CustomPainter {
  const _InkWipePainter(this.t);
  final double t;

  static const _drops = [
    Offset(0.50, 0.50),
    Offset(0.00, 0.00), Offset(1.00, 0.00),
    Offset(0.00, 1.00), Offset(1.00, 1.00),
    Offset(0.50, 0.00), Offset(0.50, 1.00),
    Offset(0.00, 0.50), Offset(1.00, 0.50),
  ];

  @override
  void paint(Canvas canvas, Size size) {
    if (t <= 0) return;
    final paint = Paint()..color = const Color(0xFF1A1612);
    final diag = math.sqrt(size.width * size.width + size.height * size.height);
    final maxR = diag * 0.72;
    for (var i = 0; i < _drops.length; i++) {
      final delay = i == 0 ? 0.0 : (i / _drops.length) * 0.18;
      final raw = (t - delay) / (1.0 - delay);
      final localT = raw.clamp(0.0, 1.0);
      if (localT <= 0) continue;
      final eased = 1.0 - (1.0 - localT) * (1.0 - localT);
      canvas.drawCircle(
        Offset(_drops[i].dx * size.width, _drops[i].dy * size.height),
        maxR * eased,
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(_InkWipePainter old) => old.t != t;
}

// ══════════════════════════════════════════════════════════════════════════════
// VFX painter
// ══════════════════════════════════════════════════════════════════════════════

class _VfxPainter extends CustomPainter {
  const _VfxPainter({required this.effects, required this.flashOpacity});
  final List<_SlashEffect> effects;
  final double flashOpacity;

  @override
  void paint(Canvas canvas, Size size) {
    if (flashOpacity > 0) {
      canvas.drawRect(Offset.zero & size,
          Paint()..color = Color.fromRGBO(245, 240, 225, flashOpacity * 0.7));
    }
    for (final e in effects) {
      if (e.life <= 0) continue;
      final alpha = e.life.clamp(0.0, 1.0);
      final dx = math.cos(e.angle) * 55;
      final dy = math.sin(e.angle) * 55;
      canvas.drawLine(
        e.screenPos + Offset(-dx, -dy),
        e.screenPos + Offset(dx, dy),
        Paint()
          ..color = e.color.withOpacity(alpha)
          ..strokeWidth = 3.5 * alpha + 0.5
          ..strokeCap = StrokeCap.round
          ..style = PaintingStyle.stroke,
      );
      if (e.particles.length > 8) {
        final dx2 = math.cos(e.angle + math.pi / 2) * 30;
        final dy2 = math.sin(e.angle + math.pi / 2) * 30;
        canvas.drawLine(
          e.screenPos + Offset(-dx2, -dy2),
          e.screenPos + Offset(dx2, dy2),
          Paint()
            ..color = e.color.withOpacity(alpha * 0.55)
            ..strokeWidth = 2.0 * alpha
            ..strokeCap = StrokeCap.round
            ..style = PaintingStyle.stroke,
        );
      }
      for (final p in e.particles) {
        if (p.life <= 0) continue;
        canvas.drawCircle(
          e.screenPos + p.pos,
          (3.0 * p.life + 0.8).clamp(0.5, 5.0),
          Paint()..color = p.color.withOpacity((p.life * alpha).clamp(0.0, 1.0)),
        );
      }
    }
  }

  @override
  bool shouldRepaint(_VfxPainter old) => true;
}

// ══════════════════════════════════════════════════════════════════════════════
// Demon label widget
// ══════════════════════════════════════════════════════════════════════════════

class _DemonLabel extends StatelessWidget {
  const _DemonLabel({
    required this.number,
    required this.locked,
    required this.killedSoFar,
  });
  final int number;
  final bool locked;
  final int killedSoFar;

  @override
  Widget build(BuildContext context) {
    if (number == 0) {
      return Container(
        width: 32, height: 32,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(color: const Color(0x66EFE7D6), width: 1.5),
        ),
        child: const Center(
          child: Text('斬',
              style: TextStyle(color: Color(0xAAEFE7D6), fontSize: 13, fontWeight: FontWeight.w700)),
        ),
      );
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: locked ? const Color(0xCC2A0800) : const Color(0xCC001800),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(
          color: locked ? const Color(0xCCE5392B) : const Color(0xCC88EFE7D6),
          width: 1.5,
        ),
        boxShadow: [
          BoxShadow(
            color: locked ? const Color(0x88E5392B) : const Color(0x44EFE7D6),
            blurRadius: 8,
          ),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text('$number',
              style: TextStyle(
                color: locked ? const Color(0xFFE5392B) : const Color(0xFFEFE7D6),
                fontSize: 22, fontWeight: FontWeight.w900, height: 1.0,
              )),
          Text(locked ? '$killedSoFar / $number' : '斬',
              style: TextStyle(
                color: locked ? const Color(0xAAE5392B) : const Color(0xAAEFE7D6),
                fontSize: 10, fontWeight: FontWeight.w600,
              )),
        ],
      ),
    );
  }
}

// ══════════════════════════════════════════════════════════════════════════════
// Data classes
// ══════════════════════════════════════════════════════════════════════════════

class _Ring {
  _Ring({required this.center, required this.tangent, required this.z});
  final _V3 center, tangent;
  final double z;
}

class _DemonData {
  _DemonData({required this.demon, required this.t, required this.xOffset});
  final Demon demon;
  final double t, xOffset;
  bool dead = false;
}

class _VisibleDemon {
  _VisibleDemon({
    required this.data,
    required this.screenPos,
    required this.screenRadius,
    required this.depth,
  });
  final _DemonData data;
  final Offset screenPos;
  final double screenRadius, depth;
}

class _SlashEffect {
  _SlashEffect({
    required this.screenPos,
    required this.angle,
    required this.color,
    required this.particles,
  });
  final Offset screenPos;
  final double angle;
  final Color color;
  final List<_Particle> particles;
  double life = 1.0;
}

class _Particle {
  _Particle({required this.vel, required this.color});
  Offset vel;
  final Color color;
  Offset pos = Offset.zero;
  double life = 1.0;
}

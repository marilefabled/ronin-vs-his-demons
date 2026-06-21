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

  late _Curve3 _curve;
  late List<_DemonData> _demons;
  late _Camera _camera;

  late final AnimationController _wipeCtrl;
  Ticker? _ticker;
  Duration _lastTick = Duration.zero;

  double _t = 0;
  _V3 _smoothFwd = const _V3(0, -0.15, -1);
  double _smoothVpX = 540.0; // screen-x of vanishing point, exponentially smoothed
  static const _speed = 0.165;
  static const _eyeH = 55.0;
  static const _fovV = 70.0 * math.pi / 180;

  List<_VisibleDemon> _visible = [];
  bool _sceneReady = false;
  bool _done = false;
  bool _wipingOut = false;

  final List<_SlashEffect> _slashEffects = [];
  final List<_InkRing> _inkRings = [];
  double _flashOpacity = 0; // 1→0: >0.5 = red phase, ≤0.5 = paper phase
  double _shakeAmt = 0;
  int _killedCount = 0;

  Size _screen = Size.zero;

  // ── Lifecycle ──────────────────────────────────────────────────────────────

  @override
  void initState() {
    super.initState();
    // No addListener — single setState source is the ticker
    _wipeCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 600),
      value: 1.0,
    );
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
    // Subsample: drop points closer than 18 units to each other.
    // Raw gesture paths can have 500+ near-duplicate points which make
    // Catmull-Rom oscillate wildly between them.
    final raw = widget.path.map((p) => _V3(p.x - 540, 0, p.y - 960)).toList();
    var pts = <_V3>[];
    for (final p in raw) {
      if (pts.isEmpty || pts.last.distanceTo(p) >= 18.0) pts.add(p);
    }
    if (pts.isEmpty) pts = [_V3(0, 0, 400), _V3(0, 0, -400)];
    else if (pts.length < 2) pts = [...pts, _V3(pts.first.x, 0, pts.first.z - 400)];

    _curve = _Curve3(pts);

    final rng = math.Random(42);
    // Map each demon to its curve-t, clamped so nothing spawns at the very
    // start (insta-kill) or at the very end (never reached).
    final rawDemons = widget.demons.where((d) => !d.dead).map((d) {
      final raw = _curve.closestT(_V3(d.position.x - 540, 0, d.position.y - 960));
      return _DemonData(
        demon: d,
        t: raw.clamp(0.14, 0.88),
        xOffset: rng.nextDouble() * 60 - 30,
      );
    }).toList()
      ..sort((a, b) => a.t.compareTo(b.t)); // encounter in path order

    // Enforce minimum spacing so demons close in 2D don't kill back-to-back.
    const minSpacing = 0.10;
    for (int i = 1; i < rawDemons.length; i++) {
      final needed = rawDemons[i - 1].t + minSpacing;
      if (rawDemons[i].t < needed) rawDemons[i].t = needed.clamp(0.0, 0.93);
    }
    _demons = rawDemons;

    final startTang = _curve.tangent(0.0);
    _smoothFwd = _V3(startTang.x, -0.15, startTang.z).normalized;
    _smoothVpX = _screen.width / 2;

    _updateCamera();
    _sceneReady = true;
    _ticker = createTicker(_onTick)..start();

    Future.delayed(const Duration(milliseconds: 80), () {
      if (mounted) _wipeCtrl.reverse();
    });
  }

  void _updateCamera() {
    final cp = _curve.at(_t);
    final camPos = _V3(cp.x, cp.y + _eyeH, cp.z);

    // Target direction: look 8% of the curve ahead for a stable bearing,
    // rather than using the derivative at exactly _t (prone to spikes).
    final lookPt = _curve.at((_t + 0.08).clamp(0.0, 1.0));
    var dir = lookPt - cp;
    if (dir.length < 0.5) dir = _curve.tangent(_t); // fallback for very short paths
    final targetFwd = _V3(dir.x, -0.15 * dir.length, dir.z).normalized;

    // Exponential smoothing: ~10 % blend per frame ≈ 0.15 s lag at 60 fps.
    // This kills the sudden snaps when the curve has a sharp kink.
    const alpha = 0.10;
    _smoothFwd = _V3(
      _smoothFwd.x + (targetFwd.x - _smoothFwd.x) * alpha,
      _smoothFwd.y + (targetFwd.y - _smoothFwd.y) * alpha,
      _smoothFwd.z + (targetFwd.z - _smoothFwd.z) * alpha,
    ).normalized;

    _camera = _Camera(camPos, _smoothFwd);

    // Smooth the vanishing-point x so ground lines don't jitter.
    final farPt = _curve.at((_t + 0.22).clamp(0.0, 1.0));
    final farSp = _camera.project(farPt, _fl, _screen);
    if (farSp != null) {
      final tx = farSp.dx.clamp(_screen.width * 0.12, _screen.width * 0.88);
      _smoothVpX += (tx - _smoothVpX) * 0.04; // slow drift
    }
  }

  void _onTick(Duration elapsed) {
    if (_done) return;
    final dt = _lastTick == Duration.zero
        ? 0.016
        : (elapsed - _lastTick).inMicroseconds / 1e6;
    _lastTick = elapsed;

    if (!_wipingOut) {
      _t = (_t + dt * _speed).clamp(0.0, 1.0);
      _updateCamera();
      _refreshVisible();
      _checkAutoKill();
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
      if (d.t <= _t) continue; // camera already passed this demon
      final cp = _curve.at(d.t);
      final wp = _V3(cp.x + d.xOffset, cp.y + 36, cp.z);
      final z = _camera.zOf(wp);
      if (z < 1 || z > 3200) continue; // must be ahead and not over the horizon
      final sp = _camera.project(wp, fl, _screen);
      if (sp == null) continue;
      final r = (d.bodyRadius * fl / z).clamp(12.0, 220.0);
      _visible.add(_VisibleDemon(data: d, screenPos: sp, screenRadius: r, depth: z));
    }
    _visible.sort((a, b) => b.depth.compareTo(a.depth));
  }

  // Kill demons the camera walks past (t-based, not z-based — reliable ordering).
  void _checkAutoKill() {
    for (final d in _demons) {
      if (d.dead || d.t > _t) continue;
      _autoSlay(d);
    }
  }

  void _autoSlay(_DemonData d) {
    d.dead = true;
    _killedCount++;
    final center = Offset(_screen.width / 2, _screen.height * 0.50);
    // Fan of 3 slashes
    for (int i = 0; i < 3; i++) {
      _addSlash(center, hit: true, angleOffset: (i - 1) * 0.38);
    }
    // Two expanding ink rings: dark then red
    _inkRings.add(_InkRing(pos: center, color: const Color(0xFF1A1612)));
    _inkRings.add(_InkRing(pos: center, color: const Color(0xFFE5392B)));
    _shakeAmt = 16.0;
    _flashOpacity = 1.0; // red→paper sequence handled in painter
    widget.sfx.play(Sfx.slash);
    widget.voice.playCombo(_killedCount);
  }

  void _tickVfx(double dt) {
    if (_flashOpacity > 0) _flashOpacity = (_flashOpacity - dt * 2.8).clamp(0, 1);
    if (_shakeAmt > 0) _shakeAmt = (_shakeAmt - dt * 90).clamp(0, 30);

    _slashEffects.removeWhere((e) => e.life <= 0);
    for (final e in _slashEffects) {
      e.life -= dt * 1.6;
      for (final p in e.particles) {
        if (p.life <= 0) continue;
        p.life -= dt * 1.4;
        p.pos = p.pos + p.vel * dt;
        p.vel = Offset(p.vel.dx * 0.84, p.vel.dy * 0.84 + dt * 320); // gravity
      }
    }

    _inkRings.removeWhere((r) => r.life <= 0);
    for (final r in _inkRings) {
      r.life -= dt * 1.6;
      r.radius += dt * 340;
    }
  }

  @override
  void dispose() {
    _wipeCtrl.dispose();
    _ticker?.dispose();
    super.dispose();
  }

  // ── Hit detection (tap to slash nearest in-range demon) ──────────────────

  void _onTap(TapDownDetails d) {
    if (!_sceneReady || _done || _wipingOut) return;

    final tap = d.localPosition;
    _VisibleDemon? nearest;
    double nearestZ = double.infinity;
    for (final v in _visible) {
      if (v.depth < nearestZ) { nearestZ = v.depth; nearest = v; }
    }

    if (nearest != null && nearestZ < 600) {
      _tapSlay(nearest, tap);
    } else {
      _addSlash(tap, hit: false);
    }
  }

  void _tapSlay(_VisibleDemon v, Offset tapPos) {
    v.data.dead = true;
    _killedCount++;
    for (int i = 0; i < 3; i++) {
      _addSlash(tapPos, hit: true, angleOffset: (i - 1) * 0.38);
    }
    _inkRings.add(_InkRing(pos: tapPos, color: const Color(0xFF1A1612)));
    _inkRings.add(_InkRing(pos: tapPos, color: const Color(0xFFE5392B)));
    _shakeAmt = 16.0;
    _flashOpacity = 1.0;
    widget.sfx.play(Sfx.slash);
    widget.voice.playCombo(_killedCount);
    _refreshVisible();
    if (mounted) setState(() {});
  }

  void _addSlash(Offset pos, {required bool hit, bool rejected = false, double angleOffset = 0}) {
    final rng = math.Random();
    final angle = -math.pi / 4 + rng.nextDouble() * math.pi / 3 + angleOffset;
    final base = rejected
        ? const Color(0xFFE5392B)
        : hit ? const Color(0xFFEFE7D6) : const Color(0x88EFE7D6);
    final n = hit ? 30 : 5;
    final particles = List<_Particle>.generate(n, (i) {
      final a = i * math.pi * 2 / n + rng.nextDouble() * 0.6;
      final spd = hit ? 120.0 + rng.nextDouble() * 260 : 35.0 + rng.nextDouble() * 55;
      final isInk = i % 4 == 0 && hit;
      return _Particle(
        vel: Offset(math.cos(a) * spd, math.sin(a) * spd),
        color: isInk ? const Color(0xFF1A1612) : (i % 5 == 0 ? const Color(0xFFE5392B) : base),
        size: isInk ? 2.8 : (1.0 + rng.nextDouble() * 0.8),
      );
    });
    _slashEffects.add(_SlashEffect(
      screenPos: pos,
      angle: angle,
      color: base,
      particles: particles,
      halfLen: hit ? 140.0 : 48.0,
    ));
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
              painter: _ScenePainter(
                camera: _camera,
                curve: _curve,
                t: _t,
                fl: _fl,
                screen: _screen,
                vpX: _smoothVpX,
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
                  inkRings: List.unmodifiable(_inkRings),
                  flashOpacity: _flashOpacity,
                  shakeAmt: _shakeAmt,
                  time: _lastTick.inMilliseconds / 1000.0,
                ),
              ),
            ),
          ),
          ..._buildLabels(),
          // Ink-wipe driven by AnimationController value read each tick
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
    final locked = v.data.demon.isNumbered &&
        _killedCount < v.data.demon.requiredNumber;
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
// Scene painter — open sumi-e landscape
// ══════════════════════════════════════════════════════════════════════════════

class _ScenePainter extends CustomPainter {
  const _ScenePainter({
    required this.camera,
    required this.curve,
    required this.t,
    required this.fl,
    required this.screen,
    required this.vpX,
    required this.visible,
    required this.time,
  });

  final _Camera camera;
  final _Curve3 curve;
  final double t, fl, time, vpX;
  final Size screen;
  final List<_VisibleDemon> visible;

  static const _up = _V3(0, 1, 0);

  // Vanishing point uses the pre-smoothed vpX from state — no in-painter jitter.
  Offset _vp(Size size) => Offset(vpX, size.height * 0.38);

  @override
  void paint(Canvas canvas, Size size) {
    final vp = _vp(size);
    final hz = vp.dy;

    // ── Sky ────────────────────────────────────────────────────────────────
    canvas.drawRect(
      Rect.fromLTWH(0, 0, size.width, hz),
      Paint()..color = const Color(0xFFF0E6D2),
    );

    // Faint sky wash near horizon
    canvas.drawRect(
      Rect.fromLTWH(0, hz - size.height * 0.12, size.width, size.height * 0.12),
      Paint()
        ..color = const Color(0x22D4AA80)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 18),
    );

    // ── Ground ────────────────────────────────────────────────────────────
    canvas.drawRect(
      Rect.fromLTWH(0, hz, size.width, size.height - hz),
      Paint()..color = const Color(0xFFD8C9A8),
    );

    // Ground darkens toward bottom (foreshortening shadow)
    final groundGrad = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: const [Color(0x00000000), Color(0x33000000)],
      ).createShader(Rect.fromLTWH(0, hz, size.width, size.height - hz));
    canvas.drawRect(
      Rect.fromLTWH(0, hz, size.width, size.height - hz),
      groundGrad,
    );

    // ── Ink horizon stroke ─────────────────────────────────────────────
    canvas.drawLine(
      Offset(0, hz),
      Offset(size.width, hz),
      Paint()
        ..color = const Color(0xFF2A1608)
        ..strokeWidth = 2.2
        ..strokeCap = StrokeCap.round,
    );

    // ── Ground perspective lines ──────────────────────────────────────
    _drawGroundLines(canvas, size, vp);

    // ── Path ink trace on ground ──────────────────────────────────────
    _drawPathTrace(canvas, size, vp);

    // ── Torii gate ────────────────────────────────────────────────────
    _drawGate(canvas, size, vp);

    // ── Demons ────────────────────────────────────────────────────────
    for (final v in visible) {
      _drawDemon(canvas, v, vp);
    }
  }

  void _drawGroundLines(Canvas canvas, Size size, Offset vp) {
    final paint = Paint()
      ..color = const Color(0x44503010)
      ..strokeWidth = 0.8;

    // Radial lines from bottom edge → vanishing point
    const count = 9;
    for (int i = 0; i <= count; i++) {
      final x = size.width * i / count;
      canvas.drawLine(Offset(x, size.height), vp, paint);
    }

    // Horizontal depth rings (perspectively spaced)
    const hLines = 7;
    for (int i = 1; i <= hLines; i++) {
      final frac = math.pow(i / hLines, 1.6).toDouble();
      final y = vp.dy + (size.height - vp.dy) * frac;
      final halfW = (size.width * 0.5) * (frac * 0.9 + 0.1);
      canvas.drawLine(
        Offset(vp.dx - halfW, y),
        Offset(vp.dx + halfW, y),
        Paint()
          ..color = Color.fromARGB(
              (0x30 * (1 - frac * 0.7)).round().clamp(0, 255), 0x50, 0x30, 0x10)
          ..strokeWidth = 0.8,
      );
    }
  }

  // Draw the path the player drew, projected onto the ground plane
  void _drawPathTrace(Canvas canvas, Size size, Offset vp) {
    // Sample the curve ahead and project path center points as ink strokes
    final paint = Paint()
      ..color = const Color(0x55302010)
      ..strokeWidth = 2.5
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;

    final path = Path();
    bool first = true;

    for (int i = 0; i <= 60; i++) {
      final rt = (t + i / 60 * 0.55).clamp(0.0, 1.0);
      final wp = curve.at(rt); // on ground plane (y=0)
      final z = camera.zOf(wp);
      if (z < 5) continue;
      final sp = camera.project(wp, fl, size);
      if (sp == null || sp.dy < vp.dy - 5) continue; // above horizon = skip
      if (first) { path.moveTo(sp.dx, sp.dy); first = false; }
      else path.lineTo(sp.dx, sp.dy);
    }
    canvas.drawPath(path, paint);
  }

  void _drawGate(Canvas canvas, Size size, Offset vp) {
    // Gate appears in last 35% of journey, grows as you approach
    if (t < 0.40) return;
    final progress = ((t - 0.40) / 0.60).clamp(0.0, 1.0);
    final eased = progress * progress; // ease in

    final gateH = size.height * 0.38 * eased;
    final gateW = gateH * 1.25;
    if (gateH < 4) return;

    final cx = vp.dx;
    final top = vp.dy - gateH;
    final red = const Color(0xFF8B1A04);
    final dark = const Color(0xFF3A1408);

    final pilW = gateW * 0.09;
    final fill = Paint()..color = red;
    final darkFill = Paint()..color = dark;

    // Left pillar
    canvas.drawRect(Rect.fromLTWH(cx - gateW / 2, top + gateH * 0.06, pilW, gateH * 0.94), fill);
    // Right pillar
    canvas.drawRect(Rect.fromLTWH(cx + gateW / 2 - pilW, top + gateH * 0.06, pilW, gateH * 0.94), fill);

    // Top kasagi (curved main beam)
    final kasagiPath = Path()
      ..moveTo(cx - gateW / 2 - gateW * 0.07, top + gateH * 0.04)
      ..quadraticBezierTo(cx, top - gateH * 0.04, cx + gateW / 2 + gateW * 0.07, top + gateH * 0.04)
      ..lineTo(cx + gateW / 2 + gateW * 0.07, top + gateH * 0.11)
      ..quadraticBezierTo(cx, top + gateH * 0.03, cx - gateW / 2 - gateW * 0.07, top + gateH * 0.11)
      ..close();
    canvas.drawPath(kasagiPath, darkFill);

    // Inner nuki beam
    canvas.drawRect(
      Rect.fromLTWH(cx - gateW / 2 + pilW, top + gateH * 0.28, gateW - pilW * 2, gateH * 0.07),
      darkFill,
    );

    // Glow / aura through gate opening
    if (eased > 0.3) {
      canvas.drawOval(
        Rect.fromCenter(center: Offset(cx, vp.dy - gateH * 0.15), width: gateW * 0.5, height: gateH * 0.3),
        Paint()
          ..color = Color.fromARGB((80 * eased).round().clamp(0, 255), 0xFF, 0xEE, 0xCC)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 20),
      );
    }
  }

  void _drawDemon(Canvas canvas, _VisibleDemon v, Offset vp) {
    final sp = v.screenPos;
    final r = v.screenRadius;
    final d = v.data.demon;
    final pulse = 0.88 + math.sin(time * 1.9 + v.data.t * 11) * 0.12;
    final strokeW = (3.5 * fl / v.depth).clamp(1.0, 6.0);

    // Ground shadow
    final shadowY = vp.dy + (sp.dy - vp.dy) * 0.85 + r * 0.4;
    canvas.drawOval(
      Rect.fromCenter(center: Offset(sp.dx, shadowY), width: r * 1.9, height: r * 0.32),
      Paint()..color = const Color(0x40000000),
    );

    if (d is TurretDemon) {
      // ── Turret: bigger, rotating barrel, aim-warn glow ─────────────────
      // Strong pulsing glow (aim warn)
      final warnPulse = 0.6 + math.sin(time * 3.5 + v.data.t * 8) * 0.4;
      canvas.drawCircle(sp, r * 2.2 * warnPulse,
          Paint()
            ..color = Color.fromARGB((80 * warnPulse).round(), 0xE5, 0x39, 0x2B)
            ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 20));

      // Ink body
      canvas.drawCircle(sp, r, Paint()..color = const Color(0xFF1A1612));
      canvas.drawCircle(sp, r,
          Paint()
            ..color = const Color(0xFFE5392B)
            ..style = PaintingStyle.stroke
            ..strokeWidth = strokeW * 1.4);

      // Rotating barrel — thick ink stroke
      final barrelAngle = time * 0.9 + v.data.t * 5;
      final barrelLen = r * 1.15;
      canvas.drawLine(
        sp,
        Offset(sp.dx + math.cos(barrelAngle) * barrelLen,
               sp.dy + math.sin(barrelAngle) * barrelLen),
        Paint()
          ..color = const Color(0xFF3A1008)
          ..strokeWidth = r * 0.28
          ..strokeCap = StrokeCap.round,
      );

      // Single large eye (barrel camera)
      canvas.drawCircle(sp, r * 0.28,
          Paint()..color = const Color(0xFFFF2200));
      canvas.drawCircle(sp, r * 0.12,
          Paint()..color = const Color(0xFFFFCC00));

    } else if (d is OrbitalDemon) {
      // ── Orbital: orbit ring, eerie blue-tinged aura ─────────────────────
      // Orbit ring
      final ringR = r * 1.55;
      canvas.drawCircle(sp, ringR,
          Paint()
            ..color = const Color(0x55AA44FF)
            ..style = PaintingStyle.stroke
            ..strokeWidth = (1.5 * fl / v.depth).clamp(0.8, 3.0));

      // Aura
      canvas.drawCircle(sp, r * 1.7 * pulse,
          Paint()
            ..color = const Color(0x44882BE5)
            ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 14));

      // Ink body
      canvas.drawCircle(sp, r, Paint()..color = const Color(0xFF1A1612));
      canvas.drawCircle(sp, r,
          Paint()
            ..color = const Color(0xCC882BE5)
            ..style = PaintingStyle.stroke
            ..strokeWidth = strokeW);

      // Eyes (slightly wider apart, glowing purple)
      final eyeY = sp.dy - r * 0.15;
      final eyeR = r * 0.15;
      for (final sx in [-1.0, 1.0]) {
        canvas.drawCircle(Offset(sp.dx + sx * r * 0.34, eyeY), eyeR,
            Paint()..color = const Color(0xFFBB44FF));
        canvas.drawCircle(Offset(sp.dx + sx * r * 0.34, eyeY), eyeR * 0.4,
            Paint()..color = const Color(0xFFFFAAFF));
      }

    } else {
      // ── PatrolDemon / base: standard red ink demon ───────────────────────
      canvas.drawCircle(sp, r * 1.8 * pulse,
          Paint()
            ..color = const Color(0x44E5392B)
            ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 14));

      canvas.drawCircle(sp, r, Paint()..color = const Color(0xFF1A1612));
      canvas.drawCircle(sp, r,
          Paint()
            ..color = const Color(0xCCE5392B)
            ..style = PaintingStyle.stroke
            ..strokeWidth = strokeW);

      // Red eyes
      final eyeY = sp.dy - r * 0.15;
      final eyeR = r * 0.16;
      final eyeOff = r * 0.3;
      for (final sx in [-1.0, 1.0]) {
        canvas.drawCircle(Offset(sp.dx + sx * eyeOff, eyeY), eyeR,
            Paint()..color = const Color(0xFFFF2200));
        canvas.drawCircle(Offset(sp.dx + sx * eyeOff, eyeY), eyeR * 0.42,
            Paint()..color = const Color(0xFFFFCC00));
      }
    }
  }

  @override
  bool shouldRepaint(_ScenePainter o) => true;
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
  _V3 get normalized { final l = length; return l < 1e-8 ? this : scaled(1 / l); }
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
    final t2 = f * f, t3 = t2 * f;
    double cm(double a, double b, double c, double d) =>
        0.5 * ((2 * b) + (-a + c) * f + (2 * a - 5 * b + 4 * c - d) * t2 +
            (-a + 3 * b - 3 * c + d) * t3);
    return _V3(cm(p0.x, p1.x, p2.x, p3.x), cm(p0.y, p1.y, p2.y, p3.y),
        cm(p0.z, p1.z, p2.z, p3.z));
  }

  _V3 tangent(double t) {
    // Wide stencil (2 %) averages over local noise in the sampled curve.
    const dt = 0.02;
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
    // Guard against gimbal lock: if forward ≈ world-up, fall back to world-X.
    var r = forward.cross(const _V3(0, 1, 0));
    if (r.length < 0.01) r = forward.cross(const _V3(1, 0, 0));
    right = r.normalized;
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
  const _VfxPainter({
    required this.effects,
    required this.inkRings,
    required this.flashOpacity,
    required this.shakeAmt,
    required this.time,
  });
  final List<_SlashEffect> effects;
  final List<_InkRing> inkRings;
  final double flashOpacity, shakeAmt, time;

  @override
  void paint(Canvas canvas, Size size) {
    // Flash: >0.5 = red phase, ≤0.5 = paper phase
    if (flashOpacity > 0) {
      if (flashOpacity > 0.5) {
        final redA = ((flashOpacity - 0.5) * 2).clamp(0.0, 1.0) * 0.55;
        canvas.drawRect(Offset.zero & size,
            Paint()..color = Color.fromRGBO(229, 57, 43, redA));
      } else {
        final paperA = (flashOpacity * 2).clamp(0.0, 1.0) * 0.50;
        canvas.drawRect(Offset.zero & size,
            Paint()..color = Color.fromRGBO(245, 240, 225, paperA));
      }
    }

    // Screen shake: translate the effects layer (not the flash)
    if (shakeAmt > 0) {
      final sx = math.sin(time * 53.0) * shakeAmt;
      final sy = math.cos(time * 37.0) * shakeAmt;
      canvas.save();
      canvas.translate(sx, sy);
    }

    // Expanding ink rings
    for (final r in inkRings) {
      if (r.life <= 0) continue;
      final a = r.life.clamp(0.0, 1.0);
      canvas.drawCircle(
        r.pos, r.radius,
        Paint()
          ..color = r.color.withOpacity(a * 0.75)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 4.0 * a + 0.5,
      );
    }

    // Slash strokes + particles
    for (final e in effects) {
      if (e.life <= 0) continue;
      final alpha = e.life.clamp(0.0, 1.0);
      final hl = e.halfLen;

      // Main slash line
      final dx = math.cos(e.angle) * hl;
      final dy = math.sin(e.angle) * hl;
      canvas.drawLine(
        e.screenPos + Offset(-dx, -dy),
        e.screenPos + Offset(dx, dy),
        Paint()
          ..color = e.color.withOpacity(alpha)
          ..strokeWidth = 5.0 * alpha + 0.5
          ..strokeCap = StrokeCap.round,
      );

      // Cross stroke (shorter, darker)
      if (e.particles.length > 8) {
        final dx2 = math.cos(e.angle + math.pi / 2) * hl * 0.4;
        final dy2 = math.sin(e.angle + math.pi / 2) * hl * 0.4;
        canvas.drawLine(
          e.screenPos + Offset(-dx2, -dy2),
          e.screenPos + Offset(dx2, dy2),
          Paint()
            ..color = const Color(0xFF1A1612).withOpacity(alpha * 0.6)
            ..strokeWidth = 3.0 * alpha
            ..strokeCap = StrokeCap.round,
        );
      }

      // Particles (ink blobs with gravity trail)
      for (final p in e.particles) {
        if (p.life <= 0) continue;
        final pa = (p.life * alpha).clamp(0.0, 1.0);
        final r = (p.size * 5.5 * p.life + 0.5).clamp(0.5, 9.0);
        canvas.drawCircle(
          e.screenPos + p.pos, r,
          Paint()..color = p.color.withOpacity(pa),
        );
      }
    }

    if (shakeAmt > 0) canvas.restore();
  }

  @override
  bool shouldRepaint(_VfxPainter o) => true;
}

// ══════════════════════════════════════════════════════════════════════════════
// Demon label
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
          child: Text('斬', style: TextStyle(
            color: Color(0xAAEFE7D6), fontSize: 13, fontWeight: FontWeight.w700)),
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
        boxShadow: [BoxShadow(
          color: locked ? const Color(0x88E5392B) : const Color(0x44EFE7D6),
          blurRadius: 8,
        )],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text('$number', style: TextStyle(
            color: locked ? const Color(0xFFE5392B) : const Color(0xFFEFE7D6),
            fontSize: 22, fontWeight: FontWeight.w900, height: 1.0,
          )),
          Text(locked ? '$killedSoFar / $number' : '斬', style: TextStyle(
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

class _DemonData {
  _DemonData({required this.demon, required this.t, required this.xOffset})
      : bodyRadius = demon is TurretDemon ? 44.0 : 36.0;
  final Demon demon;
  double t;
  final double xOffset;
  final double bodyRadius; // matches the 2D game's actual bodyRadius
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
    this.halfLen = 120.0,
  });
  final Offset screenPos;
  final double angle;
  final Color color;
  final List<_Particle> particles;
  final double halfLen;
  double life = 1.0;
}

class _Particle {
  _Particle({required this.vel, required this.color, this.size = 1.0});
  Offset vel;
  final Color color;
  final double size;
  Offset pos = Offset.zero;
  double life = 1.0;
}

class _InkRing {
  _InkRing({required this.pos, required this.color});
  final Offset pos;
  final Color color;
  double radius = 4.0;
  double life = 1.0;
}

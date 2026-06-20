import 'dart:math' as math;

import 'package:flame/components.dart' show Vector2;
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter_gl/flutter_gl.dart';
import 'package:three_dart/three_dart.dart' as THREE;

import '../audio/sfx.dart';
import '../audio/voice.dart';
import '../components/demon.dart';

// ── Public widget ─────────────────────────────────────────────────────────────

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

// ── State ─────────────────────────────────────────────────────────────────────

class _CorridorViewState extends State<CorridorView>
    with SingleTickerProviderStateMixin {

  // ── flutter_gl ────────────────────────────────────────────────────────────
  late FlutterGlPlugin _gl;
  THREE.WebGLRenderer? _renderer;
  THREE.Scene? _scene;
  THREE.PerspectiveCamera? _camera;
  THREE.WebGLRenderTarget? _renderTarget;
  dynamic _sourceTexture;

  // ── corridor ──────────────────────────────────────────────────────────────
  late THREE.CatmullRomCurve3 _curve;
  late List<_DemonMesh> _demonMeshes;
  int _killedCount = 0;
  bool _done = false;
  bool _disposed = false;
  bool _wipingOut = false;
  bool _firstRender = false;

  // camera travels t: 0 → 1 along the curve
  double _t = 0;
  static const double _speed = 0.13;
  int _lastMs = 0;

  // ── ink-wipe animation (single controller: 1 = covered, 0 = revealed) ────
  late final AnimationController _wipeCtrl;

  // ── VFX ───────────────────────────────────────────────────────────────────
  final List<_SlashEffect> _slashEffects = [];
  double _flashOpacity = 0;

  // ── GL surface ────────────────────────────────────────────────────────────
  late double _width;
  late double _height;
  late double _dpr;
  bool _glReady = false;

  // ── Lifecycle ─────────────────────────────────────────────────────────────

  @override
  void initState() {
    super.initState();
    _wipeCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 550),
      value: 1.0, // start fully ink-covered
    )..addListener(() {
        if (mounted) setState(() {});
      });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_glReady && !_disposed) {
      final mq = MediaQuery.of(context);
      _width = mq.size.width;
      _height = mq.size.height;
      _dpr = mq.devicePixelRatio;
      _initGl();
    }
  }

  Future<void> _initGl() async {
    try {
      _gl = FlutterGlPlugin();
      await _gl.initialize(options: {
        'antialias': true,
        'alpha': false,
        'width': _width.toInt(),
        'height': _height.toInt(),
        'dpr': _dpr,
      });
      if (!mounted) return;
      setState(() {});

      await Future<void>.delayed(const Duration(milliseconds: 100));
      if (!mounted || _disposed) return;

      await _gl.prepareContext();
      _buildScene();
      setState(() => _glReady = true);
      _animate();
    } catch (e) {
      // GL unavailable (sandbox, driver, entitlement issue) — skip 3D
      if (mounted && !_disposed && !_done) _finish();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _wipeCtrl.dispose();
    _renderer?.dispose();
    _gl.dispose();
    super.dispose();
  }

  // ── Scene construction ────────────────────────────────────────────────────

  void _buildScene() {
    _scene = THREE.Scene();
    _scene!.background = THREE.Color(0x1a1612);
    _scene!.fog = THREE.FogExp2(0x1a1612, 0.0009);

    _camera = THREE.PerspectiveCamera(70, _width / _height, 0.5, 8000);

    _buildLights();
    _buildCorridor();
    _buildDemons();

    _renderer = THREE.WebGLRenderer({
      'gl': _gl.gl,
      'antialias': true,
      'canvas': _gl.element,
    });
    _renderer!.setPixelRatio(_dpr);
    _renderer!.setSize(_width, _height, false);
    _renderer!.shadowMap.enabled = false;
    _renderer!.autoClear = false;

    if (!kIsWeb) {
      final pars = THREE.WebGLRenderTargetOptions({
        'minFilter': THREE.LinearFilter,
        'magFilter': THREE.LinearFilter,
        'format': THREE.RGBAFormat,
        'samples': 4,
      });
      _renderTarget = THREE.WebGLRenderTarget(
        (_width * _dpr).toInt(),
        (_height * _dpr).toInt(),
        pars,
      );
      _renderer!.setRenderTarget(_renderTarget);
      _sourceTexture = _renderer!.getRenderTargetGLTexture(_renderTarget!);
    }
  }

  void _buildLights() {
    _scene!.add(THREE.AmbientLight(0xffe8c0, 0.35));

    final dir = THREE.DirectionalLight(0xfff4e0, 1.1);
    dir.position.set(200, 800, 400);
    _scene!.add(dir);

    // Red demon-glow from behind the camera heading
    final rim = THREE.PointLight(0xff2200, 2.0, 3500);
    rim.position.set(0, 300, -800);
    _scene!.add(rim);

    // Subtle warm follow-light near the camera
    final follow = THREE.PointLight(0xffeedd, 0.7, 1200);
    follow.position.set(0, 200, 0);
    _scene!.add(follow);
  }

  void _buildCorridor() {
    // 2D portrait coords (origin top-left) → 3D XZ plane, centred at world origin
    final pts = widget.path
        .map((p) => THREE.Vector3(p.x - 540, 0, p.y - 960))
        .toList();
    _curve = THREE.CatmullRomCurve3(points: pts);

    // Inner tube walls
    final tubeGeo = THREE.TubeGeometry(_curve, 220, 130, 12, false);
    final tubeMat = THREE.MeshStandardMaterial({
      'color': 0x221810,
      'roughness': 0.92,
      'metalness': 0.04,
      'side': THREE.BackSide,
    });
    _scene!.add(THREE.Mesh(tubeGeo, tubeMat));

    // Ink-vein line running along the path centre
    final edgeMat = THREE.LineBasicMaterial({'color': 0x3d2a1a});
    final edgeGeo = THREE.BufferGeometry()
        .setFromPoints(_curve.getPoints(220).cast<THREE.Vector3>());
    _scene!.add(THREE.Line(edgeGeo, edgeMat));

    // Floating lanterns along the tube at even intervals
    _addLanterns();
  }

  void _addLanterns() {
    const count = 8;
    for (var i = 1; i < count; i++) {
      final t = i / count;
      final pos = _curve.getPointAt(t, null) as THREE.Vector3;

      // Glowing sphere lantern
      final geo = THREE.SphereGeometry(14, 8, 8);
      final mat = THREE.MeshStandardMaterial({
        'color': 0xffaa44,
        'emissive': 0xff8800,
        'emissiveIntensity': 1.2,
      });
      final lantern = THREE.Mesh(geo, mat);
      lantern.position.set(pos.x + 90, pos.y + 80, pos.z);
      _scene!.add(lantern);

      final mirror = THREE.Mesh(geo, mat);
      mirror.position.set(pos.x - 90, pos.y + 80, pos.z);
      _scene!.add(mirror);

      // Warm point light at each lantern pair
      final light = THREE.PointLight(0xff9922, 0.6, 600);
      light.position.set(pos.x, pos.y + 80, pos.z);
      _scene!.add(light);
    }
  }

  void _buildDemons() {
    _demonMeshes = [];
    final rng = math.Random(42);

    for (final demon in widget.demons) {
      if (demon.dead) continue;

      final demonPt = THREE.Vector3(
          demon.position.x - 540, 0, demon.position.y - 960);
      final t = _closestT(demonPt);
      final pos = _curve.getPointAt(t, null) as THREE.Vector3;

      // Scatter off the path centre so they're staggered left/right
      final offset = rng.nextDouble() * 70 - 35;
      pos.x += offset;
      pos.y += 50; // waist height above tube floor

      // Body mesh
      final geo = THREE.SphereGeometry(42, 18, 18);
      final mat = THREE.MeshStandardMaterial({
        'color': 0x1a1612,
        'emissive': 0x550000,
        'roughness': 0.7,
        'metalness': 0.1,
      });
      final mesh = THREE.Mesh(geo, mat);
      mesh.position.copy(pos);
      _scene!.add(mesh);

      // Red aura glow
      final glow = THREE.PointLight(0xff2200, 1.0, 500);
      glow.position.copy(pos);
      _scene!.add(glow);

      _demonMeshes.add(_DemonMesh(
        demon: demon,
        mesh: mesh,
        glow: glow,
        curveT: t,
        baseY: pos.y.toDouble(),
      ));
    }
  }

  // ── Render loop ───────────────────────────────────────────────────────────

  void _animate() {
    if (!mounted || _disposed || _done) return;

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final dt = _lastMs == 0 ? 0.016 : (nowMs - _lastMs) / 1000.0;
    _lastMs = nowMs;

    if (dt > 0 && dt < 0.2 && !_wipingOut) {
      _t = (_t + dt * _speed).clamp(0.0, 1.0);
      _updateCamera();
      _animateDemons();
    }

    _updateVfx(dt);
    _render();

    // Reveal scene on first frame
    if (!_firstRender) {
      _firstRender = true;
      // Slight delay to ensure first frame is on-screen before ink recedes
      Future.delayed(const Duration(milliseconds: 60), () {
        if (mounted && !_disposed) _wipeCtrl.reverse();
      });
    }

    // Trigger wipe-out when camera reaches end
    if (_t >= 1.0 && !_wipingOut) {
      _wipingOut = true;
      _wipeCtrl.forward().then((_) {
        if (mounted && !_disposed) _finish();
      });
    }

    // Always call setState so labels and VFX overlay repaint
    if (mounted) setState(() {});

    Future.delayed(const Duration(milliseconds: 16), _animate);
  }

  void _updateCamera() {
    final pos = _curve.getPointAt(_t, null) as THREE.Vector3;
    final lookT = (_t + 0.025).clamp(0.0, 1.0);
    final ahead = _curve.getPointAt(lookT, null) as THREE.Vector3;

    _camera!.position.set(pos.x, pos.y + 170, pos.z);
    _camera!.lookAt(THREE.Vector3(ahead.x, ahead.y + 90, ahead.z));
    _camera!.updateMatrixWorld();
  }

  void _animateDemons() {
    final now = DateTime.now().millisecondsSinceEpoch / 1000.0;
    for (final dm in _demonMeshes) {
      if (dm.dead) continue;
      // Breathing bob
      dm.mesh.position.y =
          dm.baseY + math.sin(now * 1.8 + dm.curveT * 10) * 14;
      // Pulse glow
      dm.glow.intensity = 0.7 + math.sin(now * 2.8 + dm.curveT * 8) * 0.4;
    }
  }

  void _updateVfx(double dt) {
    if (_flashOpacity > 0) {
      _flashOpacity = (_flashOpacity - dt * 4.5).clamp(0.0, 1.0);
    }
    _slashEffects.removeWhere((e) => e.life <= 0);
    for (final e in _slashEffects) {
      e.life -= dt * 2.2;
      for (final p in e.particles) {
        if (p.life <= 0) continue;
        p.life -= dt * 1.8;
        p.pos += p.vel * dt;
        p.vel = Offset(p.vel.dx * 0.88, p.vel.dy * 0.88); // drag
      }
    }
  }

  void _render() {
    _renderer!.clear();
    _renderer!.render(_scene!, _camera!);
    _gl.gl.flush();
    if (!kIsWeb) {
      _gl.updateTexture(_sourceTexture);
    }
  }

  // ── Hit detection ─────────────────────────────────────────────────────────

  void _onTap(TapDownDetails details) {
    if (!_glReady || _done || _wipingOut) return;
    if (_wipeCtrl.isAnimating) return; // still wiping in

    final ndcX = (details.localPosition.dx / _width) * 2 - 1;
    final ndcY = -(details.localPosition.dy / _height) * 2 + 1;

    final raycaster = THREE.Raycaster();
    raycaster.setFromCamera(THREE.Vector2(ndcX, ndcY), _camera!);

    final aliveMeshes = _demonMeshes
        .where((d) => !d.dead)
        .map<THREE.Object3D>((d) => d.mesh)
        .toList();

    if (aliveMeshes.isEmpty) {
      _addSlashEffect(details.localPosition, hit: false);
      return;
    }

    final hits = raycaster.intersectObjects(aliveMeshes, false);
    if (hits.isEmpty) {
      _addSlashEffect(details.localPosition, hit: false);
      return;
    }

    final hitMesh = hits.first.object as THREE.Mesh;
    final dm = _demonMeshes.firstWhere((d) => d.mesh == hitMesh);

    // Number gate: need enough kills first
    if (dm.demon.isNumbered && _killedCount < dm.demon.requiredNumber) {
      _addSlashEffect(details.localPosition, hit: false, rejected: true);
      widget.sfx.play(Sfx.hurt);
      return;
    }

    _slayDemon(dm, details.localPosition);
  }

  void _slayDemon(_DemonMesh dm, Offset tapPos) {
    dm.dead = true;
    _killedCount++;

    _addSlashEffect(tapPos, hit: true);
    _flashOpacity = 0.55;

    widget.sfx.play(Sfx.slash);
    widget.voice.playCombo(_killedCount);

    // Flash mesh white then dissolve
    (dm.mesh.material as THREE.MeshStandardMaterial).color.set(0xffffff);
    Future.delayed(const Duration(milliseconds: 90), () {
      if (!_disposed) {
        _scene?.remove(dm.mesh);
        _scene?.remove(dm.glow);
      }
    });
  }

  void _addSlashEffect(Offset pos, {
    required bool hit,
    bool rejected = false,
  }) {
    final rng = math.Random();
    final angle = -math.pi / 4 + rng.nextDouble() * math.pi / 2;
    final baseColor = rejected
        ? const Color(0xFFE5392B)
        : hit
            ? const Color(0xFFEFE7D6)
            : const Color(0x88EFE7D6);

    final particles = List<_Particle>.generate(hit ? 14 : 6, (i) {
      final a = i * math.pi * 2 / (hit ? 14 : 6) + rng.nextDouble() * 0.6;
      final spd = hit
          ? 90 + rng.nextDouble() * 160
          : 40 + rng.nextDouble() * 60;
      return _Particle(
        vel: Offset(math.cos(a) * spd, math.sin(a) * spd),
        color: (i % 3 == 0 && hit)
            ? const Color(0xFFE5392B)
            : baseColor,
      );
    });

    _slashEffects.add(_SlashEffect(
      screenPos: pos,
      angle: angle,
      color: baseColor,
      particles: particles,
    ));
  }

  void _finish() {
    _done = true;
    widget.onComplete(_killedCount);
  }

  // ── Utilities ─────────────────────────────────────────────────────────────

  // Projects a 3D world position to 2D screen coordinates.
  // Returns null if behind the camera.
  Offset? _project3D(THREE.Vector3 worldPos) {
    if (_camera == null) return null;
    final v = THREE.Vector3(worldPos.x, worldPos.y, worldPos.z);
    v.project(_camera!);
    if (v.z >= 1) return null; // clipped
    return Offset(
      (v.x + 1) * _width / 2,
      (1 - v.y) * _height / 2,
    );
  }

  // Ternary search for the arc-length parameter closest to a world point.
  double _closestT(THREE.Vector3 target) {
    double lo = 0, hi = 1;
    for (var i = 0; i < 24; i++) {
      final m1 = lo + (hi - lo) / 3;
      final m2 = hi - (hi - lo) / 3;
      final d1 = (_curve.getPointAt(m1, null) as THREE.Vector3)
          .distanceTo(target);
      final d2 = (_curve.getPointAt(m2, null) as THREE.Vector3)
          .distanceTo(target);
      if (d1 < d2) hi = m2; else lo = m1;
    }
    return (lo + hi) / 2;
  }

  // ── Build ─────────────────────────────────────────────────────────────────

  List<Widget> _buildDemonLabels() {
    if (!_glReady || _camera == null) return [];
    final out = <Widget>[];
    for (final dm in _demonMeshes) {
      if (dm.dead) continue;
      final screen = _project3D(dm.mesh.position);
      if (screen == null) continue;
      final locked = dm.demon.isNumbered &&
          _killedCount < dm.demon.requiredNumber;
      out.add(Positioned(
        left: screen.dx - 30,
        top: screen.dy - 100,
        child: _DemonLabel(
          number: dm.demon.requiredNumber,
          locked: locked,
          killedSoFar: _killedCount,
        ),
      ));
    }
    return out;
  }

  @override
  Widget build(BuildContext context) {
    final labels = _buildDemonLabels();

    Widget glSurface;
    if (!_gl.isInitialized) {
      glSurface = const SizedBox.expand();
    } else if (kIsWeb) {
      glSurface = HtmlElementView(viewType: _gl.textureId!.toString());
    } else {
      glSurface = Texture(textureId: _gl.textureId!);
    }

    return Stack(
      children: [
        // ── GL layer ──────────────────────────────────────────────────
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: _onTap,
          child: glSurface,
        ),

        // ── VFX overlay (slash, flash, particles) ─────────────────────
        IgnorePointer(
          child: SizedBox(
            width: _width,
            height: _height,
            child: CustomPaint(
              painter: _VfxPainter(
                effects: List.unmodifiable(_slashEffects),
                flashOpacity: _flashOpacity,
              ),
            ),
          ),
        ),

        // ── Numbered demon labels ──────────────────────────────────────
        ...labels,

        // ── Loading indicator before GL ready ─────────────────────────
        if (!_glReady)
          const ColoredBox(
            color: Color(0xFF1A1612),
            child: Center(
              child: SizedBox(
                width: 32,
                height: 32,
                child: CircularProgressIndicator(
                  color: Color(0xFFEFE7D6),
                  strokeWidth: 2,
                ),
              ),
            ),
          ),

        // ── Ink-wipe transition (top layer) ───────────────────────────
        IgnorePointer(
          child: SizedBox(
            width: _width,
            height: _height,
            child: CustomPaint(
              painter: _InkWipePainter(_wipeCtrl.value),
            ),
          ),
        ),
      ],
    );
  }
}

// ── Ink-wipe painter ──────────────────────────────────────────────────────────

class _InkWipePainter extends CustomPainter {
  const _InkWipePainter(this.t);
  final double t; // 1 = fully covered, 0 = fully revealed

  // Fixed drop centres in normalised [0,1] space. Centre leads, corners follow.
  static const _drops = [
    Offset(0.50, 0.50), // centre — leads
    Offset(0.00, 0.00), Offset(1.00, 0.00),
    Offset(0.00, 1.00), Offset(1.00, 1.00),
    Offset(0.50, 0.00), Offset(0.50, 1.00),
    Offset(0.00, 0.50), Offset(1.00, 0.50),
  ];

  @override
  void paint(Canvas canvas, Size size) {
    if (t <= 0) return;
    final paint = Paint()..color = const Color(0xFF1A1612);
    final diag =
        math.sqrt(size.width * size.width + size.height * size.height);
    // Each drop needs to grow to cover the whole screen from its corner,
    // so max radius = screen diagonal.
    final maxR = diag * 0.72;

    for (var i = 0; i < _drops.length; i++) {
      // Outer drops are slightly delayed relative to the centre drop.
      final delay = i == 0 ? 0.0 : (i / _drops.length) * 0.18;
      final raw = (t - delay) / (1.0 - delay);
      final localT = raw.clamp(0.0, 1.0);
      if (localT <= 0) continue;
      // Ease-out: fast start, slow finish — feels like ink bleeding.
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

// ── VFX painter ───────────────────────────────────────────────────────────────

class _VfxPainter extends CustomPainter {
  const _VfxPainter({required this.effects, required this.flashOpacity});
  final List<_SlashEffect> effects;
  final double flashOpacity;

  @override
  void paint(Canvas canvas, Size size) {
    // Screen flash
    if (flashOpacity > 0) {
      canvas.drawRect(
        Offset.zero & size,
        Paint()
          ..color = Color.fromRGBO(245, 240, 225, flashOpacity * 0.7),
      );
    }

    for (final e in effects) {
      if (e.life <= 0) continue;
      final alpha = e.life.clamp(0.0, 1.0);

      // Slash line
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

      // Second cross-slash for hit kills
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

      // Particles
      for (final p in e.particles) {
        if (p.life <= 0) continue;
        canvas.drawCircle(
          e.screenPos + p.pos,
          (3.0 * p.life + 0.8).clamp(0.5, 5.0),
          Paint()
            ..color = p.color.withOpacity((p.life * alpha).clamp(0.0, 1.0)),
        );
      }
    }
  }

  @override
  bool shouldRepaint(_VfxPainter old) => true;
}

// ── Demon label ───────────────────────────────────────────────────────────────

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
      // Unlocked, plain demon — just a subtle target indicator
      return Container(
        width: 32,
        height: 32,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(color: const Color(0x66EFE7D6), width: 1.5),
        ),
        child: const Center(
          child: Text(
            '斬',
            style: TextStyle(
              color: Color(0xAAEFE7D6),
              fontSize: 13,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
      );
    }

    // Numbered demon: show required number and lock status
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: locked
            ? const Color(0xCC2A0800)
            : const Color(0xCC001800),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(
          color: locked
              ? const Color(0xCCE5392B)
              : const Color(0xCC88EFE7D6),
          width: 1.5,
        ),
        boxShadow: [
          BoxShadow(
            color: locked
                ? const Color(0x88E5392B)
                : const Color(0x44EFE7D6),
            blurRadius: 8,
          ),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            '$number',
            style: TextStyle(
              color: locked
                  ? const Color(0xFFE5392B)
                  : const Color(0xFFEFE7D6),
              fontSize: 22,
              fontWeight: FontWeight.w900,
              height: 1.0,
            ),
          ),
          Text(
            locked ? '$killedSoFar / $number' : '斬',
            style: TextStyle(
              color: locked
                  ? const Color(0xAAE5392B)
                  : const Color(0xAAEFE7D6),
              fontSize: 10,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}

// ── Data classes ──────────────────────────────────────────────────────────────

class _DemonMesh {
  _DemonMesh({
    required this.demon,
    required this.mesh,
    required this.glow,
    required this.curveT,
    required this.baseY,
  });

  final Demon demon;
  final THREE.Mesh mesh;
  final THREE.PointLight glow;
  final double curveT;
  final double baseY;
  bool dead = false;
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
  _Particle({required Offset vel, required this.color})
      : vel = vel;

  Offset vel;
  final Color color;
  Offset pos = Offset.zero;
  double life = 1.0;
}

import 'dart:async';
import 'dart:math' as math;

import 'package:flame/components.dart' show Vector2;
import 'package:flutter/material.dart';
import 'package:flutter_gl/flutter_gl.dart';
import 'package:three_dart/three_dart.dart' as THREE;
import 'package:three_dart/three_dart_jsm/three_dart_jsm.dart' as THREE_JSM;

import '../components/demon.dart';

/// Overlays the Flame canvas during [GamePhase.corridor].
/// The player rides a first-person camera along the 3D corridor built from
/// the drawn path, slashing demons with taps. Calls [onComplete] with the
/// number of demons killed when the camera reaches the end.
class CorridorView extends StatefulWidget {
  const CorridorView({
    super.key,
    required this.path,
    required this.demons,
    required this.onComplete,
  });

  final List<Vector2> path;
  final List<Demon> demons;
  final void Function(int killedCount) onComplete;

  @override
  State<CorridorView> createState() => _CorridorViewState();
}

class _CorridorViewState extends State<CorridorView>
    with SingleTickerProviderStateMixin {
  // ── flutter_gl / three_dart handles ──────────────────────────────────────
  late FlutterGlPlugin _gl;
  THREE.WebGLRenderer? _renderer;
  THREE.Scene? _scene;
  THREE.PerspectiveCamera? _camera;
  THREE.AnimationMixer? _mixer;

  // ── corridor state ────────────────────────────────────────────────────────
  late THREE.CatmullRomCurve3 _curve;
  late List<_DemonMesh> _demonMeshes;
  int _killedCount = 0;
  bool _done = false;

  // camera travels t: 0 → 1 along the curve
  double _t = 0;
  static const double _speed = 0.18; // curve-units per second

  // ticker drives the render loop
  late final Ticker _ticker;
  double _lastElapsed = 0;

  // GL surface dimensions (filled in initState / didChangeDependencies)
  double _width = 0;
  double _height = 0;
  int _glTextureId = -1;
  bool _glReady = false;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_width == 0) {
      final size = MediaQuery.of(context).size;
      _width = size.width;
      _height = size.height;
      _initGl();
    }
  }

  Future<void> _initGl() async {
    _gl = FlutterGlPlugin();
    await _gl.initialize(options: {
      'antialias': true,
      'alpha': false,
      'width': _width.toInt(),
      'height': _height.toInt(),
    });

    _glTextureId = _gl.textureId!;

    await _gl.prepareContext();

    _buildScene();

    setState(() => _glReady = true);
    _ticker.start();
  }

  // ── Scene construction ────────────────────────────────────────────────────

  void _buildScene() {
    _scene = THREE.Scene();
    _scene!.background = THREE.Color(0x1a1612);

    // Fog for depth atmosphere
    _scene!.fog = THREE.FogExp2(0x1a1612, 0.0008);

    _camera = THREE.PerspectiveCamera(75, _width / _height, 0.5, 8000);

    _buildLights();
    _buildCorridor();
    _buildDemons();

    _renderer = THREE.WebGLRenderer({
      'gl': _gl.gl,
      'canvas': _gl.element,
      'antialias': true,
    });
    _renderer!.setSize(_width, _height);
    _renderer!.setPixelRatio(1.0);
  }

  void _buildLights() {
    // Warm ambient — ink-wash feel
    _scene!.add(THREE.AmbientLight(0xffe8c0, 0.4));

    // Main directional light (moonlike, top-front)
    final dir = THREE.DirectionalLight(0xfff4e0, 1.2);
    dir.position.set(200, 800, 400);
    _scene!.add(dir);

    // Red accent rim from behind — demon glow
    final rim = THREE.PointLight(0xff2200, 1.8, 3000);
    rim.position.set(0, 200, -1000);
    _scene!.add(rim);
  }

  void _buildCorridor() {
    // Convert 2D path points (x, y screen-coords) into a 3D Catmull-Rom curve.
    // We lay the path flat on the XZ plane; Y is height.
    final points = widget.path
        .map((p) => THREE.Vector3(p.x - 540, 0, p.y - 960))
        .toList();
    _curve = THREE.CatmullRomCurve3(points);

    // Tube corridor
    final tubeGeo = THREE.TubeGeometry(_curve, 200, 120, 12, false);
    final tubeMat = THREE.MeshStandardMaterial({
      'color': 0x2a1f14,
      'roughness': 0.9,
      'metalness': 0.05,
      'side': THREE.BackSide, // render inside of tube
    });
    _scene!.add(THREE.Mesh(tubeGeo, tubeMat));

    // Faint inner edge line for the ink-path silhouette
    final edgeMat = THREE.LineBasicMaterial({'color': 0x4a3828, 'linewidth': 1});
    final edgeGeo = THREE.BufferGeometry().setFromPoints(
      _curve.getPoints(200),
    );
    _scene!.add(THREE.Line(edgeGeo, edgeMat));
  }

  void _buildDemons() {
    _demonMeshes = [];
    // Map each 2D demon to an arc-length t on the curve, then place in 3D.
    for (final demon in widget.demons) {
      if (demon.dead) continue;

      // Find the closest point on the curve to this demon's 2D position.
      final demonPt = THREE.Vector3(
          demon.position.x - 540, 0, demon.position.y - 960);
      final t = _closestT(demonPt);
      final pos = _curve.getPointAt(t);

      // Scatter demons slightly off-center so they're not all in the tube axis.
      final offset = math.Random(demon.requiredNumber + demon.position.x.toInt())
          .nextDouble() * 60 - 30;
      pos.x += offset;
      pos.y += 40; // waist height

      final geo = THREE.SphereGeometry(40, 16, 16);
      final mat = THREE.MeshStandardMaterial({
        'color': 0xcc1100,
        'emissive': 0x660000,
        'roughness': 0.6,
        'metalness': 0.2,
      });
      final mesh = THREE.Mesh(geo, mat);
      mesh.position.copy(pos);
      _scene!.add(mesh);

      // Pulsing point light per demon for the "evil glow" look
      final glow = THREE.PointLight(0xff2200, 0.8, 400);
      glow.position.copy(pos);
      _scene!.add(glow);

      _demonMeshes.add(_DemonMesh(
        demon: demon,
        mesh: mesh,
        glow: glow,
        curveT: t,
      ));
    }
  }

  // ── Render loop ───────────────────────────────────────────────────────────

  void _onTick(Duration elapsed) {
    if (!_glReady || _done) return;

    final dt = (elapsed.inMicroseconds - _lastElapsed) / 1e6;
    _lastElapsed = elapsed.inMicroseconds.toDouble();
    if (dt <= 0 || dt > 0.2) return; // skip first frame / stalls

    _t = (_t + dt * _speed).clamp(0.0, 1.0);

    _updateCamera();
    _animateDemons(dt);
    _render();

    if (_t >= 1.0 && !_done) {
      _finish();
    }
  }

  void _updateCamera() {
    final pos = _curve.getPointAt(_t);
    final lookT = (_t + 0.02).clamp(0.0, 1.0);
    final lookAt = _curve.getPointAt(lookT);

    _camera!.position.set(pos.x, pos.y + 160, pos.z); // eye height 160
    _camera!.lookAt(THREE.Vector3(lookAt.x, lookAt.y + 80, lookAt.z));
    _camera!.updateMatrixWorld(force: false);
  }

  void _animateDemons(double dt) {
    final now = DateTime.now().millisecondsSinceEpoch / 1000.0;
    for (final dm in _demonMeshes) {
      if (dm.dead) continue;
      // Breathe: bob up and down
      dm.mesh.position.y =
          dm.baseY + math.sin(now * 2.0 + dm.curveT * 10) * 12;
      dm.glow.intensity = 0.6 + math.sin(now * 3.0 + dm.curveT * 8) * 0.3;
    }
  }

  void _render() {
    _renderer!.render(_scene!, _camera!);
    _gl.updateTexture(_renderer!.properties.get(_renderer!.getRenderTarget()));
  }

  // ── Hit detection (tap) ───────────────────────────────────────────────────

  void _onTap(TapDownDetails details) {
    if (!_glReady || _done) return;

    // Convert screen tap to NDC
    final ndcX = (details.localPosition.dx / _width) * 2 - 1;
    final ndcY = -(details.localPosition.dy / _height) * 2 + 1;

    final raycaster = THREE.Raycaster();
    raycaster.setFromCamera(
        THREE.Vector2(ndcX.toDouble(), ndcY.toDouble()), _camera!);

    final meshes = _demonMeshes
        .where((d) => !d.dead)
        .map((d) => d.mesh)
        .toList();
    final hits = raycaster.intersectObjects(meshes, recursive: false);

    if (hits.isEmpty) return;

    // Find which _DemonMesh was hit
    final hitMesh = hits.first.object as THREE.Mesh;
    final dm = _demonMeshes.firstWhere((d) => d.mesh == hitMesh);
    _slayDemon(dm);
  }

  void _slayDemon(_DemonMesh dm) {
    dm.dead = true;
    _killedCount++;

    // Flash the mesh white then remove
    (dm.mesh.material as THREE.MeshStandardMaterial)
        .color
        .set(0xffffff);
    Future.delayed(const Duration(milliseconds: 80), () {
      _scene?.remove(dm.mesh);
      _scene?.remove(dm.glow);
    });
  }

  void _finish() {
    _done = true;
    _ticker.stop();
    widget.onComplete(_killedCount);
  }

  // ── Utilities ─────────────────────────────────────────────────────────────

  /// Binary search for the closest arc-length t to a world point.
  double _closestT(THREE.Vector3 target) {
    double lo = 0, hi = 1;
    for (var i = 0; i < 24; i++) {
      final m1 = lo + (hi - lo) / 3;
      final m2 = hi - (hi - lo) / 3;
      if (_curve.getPointAt(m1).distanceTo(target) <
          _curve.getPointAt(m2).distanceTo(target)) {
        hi = m2;
      } else {
        lo = m1;
      }
    }
    return (lo + hi) / 2;
  }

  // ── Dispose ───────────────────────────────────────────────────────────────

  @override
  void dispose() {
    _ticker.dispose();
    _renderer?.dispose();
    _gl.dispose();
    super.dispose();
  }

  // ── Build ─────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    if (!_glReady) {
      return const ColoredBox(
        color: Color(0xFF1A1612),
        child: Center(
          child: CircularProgressIndicator(color: Color(0xFFEFE7D6)),
        ),
      );
    }

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: _onTap,
      child: Texture(textureId: _glTextureId),
    );
  }
}

// ── Data class ────────────────────────────────────────────────────────────────

class _DemonMesh {
  _DemonMesh({
    required this.demon,
    required this.mesh,
    required this.glow,
    required this.curveT,
  }) : baseY = mesh.position.y;

  final Demon demon;
  final THREE.Mesh mesh;
  final THREE.PointLight glow;
  final double curveT;
  final double baseY;
  bool dead = false;
}

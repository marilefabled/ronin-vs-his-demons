import 'dart:math' as math;

import 'package:flame/components.dart' show Vector2;
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter_gl/flutter_gl.dart';
import 'package:three_dart/three_dart.dart' as THREE;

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

class _CorridorViewState extends State<CorridorView> {
  // ── flutter_gl / three_dart handles ──────────────────────────────────────
  late FlutterGlPlugin _gl;
  THREE.WebGLRenderer? _renderer;
  THREE.Scene? _scene;
  THREE.PerspectiveCamera? _camera;
  THREE.WebGLRenderTarget? _renderTarget;
  dynamic _sourceTexture;

  // ── corridor state ────────────────────────────────────────────────────────
  late THREE.CatmullRomCurve3 _curve;
  late List<_DemonMesh> _demonMeshes;
  int _killedCount = 0;
  bool _done = false;
  bool _disposed = false;

  // camera travels t: 0 → 1 along the curve
  double _t = 0;
  static const double _speed = 0.14; // curve-units per second
  int _lastMs = 0;

  // GL surface dimensions
  late double _width;
  late double _height;
  late double _dpr;
  bool _glReady = false;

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
    _gl = FlutterGlPlugin();
    await _gl.initialize(options: {
      'antialias': true,
      'alpha': false,
      'width': _width.toInt(),
      'height': _height.toInt(),
      'dpr': _dpr,
    });

    if (!mounted) return;
    setState(() {}); // surface exists, textureId available

    // Small delay lets the GL context fully settle before building the scene
    await Future<void>.delayed(const Duration(milliseconds: 100));
    if (!mounted || _disposed) return;

    await _gl.prepareContext();
    _buildScene();
    setState(() => _glReady = true);
    _animate();
  }

  // ── Scene construction ────────────────────────────────────────────────────

  void _buildScene() {
    _scene = THREE.Scene();
    _scene!.background = THREE.Color(0x1a1612);
    _scene!.fog = THREE.FogExp2(0x1a1612, 0.0008);

    _camera = THREE.PerspectiveCamera(75, _width / _height, 0.5, 8000);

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
    _scene!.add(THREE.AmbientLight(0xffe8c0, 0.4));

    final dir = THREE.DirectionalLight(0xfff4e0, 1.2);
    dir.position.set(200, 800, 400);
    _scene!.add(dir);

    final rim = THREE.PointLight(0xff2200, 1.8, 3000);
    rim.position.set(0, 200, -1000);
    _scene!.add(rim);
  }

  void _buildCorridor() {
    // Convert 2D path (portrait coords, origin top-left) to 3D XZ plane.
    // Centre the corridor around (0,0,0) by subtracting half the world dims.
    final pts = widget.path
        .map((p) => THREE.Vector3(p.x - 540, 0, p.y - 960))
        .toList();
    _curve = THREE.CatmullRomCurve3(points: pts);

    final tubeGeo = THREE.TubeGeometry(_curve, 200, 120, 12, false);
    final tubeMat = THREE.MeshStandardMaterial({
      'color': 0x2a1f14,
      'roughness': 0.9,
      'metalness': 0.05,
      'side': THREE.BackSide,
    });
    _scene!.add(THREE.Mesh(tubeGeo, tubeMat));

    // Ink-path centre line
    final edgeMat = THREE.LineBasicMaterial({'color': 0x4a3828});
    final edgeGeo = THREE.BufferGeometry()
        .setFromPoints(_curve.getPoints(200).cast<THREE.Vector3>());
    _scene!.add(THREE.Line(edgeGeo, edgeMat));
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

      final offset = rng.nextDouble() * 60 - 30;
      pos.x += offset;
      pos.y += 40;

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

      final glow = THREE.PointLight(0xff2200, 0.8, 400);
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

    if (dt > 0 && dt < 0.2) {
      _t = (_t + dt * _speed).clamp(0.0, 1.0);
      _updateCamera();
      _animateDemons();
      _render();

      if (_t >= 1.0) {
        _finish();
        return;
      }
    }

    Future.delayed(const Duration(milliseconds: 16), _animate);
  }

  void _updateCamera() {
    final pos = _curve.getPointAt(_t, null) as THREE.Vector3;
    final lookT = (_t + 0.02).clamp(0.0, 1.0);
    final lookAt = _curve.getPointAt(lookT, null) as THREE.Vector3;

    _camera!.position.set(pos.x, pos.y + 160, pos.z);
    _camera!.lookAt(THREE.Vector3(lookAt.x, lookAt.y + 80, lookAt.z));
    _camera!.updateMatrixWorld();
  }

  void _animateDemons() {
    final now = DateTime.now().millisecondsSinceEpoch / 1000.0;
    for (final dm in _demonMeshes) {
      if (dm.dead) continue;
      dm.mesh.position.y =
          dm.baseY + math.sin(now * 2.0 + dm.curveT * 10) * 12;
      dm.glow.intensity = 0.6 + math.sin(now * 3.0 + dm.curveT * 8) * 0.3;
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

  // ── Hit detection (tap) ───────────────────────────────────────────────────

  void _onTap(TapDownDetails details) {
    if (!_glReady || _done) return;

    final ndcX = (details.localPosition.dx / _width) * 2 - 1;
    final ndcY = -(details.localPosition.dy / _height) * 2 + 1;

    final raycaster = THREE.Raycaster();
    raycaster.setFromCamera(
        THREE.Vector2(ndcX, ndcY), _camera!);

    final aliveMeshes = _demonMeshes
        .where((d) => !d.dead)
        .map<THREE.Object3D>((d) => d.mesh)
        .toList();
    if (aliveMeshes.isEmpty) return;

    final hits = raycaster.intersectObjects(aliveMeshes, false);
    if (hits.isEmpty) return;

    final hitMesh = hits.first.object as THREE.Mesh;
    final dm = _demonMeshes.firstWhere((d) => d.mesh == hitMesh);
    _slayDemon(dm);
  }

  void _slayDemon(_DemonMesh dm) {
    dm.dead = true;
    _killedCount++;

    (dm.mesh.material as THREE.MeshStandardMaterial).color.set(0xffffff);
    Future.delayed(const Duration(milliseconds: 80), () {
      if (!_disposed) {
        _scene?.remove(dm.mesh);
        _scene?.remove(dm.glow);
      }
    });
  }

  void _finish() {
    _done = true;
    widget.onComplete(_killedCount);
  }

  // ── Utilities ─────────────────────────────────────────────────────────────

  double _closestT(THREE.Vector3 target) {
    double lo = 0, hi = 1;
    for (var i = 0; i < 24; i++) {
      final m1 = lo + (hi - lo) / 3;
      final m2 = hi - (hi - lo) / 3;
      final d1 = (_curve.getPointAt(m1, null) as THREE.Vector3)
          .distanceTo(target);
      final d2 = (_curve.getPointAt(m2, null) as THREE.Vector3)
          .distanceTo(target);
      if (d1 < d2) {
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
    _disposed = true;
    _renderer?.dispose();
    _gl.dispose();
    super.dispose();
  }

  // ── Build ─────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: _onTap,
      child: !_gl.isInitialized
          ? const ColoredBox(
              color: Color(0xFF1A1612),
              child: Center(
                child: CircularProgressIndicator(color: Color(0xFFEFE7D6)),
              ),
            )
          : kIsWeb
              ? HtmlElementView(
                  viewType: _gl.textureId!.toString())
              : Texture(textureId: _gl.textureId!),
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
    required this.baseY,
  });

  final Demon demon;
  final THREE.Mesh mesh;
  final THREE.PointLight glow;
  final double curveT;
  final double baseY;
  bool dead = false;
}

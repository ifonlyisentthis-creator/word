import 'dart:math' as math;

import 'package:flutter/material.dart';

/// The home button and the Soul Fire picker share this vector artwork.
/// Draw in a 240-unit square so highlights stay aligned at thumbnail sizes.
class EtherealOrbPainter extends CustomPainter {
  EtherealOrbPainter({
    required this.breath,
    required this.orbit,
    required this.hold,
    required this.flash,
  }) : super(repaint: Listenable.merge([breath, orbit, hold, flash]));

  const EtherealOrbPainter.preview()
    : breath = const AlwaysStoppedAnimation(0.65),
      orbit = const AlwaysStoppedAnimation(0.08),
      hold = const AlwaysStoppedAnimation(0),
      flash = const AlwaysStoppedAnimation(0);

  final Animation<double> breath;
  final Animation<double> orbit;
  final Animation<double> hold;
  final Animation<double> flash;

  @override
  void paint(Canvas canvas, Size size) {
    final scale = size.shortestSide / 240;
    if (scale <= 0) return;
    canvas.save();
    canvas.translate(size.width / 2, size.height / 2);
    canvas.scale(scale);
    _OrbScene(
      canvas,
      breath.value,
      orbit.value,
      hold.value,
      flash.value,
      miniature: size.shortestSide < 80,
    ).draw();
    canvas.restore();
  }

  @override
  bool shouldRepaint(EtherealOrbPainter old) =>
      old.orbit != orbit ||
      old.breath != breath ||
      old.hold != hold ||
      old.flash != flash;
}

class _OrbScene {
  _OrbScene(
    this.canvas,
    this.breath,
    double orbit,
    this.hold,
    this.flash, {
    required this.miniature,
  }) : phase = orbit * 2 * math.pi,
       heat = Curves.easeInOut.transform(hold);

  final Canvas canvas;
  final double phase, breath, hold, heat, flash;
  final bool miniature;
  static const _tau = 2 * math.pi;
  static const _center = Offset.zero;
  static const _edge = Rect.fromLTRB(-80, -80, 80, 80);
  static const _white = Color(0xFFFFFCFF);
  static const _clear = Colors.transparent;
  static const _tilt = -0.42;

  Color _tint(int cool, int hot) => Color.lerp(Color(cool), Color(hot), heat)!;

  late final ice = _tint(0xff79fff7, 0xfffff7b2);
  late final sky = _tint(0xff3bbafc, 0xffffaf4b);
  late final iris = _tint(0xff7251ff, 0xffff752d);
  late final violet = _tint(0xffb18aff, 0xffffcb69);
  late final rose = _tint(0xffff78dc, 0xffff8493);
  late final shell = _tint(0xff29136b, 0xff6b1c39);

  // Soft light is painted with bounded gradients rather than full-layer blurs.
  void _glow(Offset center, double radius, Color color, double opacity) {
    final bounds = Rect.fromCircle(center: center, radius: radius);
    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..shader = RadialGradient(
          colors: [
            color.withValues(alpha: opacity),
            color.withValues(alpha: opacity * .38),
            color.withValues(alpha: 0),
          ],
          stops: const [0, .42, 1],
        ).createShader(bounds),
    );
  }

  Paint _stroke(double width) => Paint()
    ..style = PaintingStyle.stroke
    ..strokeWidth = width
    ..strokeCap = StrokeCap.round;

  static final _star = Path()
    ..moveTo(0, -1)
    ..quadraticBezierTo(.05, -.09, .72, 0)
    ..quadraticBezierTo(.05, .09, 0, 1)
    ..quadraticBezierTo(-.05, .09, -.72, 0)
    ..quadraticBezierTo(-.05, -.09, 0, -1)
    ..close();

  void _glint(Offset p, double r, Color light) {
    if (r <= .001) return;
    _glow(p, r * 2.4, light, .45);
    canvas.save();
    canvas.translate(p.dx, p.dy);
    canvas.scale(r);
    canvas.drawPath(_star, Paint()..color = _white);
    canvas.restore();
  }

  void draw() {
    final body = .964 + .036 * breath - .035 * math.sin(hold * math.pi);
    final pulse = math.sin(math.pi * flash);
    _glow(_center, 119, iris, .43 + heat * .2);
    if (!miniature) _halo();
    canvas.save();
    canvas.scale(body + .045 * pulse);
    _orbit(front: false);
    _glass();
    canvas.save();
    canvas.clipPath(Path()..addOval(_edge));
    _glow(const Offset(-52, -49), 68, sky, .62);
    _glow(const Offset(42, 58), 57, rose, .66);
    _glow(const Offset(2, -3), 57, iris, .44);
    _glow(Offset(-20 + 7 * math.sin(phase), 62), 37, sky, .39);
    _glow(Offset(45, -38 + 5 * math.cos(phase)), 34, violet, .33);
    if (!miniature) _stars();
    _aurora();
    _heart();
    if (!miniature) _embers();
    _reflections();
    canvas.restore();
    _rim();
    _orbit(front: true);
    canvas.restore();

    if (!miniature) {
      _glint(Offset(-65, -65 + 2 * math.sin(phase)), 5.4 + 1.4 * breath, ice);
      _glint(const Offset(71, 55), 3.5 + breath, rose);
      if (hold > 0 && flash < 1) _progress();
      if (flash > 0 && flash < 1) _bloom();
    }
  }

  // Feathered light just beyond the glass. The outer specks follow the
  // same six-second loop as the two satellites without popping at its seam.
  void _halo() {
    const field = Rect.fromLTRB(-116, -116, 116, 116);
    canvas.drawCircle(
      _center,
      116,
      Paint()
        ..shader = RadialGradient(
          colors: [
            _clear,
            iris.withValues(alpha: .34 + .12 * breath),
            violet.withValues(alpha: .12),
            _clear,
          ],
          stops: const [.56, .68, .78, 1],
        ).createShader(field),
    );
    final paint = Paint();
    for (int i = 0; i < 40; i++) {
      final wave = math.cos(phase + 1.61 * i);
      final a = 2.39996323 * i + .026 * wave;
      final d = 87 + 26 * ((i * .37) % 1) + 1.5 * wave;
      final star = Offset(d * math.cos(a), d * math.sin(a));
      paint.color = (i.isEven ? ice : violet).withValues(
        alpha: .38 + .28 * wave,
      );
      canvas.drawCircle(star, .35 + .19 * (i % 3), paint);
    }
  }

  // Rising light fades at both ends of its path, even when held mid-cycle.
  void _embers() {
    final paint = Paint()..blendMode = BlendMode.plus;
    for (int i = 0; i < 12; i++) {
      final t = (phase / _tau * (1 + i % 2) + i * .618) % 1;
      final light = math.sin(math.pi * t);
      final x =
          (i.isEven ? 1 : -1) * (6 + (i % 5) * 4.5) +
          (5 + 2 * heat) * math.sin(_tau * t + i);
      final y = -6 - 60 * t;
      paint.color = (i % 3 == 0 ? rose : ice).withValues(alpha: light * .88);
      canvas.drawCircle(Offset(x, y), (.65 + .25 * (i % 4)) * light, paint);
    }
  }

  void _glass() {
    canvas.drawCircle(
      _center,
      80,
      Paint()
        ..shader = RadialGradient(
          center: const Alignment(.08, -.13),
          radius: .58,
          colors: [
            _tint(0xff1c1450, 0xff542241),
            _tint(0xff09082a, 0xff230f30),
            shell,
            iris,
          ],
          stops: const [0, .53, .81, 1],
        ).createShader(_edge),
    );
    canvas.drawCircle(
      _center,
      80,
      Paint()
        ..shader = SweepGradient(
          colors: [
            iris,
            rose,
            violet,
            iris,
            sky,
            ice,
            iris,
            rose,
            iris,
          ].map((c) => c.withValues(alpha: .32)).toList(),
        ).createShader(_edge),
    );
  }

  // Fixed sky positions keep the field continuous at the animation seam.
  static final _dust = List.generate(85, (i) {
    final a = 2.39996323 * i;
    final d = 75 * math.sqrt((i + .5) / 85);
    return Offset(d * math.cos(a), d * math.sin(a));
  }, growable: false);

  void _stars() {
    final paint = Paint();
    for (var i = 0; i < _dust.length; i++) {
      final wave = math.sin(phase * (i % 2 + 1) + i * 5);
      final p = _dust[i] + Offset(1.1 * wave, 1.8 * math.cos(phase + i));
      paint.color = (i % 3 == 0 ? ice : _white).withValues(
        alpha: .53 + .32 * wave,
      );
      canvas.drawCircle(p, .36 + .15 * (i % 4), paint);
    }
  }

  // Each ribbon is a fan of related cubic curves. Tangents move together,
  // giving the filaments the appearance of light refracted inside the shell.
  void _aurora() {
    final drift = 6 * math.sin(phase);
    for (int bank = 0; bank < 3; bank++) {
      canvas.save();
      canvas.rotate([-.32, 2.78, 3.26][bank] + .045 * math.sin(phase + bank));
      if (bank == 2) canvas.scale(.97, .81);
      final a = [ice, rose, sky][bank];
      final b = [iris, violet, ice][bank];
      final bounds = const Rect.fromLTRB(-84, -45, 84, 68);
      final strand = Paint()
        ..style = PaintingStyle.stroke
        ..blendMode = BlendMode.plus
        ..shader = LinearGradient(
          colors: [
            _clear,
            a.withValues(alpha: .45),
            b.withValues(alpha: .24),
            a.withValues(alpha: .32),
            _clear,
          ],
          stops: const [0, .15, .5, .8, 1],
        ).createShader(bounds);
      final n = miniature ? 4 : 15;
      for (int i = 0; i < n; i++) {
        final t = i / (n - 1);
        final bend = drift * math.sin(t * math.pi + bank);
        final path = Path()
          ..moveTo(-86, 1 - 30 * t)
          ..cubicTo(-62, 52 + 22 * t + bend, -19, 52 - 36 * t, 12, 29 - 14 * t)
          ..cubicTo(
            48,
            1 - 33 * t + drift,
            67,
            4 + 29 * t + bend,
            87,
            12 + 14 * t,
          );
        strand.strokeWidth = i == 0 ? 1.35 : .42 + .28 * t;
        canvas.drawPath(path, strand);
      }
      canvas.restore();
    }
  }

  // A glass flame folds around a floating pearl. The tip and inner folds
  // breathe out of phase to keep the silhouette fluid.
  void _heart() {
    final sway = 3.3 * math.sin(phase);
    final tip = -48 - 2 * breath + 1.4 * math.sin(2 * phase);
    final lift = 2 * math.cos(phase);
    canvas.save();
    canvas.translate(0, lift);
    canvas.scale(.96 + .045 * breath + .13 * heat);
    _glow(_center, 52, violet, .45);
    final flame = Path()
      ..moveTo(0, 32)
      ..cubicTo(-23, 31, -34, 9, -16, -13)
      ..cubicTo(-5, -27, 3 + sway, -30, 3 + sway, tip)
      ..cubicTo(20 + sway, -31, 6, -18, 17, -8)
      ..cubicTo(22, -3, 23, -11, 23, -15)
      ..cubicTo(37, 11, 22, 32, 0, 32)
      ..close();
    const bounds = Rect.fromLTRB(-30, -49, 30, 32);
    canvas.drawPath(
      flame,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            _white,
            ice,
            sky.withValues(alpha: .67),
            iris.withValues(alpha: .22),
            violet.withValues(alpha: .77),
            rose,
            _white,
          ],
          stops: const [0, .25, .4, .56, .76, .9, 1],
        ).createShader(bounds),
    );
    final fold = Path()
      ..moveTo(3 + sway, tip)
      ..cubicTo(12 + sway, -20, -27, -3, -9, 23)
      ..cubicTo(-2, 33, 15, 30, 22, 20)
      ..cubicTo(5, 46, -35, 26, -22, 0)
      ..cubicTo(-15, -17, 5 + sway, -25, 3 + sway, tip)
      ..close();
    canvas.drawPath(
      fold,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [_white, ice, sky.withValues(alpha: .12), violet, _white],
          stops: const [0, .28, .64, .88, 1],
        ).createShader(bounds),
    );
    canvas.drawPath(
      flame,
      _stroke(.85)
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [ice, _white, _clear, rose, _white],
          stops: const [0, .24, .54, .79, 1],
        ).createShader(bounds),
    );
    final tongue = Path()
      ..moveTo(4 + sway, -24)
      ..cubicTo(2, -10, 24, 7, 9, 20)
      ..cubicTo(4, 25, -3, 25, -9, 18)
      ..cubicTo(-18, 5, -1, -11, 4 + sway, -24)
      ..close();
    canvas.drawPath(
      tongue,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            ice.withValues(alpha: .28),
            _white,
            ice,
            rose.withValues(alpha: .65),
          ],
          stops: const [0, .57, .72, 1],
        ).createShader(tongue.getBounds()),
    );
    final pearl = Offset(0, 8 + lift * .4);
    _glow(pearl, 26 + 5 * breath, ice, .7);
    _glow(pearl, 14 + 3 * breath, _white, .95);
    _glint(pearl, 10 + breath * 2 + heat * 3, _white);
    canvas.restore();
  }

  void _reflections() {
    final highlight = Path()
      ..moveTo(-73, -16)
      ..cubicTo(-65, -65, -10, -87, 33, -64)
      ..cubicTo(2, -71, -38, -47, -51, -21)
      ..quadraticBezierTo(-73, 16, -73, -16);
    canvas.drawPath(
      highlight,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            _white.withValues(alpha: .54),
            ice.withValues(alpha: .07),
            _clear,
          ],
          stops: const [0, .47, .8],
        ).createShader(highlight.getBounds()),
    );
    canvas.drawCircle(
      _center,
      80,
      Paint()
        ..shader = RadialGradient(
          colors: [
            _clear,
            iris.withValues(alpha: .09),
            shell.withValues(alpha: .53),
            violet.withValues(alpha: .15),
            _white.withValues(alpha: .57),
          ],
          stops: const [.65, .81, .9, .973, 1],
        ).createShader(_edge),
    );
    canvas.save();
    canvas.rotate(.08 * math.sin(phase));
    for (var i = 0; i < 2; i++) {
      final c = i == 0 ? ice : rose;
      final crescent = Path()
        ..moveTo(-75, -8)
        ..cubicTo(-75, -44, -42, -76, -6, -75)
        ..cubicTo(-39, -70, -66, -51, -75, -8);
      canvas.drawPath(
        crescent,
        Paint()
          ..shader = LinearGradient(
            colors: [_clear, c, _white, c.withValues(alpha: 0)],
            stops: const [0, .22, .41, 1],
          ).createShader(crescent.getBounds()),
      );
      canvas.rotate(math.pi);
    }
    canvas.restore();
  }

  void _rim() {
    canvas.drawCircle(
      _center,
      79.7,
      _stroke(miniature ? 2.1 : 1.05)
        ..shader = SweepGradient(
          colors: [
            violet,
            rose,
            _white,
            violet,
            iris,
            sky,
            _white,
            ice,
            violet,
            iris,
            violet,
          ],
          stops: const [0, .11, .18, .25, .42, .52, .6, .69, .79, .91, 1],
        ).createShader(_edge),
    );
    if (miniature) return;
    canvas.drawCircle(
      _center,
      83,
      _stroke(.5)
        ..shader = SweepGradient(
          colors: [_clear, rose, _clear, _clear, ice, _clear, _clear],
          stops: const [0, .15, .29, .44, .63, .77, 1],
        ).createShader(_edge),
    );
    _glint(const Offset(-55, -56), 6 + 2 * breath, ice);
    _glint(const Offset(39, 65), 4 + 1.6 * math.sin(phase), rose);
  }

  // Draw the far half before the sphere and the near half afterwards.
  void _orbit({required bool front}) {
    canvas.save();
    canvas.rotate(_tilt + .055 * math.sin(phase));
    final height = 37 + 3 * math.cos(phase);
    final oval = Rect.fromCenter(
      center: _center,
      width: 218,
      height: height * 2,
    );
    final thread = _stroke(miniature ? 1.9 : .85)
      ..shader = LinearGradient(
        colors: [
          ice,
          _white,
          sky.withValues(alpha: .33),
          violet.withValues(alpha: .22),
          rose,
          _white,
        ],
        stops: const [0, .07, .28, .59, .92, 1],
      ).createShader(oval);
    canvas.drawArc(oval, front ? 0 : math.pi, math.pi, false, thread);
    if (!miniature) {
      final point = phase + 2.55;
      for (var i = 0; i < 2; i++) {
        final t = point + math.pi * i;
        if ((math.sin(t) >= 0) != front) continue;
        final c = i == 0 ? ice : rose;
        final p = Offset(109 * math.cos(t), height * math.sin(t));
        final tail = Paint()
          ..strokeCap = StrokeCap.round
          ..style = PaintingStyle.stroke;
        for (var j = 0; j < 10; j++) {
          tail.strokeWidth = 1.8 - .13 * j;
          tail.color = c.withValues(alpha: .66 - .06 * j);
          canvas.drawArc(oval, t - .046 * (j + 1), .047, false, tail);
        }
        _glow(p, 10, c, .88);
        canvas.drawCircle(p, 2.35, Paint()..color = _white);
      }
    }
    canvas.restore();
  }

  void _progress() {
    const bounds = Rect.fromLTRB(-94, -94, 94, 94);
    final angle = _tau * hold;
    final visibility =
        Curves.easeOut.transform((hold / .055).clamp(0.0, 1.0)) *
        (1 - Curves.easeInOut.transform(flash));
    canvas.drawCircle(
      _center,
      94,
      _stroke(1)..color = _white.withValues(alpha: .17 * hold * visibility),
    );
    canvas.drawArc(
      bounds,
      -math.pi / 2,
      angle,
      false,
      _stroke(2.1 * visibility)
        ..shader = SweepGradient(
          transform: const GradientRotation(-math.pi / 2),
          colors: [
            ice,
            violet,
            rose,
            _white,
            ice,
          ].map((color) => color.withValues(alpha: visibility)).toList(),
        ).createShader(bounds),
    );
    _glint(
      Offset(94 * math.sin(angle), -94 * math.cos(angle)),
      5.6 * visibility,
      _white,
    );
  }

  void _bloom() {
    final t = Curves.easeOutCubic.transform(flash);
    final light =
        (1 - flash) * Curves.easeOut.transform((flash * 7).clamp(0.0, 1.0));
    canvas.drawCircle(
      _center,
      78 + 39 * t,
      _stroke(2 - t)..color = ice.withValues(alpha: light * .72),
    );
    _glow(_center, 115, _white, .52 * light);
    final paint = Paint()..color = _white.withValues(alpha: light);
    for (int i = 0; i < 28; i++) {
      final a = i * _tau / 28;
      final d = 64 + t * (34 + 17 * math.sin(i * 11));
      canvas.drawCircle(Offset(d * math.cos(a), d * math.sin(a)), 1.1, paint);
    }
  }
}

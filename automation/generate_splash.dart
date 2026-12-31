import 'dart:io';
import 'dart:math' as math;

import 'package:image/image.dart' as img;

const _size = 1152;

img.Image _ring() {
  final file = File.fromUri(
    Platform.script.resolve('../viewer/android-chrome-512x512.png'),
  );
  final icon = img.decodePng(file.readAsBytesSync());
  if (icon == null || icon.width != 512 || icon.height != 512) {
    throw FormatException('Expected a 512 by 512 PNG at ${file.path}');
  }
  final side = (_size * .62).floor();
  final ring = img.copyResize(
    icon.convert(numChannels: 3),
    width: side,
    height: side,
    interpolation: img.Interpolation.cubic,
  );
  return img.compositeImage(
    img.Image(width: _size, height: _size),
    ring,
    center: true,
  );
}

void _outline(
  img.Image canvas,
  int x,
  int y,
  double size,
  img.Color ink,
  int width,
) {
  final w = size * .48;
  final h = size * .58;
  final points = <img.Point>[];
  for (var i = 0; i <= 30; i++) {
    final angle = math.pi * (1 + i / 30);
    points.add(
      img.Point(
        x + w * .92 * math.cos(angle),
        y + h * (-.31 + .11 * math.sin(angle)),
      ),
    );
  }
  for (var i = 1; i < 40; i++) {
    final t = i <= 20 ? i / 20 : (40 - i) / 20;
    points.add(
      img.Point(
        x + (i <= 20 ? w : -w) * (1 - math.pow(t, 1.3)),
        y + h * (.15 + .43 * t),
      ),
    );
  }
  img.drawPolygon(canvas, vertices: points, color: ink, thickness: width);
}

img.Image _shield() {
  // Draw at twice the output resolution for a smooth edge on thin gold lines.
  const side = _size * 2;
  const c = side ~/ 2;
  const size = side * .65;
  final canvas = img.Image(width: side, height: side);
  for (var i = 100; i > 0; i--) {
    final t = i / 100;
    final glow = (30 * math.exp(-math.pow((t - .75) / .19, 2))).round();
    img.fillCircle(
      canvas,
      x: c,
      y: c,
      radius: (side * .42 * t).round(),
      color: img.ColorRgb8(glow, (glow * .8).round(), (glow * .35).round()),
    );
  }
  for (var i = 0; i < 3; i++) {
    final radius = size * (.52 + i * .06);
    final ink = img.ColorRgba8(212, 168, 75, 35 - 10 * i);
    img.Point at(int degrees) {
      final angle = degrees * math.pi / 180;
      return img.Point(
        c + radius * math.cos(angle),
        c + radius * math.sin(angle),
      );
    }

    var previous = at(200);
    for (var degree = 201; degree <= 340; degree++) {
      final next = at(degree);
      img.drawLine(
        canvas,
        x1: previous.xi,
        y1: previous.yi,
        x2: next.xi,
        y2: next.yi,
        color: ink,
        thickness: 4 - i,
      );
      previous = next;
    }
  }
  _outline(canvas, c, c, size, img.ColorRgba8(212, 168, 75, 200), 5);
  _outline(
    canvas,
    c,
    c + (size * .01).floor(),
    size * .88,
    img.ColorRgba8(139, 105, 20, 60),
    2,
  );
  final gold = img.ColorRgba8(232, 195, 106, 220);
  final keyY = c - (size * .02).round();
  const w = size * .028;
  final top = keyY + size * .022;
  final bottom = top + size * .10;
  img.fillPolygon(
    canvas,
    color: gold,
    vertices: [
      img.Point(c - w, top),
      img.Point(c + w, top),
      img.Point(c + w / 2, bottom),
      img.Point(c - w / 2, bottom),
    ],
  );
  img.fillCircle(
    canvas,
    x: c,
    y: keyY,
    radius: (size * .055).round(),
    color: gold,
  );
  img.fillCircle(
    canvas,
    x: c,
    y: c - (size * .28).round(),
    radius: (size * .02).round(),
    color: img.ColorRgba8(255, 255, 255, 40),
  );
  return img.copyResize(
    canvas,
    width: _size,
    height: _size,
    interpolation: img.Interpolation.average,
  );
}

void main(List<String> args) {
  if (args.isEmpty ||
      args.length > 2 ||
      !{'shield', 'ring'}.contains(args.first)) {
    throw ArgumentError(
      'Usage: dart automation/generate_splash.dart shield|ring [output.png]',
    );
  }
  final image = args.first == 'ring' ? _ring() : _shield();
  final out = File(args.length == 2 ? args.last : 'assets/splash_icon.png');
  out.parent.createSync(recursive: true);
  out.writeAsBytesSync(img.encodePng(image));
  stdout.writeln('Saved ${out.path} (${image.width}x${image.height})');
}

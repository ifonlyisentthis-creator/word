import 'package:afterword/widgets/ethereal_orb.dart';
import 'package:afterword/widgets/soul_fire_button.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Widget render(
    VoidCallback confirm, {
    bool enabled = true,
    bool reduce = false,
  }) {
    return Directionality(
      textDirection: TextDirection.ltr,
      child: MediaQuery(
        data: MediaQueryData(disableAnimations: reduce),
        child: Center(
          child: SoulFireButton(enabled: enabled, onConfirmed: confirm),
        ),
      ),
    );
  }

  EtherealOrbPainter painter(WidgetTester tester) {
    final view = tester.widget<CustomPaint>(
      find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is EtherealOrbPainter,
      ),
    );
    return view.painter! as EtherealOrbPainter;
  }

  testWidgets('one uninterrupted hold emits exactly one check-in', (
    tester,
  ) async {
    var signals = 0;
    await tester.pumpWidget(
      render(() {
        signals++;
      }),
    );
    final gesture = await tester.startGesture(
      tester.getCenter(find.byType(SoulFireButton)),
    );
    await tester.pump(const Duration(milliseconds: 150));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 1850)),
    );
    await tester.pump(const Duration(milliseconds: 1850));
    expect(signals, 1);
    await tester.pump(const Duration(milliseconds: 900));
    await tester.pump(const Duration(milliseconds: 250));
    expect(painter(tester).hold.value, inExclusiveRange(0, 1));
    await tester.pump(const Duration(milliseconds: 300));
    await gesture.up();
    expect(signals, 1);
    expect(painter(tester).hold.value, 0);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('orb tracks a single finger and cancels an interrupted hold', (
    tester,
  ) async {
    var signals = 0;
    void confirm() {
      signals++;
    }

    await tester.pumpWidget(render(confirm));
    final center = tester.getCenter(find.byType(SoulFireButton));
    final first = await tester.startGesture(center);
    await tester.pump(const Duration(milliseconds: 150));
    await tester.pump(const Duration(milliseconds: 500));
    expect(painter(tester).hold.value, greaterThan(0));
    final second = await tester.startGesture(center, pointer: 42);
    await second.up();
    await tester.pump(const Duration(milliseconds: 400));
    expect(painter(tester).hold.value, greaterThan(.3));
    await first.moveBy(const Offset(14, 0));
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    await first.up();
    expect(signals, 0);
    expect(painter(tester).hold.value, 0);
    final next = await tester.startGesture(center);
    await tester.pump(const Duration(milliseconds: 160));
    await tester.pumpWidget(render(confirm, enabled: false));
    await tester.pump(const Duration(seconds: 2));
    await next.up();
    expect(signals, 0);
    expect(painter(tester).hold.value, 0);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('reduced motion stops idle motion and preserves hold timing', (
    tester,
  ) async {
    var signals = 0;
    await tester.pumpWidget(
      render(() {
        signals++;
      }, reduce: true),
    );
    final initial = painter(tester).orbit.value;
    await tester.pump(const Duration(milliseconds: 800));
    expect(painter(tester).orbit.value, initial);
    final gesture = await tester.startGesture(
      tester.getCenter(find.byType(SoulFireButton)),
    );
    await tester.pump(const Duration(milliseconds: 150));
    await tester.pump(const Duration(milliseconds: 400));
    expect(painter(tester).hold.value, inExclusiveRange(0, 1));
    await gesture.up();
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    expect(signals, 0);
    await tester.pumpWidget(const SizedBox());
  });
}

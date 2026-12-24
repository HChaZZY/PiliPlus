import 'package:PiliPlus/plugin/pl_player/utils/operating_rate.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('integer, decimal and rational video fps', () {
    for (final source in ['60', '59.94', '60000/1001']) {
      final rate = OperatingRate()..fps = parseVideoFps(source);
      expect(rate.update(2), 'operating_rate=120');
      expect(rate.update(3), 'operating_rate=180');
    }
    for (final source in [null, '', '0/0', '1/0', 'NaN', '0', '1/2/3']) {
      expect(parseVideoFps(source), isNull);
    }
  });

  test('source changes, duplicate rates and reset to normal playback', () {
    final rate = OperatingRate()..fps = 60;
    expect(rate.update(1), isNull);
    expect(rate.update(2), 'operating_rate=120');
    expect(rate.update(2), isNull);
    rate.fps = 30;
    expect(rate.update(2), 'operating_rate=60');
    rate.fps = null;
    expect(rate.update(2), '');
    rate.fps = 60;
    expect(rate.update(2), 'operating_rate=120');
    expect(rate.update(1), '');
    expect(rate.update(.5), isNull);
  });
}

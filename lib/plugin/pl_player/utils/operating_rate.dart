double? parseVideoFps(String? value) {
  if (value == null) return null;
  final parts = value.split('/');
  if (parts.length > 2) return null;
  final numerator = double.tryParse(parts.first);
  final denominator = parts.length == 1 ? 1.0 : double.tryParse(parts.last);
  if (numerator == null || denominator == null || denominator <= 0) return null;
  final fps = numerator / denominator;
  return fps > 0 && fps <= 1000 ? fps : null;
}

class OperatingRate {
  int _current = 0;
  double? fps;

  String? update(double speed) {
    final rate = speed > 1 && fps != null ? (fps! * speed).ceil() : 0;
    if (_current == rate) return null;
    _current = rate;
    return rate == 0 ? '' : 'operating_rate=$rate';
  }
}

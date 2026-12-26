/// One measured preview height for the current layout/content identity.
/// Stores no widget, controller, image bytes, file, or message reference.
class PreviewLayoutMemory {
  Object? _identity;
  double? _height;

  double heightFor(Object identity) {
    if (_identity != identity) {
      _identity = identity;
      _height = null;
    }
    return _height ?? 0;
  }

  void record(Object identity, double height) {
    if (_identity == identity && height.isFinite && height >= 0) {
      _height = height;
    }
  }
}

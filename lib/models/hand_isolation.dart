/// Controls which hand(s) of a grand staff are tracked and highlighted during practice.
enum HandIsolationMode {
  both('both', 'Both', 'Both Hands'),
  rightHand('right', 'RH', 'Right Hand'),
  leftHand('left', 'LH', 'Left Hand');

  final String id;
  final String shortLabel;
  final String label;

  const HandIsolationMode(this.id, this.shortLabel, this.label);

  HandIsolationMode get next {
    switch (this) {
      case HandIsolationMode.both:
        return HandIsolationMode.rightHand;
      case HandIsolationMode.rightHand:
        return HandIsolationMode.leftHand;
      case HandIsolationMode.leftHand:
        return HandIsolationMode.both;
    }
  }

  static HandIsolationMode fromId(String? raw) {
    for (final mode in values) {
      if (mode.id == raw) return mode;
    }
    return HandIsolationMode.both;
  }
}

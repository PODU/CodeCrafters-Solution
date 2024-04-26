class _Member {
  const _Member(this.score, this.name);
  final double score;
  final String name;
}

/// Members ordered by score, with ties broken by comparing the member bytes.
class SortedSet {
  // Two views of the same members: one to look up a score, one to keep the order.
  final Map<String, double> _scores = {};
  final List<_Member> _ordered = [];

  static int _compare(double score1, String name1, double score2, String name2) {
    final byScore = score1.compareTo(score2);
    return byScore != 0 ? byScore : name1.compareTo(name2);
  }

  /// Where (score, name) is, or would be inserted.
  int _position(double score, String name) {
    var low = 0;
    var high = _ordered.length;
    while (low < high) {
      final mid = (low + high) >> 1;
      final member = _ordered[mid];
      if (_compare(member.score, member.name, score, name) < 0) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    return low;
  }

  /// True when the member is new, false when only its score changed.
  bool add(String name, double score) {
    final previous = _scores[name];
    _scores[name] = score;
    if (previous != null) {
      _ordered.removeAt(_position(previous, name));
    }
    _ordered.insert(_position(score, name), _Member(score, name));
    return previous == null;
  }

  bool remove(String name) {
    final score = _scores.remove(name);
    if (score == null) {
      return false;
    }
    _ordered.removeAt(_position(score, name));
    return true;
  }

  double? score(String name) => _scores[name];

  /// Zero-based position, or null when the member isn't here.
  int? rank(String name) {
    final score = _scores[name];
    return score == null ? null : _position(score, name);
  }

  int get length => _scores.length;

  /// Names from position start to stop, both included.
  List<String> range(int start, int stop) => [
        for (var i = start; i <= stop && i < _ordered.length; i++) _ordered[i].name,
      ];

  Map<String, double> get scores => _scores;
}

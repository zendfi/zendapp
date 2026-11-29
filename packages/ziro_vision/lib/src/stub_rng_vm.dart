/// The VM-only half of `stub_reference.dart`: SplitMix64 with wrapping 64-bit ints, the
/// Box-Muller stream and the projection matrix. Kept apart because its 64-bit constants
/// can't be compiled to JavaScript; `portable_rng.dart` is the version that runs everywhere.
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'stub_reference.dart' show stubInputLen;

/// SplitMix64 (Steele, Lea, Flood 2014). All arithmetic is mod 2^64.
///
/// Uses Dart VM 64-bit wrapping ints; not valid on the web.
class SplitMix64 {
  SplitMix64(int seed) : _state = seed;

  int _state;

  /// Next 64-bit output, as a (possibly negative) Dart int holding the bits.
  int next() {
    _state = _state + 0x9E3779B97F4A7C15;
    var z = _state;
    z = (z ^ (z >>> 30)) * 0xBF58476D1CE4E5B9;
    z = (z ^ (z >>> 27)) * 0x94D049BB133111EB;
    return z ^ (z >>> 31);
  }

  /// Uniform double in [0, 1): top 53 bits × 2^-53.
  double nextDouble() => (next() >>> 11) * (1.0 / 9007199254740992.0);
}

/// Standard normal deviates by Box-Muller, both outputs used in order:
/// u1 = 1 - nextDouble() (in (0, 1]), u2 = nextDouble(),
/// r = sqrt(-2 ln u1), first = r cos(2π u2), second = r sin(2π u2).
class GaussianStream {
  GaussianStream(int seed) : _rng = SplitMix64(seed);

  final SplitMix64 _rng;
  double? _spare;

  double next() {
    final spare = _spare;
    if (spare != null) {
      _spare = null;
      return spare;
    }
    final u1 = 1.0 - _rng.nextDouble();
    final u2 = _rng.nextDouble();
    final r = math.sqrt(-2.0 * math.log(u1));
    final theta = 2.0 * math.pi * u2;
    _spare = r * math.sin(theta);
    return r * math.cos(theta);
  }
}

/// Projection matrix, row-major `rows × 1024`, each entry a Gaussian deviate
/// rounded to float32. Entry (i, j) is deviate number `i * 1024 + j`.
Float32List projectionMatrix(int seed, int rows) {
  final g = GaussianStream(seed);
  final m = Float32List(rows * stubInputLen);
  for (var k = 0; k < m.length; k++) {
    m[k] = g.next();
  }
  return m;
}


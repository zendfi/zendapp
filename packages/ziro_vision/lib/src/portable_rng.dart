/// SplitMix64 that gives the same bits on the Dart VM and on the web.
///
/// `stub_reference.dart`'s [SplitMix64] relies on the VM's wrapping 64-bit ints, which the
/// web doesn't have (numbers are doubles there). This keeps the state as two 32-bit halves and
/// multiplies through 16-bit limbs, so every intermediate stays below 2^53 and every bitwise
/// operation sees a value below 2^32. Tests check it against [SplitMix64] on the VM.
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'stub_reference.dart' show stubInputLen;

const int _two32 = 4294967296;
const int _mask16 = 0xFFFF;

class _U64 {
  const _U64(this.hi, this.lo);
  final int hi; // 0 <= hi < 2^32
  final int lo; // 0 <= lo < 2^32

  _U64 add(_U64 o) {
    var lo = this.lo + o.lo;
    var carry = 0;
    if (lo >= _two32) {
      lo -= _two32;
      carry = 1;
    }
    var hi = this.hi + o.hi + carry;
    if (hi >= _two32) hi -= _two32;
    return _U64(hi, lo);
  }

  _U64 xor(_U64 o) => _U64((hi ^ o.hi) & 0xFFFFFFFF, (lo ^ o.lo) & 0xFFFFFFFF);

  /// Logical shift right by [n], 0 < n < 32.
  _U64 shr(int n) => _U64(hi >>> n, ((lo >>> n) | ((hi << (32 - n)) & 0xFFFFFFFF)) & 0xFFFFFFFF);

  /// Product mod 2^64, through 16-bit limbs.
  _U64 mul(_U64 o) {
    final a = [lo & _mask16, lo >>> 16, hi & _mask16, hi >>> 16];
    final b = [o.lo & _mask16, o.lo >>> 16, o.hi & _mask16, o.hi >>> 16];
    final c = List<int>.filled(4, 0);
    for (var i = 0; i < 4; i++) {
      for (var j = 0; i + j < 4; j++) {
        c[i + j] += a[i] * b[j];
      }
    }
    final r = List<int>.filled(4, 0);
    var carry = 0;
    for (var k = 0; k < 4; k++) {
      final v = c[k] + carry;
      r[k] = v % 65536;
      carry = v ~/ 65536;
    }
    return _U64(r[3] * 65536 + r[2], r[1] * 65536 + r[0]);
  }
}

class PortableSplitMix64 {
  PortableSplitMix64(int seed) : _s = _U64(0, seed & 0xFFFFFFFF) {
    if (seed < 0 || seed >= _two32) throw ArgumentError.value(seed, 'seed', 'must fit in 32 bits');
  }

  _U64 _s;
  static const _gamma = _U64(0x9E3779B9, 0x7F4A7C15);
  static const _m1 = _U64(0xBF58476D, 0x1CE4E5B9);
  static const _m2 = _U64(0x94D049BB, 0x133111EB);

  ({int hi, int lo}) nextBits() {
    _s = _s.add(_gamma);
    var z = _s;
    z = z.xor(z.shr(30)).mul(_m1);
    z = z.xor(z.shr(27)).mul(_m2);
    z = z.xor(z.shr(31));
    return (hi: z.hi, lo: z.lo);
  }

  /// Uniform double in [0, 1): top 53 bits × 2^-53, as `SplitMix64.nextDouble`.
  double nextDouble() {
    final b = nextBits();
    final top53 = b.hi * 2097152 + (b.lo >>> 11); // hi << 21 | lo >>> 11
    return top53 * (1.0 / 9007199254740992.0);
  }
}

/// `stub_reference.projectionMatrix`, valid on every platform.
Float32List portableProjectionMatrix(int seed, int rows) {
  final rng = PortableSplitMix64(seed);
  final m = Float32List(rows * stubInputLen);
  double? spare;
  for (var k = 0; k < m.length; k++) {
    if (spare != null) {
      m[k] = spare;
      spare = null;
      continue;
    }
    final u1 = 1.0 - rng.nextDouble();
    final u2 = rng.nextDouble();
    final r = math.sqrt(-2.0 * math.log(u1));
    final theta = 2.0 * math.pi * u2;
    spare = r * math.sin(theta);
    m[k] = r * math.cos(theta);
  }
  return m;
}

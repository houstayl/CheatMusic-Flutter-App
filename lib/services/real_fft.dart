import 'dart:math' as math;
import 'dart:typed_data';

/// High-performance reusable 4096-point real-input FFT with precomputed Hann
/// window, bit-reversal permutation, and twiddle-factor LUTs.
///
/// Packs the 4096 real samples into a 2048-point complex FFT and unpacks the
/// Hermitian-symmetric spectrum into bins `0..2048`, cutting FFT work roughly in
/// half compared to a naive 4096-point complex FFT with zero per-frame
/// trigonometric calls or floating-point recurrence drift.
class RealFft4096 {
  static const int size = 4096;
  static const int halfSize = size ~/ 2; // 2048

  static final Float64List hannWindow = _buildHannWindow();
  static final Int32List _bitRevHalf = _buildBitRev(halfSize);
  static final Float64List _twStageRe = _buildStageTwiddles(halfSize, isCos: true);
  static final Float64List _twStageIm = _buildStageTwiddles(halfSize, isCos: false);
  static final Float64List _unpackCos = _buildUnpackTwiddles(isCos: true);
  static final Float64List _unpackSin = _buildUnpackTwiddles(isCos: false);

  final Float64List _zRe = Float64List(halfSize);
  final Float64List _zIm = Float64List(halfSize);

  static Float64List _buildHannWindow() {
    final w = Float64List(size);
    const factor = 2.0 * math.pi / (size - 1);
    for (var i = 0; i < size; i++) {
      w[i] = 0.5 * (1.0 - math.cos(factor * i));
    }
    return w;
  }

  static Int32List _buildBitRev(int n) {
    final rev = Int32List(n);
    final bits = (math.log(n) / math.ln2).round();
    for (var i = 0; i < n; i++) {
      var r = 0;
      var x = i;
      for (var b = 0; b < bits; b++) {
        r = (r << 1) | (x & 1);
        x >>= 1;
      }
      rev[i] = r;
    }
    return rev;
  }

  /// Flattened per-stage twiddle table of length `n - 1`:
  /// stage with `halfLen = 1, 2, 4, ..., n/2` starts at offset `halfLen - 1`.
  static Float64List _buildStageTwiddles(int n, {required bool isCos}) {
    final table = Float64List(n);
    for (var len = 2; len <= n; len <<= 1) {
      final halfLen = len >> 1;
      final base = halfLen - 1;
      final angleStep = -2.0 * math.pi / len;
      for (var j = 0; j < halfLen; j++) {
        final a = angleStep * j;
        table[base + j] = isCos ? math.cos(a) : math.sin(a);
      }
    }
    return table;
  }

  static Float64List _buildUnpackTwiddles({required bool isCos}) {
    final table = Float64List(halfSize ~/ 2 + 1);
    const angleStep = -2.0 * math.pi / size;
    for (var k = 0; k < table.length; k++) {
      final a = angleStep * k;
      table[k] = isCos ? math.cos(a) : math.sin(a);
    }
    return table;
  }

  /// Compute the forward real FFT of [input] (length >= 4096) and write bins
  /// `0..2048` into [outRe] and [outIm] (each of length >= 2049, or >= 2048
  /// when Nyquist bin 2048 is not needed).
  void transform(Float64List input, Float64List outRe, Float64List outIm) {
    final zRe = _zRe;
    final zIm = _zIm;
    final bitRev = _bitRevHalf;

    // 1. Pack x[2m] + i*x[2m+1] directly in bit-reversed order.
    for (var m = 0; m < halfSize; m++) {
      final r = bitRev[m];
      final idx = m << 1;
      zRe[r] = input[idx];
      zIm[r] = input[idx + 1];
    }

    // 2. 2048-point radix-2 DIF/DIT butterfly with precomputed twiddles.
    final twRe = _twStageRe;
    final twIm = _twStageIm;
    for (var len = 2; len <= halfSize; len <<= 1) {
      final halfLen = len >> 1;
      final twBase = halfLen - 1;
      for (var i = 0; i < halfSize; i += len) {
        for (var j = 0; j < halfLen; j++) {
          final wRe = twRe[twBase + j];
          final wIm = twIm[twBase + j];
          final p = i + j;
          final q = p + halfLen;
          final uRe = zRe[p];
          final uIm = zIm[p];
          final vRe = zRe[q] * wRe - zIm[q] * wIm;
          final vIm = zRe[q] * wIm + zIm[q] * wRe;
          zRe[p] = uRe + vRe;
          zIm[p] = uIm + vIm;
          zRe[q] = uRe - vRe;
          zIm[q] = uIm - vIm;
        }
      }
    }

    // 3. Unpack 2048-point complex spectrum into 4096-point real spectrum bins 0..2048.
    final z0Re = zRe[0];
    final z0Im = zIm[0];
    outRe[0] = z0Re + z0Im;
    outIm[0] = 0.0;
    if (outRe.length > halfSize && outIm.length > halfSize) {
      outRe[halfSize] = z0Re - z0Im;
      outIm[halfSize] = 0.0;
    }

    const quarter = halfSize >> 1; // 1024
    final uCos = _unpackCos;
    final uSin = _unpackSin;
    for (var k = 1; k < quarter; k++) {
      final mk = halfSize - k;
      final aRe = zRe[k];
      final aIm = zIm[k];
      final bRe = zRe[mk];
      final bIm = -zIm[mk];

      final evenRe = 0.5 * (aRe + bRe);
      final evenIm = 0.5 * (aIm + bIm);
      final diffRe = 0.5 * (aRe - bRe);
      final diffIm = 0.5 * (aIm - bIm);
      // odd = -i * (diffRe + i*diffIm) = diffIm - i*diffRe
      final oddRe = diffIm;
      final oddIm = -diffRe;

      final wRe = uCos[k];
      final wIm = uSin[k];
      final tRe = oddRe * wRe - oddIm * wIm;
      final tIm = oddRe * wIm + oddIm * wRe;

      outRe[k] = evenRe + tRe;
      outIm[k] = evenIm + tIm;
      outRe[mk] = evenRe - tRe;
      outIm[mk] = -(evenIm - tIm);
    }

    // Quarter-point bin k = 1024: W_4096^1024 = -i
    final qRe = zRe[quarter];
    final qIm = zIm[quarter];
    outRe[quarter] = qRe;
    outIm[quarter] = -qIm;
  }
}

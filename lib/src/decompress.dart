/// The Snappy block decompressor.
library;

import 'dart:typed_data';

import 'package:blit/convert.dart';

import 'format.dart';
import 'varint.dart';

/// Reads the uncompressed length from the header of a Snappy block stream.
///
/// The whole stream is not validated; use [decompressBlock] for that.
int uncompressedLengthFrom(Uint8List source) {
  final (value, _) = readVarint(source, 0);
  return value;
}

/// Decodes [source] into a newly allocated [Uint8List].
Uint8List decompressBlock(
  Uint8List source, {
  int? expectedLength,
  int? maxOutputLength,
}) {
  final (expected, headerLength) = readVarint(source, 0);
  checkBlockLength(expected, expectedLength, maxOutputLength);
  final buffer = Uint8List(expected + outputSlop);
  decodeBlock(source, headerLength, buffer, expected, outputSlop);
  return Uint8List.sublistView(buffer, 0, expected);
}

/// Decodes [source] into [destination], which must hold at least the declared
/// uncompressed length.
///
/// Exactly the declared number of bytes is written; spare capacity in
/// [destination] is never touched. Returns the number of bytes written (the
/// declared uncompressed length).
int decompressBlockInto(
  Uint8List source,
  Uint8List destination, {
  int? expectedLength,
}) {
  final (expected, headerLength) = readVarint(source, 0);
  checkBlockLength(expected, expectedLength, null);
  if (destination.length < expected) {
    throw ArgumentError.value(
      destination.length,
      'destination.length',
      'must be at least the uncompressed length ($expected)',
    );
  }
  decodeBlock(source, headerLength, destination, expected, 0);
  return expected;
}

/// Decodes the tag stream in [source] starting at [offset] into
/// `destination[0, outputLength)`.
///
/// [overCopy] spare bytes at the end of [destination] may be over-written by
/// the copy fast paths; [destination] must be at least `outputLength +
/// overCopy` long.
int decodeBlock(
  Uint8List source,
  int offset,
  Uint8List destination,
  int outputLength,
  int overCopy,
) => _decodeBlockAt(source, offset, destination, outputLength, overCopy);

/// Decodes into `destination[destinationOffset, destinationOffset+outputLength)`.
///
/// [overCopy] spare bytes after that region may be over-written, so the
/// destination must have room for `outputLength + overCopy` bytes starting at
/// [destinationOffset]. This lets the framing decoder write every chunk
/// straight into the final buffer instead of decoding into a scratch buffer and
/// copying.
int decodeBlockInto(
  Uint8List source,
  int sourceOffset,
  Uint8List destination,
  int destinationOffset,
  int outputLength,
  int overCopy,
) => _decodeBlockAt(
  source,
  sourceOffset,
  destinationOffset == 0
      ? destination
      : Uint8List.sublistView(destination, destinationOffset),
  outputLength,
  overCopy,
);

int _decodeBlockAt(
  Uint8List source,
  int offset,
  Uint8List destination,
  int outputLength,
  int overCopy,
) {
  final int sourceLength = source.length;
  final int writeLimit = outputLength + overCopy;
  final ByteData sourceData = ByteData.sublistView(source);
  final ByteData destinationData = ByteData.sublistView(destination);
  var ip = offset;
  var op = 0;

  while (ip < sourceLength) {
    final int tag = source[ip++];
    final int tagType = tag & 0x03;

    if (tagType == 0) {
      // Literal.
      final int encoded = tag >> 2;
      var length = encoded + 1;
      if (encoded >= 60) {
        final int lengthBytes = encoded - 59; // 1..4
        if (ip + lengthBytes > sourceLength) {
          throw const FormatException(
            'snappy: truncated literal length in tag',
          );
        }
        var value = 0;
        for (var i = 0; i < lengthBytes; i++) {
          // Multiplication instead of `<<`: Dart web integers are doubles and
          // a 32-bit shift would drop the high length bits.
          value += source[ip + i] * (1 << (i << 3));
        }
        length = value + 1;
        ip += lengthBytes;
      }
      final int end = op + length;
      if (end > outputLength) {
        throw const FormatException('snappy: literal overruns the output');
      }
      if (ip + length > sourceLength) {
        throw const FormatException('snappy: truncated literal');
      }
      if (length <= 4 && ip + 4 <= sourceLength && op + 4 <= writeLimit) {
        // Most literals in real data are 1-3 bytes; one 32-bit store is
        // cheaper than a range copy.
        destinationData.setUint32(
          op,
          sourceData.getUint32(ip, Endian.little),
          Endian.little,
        );
      } else {
        destination.setRange(op, end, source, ip);
      }
      op = end;
      ip += length;
      continue;
    }

    // Copy.
    final int length;
    final int copyOffset;
    if (tagType == 1) {
      length = 4 + ((tag >> 2) & 0x07);
      if (ip >= sourceLength) {
        throw const FormatException('snappy: truncated copy offset');
      }
      copyOffset = ((tag >> 5) << 8) | source[ip];
      ip += 1;
    } else if (tagType == 2) {
      length = 1 + (tag >> 2);
      if (ip + 2 > sourceLength) {
        throw const FormatException('snappy: truncated copy offset');
      }
      copyOffset = source[ip] | (source[ip + 1] << 8);
      ip += 2;
    } else {
      length = 1 + (tag >> 2);
      if (ip + 4 > sourceLength) {
        throw const FormatException('snappy: truncated copy offset');
      }
      copyOffset =
          source[ip] +
          (source[ip + 1] << 8) +
          (source[ip + 2] << 16) +
          source[ip + 3] * 0x1000000;
      ip += 4;
    }
    if (copyOffset == 0 || copyOffset > op) {
      throw const FormatException(
        'snappy: copy references data before the start of the output',
      );
    }
    final int end = op + length;
    if (end > outputLength) {
      throw const FormatException('snappy: copy overruns the output');
    }

    // Fast paths for the tag shapes that dominate real streams: offsets of at
    // least 8 are copied in 8-byte granules, offsets of 4..7 in 4-byte ones.
    // Both may write past the logical end, hence [writeLimit].
    if (copyOffset >= 8) {
      if (length <= 16 && op + 16 <= writeLimit) {
        final int from = op - copyOffset;
        destinationData.setUint32(
          op,
          destinationData.getUint32(from, Endian.little),
          Endian.little,
        );
        destinationData.setUint32(
          op + 4,
          destinationData.getUint32(from + 4, Endian.little),
          Endian.little,
        );
        if (length > 8) {
          destinationData.setUint32(
            op + 8,
            destinationData.getUint32(from + 8, Endian.little),
            Endian.little,
          );
          destinationData.setUint32(
            op + 12,
            destinationData.getUint32(from + 12, Endian.little),
            Endian.little,
          );
        }
        op = end;
        continue;
      }
      copyFromOutput(destination, op, copyOffset, length);
      op = end;
      continue;
    }
    if (copyOffset >= 4) {
      if (length <= 8 && op + 8 <= writeLimit) {
        final int from = op - copyOffset;
        destinationData.setUint32(
          op,
          destinationData.getUint32(from, Endian.little),
          Endian.little,
        );
        destinationData.setUint32(
          op + 4,
          destinationData.getUint32(from + 4, Endian.little),
          Endian.little,
        );
        op = end;
        continue;
      }
      copyFromOutput(destination, op, copyOffset, length);
      op = end;
      continue;
    }
    if (copyOffset == 1) {
      destination.fillRange(op, end, destination[op - 1]);
      op = end;
      continue;
    }
    copyFromOutput(destination, op, copyOffset, length);
    op = end;
  }

  if (op != outputLength) {
    throw FormatException(
      'snappy: stream declares $outputLength bytes but produced $op',
    );
  }
  return op;
}

/// Copies [length] bytes from [offset] bytes before [op] to [op] in [output].
///
/// This is the LZ77 copy. When the source and destination do not overlap, one
/// `setRange` (a memmove intrinsic) beats any word-by-word loop by a wide
/// margin. When they do overlap (run-length encoding), the copy seeds the
/// pattern and then doubles it; every individual move is non-overlapping, so
/// each one is still a plain memmove.
void copyFromOutput(Uint8List output, int op, int offset, int length) {
  final int source = op - offset;
  if (offset >= length) {
    output.setRange(op, op + length, output, source);
    return;
  }
  var written = offset;
  output.setRange(op, op + written, output, source);
  while (written < length) {
    final int chunk = written < length - written ? written : length - written;
    output.setRange(op + written, op + written + chunk, output, op);
    written += chunk;
  }
}

void checkBlockLength(int length, int? expected, int? maximum) {
  final limit = decodeLimit(expected, maximum);
  checkDecodedLength(length, expected);
  if (limit != null && length > limit) {
    throw const FormatException('Snappy output exceeds the configured limit');
  }
}

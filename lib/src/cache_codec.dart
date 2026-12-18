/// Compact binary codec for cached [ApiSymbol] packages.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'cache.dart';
import 'model.dart';
import 'packages.dart';

/// Magic bytes identifying a binary `dlens` package cache file (`DLNS`).
const _magicBytes = [0x44, 0x4C, 0x4E, 0x53];

/// Binary cache payload codec version.
const cacheCodecVersion = 1;

const _flagDeprecated = 0x01;
const _flagDoc = 0x02;
const _flagConditions = 0x04;
const _flagMembers = 0x08;
const _flagSupertypes = 0x10;
const _flagReferences = 0x20;
const _flagImportedPackages = 0x40;
const _flagPrefixedTargets = 0x80;

/// Encodes [symbols] and freshness metadata for [package] into a compact
/// binary payload with an interned shared string pool and split metadata
/// (Section B) / heavy details (Section C) layout.
Uint8List encodePackageCache({
  required String package,
  required String libPath,
  required String stamp,
  required Map<String, String> reexportedStamps,
  required List<ApiSymbol> symbols,
}) {
  final pool = <String>[];
  final poolIndex = <String, int>{};

  int intern(String value) {
    final existing = poolIndex[value];
    if (existing != null) {
      return existing;
    }
    final id = pool.length;
    pool.add(value);
    poolIndex[value] = id;
    return id;
  }

  final secB = _BinaryWriter(symbols.length * 40 + 64)
    ..writeUint(symbols.length);
  final secC = _BinaryWriter(symbols.length * 64 + 64);

  for (final symbol in symbols) {
    var flags = 0;
    if (symbol.deprecated != null) {
      flags |= _flagDeprecated;
    }
    if (symbol.doc != null) {
      flags |= _flagDoc;
    }
    if (symbol.conditions.isNotEmpty) {
      flags |= _flagConditions;
    }
    if (symbol.members.isNotEmpty) {
      flags |= _flagMembers;
    }
    if (symbol.supertypes.isNotEmpty) {
      flags |= _flagSupertypes;
    }
    if (symbol.references.isNotEmpty) {
      flags |= _flagReferences;
    }
    if (symbol.importedPackages.isNotEmpty) {
      flags |= _flagImportedPackages;
    }
    if (symbol.prefixedTargets.isNotEmpty) {
      flags |= _flagPrefixedTargets;
    }

    // Section B: core metadata always decoded for L0 map / tree / matching.
    secB
      ..writeByte(flags)
      ..writeString(symbol.name)
      ..writeUint(intern(symbol.kind))
      ..writeUint(intern(symbol.package))
      ..writeUint(intern(symbol.path))
      ..writeUint(symbol.line)
      ..writeUint(symbol.entries.length);
    for (final entry in symbol.entries) {
      secB.writeUint(intern(entry));
    }
    if (symbol.deprecated != null) {
      secB.writeUint(intern(symbol.deprecated!));
    }
    if (symbol.conditions.isNotEmpty) {
      secB.writeUint(symbol.conditions.length);
      for (final cond in symbol.conditions) {
        secB.writeUint(intern(cond));
      }
    }
    if (symbol.supertypes.isNotEmpty) {
      secB.writeUint(symbol.supertypes.length);
      for (final sup in symbol.supertypes) {
        secB.writeUint(intern(sup));
      }
    }
    if (symbol.importedPackages.isNotEmpty) {
      secB.writeUint(symbol.importedPackages.length);
      for (final pkg in symbol.importedPackages) {
        secB.writeUint(intern(pkg));
      }
    }
    if (symbol.prefixedTargets.isNotEmpty) {
      secB.writeUint(symbol.prefixedTargets.length);
      for (final item in symbol.prefixedTargets.entries) {
        secB
          ..writeUint(intern(item.key))
          ..writeUint(intern(item.value));
      }
    }

    // Section C: heavy signatures/members/references skipped when not needed.
    secC.writeString(symbol.header);
    if (symbol.doc != null) {
      secC.writeString(symbol.doc!);
    }
    if (symbol.members.isNotEmpty) {
      secC.writeUint(symbol.members.length);
      for (final member in symbol.members) {
        secC.writeString(member);
      }
    }
    if (symbol.references.isNotEmpty) {
      secC.writeUint(symbol.references.length);
      for (final ref in symbol.references) {
        secC.writeUint(intern(ref));
      }
    }
  }

  final out = _BinaryWriter(
    128 + pool.length * 24 + secB.length + secC.length,
  );
  for (final b in _magicBytes) {
    out.writeByte(b);
  }
  out
    ..writeUint(cacheCodecVersion)
    ..writeString(package)
    ..writeString(libPath)
    ..writeString(stamp)
    ..writeUint(reexportedStamps.length);
  for (final item in reexportedStamps.entries) {
    out
      ..writeString(item.key)
      ..writeString(item.value);
  }
  out.writeUint(pool.length);
  for (final s in pool) {
    out.writeString(s);
  }
  out
    ..writeUint(secB.length)
    ..writeUint(secC.length)
    ..writeBytes(secB.view)
    ..writeBytes(secC.view);
  return out.takeBytes();
}

/// Decodes a binary package cache buffer if its header and freshness stamps
/// match [expectedPackage], [expectedLibPath], [expectedStamp], and
/// [allPackages]. Returns `null` on stale stamps or malformed payloads.
///
/// When [includeDetails] is `false`, skips Section C decoding altogether and
/// populates empty `header` / `members` / `references` / `null` `doc`.
CachedPackage? decodePackageCache(
  Uint8List bytes, {
  required String expectedPackage,
  required String expectedLibPath,
  required String expectedStamp,
  required Map<String, ResolvedPackage> allPackages,
  required String Function(ResolvedPackage pkg) stampOf,
  bool includeDetails = true,
}) {
  try {
    final reader = _BinaryReader(bytes);
    for (final magicByte in _magicBytes) {
      if (reader.readByte() != magicByte) {
        return null;
      }
    }
    if (reader.readUint() != cacheCodecVersion) {
      return null;
    }
    if (reader.readString() != expectedPackage ||
        reader.readString() != expectedLibPath ||
        reader.readString() != expectedStamp) {
      return null;
    }

    final reexportCount = reader.readUint();
    reader.checkCount(reexportCount);
    final reexported = <String>{};
    for (var i = 0; i < reexportCount; i++) {
      final pkgName = reader.readString();
      final pkgStamp = reader.readString();
      final targetPkg = allPackages[pkgName];
      if (targetPkg == null || pkgStamp != stampOf(targetPkg)) {
        return null;
      }
      reexported.add(pkgName);
    }

    final poolCount = reader.readUint();
    reader.checkCount(poolCount);
    final pool = List<String>.generate(
      poolCount,
      (_) => reader.readString(),
      growable: false,
    );

    final secBLen = reader.readUint();
    final secCLen = reader.readUint();
    if (secBLen < 0 ||
        secCLen < 0 ||
        secBLen > reader.remaining ||
        secCLen != reader.remaining - secBLen) {
      throw const FormatException('cache: section length mismatch');
    }
    final secBStart = reader.position;
    final secBEnd = secBStart + secBLen;
    final secBReader = _BinaryReader(
      Uint8List.sublistView(bytes, secBStart, secBEnd),
    );

    final symbolCount = secBReader.readUint();
    secBReader.checkCount(symbolCount);
    if (!includeDetails) {
      final symbols = List<ApiSymbol>.generate(
        symbolCount,
        (_) => _readCoreSymbol(secBReader, pool).build(),
        growable: false,
      );
      if (secBReader.remaining != 0) {
        throw const FormatException('cache: section B end mismatch');
      }
      return CachedPackage(symbols: symbols, reexportedPackages: reexported);
    }

    final cores = List<_DecodedCore>.generate(
      symbolCount,
      (_) => _readCoreSymbol(secBReader, pool),
      growable: false,
    );
    if (secBReader.remaining != 0) {
      throw const FormatException('cache: section B end mismatch');
    }
    final secCReader = _BinaryReader(
      Uint8List.sublistView(bytes, secBEnd, bytes.length),
    );
    final symbols = List<ApiSymbol>.generate(
      symbolCount,
      (i) {
        final core = cores[i];
        final flags = core.flags;
        final header = secCReader.readString();
        final doc = (flags & _flagDoc) != 0 ? secCReader.readString() : null;
        final List<String> members;
        if ((flags & _flagMembers) != 0) {
          final memberCount = secCReader.readUint();
          secCReader.checkCount(memberCount);
          members = memberCount == 0
              ? const []
              : List<String>.generate(
                  memberCount,
                  (_) => secCReader.readString(),
                  growable: false,
                );
        } else {
          members = const [];
        }
        final references = (flags & _flagReferences) != 0
            ? secCReader.readPooledList(pool)
            : const <String>[];
        return core.build(
          header: header,
          doc: doc,
          members: members,
          references: references,
        );
      },
      growable: false,
    );
    if (secCReader.remaining != 0) {
      throw const FormatException('cache: trailing bytes');
    }
    return CachedPackage(symbols: symbols, reexportedPackages: reexported);
  } on FormatException {
    return null;
  }
}

_DecodedCore _readCoreSymbol(_BinaryReader reader, List<String> pool) {
  final flags = reader.readByte();
  final name = reader.readString();
  final kind = reader.readPooled(pool);
  final package = reader.readPooled(pool);
  final path = reader.readPooled(pool);
  final line = reader.readUint();
  final entries = reader.readPooledList(pool);
  if (entries.isEmpty) {
    throw const FormatException('cache: empty entries');
  }
  final deprecated = (flags & _flagDeprecated) != 0
      ? reader.readPooled(pool)
      : null;
  final conditions = (flags & _flagConditions) != 0
      ? reader.readPooledList(pool)
      : const <String>[];
  final supertypes = (flags & _flagSupertypes) != 0
      ? reader.readPooledList(pool)
      : const <String>[];
  final importedPackages = (flags & _flagImportedPackages) != 0
      ? reader.readPooledList(pool)
      : const <String>[];
  final Map<String, String> prefixedTargets;
  if ((flags & _flagPrefixedTargets) != 0) {
    final pairCount = reader.readUint();
    reader.checkCount(pairCount);
    prefixedTargets = <String, String>{
      for (var i = 0; i < pairCount; i++)
        reader.readPooled(pool): reader.readPooled(pool),
    };
  } else {
    prefixedTargets = const {};
  }
  return _DecodedCore(
    flags: flags,
    name: name,
    kind: kind,
    package: package,
    path: path,
    line: line,
    entries: entries,
    deprecated: deprecated,
    conditions: conditions,
    supertypes: supertypes,
    importedPackages: importedPackages,
    prefixedTargets: prefixedTargets,
  );
}

final class _DecodedCore {
  const _DecodedCore({
    required this.flags,
    required this.name,
    required this.kind,
    required this.package,
    required this.path,
    required this.line,
    required this.entries,
    required this.deprecated,
    required this.conditions,
    required this.supertypes,
    required this.importedPackages,
    required this.prefixedTargets,
  });

  final int flags;
  final String name;
  final String kind;
  final String package;
  final String path;
  final int line;
  final List<String> entries;
  final String? deprecated;
  final List<String> conditions;
  final List<String> supertypes;
  final List<String> importedPackages;
  final Map<String, String> prefixedTargets;

  ApiSymbol build({
    String header = '',
    List<String> members = const [],
    List<String> references = const [],
    String? doc,
  }) => ApiSymbol(
    name: name,
    kind: kind,
    package: package,
    entries: entries,
    path: path,
    line: line,
    header: header,
    members: members,
    supertypes: supertypes,
    references: references,
    importedPackages: importedPackages,
    prefixedTargets: prefixedTargets,
    conditions: conditions,
    doc: doc,
    deprecated: deprecated,
  );
}

final class _BinaryWriter {
  _BinaryWriter([int initialCapacity = 4096])
    : _buf = Uint8List(initialCapacity);

  Uint8List _buf;
  var _len = 0;

  int get length => _len;

  Uint8List get view => Uint8List.sublistView(_buf, 0, _len);

  Uint8List takeBytes() => Uint8List.fromList(view);

  void _ensure(int extra) {
    final needed = _len + extra;
    if (needed <= _buf.length) {
      return;
    }
    var nextCap = _buf.length * 2;
    while (nextCap < needed) {
      nextCap *= 2;
    }
    _buf = Uint8List(nextCap)..setRange(0, _len, _buf);
  }

  void writeByte(int value) {
    _ensure(1);
    _buf[_len++] = value & 0xff;
  }

  void writeBytes(Uint8List bytes) {
    _ensure(bytes.length);
    _buf.setRange(_len, _len + bytes.length, bytes);
    _len += bytes.length;
  }

  void writeUint(int value) {
    if (value < 0 || value > 0x1fffffffffffff) {
      throw RangeError.range(value, 0, 0x1fffffffffffff, 'value');
    }
    var v = value;
    _ensure(10);
    while (v >= 0x80) {
      _buf[_len++] = (v & 0x7f) | 0x80;
      v >>>= 7;
    }
    _buf[_len++] = v;
  }

  void writeString(String value) {
    final charLen = value.length;
    if (charLen == 0) {
      writeUint(0);
      return;
    }
    if (charLen <= 0x7fff) {
      final lenBytes = charLen < 0x80 ? 1 : (charLen < 0x4000 ? 2 : 3);
      _ensure(lenBytes + charLen);
      final start = _len;
      writeUint(charLen);
      var isAscii = true;
      for (var i = 0; i < charLen; i++) {
        final cu = value.codeUnitAt(i);
        if (cu > 0x7f) {
          isAscii = false;
          break;
        }
        _buf[_len++] = cu;
      }
      if (isAscii) {
        return;
      }
      _len = start;
    }
    final encoded = utf8.encode(value);
    writeUint(encoded.length);
    writeBytes(encoded);
  }
}

final class _BinaryReader {
  _BinaryReader(this._bytes);

  final Uint8List _bytes;
  var _pos = 0;

  int get position => _pos;

  int get remaining => _bytes.length - _pos;

  void checkCount(int count) {
    if (count < 0 || count > _bytes.length - _pos) {
      throw const FormatException('cache: count exceeds remaining bytes');
    }
  }

  int readByte() {
    if (_pos >= _bytes.length) {
      throw const FormatException('cache: unexpected EOF');
    }
    return _bytes[_pos++];
  }

  int readUint() {
    var result = 0;
    var shift = 0;
    while (true) {
      if (_pos >= _bytes.length) {
        throw const FormatException('cache: truncated varint');
      }
      final byte = _bytes[_pos++];
      if (shift >= 49 && byte > 0x0f) {
        throw const FormatException('cache: varint overflow');
      }
      result |= (byte & 0x7f) << shift;
      if ((byte & 0x80) == 0) {
        return result;
      }
      shift += 7;
      if (shift > 49) {
        throw const FormatException('cache: varint too long');
      }
    }
  }

  String readString() {
    final byteLen = readUint();
    if (byteLen == 0) {
      return '';
    }
    if (byteLen < 0 || byteLen > _bytes.length - _pos) {
      throw const FormatException('cache: truncated string');
    }
    final start = _pos;
    final end = start + byteLen;
    _pos = end;
    var orBits = 0;
    for (var i = start; i < end; i++) {
      orBits |= _bytes[i];
    }
    if ((orBits & 0x80) == 0) {
      return String.fromCharCodes(_bytes, start, end);
    }
    return utf8.decode(Uint8List.sublistView(_bytes, start, end));
  }

  String readPooled(List<String> pool) {
    final id = readUint();
    if (id < 0 || id >= pool.length) {
      throw FormatException('cache: pool index $id out of range');
    }
    return pool[id];
  }

  List<String> readPooledList(List<String> pool) {
    final count = readUint();
    if (count == 0) {
      return const [];
    }
    checkCount(count);
    return List<String>.generate(
      count,
      (_) => readPooled(pool),
      growable: false,
    );
  }
}

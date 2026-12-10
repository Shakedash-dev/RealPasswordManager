import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'store.dart' show KeyStash;

/// macOS login keychain through Security.framework (no helper process, so it
/// also works inside the sandboxed desktop app). A generic password item,
/// service "RPM", account = the key id.
class MacKeychainStash implements KeyStash {
  final String service;
  MacKeychainStash({this.service = 'RPM'});

  @override
  String get name => 'macos-keychain';

  static _Sec? _sec;
  static _Sec get _s => _sec ??= _Sec();

  @override
  Future<bool> save(String id, String secret) async {
    try {
      final s = _s;
      s.delete(service, id);
      if (!s.add(service, id, 'RPM computer key', utf8.encode(secret))) {
        return false;
      }
      return await load(id) == secret;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<String?> load(String id) async {
    try {
      final v = _s.read(service, id);
      return v == null ? null : utf8.decode(v);
    } catch (_) {
      return null;
    }
  }

  /// Removes the item (tests).
  void remove(String id) => _s.delete(service, id);

  /// True when Security.framework can be loaded.
  static bool available() {
    if (!Platform.isMacOS) return false;
    try {
      _s;
      return true;
    } catch (_) {
      return false;
    }
  }
}

typedef _CFStrCreateN = Pointer<Void> Function(
  Pointer<Void>,
  Pointer<Utf8>,
  Uint32,
);
typedef _CFStrCreateD = Pointer<Void> Function(
  Pointer<Void>,
  Pointer<Utf8>,
  int,
);
typedef _CFDataCreateN = Pointer<Void> Function(
  Pointer<Void>,
  Pointer<Uint8>,
  IntPtr,
);
typedef _CFDataCreateD = Pointer<Void> Function(
  Pointer<Void>,
  Pointer<Uint8>,
  int,
);
typedef _CFDictCreateN = Pointer<Void> Function(
  Pointer<Void>,
  Pointer<Pointer<Void>>,
  Pointer<Pointer<Void>>,
  IntPtr,
  Pointer<Void>,
  Pointer<Void>,
);
typedef _CFDictCreateD = Pointer<Void> Function(
  Pointer<Void>,
  Pointer<Pointer<Void>>,
  Pointer<Pointer<Void>>,
  int,
  Pointer<Void>,
  Pointer<Void>,
);
typedef _PtrN = Void Function(Pointer<Void>);
typedef _PtrD = void Function(Pointer<Void>);
typedef _LenN = IntPtr Function(Pointer<Void>);
typedef _LenD = int Function(Pointer<Void>);
typedef _BytesN = Pointer<Uint8> Function(Pointer<Void>);
typedef _SecQN = Int32 Function(Pointer<Void>, Pointer<Pointer<Void>>);
typedef _SecQD = int Function(Pointer<Void>, Pointer<Pointer<Void>>);
typedef _SecDelN = Int32 Function(Pointer<Void>);
typedef _SecDelD = int Function(Pointer<Void>);

class _Sec {
  static const _utf8 = 0x08000100; // kCFStringEncodingUTF8
  final DynamicLibrary cf = DynamicLibrary.open(
    '/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation',
  );
  final DynamicLibrary sec = DynamicLibrary.open(
    '/System/Library/Frameworks/Security.framework/Security',
  );
  late final _strCreate = cf.lookupFunction<_CFStrCreateN, _CFStrCreateD>(
    'CFStringCreateWithCString',
  );
  late final _dataCreate = cf.lookupFunction<_CFDataCreateN, _CFDataCreateD>(
    'CFDataCreate',
  );
  late final _dictCreate = cf.lookupFunction<_CFDictCreateN, _CFDictCreateD>(
    'CFDictionaryCreate',
  );
  late final _release = cf.lookupFunction<_PtrN, _PtrD>('CFRelease');
  late final _dataLen = cf.lookupFunction<_LenN, _LenD>('CFDataGetLength');
  late final _dataPtr = cf.lookupFunction<_BytesN, _BytesN>('CFDataGetBytePtr');
  late final _add = sec.lookupFunction<_SecQN, _SecQD>('SecItemAdd');
  late final _copy = sec.lookupFunction<_SecQN, _SecQD>('SecItemCopyMatching');
  late final _del = sec.lookupFunction<_SecDelN, _SecDelD>('SecItemDelete');

  Pointer<Void> _sym(DynamicLibrary l, String n) =>
      l.lookup<Pointer<Void>>(n).value;
  Pointer<Void> _addr(DynamicLibrary l, String n) => l.lookup<Void>(n);

  late final kSecClass = _sym(sec, 'kSecClass');
  late final kSecClassGenericPassword = _sym(sec, 'kSecClassGenericPassword');
  late final kSecAttrService = _sym(sec, 'kSecAttrService');
  late final kSecAttrAccount = _sym(sec, 'kSecAttrAccount');
  late final kSecAttrLabel = _sym(sec, 'kSecAttrLabel');
  late final kSecValueData = _sym(sec, 'kSecValueData');
  late final kSecReturnData = _sym(sec, 'kSecReturnData');
  late final kSecMatchLimit = _sym(sec, 'kSecMatchLimit');
  late final kSecMatchLimitOne = _sym(sec, 'kSecMatchLimitOne');
  late final kCFBooleanTrue = _sym(cf, 'kCFBooleanTrue');
  late final keyCallbacks = _addr(cf, 'kCFTypeDictionaryKeyCallBacks');
  late final valueCallbacks = _addr(cf, 'kCFTypeDictionaryValueCallBacks');

  _Sec() {
    kSecClass; // fail early if the framework is not usable
  }

  /// Runs [body] with a dictionary built from [pairs]; releases what it made.
  T _withDict<T>(
    List<(Pointer<Void>, Object)> pairs,
    T Function(Pointer<Void>) body,
  ) {
    final owned = <Pointer<Void>>[];
    final keys = calloc<Pointer<Void>>(pairs.length);
    final vals = calloc<Pointer<Void>>(pairs.length);
    try {
      for (var i = 0; i < pairs.length; i++) {
        final (k, v) = pairs[i];
        keys[i] = k;
        if (v is Pointer<Void>) {
          vals[i] = v;
        } else if (v is String) {
          final c = v.toNativeUtf8();
          final s = _strCreate(nullptr, c, _utf8);
          calloc.free(c);
          owned.add(s);
          vals[i] = s;
        } else if (v is List<int>) {
          final buf = calloc<Uint8>(v.length);
          buf.asTypedList(v.length).setAll(0, v);
          final d = _dataCreate(nullptr, buf, v.length);
          buf.asTypedList(v.length).fillRange(0, v.length, 0);
          calloc.free(buf);
          owned.add(d);
          vals[i] = d;
        } else {
          throw ArgumentError('unsupported value');
        }
      }
      final dict = _dictCreate(
        nullptr,
        keys,
        vals,
        pairs.length,
        keyCallbacks,
        valueCallbacks,
      );
      owned.add(dict);
      return body(dict);
    } finally {
      for (final o in owned) {
        _release(o);
      }
      calloc.free(keys);
      calloc.free(vals);
    }
  }

  List<(Pointer<Void>, Object)> _base(String service, String account) => [
    (kSecClass, kSecClassGenericPassword),
    (kSecAttrService, service),
    (kSecAttrAccount, account),
  ];

  void delete(String service, String account) =>
      _withDict(_base(service, account), _del);

  bool add(String service, String account, String label, List<int> data) =>
      _withDict([
        ..._base(service, account),
        (kSecAttrLabel, label),
        (kSecValueData, data),
      ], (d) => _add(d, nullptr)) ==
      0;

  Uint8List? read(String service, String account) => _withDict(
    [
      ..._base(service, account),
      (kSecReturnData, kCFBooleanTrue),
      (kSecMatchLimit, kSecMatchLimitOne),
    ],
    (q) {
      final out = calloc<Pointer<Void>>();
      try {
        if (_copy(q, out) != 0 || out.value == nullptr) return null;
        final d = out.value;
        final n = _dataLen(d);
        final bytes = Uint8List.fromList(_dataPtr(d).asTypedList(n));
        _release(d);
        return bytes;
      } finally {
        calloc.free(out);
      }
    },
  );
}

/// Windows: the key is sealed with DPAPI (CryptProtectData, bound to this
/// Windows user on this machine) and the sealed bytes kept in [file]. A copy
/// of the file opens nowhere else; code running as the same user can open
/// it, as with the Linux and macOS keyrings.
class DpapiStash implements KeyStash {
  final File file;
  DpapiStash(this.file);

  @override
  String get name => 'windows-dpapi';

  static const _entropy = 'RPM computer key v1';

  Map<String, dynamic> _read() {
    if (!file.existsSync()) return {};
    try {
      return (jsonDecode(file.readAsStringSync()) as Map)
          .cast<String, dynamic>();
    } catch (_) {
      return {};
    }
  }

  @override
  Future<bool> save(String id, String secret) async {
    try {
      final sealed = _Dpapi.protect(
        utf8.encode(secret),
        utf8.encode('$_entropy|$id'),
      );
      final m = {..._read(), id: base64Encode(sealed)};
      file.parent.createSync(recursive: true);
      final tmp = File('${file.path}.tmp$pid');
      tmp.writeAsStringSync(jsonEncode(m), flush: true);
      tmp.renameSync(file.path);
      return await load(id) == secret;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<String?> load(String id) async {
    try {
      final v = _read()[id];
      if (v is! String) return null;
      final plain = _Dpapi.unprotect(
        base64Decode(v),
        utf8.encode('$_entropy|$id'),
      );
      try {
        return utf8.decode(plain);
      } finally {
        plain.fillRange(0, plain.length, 0);
      }
    } catch (_) {
      return null;
    }
  }

  static bool available() {
    if (!Platform.isWindows) return false;
    try {
      _Dpapi._lib;
      return true;
    } catch (_) {
      return false;
    }
  }
}

final class _Blob extends Struct {
  @Uint32()
  external int cbData;
  external Pointer<Uint8> pbData;
}

typedef _ProtN = Int32 Function(
  Pointer<_Blob>,
  Pointer<Utf16>,
  Pointer<_Blob>,
  Pointer<Void>,
  Pointer<Void>,
  Uint32,
  Pointer<_Blob>,
);
typedef _ProtD = int Function(
  Pointer<_Blob>,
  Pointer<Utf16>,
  Pointer<_Blob>,
  Pointer<Void>,
  Pointer<Void>,
  int,
  Pointer<_Blob>,
);
typedef _UnprotN = Int32 Function(
  Pointer<_Blob>,
  Pointer<Pointer<Utf16>>,
  Pointer<_Blob>,
  Pointer<Void>,
  Pointer<Void>,
  Uint32,
  Pointer<_Blob>,
);
typedef _UnprotD = int Function(
  Pointer<_Blob>,
  Pointer<Pointer<Utf16>>,
  Pointer<_Blob>,
  Pointer<Void>,
  Pointer<Void>,
  int,
  Pointer<_Blob>,
);
typedef _LocalFreeN = Pointer<Void> Function(Pointer<Void>);

class _Dpapi {
  static final DynamicLibrary _lib = DynamicLibrary.open('crypt32.dll');
  static final DynamicLibrary _k32 = DynamicLibrary.open('kernel32.dll');
  static final _protect = _lib.lookupFunction<_ProtN, _ProtD>(
    'CryptProtectData',
  );
  static final _unprotect = _lib.lookupFunction<_UnprotN, _UnprotD>(
    'CryptUnprotectData',
  );
  static final _localFree = _k32.lookupFunction<_LocalFreeN, _LocalFreeN>(
    'LocalFree',
  );
  static const _uiForbidden = 0x1;

  static Uint8List _run(
    List<int> data,
    List<int> entropy,
    int Function(Pointer<_Blob>, Pointer<_Blob>, Pointer<_Blob>) call,
  ) {
    final inB = calloc<_Blob>();
    final entB = calloc<_Blob>();
    final outB = calloc<_Blob>();
    final inBuf = calloc<Uint8>(data.length + 1);
    final entBuf = calloc<Uint8>(entropy.length + 1);
    try {
      inBuf.asTypedList(data.length).setAll(0, data);
      entBuf.asTypedList(entropy.length).setAll(0, entropy);
      inB.ref
        ..cbData = data.length
        ..pbData = inBuf;
      entB.ref
        ..cbData = entropy.length
        ..pbData = entBuf;
      if (call(inB, entB, outB) == 0) {
        throw StateError('DPAPI call failed');
      }
      final out = Uint8List.fromList(
        outB.ref.pbData.asTypedList(outB.ref.cbData),
      );
      outB.ref.pbData
          .asTypedList(outB.ref.cbData)
          .fillRange(0, outB.ref.cbData, 0);
      _localFree(outB.ref.pbData.cast());
      return out;
    } finally {
      inBuf.asTypedList(data.length).fillRange(0, data.length, 0);
      calloc.free(inBuf);
      calloc.free(entBuf);
      calloc.free(inB);
      calloc.free(entB);
      calloc.free(outB);
    }
  }

  static Uint8List protect(List<int> data, List<int> entropy) {
    final desc = 'RPM computer key'.toNativeUtf16();
    try {
      return _run(
        data,
        entropy,
        (i, e, o) => _protect(i, desc, e, nullptr, nullptr, _uiForbidden, o),
      );
    } finally {
      calloc.free(desc);
    }
  }

  static Uint8List unprotect(List<int> data, List<int> entropy) => _run(
    data,
    entropy,
    (i, e, o) => _unprotect(i, nullptr, e, nullptr, nullptr, _uiForbidden, o),
  );
}

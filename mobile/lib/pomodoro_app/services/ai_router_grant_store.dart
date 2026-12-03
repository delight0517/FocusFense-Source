import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart';
import 'package:path/path.dart' as p;
import 'dart:math' as math;

/// AiRouterGrantStore: Manages account tokens using Windows DPAPI.
/// Performs strict validation, atomic writes, and serialization.
class AiRouterGrantStore {
  final Directory directory;
  final Uri endpoint;
  Future<void> _tail = Future.value();

  AiRouterGrantStore({required this.directory, required this.endpoint}) {
    if (!Platform.isWindows) throw UnsupportedError('Windows only');
    if (endpoint.scheme != 'http' ||
        endpoint.host != '127.0.0.1' ||
        endpoint.port < 1 || endpoint.port > 65535 ||
        endpoint.path.isNotEmpty ||
        endpoint.hasQuery ||
        endpoint.hasFragment ||
        endpoint.hasAuthority && endpoint.userInfo.isNotEmpty) {
      throw ArgumentError('Invalid endpoint: must be http://127.0.0.1:<port>');
    }
  }

  void _validatePath(String path) {
    final root = p.normalize(directory.absolute.path);
    final target = p.normalize(p.absolute(path));

    if (!p.equals(target, root) && !p.isWithin(root, target)) {
      throw StateError('Directory traversal or path error');
    }

    String cur = target;
    while (true) {
      final ptr = cur.toNativeUtf16(allocator: calloc);
      try {
        final attrs = GetFileAttributes(ptr);
        // FILE_ATTRIBUTE_REPARSE_POINT (0x400)
        if (attrs != 0xFFFFFFFF && (attrs & 0x400) != 0) {
          throw StateError('Security violation: Reparse point (junction/symlink) detected');
        }
      } finally {
        calloc.free(ptr);
      }

      if (FileSystemEntity.typeSync(cur, followLinks: false) == FileSystemEntityType.link) {
        throw StateError('Security violation: Symlink detected in path');
      }

      final parent = p.dirname(cur);
      if (parent == cur) break;
      cur = parent;
    }
  }

  File _getFile(String accountId) {
    if (!RegExp(r'^[A-Za-z0-9._:-]{1,128}$').hasMatch(accountId)) throw ArgumentError('Invalid accountId');
    final hash = sha256.convert(utf8.encode('${endpoint.toString()}|$accountId')).toString();
    final path = p.join(directory.path, '$hash.json');
    _validatePath(path);
    return File(path);
  }

  Future<String?> read(String accountId) async {
    return _serial(() async {
      final file = _getFile(accountId);
      if (!file.existsSync()) return null;
      
      final stat = await file.stat();
      if (stat.size > 65536) throw StateError('Security violation: Payload too large');
      
      final content = await file.readAsString();
      final json = jsonDecode(content) as Map<String, dynamic>;
      final encrypted = base64Decode(json['protected'] as String);
      
      final decrypted = _crypt(encrypted, accountId, true);
      final payload = jsonDecode(utf8.decode(decrypted)) as Map<String, dynamic>;
      
      if (payload['version'] != 1 || payload['endpoint'] != endpoint.toString() || 
          payload['accountId'] != accountId || payload['token'] is! String) {
        throw StateError('Security violation: Tamper or cross-account mismatch detected');
      }
      return payload['token'] as String;
    });
  }

  Future<void> write(String accountId, String token) async {
    if (!RegExp(r'^[A-Za-z0-9._:-]{1,128}$').hasMatch(accountId)) throw ArgumentError('Invalid accountId');
    if (!RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(token)) throw ArgumentError('Invalid token format');

    return _serial(() async {
      if (!directory.existsSync()) await directory.create(recursive: true);
      
      final payload = jsonEncode({'version': 1, 'endpoint': endpoint.toString(), 'accountId': accountId, 'token': token});
      final cipher = _crypt(utf8.encode(payload), accountId, false);
      
      final nonce = math.Random.secure().nextInt(1000000);
      final tempPath = p.join(directory.path, '$nonce.tmp');
      _validatePath(tempPath);
      
      final temp = File(tempPath);
      bool tempCreated = false;
      try {
        await temp.create(exclusive: true);
        tempCreated = true;
        await temp.writeAsString(jsonEncode({'version': 1, 'protected': base64Encode(cipher)}), flush: true);
        await temp.rename(_getFile(accountId).path);
      } finally {
        if (tempCreated && await temp.exists()) await temp.delete();
      }
    });
  }

  Future<void> remove(String accountId) async {
    return _serial(() async {
      final file = _getFile(accountId);
      if (file.existsSync()) await file.delete();
    });
  }

  Future<T> _serial<T>(Future<T> Function() action) {
    final next = _tail.then((_) => action());
    _tail = next.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return next;
  }

  Uint8List _crypt(List<int> data, String id, bool decrypt) {
    final blobIn = calloc<CRYPT_INTEGER_BLOB>();
    final entropy = calloc<CRYPT_INTEGER_BLOB>();
    final blobOut = calloc<CRYPT_INTEGER_BLOB>();
    
    final dataPtr = calloc<Uint8>(data.length);
    final entData = utf8.encode('VintagePomodoro.RouterGrant.v1|$endpoint|$id');
    final entPtr = calloc<Uint8>(entData.length);
    
    try {
      dataPtr.asTypedList(data.length).setAll(0, data);
      blobIn.ref.cbData = data.length;
      blobIn.ref.pbData = dataPtr;
      
      entPtr.asTypedList(entData.length).setAll(0, entData);
      entropy.ref.cbData = entData.length;
      entropy.ref.pbData = entPtr;
      
      const int uiForbidden = 1;
      final success = decrypt 
          ? CryptUnprotectData(blobIn, nullptr, entropy, nullptr, nullptr, uiForbidden, blobOut)
          : CryptProtectData(blobIn, nullptr, entropy, nullptr, nullptr, uiForbidden, blobOut);
      
      if (success == 0) throw StateError('DPAPI operation failed');
      
      final outList = Uint8List.fromList(blobOut.ref.pbData.asTypedList(blobOut.ref.cbData));
      return outList;
    } finally {
      // 1. Wipe and free input/entropy buffers
      dataPtr.asTypedList(data.length).fillRange(0, data.length, 0);
      entPtr.asTypedList(entData.length).fillRange(0, entData.length, 0);
      calloc.free(dataPtr);
      calloc.free(entPtr);
      
      // 2. Wipe and free output buffer
      if (blobOut.ref.pbData.address != 0) {
        blobOut.ref.pbData.asTypedList(blobOut.ref.cbData).fillRange(0, blobOut.ref.cbData, 0);
        LocalFree(blobOut.ref.pbData.cast<Void>());
      }
      
      // 3. Free structs
      calloc.free(blobIn);
      calloc.free(entropy);
      calloc.free(blobOut);
    }
  }

}



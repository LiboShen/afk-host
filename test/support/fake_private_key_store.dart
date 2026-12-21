/// Configurable in-memory private-key persistence for host service tests.
library;

import 'dart:typed_data';

import 'package:afk_host/services/private_key_store.dart';

class FakePrivateKeyStore implements PrivateKeyStore {
  FakePrivateKeyStore({Uint8List? value})
    : _value = value == null ? null : Uint8List.fromList(value);

  Uint8List? _value;

  Object? readError;
  Object? writeError;
  Object? readAfterWriteError;
  Object? backupError;
  bool returnNullAfterWrite = false;
  Uint8List? valueToReturnAfterWrite;

  int readCount = 0;
  int writeCount = 0;
  int deleteCount = 0;
  int backupCount = 0;
  Uint8List? backup;

  Uint8List? get value => _value == null ? null : Uint8List.fromList(_value!);

  @override
  Future<Uint8List?> read() async {
    readCount++;
    if (readError case final error?) throw error;
    if (writeCount > 0) {
      if (readAfterWriteError case final error?) throw error;
      if (returnNullAfterWrite) return null;
      final replacement = valueToReturnAfterWrite;
      if (replacement != null) return Uint8List.fromList(replacement);
    }
    return value;
  }

  @override
  Future<void> write(Uint8List key) async {
    writeCount++;
    if (writeError case final error?) throw error;
    _value = Uint8List.fromList(key);
  }

  @override
  Future<void> delete() async {
    deleteCount++;
    _value = null;
  }

  @override
  Future<void> writeBackup(Uint8List key) async {
    backupCount++;
    if (backupError case final error?) throw error;
    backup = Uint8List.fromList(key);
  }
}

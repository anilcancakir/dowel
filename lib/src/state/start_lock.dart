import 'dart:io';

import 'state_file.dart';

/// A turn in the start queue. The slot is null for a start that runs without
/// one: nothing limits it, or its wait ran out. Whoever took the turn
/// releases the slot.
typedef StartTurn = ({StartLock? slot});

/// A lock file a `start` holds. [tryAcquire] keeps two `start` runs of one
/// session apart until the first has written the record the second one can
/// read; [tryAcquireSlot] limits how many starts of one user run at once.
///
/// Two layers, because neither is enough alone. The file carries an OS lock,
/// which excludes other processes and is dropped by the OS when its holder
/// dies, so a killed `start` never wedges the next one. That lock is an fcntl
/// lock: it does not exclude its own process, where the MCP server runs every
/// `dowel_start`, so a map of the held paths is checked first.
///
/// Closing ANY descriptor of the file drops the process's lock on it, so
/// nothing may read, open or delete a lock file elsewhere. It stays on disk
/// after a release: deleting it would let a waiting process lock an unlinked
/// file while a third one locks its replacement.
final class StartLock {
  StartLock._(this._path);

  /// The paths this process holds. The value keeps the open file reachable:
  /// a collected [RandomAccessFile] is closed, which drops the lock. It is
  /// null while the file is being opened.
  static final Map<String, RandomAccessFile?> _held =
      <String, RandomAccessFile?>{};

  /// What `fcntl(F_SETLK)` answers when another process holds the lock:
  /// EACCES, or EAGAIN on Linux and on macOS.
  static const Set<int> _contentionErrors = <int>{13, 11, 35};

  final String _path;
  bool _released = false;

  /// Takes the lock of [sessionDir], creating the directory when it is
  /// missing, or returns null at once when another `start` holds it.
  ///
  /// Throws a [FileSystemException] when the lock file cannot be opened or
  /// locked for any other reason.
  static Future<StartLock?> tryAcquire(String sessionDir) =>
      _tryLock(sessionDir, 'start.lock');

  /// Takes the first free one of the [count] start slots under
  /// [StateFile.homeDir], or returns null at once when all are held.
  ///
  /// The limit is the caller's own: one that allows two starts can run beside
  /// the holder that keeps a caller allowing one waiting. Throws as
  /// [tryAcquire] does.
  static Future<StartLock?> tryAcquireSlot(int count) async {
    for (int index = 0; index < count; index++) {
      final StartLock? slot = await _tryLock(
        StateFile.homeDir,
        'start-slot-$index.lock',
      );
      if (slot != null) return slot;
    }
    return null;
  }

  static Future<StartLock?> _tryLock(String parent, String name) async {
    final Directory directory = Directory(parent);
    await directory.create(recursive: true);
    final String path = '${await directory.resolveSymbolicLinks()}/$name';

    // 1. The in-process guard, before the file is opened: closing a second
    //    descriptor of it would drop the lock the first one holds. No await
    //    between the check and the claim.
    if (_held.containsKey(path)) return null;
    _held[path] = null;

    // 2. The OS lock, against every other process. The open is outside the
    //    contention check, since EACCES there means a permission problem.
    RandomAccessFile? file;
    bool acquired = false;
    try {
      file = await File(path).open(mode: FileMode.append);
      try {
        await file.lock();
      } on FileSystemException catch (error) {
        if (!_contentionErrors.contains(error.osError?.errorCode)) rethrow;
        return null;
      }
      _held[path] = file;
      acquired = true;
      return StartLock._(path);
    } finally {
      if (!acquired) await _close(path, file);
    }
  }

  /// Frees the lock. Only the first call does anything, so a `start` can
  /// release early and still release in a `finally`.
  Future<void> release() async {
    if (_released) return;
    _released = true;
    await _close(_path, _held[_path]);
  }

  /// Closes [file], then gives up the guard. In that order: a caller let in
  /// before the close would lose its own lock to it.
  static Future<void> _close(String path, RandomAccessFile? file) async {
    try {
      await file?.close();
    } finally {
      _held.remove(path);
    }
  }
}

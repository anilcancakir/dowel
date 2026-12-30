import 'dart:io';

import 'state_file.dart';
import 'vm_service_log.dart';

/// The VM Service URI of the session [state] describes: the recorded one, or
/// the last one its run log announced, which is then recorded.
///
/// A `start` cut short by its caller leaves a session without the URI: the MCP
/// client gives up at 60s and an iOS build routinely takes longer, so the URI
/// lands in the log after the process that was going to write it is gone.
///
/// A [state] without an address answers null while the log has none, and when
/// this project's session file does not hold it any more: it was stopped or
/// replaced since the read, or the read fell back to the shared pointer.
/// Nothing is written then.
///
/// A recorded address is returned as it is, also one of another project that
/// the read took from the shared pointer: a caller that needs its own project's
/// app checks `sessionOwnershipError` first.
Future<String?> recoverVmServiceUri(Map<String, dynamic> state) async {
  final String? recorded = _uriOf(state);
  if (recorded != null) return recorded;

  // 1. What the run announced.
  final File session = File(StateFile.path);
  final String? announced = vmServiceUriFromLog(
    File('${session.parent.path}/flutter-dev.log'),
  );
  if (announced == null) return null;

  // 2. The record as it stands now: `start` may have finished it since, and
  //    `stop` may have removed it.
  if (!session.existsSync()) return null;
  final Map<String, dynamic>? current = await StateFile.read();
  if (current == null || current['pid'] != state['pid']) return null;
  final String? landed = _uriOf(current);
  if (landed != null) return landed;

  // 3. Keep it for the next reader.
  await StateFile.update(
    <String, dynamic>{...current, 'vmServiceUri': announced}..remove('booting'),
  );

  return announced;
}

String? _uriOf(Map<String, dynamic> state) => switch (state['vmServiceUri']) {
  final String uri when uri.isNotEmpty => uri,
  _ => null,
};

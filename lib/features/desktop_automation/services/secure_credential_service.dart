import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../../../core/services/logging_service.dart';
import 'flow_storage_service.dart';

/// Manages sensitive credentials for flow nodes using platform-level
/// secure storage (Windows DPAPI, macOS Keychain, Linux libsecret).
///
/// Passwords are keyed by both flow and node. Deleting a node also deletes
/// its credential.  The actual credential is **never** persisted in
/// the flow JSON. Only the saved-password indicator lives there.
class SecureCredentialService {
  static const _keyPrefix = 'flow_unlock_';
  final LoggingService _log;
  final FlutterSecureStorage _storage;
  final FlowStorageService? flows;

  SecureCredentialService({
    required LoggingService log,
    this.flows,
    FlutterSecureStorage storage = const FlutterSecureStorage(),
  }) : _log = log,
       _storage = storage;

  String _key(String flowId, String nodeId) =>
      'autonion_unlock_v2_${flowId.length}_${flowId}_$nodeId';

  // Old releases keyed passwords only by node. Never assign a shared legacy
  // password to an arbitrary copy. Require those users to configure it again.
  Future<bool> _ownsLegacy(String flowId, String nodeId) async {
    final conflict = 'autonion_unlock_conflict_$nodeId';
    if (await _storage.read(key: conflict) != null) return false;
    final saved = await flows?.listFlows();
    if (saved == null) return false;
    final owners = saved.where((f) => f.findNode(nodeId) != null).toList();
    // Removing one copy later must not silently promote the remaining one.
    if (owners.length > 1) await _storage.write(key: conflict, value: 'shared');
    return owners.length == 1 && owners.single.id == flowId;
  }

  Future<void> saveUnlockPassword(
    String nodeId,
    String password, {
    required String flowId,
  }) async {
    await _storage.write(key: _key(flowId, nodeId), value: password);
    if (await _ownsLegacy(flowId, nodeId)) {
      await _storage.delete(key: '$_keyPrefix$nodeId');
    }
    _log.info('SecureCredential', 'Saved unlock password for node $nodeId');
  }

  Future<String?> getUnlockPassword(
    String nodeId, {
    required String flowId,
  }) async {
    final current = await _storage.read(key: _key(flowId, nodeId));
    if (current != null) return current;
    final old = await _storage.read(key: '$_keyPrefix$nodeId');
    if (old == null || !await _ownsLegacy(flowId, nodeId)) return null;
    await _storage.write(key: _key(flowId, nodeId), value: old);
    await _storage.delete(key: '$_keyPrefix$nodeId');
    return old;
  }

  Future<void> deleteUnlockPassword(
    String nodeId, {
    required String flowId,
  }) async {
    await _storage.delete(key: _key(flowId, nodeId));
    if (await _ownsLegacy(flowId, nodeId)) {
      await _storage.delete(key: '$_keyPrefix$nodeId');
    }
  }

  Future<bool> hasUnlockPassword(
    String nodeId, {
    required String flowId,
  }) async =>
      (await getUnlockPassword(nodeId, flowId: flowId))?.isNotEmpty == true;
}

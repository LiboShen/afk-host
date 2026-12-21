/// Manages host permissions through an injected platform backend.
library;

import 'package:flutter/services.dart';

import 'backends/permissions_backend.dart';
import 'log_service.dart';

/// Application-facing screen-recording and accessibility permission service.
class PermissionsService {
  static final PermissionsService shared = PermissionsService();

  final PermissionsBackend _backend;

  PermissionsService({PermissionsBackend? backend})
    : _backend = backend ?? PermissionsBackend.forCurrentPlatform();

  Future<bool> checkScreenRecording() async {
    try {
      return await _backend.checkScreenRecording();
    } on PlatformException catch (e) {
      hlog('checkScreenRecording failed: ${e.message}', source: 'Permissions');
      return false;
    } catch (e) {
      hlog('checkScreenRecording failed: $e', source: 'Permissions');
      return false;
    }
  }

  Future<void> requestScreenRecording() async {
    try {
      await _backend.requestScreenRecording();
    } on PlatformException catch (e) {
      hlog(
        'requestScreenRecording failed: ${e.message}',
        source: 'Permissions',
      );
    } catch (e) {
      hlog('requestScreenRecording failed: $e', source: 'Permissions');
    }
  }

  Future<bool> checkAccessibility() async {
    try {
      return await _backend.checkAccessibility();
    } on PlatformException catch (e) {
      hlog('checkAccessibility failed: ${e.message}', source: 'Permissions');
      return false;
    } catch (e) {
      hlog('checkAccessibility failed: $e', source: 'Permissions');
      return false;
    }
  }

  Future<void> requestAccessibility() async {
    try {
      await _backend.requestAccessibility();
    } on PlatformException catch (e) {
      hlog('requestAccessibility failed: ${e.message}', source: 'Permissions');
    } catch (e) {
      hlog('requestAccessibility failed: $e', source: 'Permissions');
    }
  }

  Future<Map<String, bool>> checkAll() async {
    try {
      return await _backend.checkAll();
    } on PlatformException catch (e) {
      hlog('checkAll failed: ${e.message}', source: 'Permissions');
    } catch (e) {
      hlog('checkAll failed: $e', source: 'Permissions');
    }
    return const {'screenRecording': false, 'accessibility': false};
  }

  Future<bool> hasAllPermissions() async {
    final permissions = await checkAll();
    return permissions['screenRecording'] == true &&
        permissions['accessibility'] == true;
  }
}

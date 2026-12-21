/// Pairing wire DTOs shared by the mobile client and desktop host.
///
/// The two apps intentionally keep different pairing state machines and UI:
/// the host creates a long-poll invitation, while the client joins by code.
/// These DTOs centralize only the HTTP wire contract and its snake_case field
/// names, matching the Go signaling server exactly.
library;

/// Query parameters used by the host's long-poll invitation endpoint:
/// `GET /v0/pairing/{code}`.
class PairingInvitation {
  final String code;
  final String publicKey;
  final String deviceId;
  final String hostname;

  const PairingInvitation({
    required this.code,
    required this.publicKey,
    required this.deviceId,
    required this.hostname,
  });

  Map<String, String> toQueryParameters() => {
    'pubkey': publicKey,
    'device_id': deviceId,
    'name': hostname,
  };

  /// Build the invitation URL with correctly escaped query parameters.
  Uri buildUri(String serverUrl) {
    return Uri.parse(
      '$serverUrl/v0/pairing/$code',
    ).replace(queryParameters: toQueryParameters());
  }
}

/// Client request body for `POST /v0/pair`.
class PairingJoinRequest {
  final String code;
  final String publicKey;
  final String deviceId;
  final String deviceName;

  const PairingJoinRequest({
    required this.code,
    required this.publicKey,
    required this.deviceId,
    required this.deviceName,
  });

  factory PairingJoinRequest.fromJson(Map<String, dynamic> json) {
    return PairingJoinRequest(
      code: json['code'] as String,
      publicKey: json['pubkey'] as String,
      deviceId: json['device_id'] as String,
      deviceName: json['device_name'] as String? ?? '',
    );
  }

  Map<String, dynamic> toJson() => {
    'code': code,
    'pubkey': publicKey,
    'device_id': deviceId,
    'device_name': deviceName,
  };
}

/// Result delivered to the waiting host after a client joins.
///
/// The server still emits a legacy `user_id` key in this body (hosts released
/// before Aug 2026 hard-require it); parsing ignores it. See TODO-9a0fb45b.
class PairingHostResult {
  final String iosDeviceId;
  final String userPublicKey;
  final String? deviceName;

  const PairingHostResult({
    required this.iosDeviceId,
    required this.userPublicKey,
    this.deviceName,
  });

  factory PairingHostResult.fromJson(Map<String, dynamic> json) {
    return PairingHostResult(
      iosDeviceId: json['ios_device_id'] as String,
      userPublicKey: json['user_public_key'] as String,
      deviceName: json['device_name'] as String?,
    );
  }

  Map<String, dynamic> toJson() => {
    'ios_device_id': iosDeviceId,
    'user_public_key': userPublicKey,
    if (deviceName != null) 'device_name': deviceName,
  };
}

/// Host identity returned to the joining client by `POST /v0/pair`.
class PairingClientResult {
  final String macDeviceId;
  final String? macPublicKey;
  final String? hostname;

  const PairingClientResult({
    required this.macDeviceId,
    this.macPublicKey,
    this.hostname,
  });

  factory PairingClientResult.fromJson(Map<String, dynamic> json) {
    return PairingClientResult(
      macDeviceId: json['mac_device_id'] as String,
      macPublicKey: json['mac_public_key'] as String?,
      hostname: json['hostname'] as String?,
    );
  }

  Map<String, dynamic> toJson() => {
    'mac_device_id': macDeviceId,
    if (macPublicKey != null) 'mac_public_key': macPublicKey,
    if (hostname != null) 'hostname': hostname,
  };
}

/// Standard server error body: `{"error":{"code":...,"message":...}}`.
class PairingErrorResponse {
  final String? code;
  final String message;

  const PairingErrorResponse({this.code, required this.message});

  factory PairingErrorResponse.fromJson(Map<String, dynamic> json) {
    final error = json['error'];
    if (error is! Map) {
      return const PairingErrorResponse(message: 'Server error');
    }
    final map = Map<String, dynamic>.from(error);
    return PairingErrorResponse(
      code: map['code'] as String?,
      message: map['message'] as String? ?? 'Server error',
    );
  }

  Map<String, dynamic> toJson() => {
    'error': {if (code != null) 'code': code, 'message': message},
  };
}

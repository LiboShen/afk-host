/// Preview list messages and the URL rules both ends agree on.
///
/// A preview is an entry in the host's preview list: a loopback URL or a
/// file. The phone opens one with `preview_open`, closes it with
/// `preview_close`, and the host pushes `preview_list` whenever the list
/// changes. A file entry is served at `http://<id>.afk.localhost/<name>`.
library;

/// Phone → host: open a link as a preview. Data: `{reqId, target, sid?}`.
/// Reply: `{reqId, ok, entry?, error?}`.
const String kPreviewOpen = 'preview_open';

/// Phone → host: remove an entry. Data: `{id}`.
const String kPreviewClose = 'preview_close';

/// Host → phone: the whole list. Data: `{entries: [...]}`. Also the reply to
/// a `preview_list` request carrying `reqId`.
const String kPreviewList = 'preview_list';

/// Host-name suffix for file previews.
const String kPreviewFileDomain = 'afk.localhost';

/// Host name a loopback preview loads from, keeping the port. On a device,
/// WebKit connects to a bare `localhost` directly instead of through the
/// proxy, but it does proxy `*.localhost` names. The host proxy dials
/// `localhost:<port>` for it.
const String kPreviewLoopbackHost = 'lh.$kPreviewFileDomain';

/// Error codes in a failed `preview_open` reply.
const String kPreviewErrorNotFound = 'not_found';
const String kPreviewErrorUnsupported = 'unsupported';

enum PreviewKind { url, file }

/// One entry of the host's preview list.
class PreviewEntry {
  const PreviewEntry({
    required this.id,
    required this.kind,
    required this.target,
    required this.url,
    required this.title,
  });

  /// Short id, also the first host-name label of a file preview.
  final String id;
  final PreviewKind kind;

  /// The loopback URL, or the file's real path on the host.
  final String target;

  /// What the phone's web view loads.
  final String url;
  final String title;

  Map<String, dynamic> toJson() => {
    'id': id,
    'kind': kind.name,
    'target': target,
    'url': url,
    'title': title,
  };

  static PreviewEntry? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    final kind = PreviewKind.values
        .where((k) => k.name == json['kind'])
        .firstOrNull;
    final target = json['target'];
    final url = json['url'];
    final title = json['title'];
    if (id is! String ||
        kind == null ||
        target is! String ||
        url is! String ||
        title is! String ||
        !isValidPreviewId(id)) {
      return null;
    }
    return PreviewEntry(
      id: id,
      kind: kind,
      target: target,
      url: url,
      title: title,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is PreviewEntry &&
      other.id == id &&
      other.kind == kind &&
      other.target == target &&
      other.url == url &&
      other.title == title;

  @override
  int get hashCode => Object.hash(id, kind, target, url, title);
}

final _previewId = RegExp(r'^p[0-9]{1,9}$');

/// Ids are `p` plus digits, so they are always a valid host-name label.
bool isValidPreviewId(String id) => _previewId.hasMatch(id);

/// The preview id a request's `Host` names, or null if it is not a file
/// preview host. Accepts an optional port.
String? previewIdForHost(String host) {
  final name = _stripPort(host).toLowerCase();
  const suffix = '.$kPreviewFileDomain';
  if (!name.endsWith(suffix)) return null;
  final id = name.substring(0, name.length - suffix.length);
  return isValidPreviewId(id) ? id : null;
}

/// Whether [host] names the host computer's own loopback interface.
bool isLoopbackHost(String host) {
  final name = _stripPort(host).toLowerCase();
  if (name == 'localhost' || name.endsWith('.localhost')) return true;
  if (name == '0.0.0.0' || name == '::1' || name == '[::1]') return true;
  final parts = name.split('.');
  return parts.length == 4 &&
      parts.first == '127' &&
      parts.every((p) => int.tryParse(p) != null);
}

/// Rewrites a loopback URL so its host is `localhost`.
///
/// WebKit's proxy rules only match host names, so `127.0.0.1` would bypass
/// the tunnel, and `0.0.0.0` is a listen address, not a destination. Returns
/// null if [uri] is not an http(s) URL on a loopback host.
Uri? normalizeLoopbackUrl(Uri uri) {
  if (uri.scheme != 'http' && uri.scheme != 'https') return null;
  if (!isLoopbackHost(uri.host)) return null;
  if (uri.host.toLowerCase().endsWith('.localhost')) return uri;
  return uri.replace(host: 'localhost');
}

/// The URL a preview web view loads for loopback [uri]: the same port, path
/// and query on [kPreviewLoopbackHost]. Null if [uri] is not loopback.
Uri? previewLoopbackUrl(Uri uri) {
  final normalized = normalizeLoopbackUrl(uri);
  if (normalized == null) return null;
  if (normalized.host != 'localhost') return normalized;
  return normalized.replace(host: kPreviewLoopbackHost);
}

/// What a link in the terminal should do when opened.
enum LinkTargetKind {
  /// A public web URL: open in the system browser.
  external,

  /// A URL on the host's loopback: open as a preview.
  loopback,

  /// A file on the host: open as a preview.
  file,

  /// Anything else (mailto:, ssh:, ...): not opened.
  unsupported,
}

LinkTargetKind classifyLinkTarget(String target) {
  final uri = Uri.tryParse(target);
  if (uri == null || !uri.hasScheme || uri.scheme.length == 1) {
    // No scheme (or a Windows drive letter): a file path.
    return target.trim().isEmpty
        ? LinkTargetKind.unsupported
        : LinkTargetKind.file;
  }
  switch (uri.scheme) {
    case 'file':
      return LinkTargetKind.file;
    case 'http':
    case 'https':
      return isLoopbackHost(uri.host)
          ? LinkTargetKind.loopback
          : LinkTargetKind.external;
    default:
      return LinkTargetKind.unsupported;
  }
}

String _stripPort(String host) {
  if (host.startsWith('[')) {
    final end = host.indexOf(']');
    return end < 0 ? host : host.substring(0, end + 1);
  }
  final colon = host.indexOf(':');
  if (colon >= 0 && host.indexOf(':', colon + 1) < 0) {
    return host.substring(0, colon);
  }
  return host;
}

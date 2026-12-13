/// Purpose: Pure WebDAV transport client — verbs, auth, retry, cancellation,
/// error taxonomy, safe replacement uploads, remote lock primitives, and
/// heartbeat mechanism. No local filesystem access.
/// Inputs: HTTP requests via `package:http` and optional
/// [SyncCancellationToken].
/// Returns: `RemoteFile`, upload/check/listing results, lock states, and file
/// listings.
/// Side effects: Performs network I/O; mutates remote `.lock` and data files;
/// manages an owned `http.Client` when no injected client is supplied.
/// Notes: All timeouts, TTL, heartbeat, and retry backoff are injectable for
/// tests with defaults fixed to invariant I3. Existing public methods and
/// record return shapes stay backward-compatible; rich `*Detailed` / safe
/// replacement APIs layer cleanly on top.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import 'sync_coordinator.dart';
import 'sync_journal.dart';
import 'upload_lock.dart';
import 'webdav_config.dart';

/// Outcome status of a remote file download attempt (feature-matrix §D5).
enum RemoteFileStatus { found, notFound, error }

/// Remote file replacement strategy used by [WebDavSyncEngine] when updating
/// an existing remote data file.
enum SafeUploadStrategy {
  /// Always use a single direct HTTP PUT (legacy wire format).
  direct,

  /// Use Nextcloud Chunking NG v2 when replacing an existing non-empty file on
  /// a `/remote.php/dav/files/<user>` endpoint (mirroring Nextcloud-MyGo patch
  /// 0018), falling back to direct PUT if chunking is unsupported.
  nextcloudChunkingAuto,

  /// Always attempt Nextcloud Chunking NG v2 when replacing an existing
  /// non-empty file, falling back to direct PUT if unsupported.
  chunkedV2,

  /// Upload to a sibling hidden temporary file then atomically `MOVE` over the
  /// destination, falling back to direct PUT if `MOVE` is unsupported.
  stagedMove,
}

/// Discriminated result of a remote file download.
///
/// Distinguishes "the file does not exist on the remote" (HTTP 404) from
/// transport/server failures (feature-matrix §D5-D6). Only [notFound] may
/// trigger the upload-local-as-new sync path; treating [error] as "missing"
/// can overwrite remote data and cascade into cross-device record deletion.
class RemoteFile {
  /// Outcome of the download attempt.
  final RemoteFileStatus status;

  /// File content when [status] is [RemoteFileStatus.found].
  final String? content;

  /// Strong or raw ETag from the response headers (may be null or absent).
  final String? etag;

  /// Error message when [status] is [RemoteFileStatus.error].
  final String? error;

  /// Classified error category when [status] is [RemoteFileStatus.error].
  final SyncErrorCategory errorCategory;

  /// Optional HTTP status code observed on the response.
  final int? statusCode;

  /// Optional retry delay parsed from an HTTP `Retry-After` header.
  final Duration? retryAfter;

  /// Optional UTC server clock parsed from the HTTP `Date` header.
  final DateTime? serverDate;

  /// Purpose: Create a found result with downloaded content.
  /// Inputs: [content] file body; optional [etag] and [serverDate].
  /// Returns: A [RemoteFile] with [RemoteFileStatus.found].
  /// Side effects: None.
  /// Notes: None.
  const RemoteFile.found(
    String this.content, {
    this.etag,
    this.serverDate,
    this.statusCode = 200,
  }) : status = RemoteFileStatus.found,
       error = null,
       errorCategory = SyncErrorCategory.none,
       retryAfter = null;

  /// Purpose: Create a not-found result for HTTP 404.
  /// Inputs: Optional [serverDate].
  /// Returns: A [RemoteFile] with [RemoteFileStatus.notFound].
  /// Side effects: None.
  /// Notes: None.
  const RemoteFile.notFound({this.serverDate})
    : status = RemoteFileStatus.notFound,
      content = null,
      etag = null,
      error = null,
      errorCategory = SyncErrorCategory.notFound,
      statusCode = 404,
      retryAfter = null;

  /// Purpose: Create an error result for any non-404 failure.
  /// Inputs: [error] message and optional classification metadata.
  /// Returns: A [RemoteFile] with [RemoteFileStatus.error].
  /// Side effects: None.
  /// Notes: None.
  const RemoteFile.failure(
    String this.error, {
    this.errorCategory = SyncErrorCategory.unknown,
    this.statusCode,
    this.retryAfter,
    this.serverDate,
  }) : status = RemoteFileStatus.error,
       content = null,
       etag = null;
}

/// Detailed result of a remote upload (direct, chunked v2, or staged MOVE).
class UploadResult {
  /// Purpose: Create an upload result value.
  /// Inputs: Success/failure flags, classification, and optional headers.
  /// Returns: A new [UploadResult].
  /// Side effects: None.
  /// Notes: None.
  const UploadResult({
    this.is412 = false,
    this.error,
    this.uncertainWrite = false,
    this.unsupported = false,
    this.statusCode,
    this.etag,
    this.errorCategory = SyncErrorCategory.none,
    this.retryAfter,
    this.serverDate,
  });

  /// True when an `If-Match` or `If-None-Match` precondition returned HTTP 412.
  final bool is412;

  /// Human-readable error message, or null when the upload succeeded.
  final String? error;

  /// True when the write timed out or disconnected after bytes may have been
  /// sent, so the remote state is unknown and must be reconciled before retry.
  final bool uncertainWrite;

  /// True when an advanced upload method (chunked v2 or MOVE) is unsupported
  /// by the server and the caller may fall back safely.
  final bool unsupported;

  /// Optional HTTP status code returned by the server.
  final int? statusCode;

  /// Optional ETag returned by the server on success.
  final String? etag;

  /// Classified error category.
  final SyncErrorCategory errorCategory;

  /// Optional delay parsed from `Retry-After`.
  final Duration? retryAfter;

  /// Optional UTC server clock parsed from `Date`.
  final DateTime? serverDate;

  /// Purpose: Report whether the upload completed cleanly.
  /// Inputs: None.
  /// Returns: True when [error] is null and [is412] is false.
  /// Side effects: None.
  /// Notes: None.
  bool get ok => error == null && !is412;
}

/// Detailed connection probe result distinguishing reachability, missing
/// collections, auth errors, and Nextcloud capabilities.
class ConnectionCheckResult {
  /// Purpose: Create a connection check result.
  /// Inputs: Reachability flags, status code, classification, and server date.
  /// Returns: A new [ConnectionCheckResult].
  /// Side effects: None.
  /// Notes: None.
  const ConnectionCheckResult({
    required this.reachable,
    required this.collectionExists,
    this.statusCode,
    this.error,
    this.errorCategory = SyncErrorCategory.none,
    this.serverDate,
    this.isNextcloudFilesEndpoint = false,
  });

  /// True when the server accepted credentials (HTTP 207 or 404).
  final bool reachable;

  /// True when the target remote collection already exists (HTTP 207).
  final bool collectionExists;

  /// Observed HTTP status code, or null on transport exception.
  final int? statusCode;

  /// Error description when not reachable.
  final String? error;

  /// Classified error category.
  final SyncErrorCategory errorCategory;

  /// Optional UTC server clock parsed from `Date`.
  final DateTime? serverDate;

  /// Whether the configured URL matches Nextcloud's `/remote.php/dav/files/`.
  final bool isNextcloudFilesEndpoint;
}

/// Detailed outcome of a remote MKCOL collection creation request.
class EnsureDirResult {
  /// Purpose: Create a collection-creation outcome.
  /// Inputs: [ok], [alreadyExisted], optional [statusCode], [error], and
  /// [errorCategory].
  /// Returns: A new [EnsureDirResult].
  /// Side effects: None.
  /// Notes: None.
  const EnsureDirResult({
    required this.ok,
    this.alreadyExisted = false,
    this.statusCode,
    this.error,
    this.errorCategory = SyncErrorCategory.none,
  });

  /// True when the collection was created or already existed.
  final bool ok;

  /// True when the server reported the collection already existed (e.g. 405).
  final bool alreadyExisted;

  /// Observed HTTP status code, if any.
  final int? statusCode;

  /// Failure description when [ok] is false.
  final String? error;

  /// Classified error category.
  final SyncErrorCategory errorCategory;
}

/// Detailed outcome of reading the remote `.lock` file.
class RemoteLockRead {
  /// Purpose: Create a detailed remote lock read result.
  /// Inputs: [lock], [etag], [error], [isCorrupt], [errorCategory],
  /// [serverDate], and [retryAfter].
  /// Returns: A new [RemoteLockRead].
  /// Side effects: None.
  /// Notes: None.
  const RemoteLockRead({
    this.lock,
    this.etag,
    this.error,
    this.isCorrupt = false,
    this.errorCategory = SyncErrorCategory.none,
    this.serverDate,
    this.retryAfter,
  });

  /// Parsed remote upload lock, or null when missing/corrupt/errored.
  final WebDAVUploadLock? lock;

  /// Strong ETag from the remote `.lock` response (null if absent or weak).
  final String? etag;

  /// Transport or HTTP error message, or null when readable/missing.
  final String? error;

  /// True when `.lock` existed on the server but could not be parsed as valid
  /// lock JSON.
  final bool isCorrupt;

  /// Classified error category.
  final SyncErrorCategory errorCategory;

  /// Optional UTC server clock parsed from `Date`.
  final DateTime? serverDate;

  /// Optional delay parsed from `Retry-After`.
  final Duration? retryAfter;
}

/// Outcome status of listing a remote sub-directory via PROPFIND Depth:1.
enum RemoteListingStatus { found, notFound, error }

/// Detailed outcome of listing a remote sub-directory.
class RemoteListingResult {
  /// Purpose: Create a remote listing result.
  /// Inputs: [status], optional [entries], [statusCode], [error], and
  /// [errorCategory].
  /// Returns: A new [RemoteListingResult].
  /// Side effects: None.
  /// Notes: None.
  const RemoteListingResult({
    required this.status,
    this.entries,
    this.statusCode,
    this.error,
    this.errorCategory = SyncErrorCategory.none,
  });

  /// Discriminated listing outcome.
  final RemoteListingStatus status;

  /// Direct child file names when [status] is [RemoteListingStatus.found].
  final Set<String>? entries;

  /// HTTP status code, if any.
  final int? statusCode;

  /// Failure text when [status] is [RemoteListingStatus.error].
  final String? error;

  /// Classified error category.
  final SyncErrorCategory errorCategory;
}

/// Purpose: Classify an HTTP status code into a [SyncErrorCategory].
/// Inputs: [statusCode].
/// Returns: Matching [SyncErrorCategory].
/// Side effects: None.
/// Notes: Used by transport methods and task-level retry scheduling.
SyncErrorCategory classifyHttpStatus(int statusCode) {
  if (statusCode >= 200 && statusCode < 300) return SyncErrorCategory.none;
  return switch (statusCode) {
    401 => SyncErrorCategory.authFailed,
    403 => SyncErrorCategory.permissionDenied,
    404 => SyncErrorCategory.notFound,
    408 => SyncErrorCategory.timeout,
    409 => SyncErrorCategory.conflict,
    412 => SyncErrorCategory.preconditionFailed,
    423 => SyncErrorCategory.remoteLocked,
    429 => SyncErrorCategory.rateLimited,
    507 => SyncErrorCategory.quotaExceeded,
    >= 500 && < 600 => SyncErrorCategory.serverError,
    _ => SyncErrorCategory.unknown,
  };
}

/// Purpose: Classify a thrown transport exception into a [SyncErrorCategory].
/// Inputs: [error].
/// Returns: Matching [SyncErrorCategory].
/// Side effects: None.
/// Notes: None.
SyncErrorCategory classifyNetworkError(Object error) {
  if (error is SyncCancelledException) return SyncErrorCategory.cancelled;
  if (error is TimeoutException) return SyncErrorCategory.timeout;
  if (error is SocketException ||
      error is HttpException ||
      error is http.ClientException ||
      error is HandshakeException) {
    return SyncErrorCategory.networkUnavailable;
  }
  return SyncErrorCategory.unknown;
}

/// Purpose: Infer a [SyncErrorCategory] from an error message string when a
/// caller (such as an existing app facade) passes only text without an
/// explicit category.
/// Inputs: [message].
/// Returns: Best-effort [SyncErrorCategory].
/// Side effects: None.
/// Notes: Recognizes standard HTTP codes, lock contention messages, anomaly
/// errors, and common Dart transport exception names.
SyncErrorCategory inferSyncErrorCategoryFromMessage(String? message) {
  if (message == null || message.trim().isEmpty) {
    return SyncErrorCategory.unknown;
  }
  final lower = message.toLowerCase();
  if (lower.contains('cancelled') || lower.contains('canceled')) {
    return SyncErrorCategory.cancelled;
  }
  if (lower.contains('another device is uploading') ||
      lower.contains('another device started uploading') ||
      lower.contains('upload lock was lost') ||
      lower.contains('http 423')) {
    return SyncErrorCategory.remoteLocked;
  }
  if (lower.contains('abnormal remote deletion') ||
      lower.contains('disappeared unexpectedly') ||
      lower.contains('local sync base is unreadable')) {
    return SyncErrorCategory.dataAnomaly;
  }
  if (lower.contains('uncertain')) {
    return SyncErrorCategory.uncertainWrite;
  }
  if (lower.contains('timeoutexception') || lower.contains('timed out')) {
    return SyncErrorCategory.timeout;
  }
  if (lower.contains('socketexception') ||
      lower.contains('clientexception') ||
      lower.contains('handshakeexception') ||
      lower.contains('failed host lookup') ||
      lower.contains('network is unreachable') ||
      lower.contains('connection refused') ||
      lower.contains('connection reset') ||
      lower.contains('network down')) {
    return SyncErrorCategory.networkUnavailable;
  }
  final httpMatch = RegExp(r'\bhttp\s+(\d{3})\b').firstMatch(lower);
  if (httpMatch != null) {
    final code = int.tryParse(httpMatch.group(1)!);
    if (code != null) return classifyHttpStatus(code);
  }
  return SyncErrorCategory.unknown;
}

/// Purpose: Parse an HTTP `Date` header into UTC [DateTime].
/// Inputs: [header] raw header string.
/// Returns: UTC [DateTime], or null when absent/unparseable.
/// Side effects: None.
/// Notes: Uses `HttpDate.parse` (RFC 1123 / RFC 850 / asctime).
DateTime? parseHttpDate(String? header) {
  if (header == null || header.trim().isEmpty) return null;
  try {
    return HttpDate.parse(header.trim()).toUtc();
  } catch (_) {
    return null;
  }
}

/// Purpose: Parse an HTTP `Retry-After` header (delta-seconds or HTTP-date).
/// Inputs: [header] raw header string and [now] UTC reference time.
/// Returns: Positive [Duration] (capped at 1 hour), or null when absent or
/// unparseable.
/// Side effects: None.
/// Notes: None.
Duration? parseHttpRetryAfter(String? header, {DateTime? now}) {
  if (header == null) return null;
  final trimmed = header.trim();
  if (trimmed.isEmpty) return null;
  final seconds = int.tryParse(trimmed);
  if (seconds != null) {
    if (seconds <= 0) return Duration.zero;
    return Duration(seconds: seconds.clamp(0, 3600));
  }
  final target = parseHttpDate(trimmed);
  if (target == null) return null;
  final diff = target.difference((now ?? DateTime.now()).toUtc());
  if (diff.isNegative) return Duration.zero;
  return diff > const Duration(hours: 1) ? const Duration(hours: 1) : diff;
}

/// Purpose: Report whether [serverUrl] targets a Nextcloud WebDAV files root
/// (`/remote.php/dav/files/<user>`).
/// Inputs: [serverUrl].
/// Returns: True when [serverUrl] contains `/remote.php/dav/files/<user>`.
/// Side effects: None.
/// Notes: Used by [SafeUploadStrategy.nextcloudChunkingAuto] to enable
/// Chunking NG v2 automatically for real Nextcloud servers without altering
/// generic WebDAV transcripts.
bool isNextcloudFilesUrl(String serverUrl) =>
    nextcloudUploadsBaseUrl(serverUrl) != null;

/// Purpose: Derive the Nextcloud Chunking NG v2 uploads base URL from a
/// Nextcloud files endpoint URL.
/// Inputs: [serverUrl] (e.g. `https://host/remote.php/dav/files/alice`).
/// Returns: Uploads base URL (e.g. `https://host/remote.php/dav/uploads/alice`),
/// or null if [serverUrl] is not a Nextcloud DAV files URL.
/// Side effects: None.
/// Notes: Preserves any sub-path prefix before `/remote.php/dav/files/`.
String? nextcloudUploadsBaseUrl(String serverUrl) {
  final uri = Uri.tryParse(serverUrl.trim());
  if (uri == null || !uri.hasScheme || uri.host.isEmpty) return null;
  const marker = '/remote.php/dav/files/';
  final path = uri.path;
  final idx = path.indexOf(marker);
  if (idx == -1) return null;
  final rest = path.substring(idx + marker.length);
  final userEnd = rest.indexOf('/');
  final user = userEnd == -1 ? rest : rest.substring(0, userEnd);
  if (user.isEmpty) return null;
  final prefix = path.substring(0, idx);
  final uploadsUri = uri.replace(
    path: '$prefix/remote.php/dav/uploads/$user',
    query: null,
    fragment: null,
  );
  return uploadsUri.toString();
}

/// Purpose: Parse a WebDAV PROPFIND Depth:1 XML multistatus body into direct
/// child file names, honoring namespaces, XML entities, `<resourcetype>`, and
/// per-propstat status codes.
/// Inputs: [xmlBody] raw XML text; optional [collectionPath] to skip the
/// queried collection entry itself even when trailing slashes differ.
/// Returns: Set of direct child file basenames.
/// Side effects: None.
/// Notes: Handles both prefixed (`<d:response>`, `<D:href>`) and unprefixed
/// (`<response>`, `<href>`) elements. Falls back to `<href>` scanning only
/// when a non-standard server omits `<response>` blocks.
Set<String> parsePropfindMultistatus(
  String xmlBody, {
  String? collectionPath,
}) {
  final sanitized = xmlBody.replaceAll(
    RegExp(r'<!--[\s\S]*?-->'),
    '',
  );
  final normalizedCollection = collectionPath == null
      ? null
      : _normalizeDavPath(collectionPath);

  final responsePattern = RegExp(
    r'<(?:\w+:)?response\b[^>]*>([\s\S]*?)</(?:\w+:)?response>',
    caseSensitive: false,
  );
  final hrefPattern = RegExp(
    r'<(?:\w+:)?href\b[^>]*>([\s\S]*?)</(?:\w+:)?href>',
    caseSensitive: false,
  );
  final propstatPattern = RegExp(
    r'<(?:\w+:)?propstat\b[^>]*>([\s\S]*?)</(?:\w+:)?propstat>',
    caseSensitive: false,
  );
  final statusPattern = RegExp(
    r'<(?:\w+:)?status\b[^>]*>([\s\S]*?)</(?:\w+:)?status>',
    caseSensitive: false,
  );
  final collectionTagPattern = RegExp(
    r'<(?:\w+:)?collection\b',
    caseSensitive: false,
  );

  final names = <String>{};
  final responseMatches = responsePattern.allMatches(sanitized).toList();
  if (responseMatches.isNotEmpty) {
    for (final match in responseMatches) {
      final block = match.group(1)!;
      final hrefMatch = hrefPattern.firstMatch(block);
      if (hrefMatch == null) continue;
      final rawHref = _decodeXmlEntities(hrefMatch.group(1)!.trim());
      final decodedHref = _safeDecodeUri(rawHref);
      if (decodedHref.isEmpty || decodedHref.endsWith('/')) continue;

      final propstats = propstatPattern.allMatches(block).toList();
      if (propstats.isNotEmpty) {
        var hasOkStatus = false;
        var isCollection = false;
        for (final ps in propstats) {
          final psBody = ps.group(1)!;
          final statusText = statusPattern.firstMatch(psBody)?.group(1) ?? '';
          final isOk =
              statusText.isEmpty ||
              RegExp(r'\b2\d\d\b').hasMatch(statusText);
          if (isOk) {
            hasOkStatus = true;
            if (collectionTagPattern.hasMatch(psBody)) {
              isCollection = true;
            }
          }
        }
        if (!hasOkStatus || isCollection) continue;
      } else if (collectionTagPattern.hasMatch(block)) {
        continue;
      }

      if (normalizedCollection != null &&
          _normalizeDavPath(decodedHref) == normalizedCollection) {
        continue;
      }

      final fileName = p.posix.basename(decodedHref);
      if (fileName.isNotEmpty && fileName != '.' && fileName != '..') {
        names.add(fileName);
      }
    }
    return names;
  }

  // Fallback for minimal non-standard XML containing bare <href> tags.
  for (final match in hrefPattern.allMatches(sanitized)) {
    final decodedHref = _safeDecodeUri(
      _decodeXmlEntities(match.group(1)!.trim()),
    );
    if (decodedHref.isEmpty || decodedHref.endsWith('/')) continue;
    if (normalizedCollection != null &&
        _normalizeDavPath(decodedHref) == normalizedCollection) {
      continue;
    }
    final fileName = p.posix.basename(decodedHref);
    if (fileName.isNotEmpty && fileName != '.' && fileName != '..') {
      names.add(fileName);
    }
  }
  return names;
}

/// Purpose: Decode common XML character entities in an element body.
/// Inputs: [input] raw XML text.
/// Returns: Unescaped text.
/// Side effects: None.
/// Notes: Internal helper.
String _decodeXmlEntities(String input) {
  if (!input.contains('&')) return input;
  return input
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'")
      .replaceAllMapped(RegExp(r'&#x([0-9a-fA-F]+);'), (m) {
        final code = int.tryParse(m.group(1)!, radix: 16);
        return code == null ? m.group(0)! : String.fromCharCode(code);
      })
      .replaceAllMapped(RegExp(r'&#([0-9]+);'), (m) {
        final code = int.tryParse(m.group(1)!);
        return code == null ? m.group(0)! : String.fromCharCode(code);
      });
}

/// Purpose: Decode percent-encoded URI paths tolerantly.
/// Inputs: [value] raw href string.
/// Returns: Decoded string, or original [value] on malformed escapes.
/// Side effects: None.
/// Notes: Internal helper.
String _safeDecodeUri(String value) {
  try {
    return Uri.decodeFull(value);
  } catch (_) {
    return value;
  }
}

/// Purpose: Normalize a DAV path for collection self-entry comparison.
/// Inputs: [rawPath] full URL or path.
/// Returns: Path without trailing slash.
/// Side effects: None.
/// Notes: Internal helper.
String _normalizeDavPath(String rawPath) {
  final parsed = Uri.tryParse(rawPath);
  var path = (parsed != null && parsed.hasScheme) ? parsed.path : rawPath;
  while (path.length > 1 && path.endsWith('/')) {
    path = path.substring(0, path.length - 1);
  }
  return path;
}

/// Pure WebDAV transport client (feature-matrix §A-§D).
class WebDavClient {
  /// Purpose: Create a WebDAV transport client.
  /// Inputs: [config] server/path/credentials; [httpClient] optional injected
  /// client; [lockTtl], [heartbeatInterval], [propfindTimeout], [retryDelay],
  /// optional [maxPropfindBytes] (default 4 MiB), and optional
  /// [cancellationToken].
  /// Returns: A new [WebDavClient].
  /// Side effects: None until network methods are called.
  /// Notes: When [httpClient] is null, this instance reuses one owned
  /// `http.Client` and closes it when [close] or [cancellationToken] fires,
  /// preventing socket leaks and aborting stuck requests on timeout/cancel.
  /// Injected clients are never closed by [WebDavClient].
  WebDavClient(
    this.config, {
    http.Client? httpClient,
    this.lockTtl = const Duration(seconds: 60),
    this.heartbeatInterval = const Duration(seconds: 20),
    this.propfindTimeout = const Duration(seconds: 15),
    this.retryDelay = const Duration(seconds: 1),
    this.maxPropfindBytes = 4 * 1024 * 1024,
    SyncCancellationToken? cancellationToken,
  }) : _injectedClient = httpClient,
       _cancellationToken = cancellationToken {
    if (_cancellationToken != null) {
      _cancelListener = _abortOwnedClient;
      _cancellationToken.addListener(_cancelListener!);
    }
  }

  /// WebDAV server/path/credentials.
  final WebDAVConfig config;

  /// Injected HTTP client (never closed by this client).
  final http.Client? _injectedClient;

  /// Owned HTTP client created lazily when [_injectedClient] is null.
  http.Client? _ownedClient;

  /// Optional cancellation token linked to this client's lifetime.
  final SyncCancellationToken? _cancellationToken;
  void Function()? _cancelListener;

  /// Remote lock TTL (feature-matrix §B5, default 60s).
  final Duration lockTtl;

  /// Heartbeat refresh interval (feature-matrix §B6, default 20s).
  final Duration heartbeatInterval;

  /// PROPFIND listing timeout (feature-matrix §A18/§C-P4, default 15s).
  final Duration propfindTimeout;

  /// Base retry backoff; actual delay = `retryDelay * attemptIndex`
  /// (feature-matrix §D1, default 1s → 1s then 2s).
  final Duration retryDelay;

  /// Maximum PROPFIND response body size accepted in bytes (default 4 MiB).
  final int maxPropfindBytes;

  /// Most recent server-minus-local UTC clock skew observed from HTTP `Date`
  /// headers, if any.
  Duration? _lastServerClockSkew;

  /// Purpose: Return the most recently observed server-minus-local clock skew.
  /// Inputs: None.
  /// Returns: [Duration] (`serverUtc - localUtc`), or null if no `Date` header
  /// was observed yet.
  /// Side effects: None.
  /// Notes: Used by lock expiry checks to tolerate local clock drift.
  Duration? get lastServerClockSkew => _lastServerClockSkew;

  /// Lock TTL in seconds (derived from [lockTtl]).
  int get lockTtlSeconds => lockTtl.inSeconds;

  /// Remote `.lock` file name (feature-matrix §B1).
  static const lockFileName = '.lock';

  /// Purpose: Close any owned HTTP client and unregister cancellation hooks.
  /// Inputs: None.
  /// Returns: None.
  /// Side effects: Closes the underlying owned `http.Client` (aborting pending
  /// requests) when no client was injected.
  /// Notes: Always call in a `finally` block once a sync session finishes.
  void close() {
    if (_cancellationToken != null && _cancelListener != null) {
      _cancellationToken.removeListener(_cancelListener!);
      _cancelListener = null;
    }
    _abortOwnedClient();
  }

  /// Purpose: Close and discard the owned HTTP client if active.
  /// Inputs: None.
  /// Returns: None.
  /// Side effects: Closes [_ownedClient] and clears the reference.
  /// Notes: Internal helper; never touches [_injectedClient].
  void _abortOwnedClient() {
    final owned = _ownedClient;
    _ownedClient = null;
    if (owned != null) {
      try {
        owned.close();
      } catch (_) {}
    }
  }

  /// Purpose: Obtain an HTTP client for a request.
  /// Inputs: None.
  /// Returns: The injected client or the lazily allocated owned client.
  /// Side effects: May allocate [_ownedClient]; throws if cancelled.
  /// Notes: Internal helper.
  http.Client _clientForCall() {
    _cancellationToken?.throwIfCancelled();
    final injected = _injectedClient;
    if (injected != null) return injected;
    return _ownedClient ??= http.Client();
  }

  /// Purpose: Record observed server clock skew from an HTTP `Date` header.
  /// Inputs: [headers] response headers.
  /// Returns: Parsed UTC server [DateTime], or null when absent.
  /// Side effects: Updates [_lastServerClockSkew] when valid.
  /// Notes: Internal helper.
  DateTime? _observeServerDate(Map<String, String> headers) {
    final date = parseHttpDate(headers['date']);
    if (date != null) {
      _lastServerClockSkew = date.difference(DateTime.now().toUtc());
    }
    return date;
  }

  /// Purpose: Run an HTTP future with a timeout that actively aborts the owned
  /// client socket on expiration so timed-out requests do not outlive the call.
  /// Inputs: [operation] future and [timeout] limit.
  /// Returns: The operation result.
  /// Side effects: May close [_ownedClient] when [TimeoutException] fires.
  /// Notes: Internal helper.
  Future<T> _withAbortTimeout<T>(
    Future<T> Function() operation,
    Duration timeout,
  ) async {
    _cancellationToken?.throwIfCancelled();
    try {
      return await operation().timeout(timeout);
    } on TimeoutException {
      if (_injectedClient == null) {
        _abortOwnedClient();
      }
      rethrow;
    }
  }

  /// Purpose: Consume and discard a streamed response body.
  /// Inputs: [response] the streamed response whose body is not needed.
  /// Returns: A future completing once the body is drained, fails, or 10s pass.
  /// Side effects: Reads (and discards) the response byte stream.
  /// Notes: Internal helper.
  static Future<void> _drainBody(http.StreamedResponse response) async {
    try {
      await response.stream.drain<void>().timeout(const Duration(seconds: 10));
    } catch (_) {}
  }

  /// Purpose: Read a streamed response body as UTF-8 with both byte-size and
  /// deadline caps so stalled or huge responses cannot hang or exhaust memory.
  /// Inputs: [response], [timeout], [maxBytes].
  /// Returns: Decoded UTF-8 body string.
  /// Side effects: Reads [response.stream]; throws on timeout or overflow.
  /// Notes: Internal helper used for PROPFIND XML responses.
  Future<String> _readStreamedUtf8Capped(
    http.StreamedResponse response, {
    required Duration timeout,
    required int maxBytes,
  }) async {
    final builder = BytesBuilder(copy: false);
    var total = 0;
    final completer = Completer<Uint8List>();
    late final StreamSubscription<List<int>> sub;
    sub = response.stream.listen(
      (chunk) {
        total += chunk.length;
        if (total > maxBytes) {
          sub.cancel();
          if (!completer.isCompleted) {
            completer.completeError(
              HttpException('PROPFIND response exceeded $maxBytes bytes'),
            );
          }
          return;
        }
        builder.add(chunk);
      },
      onDone: () {
        if (!completer.isCompleted) {
          completer.complete(builder.takeBytes());
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!completer.isCompleted) {
          completer.completeError(error, stackTrace);
        }
      },
      cancelOnError: true,
    );
    try {
      final bytes = await _withAbortTimeout(() => completer.future, timeout);
      return utf8.decode(bytes);
    } catch (_) {
      await sub.cancel();
      rethrow;
    }
  }

  // ── URL / auth helpers ──

  /// Purpose: Build the full remote URL for [fileName].
  /// Inputs: [fileName] remote file name or sub-path.
  /// Returns: Full URL string.
  /// Side effects: None.
  /// Notes: feature-matrix §A5. Strips trailing `/` from `serverUrl`, ensures
  /// `remotePath` ends with `/`. Keeps existing unencoded ASCII path layout so
  /// transcripts match byte-for-byte.
  String remoteFileUrl(String fileName) {
    final base = config.serverUrl.endsWith('/')
        ? config.serverUrl.substring(0, config.serverUrl.length - 1)
        : config.serverUrl;
    final path = config.remotePath.endsWith('/')
        ? config.remotePath
        : '${config.remotePath}/';
    return '$base$path$fileName';
  }

  /// Purpose: Build a safely encoded request [Uri] for [fileName] without
  /// altering already-safe ASCII URLs.
  /// Inputs: [fileName] remote file name or sub-path.
  /// Returns: Parsed [Uri].
  /// Side effects: None.
  /// Notes: Safely percent-encodes characters such as spaces, `#`, `?`, or
  /// non-ASCII segments when constructing requests.
  Uri buildRequestUri(String fileName) {
    final raw = remoteFileUrl(fileName);
    final baseUri = Uri.tryParse(config.serverUrl.trim());
    if (baseUri == null || !baseUri.hasScheme) {
      return Uri.parse(raw);
    }
    final hasSpecialChars = fileName.contains(RegExp(r'[\s#?%]')) ||
        fileName.runes.any((r) => r > 0x7E);
    if (!hasSpecialChars) {
      return Uri.parse(raw);
    }
    final trailingSlash = fileName.endsWith('/');
    final baseSegments = baseUri.pathSegments.where((s) => s.isNotEmpty);
    final remoteSegments = config.remotePath
        .split('/')
        .where((s) => s.isNotEmpty);
    final fileSegments = fileName.split('/').where((s) => s.isNotEmpty);
    final encodedPath =
        '/${[...baseSegments, ...remoteSegments, ...fileSegments].map(Uri.encodeComponent).join('/')}'
        '${trailingSlash ? '/' : ''}';
    return baseUri.replace(path: encodedPath, query: null, fragment: null);
  }

  /// Purpose: Build HTTP Basic auth headers.
  /// Inputs: None.
  /// Returns: `Map<String, String>` with the `Authorization` header.
  /// Side effects: None.
  /// Notes: feature-matrix §A6 — identical Base64 encoding across all apps.
  Map<String, String> authHeaders() {
    final creds = base64Encode(
      utf8.encode('${config.username}:${config.password}'),
    );
    return {'Authorization': 'Basic $creds'};
  }

  /// Purpose: Return [etag] only when it is a strong ETag usable for lock or
  /// data preconditions.
  /// Inputs: [etag] from a download response, possibly null or weak (`W/...`).
  /// Returns: The strong ETag, or null when absent/weak.
  /// Side effects: None.
  /// Notes: Weak ETags must not be used in `If-Match` preconditions (RFC 9110).
  static String? strongEtag(String? etag) {
    if (etag == null || etag.trim().isEmpty || etag.startsWith('W/')) {
      return null;
    }
    return etag;
  }

  // ── Retry ──

  /// Purpose: Retry a network operation on transient failures while respecting
  /// cancellation.
  /// Inputs: [attempt] closure; [shouldRetry] optional predicate on the
  /// successful result; [retries] extra attempts after the first (default 2).
  /// Returns: `Future<T>` — the last attempt's value, or rethrows its error.
  /// Side effects: Waits `retryDelay * 1` then `retryDelay * 2` between
  /// attempts.
  /// Notes: feature-matrix §D1-D4. Retries on `SocketException`,
  /// `TimeoutException`, `http.ClientException`, `HttpException` and on
  /// [shouldRetry] (used for HTTP 5xx). Never retries [SyncCancelledException].
  Future<T> withRetry<T>(
    Future<T> Function() attempt, {
    bool Function(T value)? shouldRetry,
    int retries = 2,
  }) async {
    var attemptIndex = 0;
    while (true) {
      _cancellationToken?.throwIfCancelled();
      try {
        final value = await attempt();
        if (attemptIndex < retries && (shouldRetry?.call(value) ?? false)) {
          attemptIndex += 1;
          await _delayWithCancel(retryDelay * attemptIndex);
          continue;
        }
        return value;
      } on SyncCancelledException {
        rethrow;
      } on Object catch (e) {
        if (_cancellationToken?.isCancelled ?? false) {
          throw SyncCancelledException(_cancellationToken?.reason);
        }
        final transient =
            e is SocketException ||
            e is TimeoutException ||
            e is http.ClientException ||
            e is HttpException;
        if (!transient || attemptIndex >= retries) rethrow;
        attemptIndex += 1;
        await _delayWithCancel(retryDelay * attemptIndex);
      }
    }
  }

  /// Purpose: Delay between retry attempts while waking early if cancelled.
  /// Inputs: [duration].
  /// Returns: A future completing after [duration], or throwing on cancel.
  /// Side effects: None.
  /// Notes: Internal helper.
  Future<void> _delayWithCancel(Duration duration) async {
    if (duration <= Duration.zero) {
      _cancellationToken?.throwIfCancelled();
      return;
    }
    final token = _cancellationToken;
    if (token == null) {
      await Future<void>.delayed(duration);
      return;
    }
    token.throwIfCancelled();
    await Future.any<void>([
      Future<void>.delayed(duration),
      token.whenCancelled,
    ]);
    token.throwIfCancelled();
  }

  // ── Verbs ──

  /// Purpose: Test the WebDAV connection via PROPFIND Depth:0 and return a
  /// structured diagnosis distinguishing reachability, missing collection, and
  /// auth/transport errors.
  /// Inputs: None.
  /// Returns: [ConnectionCheckResult].
  /// Side effects: Performs network I/O.
  /// Notes: 10s timeout; drains response body. Both 207 and 404 count as
  /// reachable (feature-matrix §A9-§A10).
  Future<ConnectionCheckResult> checkConnection() async {
    final isNextcloud = isNextcloudFilesUrl(config.serverUrl);
    try {
      final base = config.serverUrl.endsWith('/')
          ? config.serverUrl.substring(0, config.serverUrl.length - 1)
          : config.serverUrl;
      final url = Uri.parse('$base${config.remotePath}/');
      final request = http.Request('PROPFIND', url);
      request.headers.addAll(authHeaders());
      request.headers['Depth'] = '0';
      request.headers['Content-Type'] = 'application/xml';
      request.body =
          '<?xml version="1.0"?><d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/></d:prop></d:propfind>';

      final client = _clientForCall();
      final streamed = await _withAbortTimeout(
        () => client.send(request),
        const Duration(seconds: 10),
      );
      final serverDate = _observeServerDate(streamed.headers);
      await _drainBody(streamed);
      final status = streamed.statusCode;
      if (status == 207 || status == 404) {
        return ConnectionCheckResult(
          reachable: true,
          collectionExists: status == 207,
          statusCode: status,
          serverDate: serverDate,
          isNextcloudFilesEndpoint: isNextcloud,
        );
      }
      return ConnectionCheckResult(
        reachable: false,
        collectionExists: false,
        statusCode: status,
        error: 'HTTP $status',
        errorCategory: classifyHttpStatus(status),
        serverDate: serverDate,
        isNextcloudFilesEndpoint: isNextcloud,
      );
    } catch (e) {
      return ConnectionCheckResult(
        reachable: false,
        collectionExists: false,
        error: '$e',
        errorCategory: classifyNetworkError(e),
        isNextcloudFilesEndpoint: isNextcloud,
      );
    }
  }

  /// Purpose: Test the WebDAV connection via PROPFIND Depth:0.
  /// Inputs: None.
  /// Returns: `true` when the server returns HTTP 207 or 404.
  /// Side effects: Performs network I/O.
  /// Notes: Delegates to [checkConnection] (feature-matrix §A9-§A10).
  Future<bool> testConnection() async => (await checkConnection()).reachable;

  /// Purpose: Ensure the remote base directory exists via MKCOL and report a
  /// structured result distinguishing creation, already-existing, auth errors,
  /// and missing parent collections.
  /// Inputs: None.
  /// Returns: [EnsureDirResult].
  /// Side effects: Performs network I/O.
  /// Notes: HTTP 200/201/204/405 are treated as success (405 Method Not
  /// Allowed is RFC 4918's standard "collection already exists" response).
  Future<EnsureDirResult> ensureRemoteDirChecked() async {
    try {
      final base = config.serverUrl.endsWith('/')
          ? config.serverUrl.substring(0, config.serverUrl.length - 1)
          : config.serverUrl;
      final url = Uri.parse('$base${config.remotePath}/');
      final request = http.Request('MKCOL', url);
      request.headers.addAll(authHeaders());
      final client = _clientForCall();
      final streamed = await _withAbortTimeout(
        () => client.send(request),
        const Duration(seconds: 10),
      );
      _observeServerDate(streamed.headers);
      await _drainBody(streamed);
      final code = streamed.statusCode;
      if ((code >= 200 && code < 300) || code == 405) {
        return EnsureDirResult(
          ok: true,
          alreadyExisted: code == 405,
          statusCode: code,
        );
      }
      return EnsureDirResult(
        ok: false,
        statusCode: code,
        error: 'HTTP $code',
        errorCategory: classifyHttpStatus(code),
      );
    } catch (e) {
      return EnsureDirResult(
        ok: false,
        error: '$e',
        errorCategory: classifyNetworkError(e),
      );
    }
  }

  /// Purpose: Ensure the remote base directory exists via MKCOL.
  /// Inputs: None.
  /// Returns: None.
  /// Side effects: Performs network I/O.
  /// Notes: feature-matrix §A11. Swallows all errors.
  Future<void> ensureRemoteDir() async {
    await ensureRemoteDirChecked();
  }

  /// Purpose: Ensure a remote sub-directory exists via MKCOL and return a
  /// structured result.
  /// Inputs: [name] sub-directory name.
  /// Returns: [EnsureDirResult].
  /// Side effects: Performs network I/O.
  /// Notes: HTTP 200/201/204/405 count as success.
  Future<EnsureDirResult> ensureRemoteSubDirChecked(String name) async {
    try {
      final url = buildRequestUri('$name/');
      final request = http.Request('MKCOL', url);
      request.headers.addAll(authHeaders());
      final client = _clientForCall();
      final streamed = await _withAbortTimeout(
        () => client.send(request),
        const Duration(seconds: 10),
      );
      _observeServerDate(streamed.headers);
      await _drainBody(streamed);
      final code = streamed.statusCode;
      if ((code >= 200 && code < 300) || code == 405) {
        return EnsureDirResult(
          ok: true,
          alreadyExisted: code == 405,
          statusCode: code,
        );
      }
      return EnsureDirResult(
        ok: false,
        statusCode: code,
        error: 'HTTP $code',
        errorCategory: classifyHttpStatus(code),
      );
    } catch (e) {
      return EnsureDirResult(
        ok: false,
        error: '$e',
        errorCategory: classifyNetworkError(e),
      );
    }
  }

  /// Purpose: Ensure a remote sub-directory exists via MKCOL.
  /// Inputs: [name] sub-directory name.
  /// Returns: None.
  /// Side effects: Performs network I/O.
  /// Notes: feature-matrix §A12. Swallows all errors.
  Future<void> ensureRemoteSubDir(String name) async {
    await ensureRemoteSubDirChecked(name);
  }

  /// Purpose: Download a remote data file with a discriminated outcome.
  /// Inputs: [name] remote file name.
  /// Returns: [RemoteFile] — [RemoteFileStatus.found] with content/ETag on 200,
  /// [RemoteFileStatus.notFound] on 404, [RemoteFileStatus.error] on any other
  /// failure.
  /// Side effects: Performs network I/O.
  /// Notes: feature-matrix §A15/§D5-§D6. 30s timeout. Retries on 5xx. Decodes
  /// bytes strictly as UTF-8.
  Future<RemoteFile> download(String name) async {
    try {
      final url = buildRequestUri(name);
      final response = await withRetry(
        () => _withAbortTimeout(
          () => _clientForCall().get(url, headers: authHeaders()),
          const Duration(seconds: 30),
        ),
        shouldRetry: (r) => r.statusCode >= 500 && r.statusCode != 507,
      );
      final serverDate = _observeServerDate(response.headers);
      if (response.statusCode == 200) {
        return RemoteFile.found(
          utf8.decode(response.bodyBytes),
          etag: response.headers['etag'],
          serverDate: serverDate,
          statusCode: response.statusCode,
        );
      }
      if (response.statusCode == 404) {
        return RemoteFile.notFound(serverDate: serverDate);
      }
      return RemoteFile.failure(
        'HTTP ${response.statusCode}',
        errorCategory: classifyHttpStatus(response.statusCode),
        statusCode: response.statusCode,
        retryAfter: parseHttpRetryAfter(
          response.headers['retry-after'],
          now: serverDate,
        ),
        serverDate: serverDate,
      );
    } catch (e) {
      return RemoteFile.failure(
        '$e',
        errorCategory: classifyNetworkError(e),
      );
    }
  }

  /// Purpose: Upload string content to a remote WebDAV path and return full
  /// uncertainty and error-classification details.
  /// Inputs: [name] remote file name; [content] UTF-8 body; optional
  /// [ifMatchEtag], [ifNoneMatchAll], [retries].
  /// Returns: [UploadResult] classifying confirmed success, 412, definite
  /// failure, or uncertain write.
  /// Side effects: Performs network I/O; may create/replace the remote file.
  /// Notes: `TimeoutException`, socket/client/HTTP disconnects, and gateway
  /// 502/503/504 errors are flagged with `uncertainWrite: true` so the sync
  /// engine reconciles remote state instead of blindly overwriting.
  Future<UploadResult> uploadDetailed(
    String name,
    String content, {
    String? ifMatchEtag,
    bool ifNoneMatchAll = false,
    int retries = 2,
  }) async {
    try {
      final url = buildRequestUri(name);
      final bodyBytes = utf8.encode(content);
      final response = await withRetry(
        () => _withAbortTimeout(
          () => _clientForCall().put(
            url,
            headers: {
              ...authHeaders(),
              'Content-Type': 'application/octet-stream',
              'If-Match': ?ifMatchEtag,
              if (ifNoneMatchAll) 'If-None-Match': '*',
            },
            body: bodyBytes,
          ),
          const Duration(seconds: 30),
        ),
        shouldRetry: (r) => r.statusCode >= 500 && r.statusCode != 507,
        retries: retries,
      );
      final serverDate = _observeServerDate(response.headers);
      if (response.statusCode == 412) {
        return UploadResult(
          is412: true,
          error: 'conditional WebDAV PUT failed (HTTP 412)',
          statusCode: 412,
          errorCategory: SyncErrorCategory.preconditionFailed,
          serverDate: serverDate,
        );
      }
      if (response.statusCode >= 200 && response.statusCode < 300) {
        return UploadResult(
          statusCode: response.statusCode,
          etag: response.headers['etag'],
          serverDate: serverDate,
        );
      }
      final code = response.statusCode;
      final isUncertainHttp = code == 408 || code == 502 || code == 503 || code == 504;
      return UploadResult(
        error: 'HTTP $code',
        statusCode: code,
        uncertainWrite: isUncertainHttp,
        errorCategory: classifyHttpStatus(code),
        retryAfter: parseHttpRetryAfter(
          response.headers['retry-after'],
          now: serverDate,
        ),
        serverDate: serverDate,
      );
    } catch (e) {
      final isUncertain =
          e is TimeoutException ||
          e is SocketException ||
          e is HttpException ||
          e is http.ClientException;
      return UploadResult(
        error: '$e',
        uncertainWrite: isUncertain,
        errorCategory: isUncertain
            ? SyncErrorCategory.uncertainWrite
            : classifyNetworkError(e),
      );
    }
  }

  /// Purpose: Upload string content to a remote WebDAV path.
  /// Inputs: [name] remote file name; [content] string body; [ifMatchEtag]
  /// optional strong ETag for conditional PUT; [ifNoneMatchAll] create-only
  /// flag; [retries] extra attempts (0 for `.lock` writes, §D4).
  /// Returns: `({bool is412, String? error})` — null error on success.
  /// Side effects: Performs network I/O; may create/replace the remote file.
  /// Notes: Backward-compatible wrapper over [uploadDetailed].
  Future<({bool is412, String? error})> upload(
    String name,
    String content, {
    String? ifMatchEtag,
    bool ifNoneMatchAll = false,
    int retries = 2,
  }) async {
    final result = await uploadDetailed(
      name,
      content,
      ifMatchEtag: ifMatchEtag,
      ifNoneMatchAll: ifNoneMatchAll,
      retries: retries,
    );
    return (is412: result.is412, error: result.error);
  }

  /// Purpose: Atomically replace an existing remote file using Nextcloud
  /// Chunking NG v2 (`MKCOL .../uploads/<user>/<id>`, `PUT .../00000001`,
  /// `MOVE .../.file`) so an interrupted upload cannot truncate the server
  /// copy in place.
  /// Inputs: [name] destination file name under `remotePath`; [bytes] complete
  /// payload; [uploadId] unique session folder name; optional [ifMatchEtag]
  /// and [ifNoneMatchAll].
  /// Returns: [UploadResult] (`unsupported: true` when the server does not
  /// offer Chunking NG v2).
  /// Side effects: Creates/cleans a temporary upload session under
  /// `/remote.php/dav/uploads/<user>/<uploadId>` and MOVEs `.file` to the
  /// target path.
  /// Notes: Directly mirrors Nextcloud-MyGo patch 0018. Cleans up the chunk
  /// session on failure.
  Future<UploadResult> uploadChunkedV2(
    String name,
    List<int> bytes, {
    required String uploadId,
    String? ifMatchEtag,
    bool ifNoneMatchAll = false,
  }) async {
    final uploadsBase = nextcloudUploadsBaseUrl(config.serverUrl);
    if (uploadsBase == null) {
      return const UploadResult(
        unsupported: true,
        error: 'Nextcloud Chunking v2 endpoint not available',
      );
    }

    final sessionUrl = '$uploadsBase/$uploadId';
    final destinationUrl = buildRequestUri(name).toString();
    var createdSession = false;

    try {
      // 1. Create the chunk upload session collection.
      final mkcolReq = http.Request('MKCOL', Uri.parse(sessionUrl));
      mkcolReq.headers.addAll(authHeaders());
      final mkcolRes = await _withAbortTimeout(
        () => _clientForCall().send(mkcolReq),
        const Duration(seconds: 15),
      );
      final mkcolDate = _observeServerDate(mkcolRes.headers);
      await _drainBody(mkcolRes);
      if (mkcolRes.statusCode == 404 ||
          mkcolRes.statusCode == 405 ||
          mkcolRes.statusCode == 501) {
        return UploadResult(
          unsupported: true,
          statusCode: mkcolRes.statusCode,
          error: 'Chunking v2 unsupported (HTTP ${mkcolRes.statusCode})',
          serverDate: mkcolDate,
        );
      }
      if (mkcolRes.statusCode < 200 || mkcolRes.statusCode >= 300) {
        return UploadResult(
          error: 'HTTP ${mkcolRes.statusCode}',
          statusCode: mkcolRes.statusCode,
          errorCategory: classifyHttpStatus(mkcolRes.statusCode),
          serverDate: mkcolDate,
        );
      }
      createdSession = true;

      // 2. Upload the complete payload into chunk 00000001.
      final chunkRes = await _withAbortTimeout(
        () => _clientForCall().put(
          Uri.parse('$sessionUrl/00000001'),
          headers: {
            ...authHeaders(),
            'Content-Type': 'application/octet-stream',
            'OC-Total-Length': '${bytes.length}',
          },
          body: bytes,
        ),
        const Duration(seconds: 30),
      );
      final chunkDate = _observeServerDate(chunkRes.headers);
      if (chunkRes.statusCode < 200 || chunkRes.statusCode >= 300) {
        await _deleteRawUrl(sessionUrl);
        return UploadResult(
          error: 'HTTP ${chunkRes.statusCode}',
          statusCode: chunkRes.statusCode,
          errorCategory: classifyHttpStatus(chunkRes.statusCode),
          retryAfter: parseHttpRetryAfter(
            chunkRes.headers['retry-after'],
            now: chunkDate,
          ),
          serverDate: chunkDate,
        );
      }

      // 3. Assemble and atomically MOVE into place on the server.
      final moveReq = http.Request('MOVE', Uri.parse('$sessionUrl/.file'));
      moveReq.headers.addAll({
        ...authHeaders(),
        'Destination': destinationUrl,
        'Overwrite': ifNoneMatchAll ? 'F' : 'T',
        'OC-Total-Length': '${bytes.length}',
        'If-Match': ?ifMatchEtag,
      });
      final moveRes = await _withAbortTimeout(
        () => _clientForCall().send(moveReq),
        const Duration(seconds: 30),
      );
      final moveDate = _observeServerDate(moveRes.headers);
      await _drainBody(moveRes);
      if (moveRes.statusCode == 412) {
        await _deleteRawUrl(sessionUrl);
        return UploadResult(
          is412: true,
          error: 'conditional WebDAV PUT failed (HTTP 412)',
          statusCode: 412,
          errorCategory: SyncErrorCategory.preconditionFailed,
          serverDate: moveDate,
        );
      }
      if (moveRes.statusCode == 405 || moveRes.statusCode == 501) {
        await _deleteRawUrl(sessionUrl);
        return UploadResult(
          unsupported: true,
          statusCode: moveRes.statusCode,
          error: 'Chunking v2 MOVE unsupported (HTTP ${moveRes.statusCode})',
          serverDate: moveDate,
        );
      }
      if (moveRes.statusCode >= 200 && moveRes.statusCode < 300) {
        return UploadResult(
          statusCode: moveRes.statusCode,
          etag: moveRes.headers['etag'],
          serverDate: moveDate,
        );
      }
      final code = moveRes.statusCode;
      final isUncertainHttp =
          code == 408 || code == 502 || code == 503 || code == 504;
      await _deleteRawUrl(sessionUrl);
      return UploadResult(
        error: 'HTTP $code',
        statusCode: code,
        uncertainWrite: isUncertainHttp,
        errorCategory: classifyHttpStatus(code),
        retryAfter: parseHttpRetryAfter(
          moveRes.headers['retry-after'],
          now: moveDate,
        ),
        serverDate: moveDate,
      );
    } catch (e) {
      if (createdSession) {
        await _deleteRawUrl(sessionUrl);
      }
      final isUncertain =
          e is TimeoutException ||
          e is SocketException ||
          e is HttpException ||
          e is http.ClientException;
      return UploadResult(
        error: '$e',
        uncertainWrite: isUncertain,
        errorCategory: isUncertain
            ? SyncErrorCategory.uncertainWrite
            : classifyNetworkError(e),
      );
    }
  }

  /// Purpose: Upload to a hidden temporary sibling file and atomically `MOVE`
  /// it into [name] on generic WebDAV servers.
  /// Inputs: [name] destination file name; [content] UTF-8 body; [tempName]
  /// temporary file name; optional [ifMatchEtag] and [ifNoneMatchAll].
  /// Returns: [UploadResult] (`unsupported: true` when `MOVE` is unsupported).
  /// Side effects: Creates/moves/cleans [tempName] on the remote server.
  /// Notes: Prevents in-place truncation on generic WebDAV servers that
  /// support atomic `MOVE`.
  Future<UploadResult> uploadStagedWithMove(
    String name,
    String content, {
    required String tempName,
    String? ifMatchEtag,
    bool ifNoneMatchAll = false,
  }) async {
    final putRes = await uploadDetailed(tempName, content, retries: 0);
    if (!putRes.ok) {
      await delete(tempName);
      return putRes;
    }

    try {
      final moveReq = http.Request('MOVE', buildRequestUri(tempName));
      moveReq.headers.addAll({
        ...authHeaders(),
        'Destination': buildRequestUri(name).toString(),
        'Overwrite': ifNoneMatchAll ? 'F' : 'T',
        'If-Match': ?ifMatchEtag,
      });
      final moveRes = await _withAbortTimeout(
        () => _clientForCall().send(moveReq),
        const Duration(seconds: 30),
      );
      final moveDate = _observeServerDate(moveRes.headers);
      await _drainBody(moveRes);
      if (moveRes.statusCode == 412) {
        await delete(tempName);
        return UploadResult(
          is412: true,
          error: 'conditional WebDAV PUT failed (HTTP 412)',
          statusCode: 412,
          errorCategory: SyncErrorCategory.preconditionFailed,
          serverDate: moveDate,
        );
      }
      if (moveRes.statusCode == 405 || moveRes.statusCode == 501) {
        await delete(tempName);
        return UploadResult(
          unsupported: true,
          statusCode: moveRes.statusCode,
          error: 'WebDAV MOVE unsupported (HTTP ${moveRes.statusCode})',
          serverDate: moveDate,
        );
      }
      if (moveRes.statusCode >= 200 && moveRes.statusCode < 300) {
        return UploadResult(
          statusCode: moveRes.statusCode,
          etag: moveRes.headers['etag'],
          serverDate: moveDate,
        );
      }
      final code = moveRes.statusCode;
      final isUncertainHttp =
          code == 408 || code == 502 || code == 503 || code == 504;
      await delete(tempName);
      return UploadResult(
        error: 'HTTP $code',
        statusCode: code,
        uncertainWrite: isUncertainHttp,
        errorCategory: classifyHttpStatus(code),
        retryAfter: parseHttpRetryAfter(
          moveRes.headers['retry-after'],
          now: moveDate,
        ),
        serverDate: moveDate,
      );
    } catch (e) {
      await delete(tempName);
      final isUncertain =
          e is TimeoutException ||
          e is SocketException ||
          e is HttpException ||
          e is http.ClientException;
      return UploadResult(
        error: '$e',
        uncertainWrite: isUncertain,
        errorCategory: isUncertain
            ? SyncErrorCategory.uncertainWrite
            : classifyNetworkError(e),
      );
    }
  }

  /// Purpose: Best-effort DELETE of an arbitrary remote URL (e.g. a temporary
  /// chunking upload session).
  /// Inputs: [rawUrl].
  /// Returns: A future completing after best-effort cleanup.
  /// Side effects: Sends HTTP DELETE; swallows all errors.
  /// Notes: Internal helper.
  Future<void> _deleteRawUrl(String rawUrl) async {
    try {
      await _withAbortTimeout(
        () => _clientForCall().delete(Uri.parse(rawUrl), headers: authHeaders()),
        const Duration(seconds: 10),
      );
    } catch (_) {}
  }

  /// Purpose: Upload binary bytes to a remote WebDAV path, with optional
  /// create-only precondition (`If-None-Match: *`).
  /// Inputs: [name] remote file name; [bytes] binary body; optional
  /// [ifNoneMatchAll].
  /// Returns: None.
  /// Side effects: Performs network I/O.
  /// Notes: feature-matrix §A14. 120s timeout. Retries on 5xx. Throws
  /// `Exception('HTTP $code')` on non-2xx.
  Future<void> uploadBytes(
    String name,
    Uint8List bytes, {
    bool ifNoneMatchAll = false,
  }) async {
    final url = buildRequestUri(name);
    final response = await withRetry(
      () => _withAbortTimeout(
        () => _clientForCall().put(
          url,
          headers: {
            ...authHeaders(),
            'Content-Type': 'application/octet-stream',
            if (ifNoneMatchAll) 'If-None-Match': '*',
          },
          body: bytes,
        ),
        const Duration(seconds: 120),
      ),
      shouldRetry: (r) => r.statusCode >= 500 && r.statusCode != 507,
    );
    _observeServerDate(response.headers);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception('HTTP ${response.statusCode}');
    }
  }

  /// Purpose: Download binary bytes from a remote WebDAV path.
  /// Inputs: [name] remote file name.
  /// Returns: `Future<Uint8List>` — the file bytes.
  /// Side effects: Performs network I/O.
  /// Notes: feature-matrix §A16. 120s timeout. Retries on 5xx. Throws
  /// `Exception('HTTP $code')` on non-200.
  Future<Uint8List> downloadBytes(String name) async {
    final url = buildRequestUri(name);
    final response = await withRetry(
      () => _withAbortTimeout(
        () => _clientForCall().get(url, headers: authHeaders()),
        const Duration(seconds: 120),
      ),
      shouldRetry: (r) => r.statusCode >= 500 && r.statusCode != 507,
    );
    _observeServerDate(response.headers);
    if (response.statusCode == 200) return response.bodyBytes;
    throw Exception('HTTP ${response.statusCode}');
  }

  /// Purpose: Delete a remote file and report whether deletion succeeded or
  /// the resource was already gone.
  /// Inputs: [name] remote file name; [etag] optional `If-Match` ETag.
  /// Returns: Structured delete outcome.
  /// Side effects: Performs network I/O.
  /// Notes: 10s timeout. HTTP 2xx, 404, and 412 (already replaced by another
  /// holder) mean this client's lock entry is no longer active on the server.
  Future<
    ({
      bool deletedOrAbsent,
      bool is412,
      int? statusCode,
      String? error,
      SyncErrorCategory errorCategory,
    })
  >
  deleteWithResult(String name, {String? etag}) async {
    try {
      final response = await _withAbortTimeout(
        () => _clientForCall().delete(
          buildRequestUri(name),
          headers: {...authHeaders(), 'If-Match': ?etag},
        ),
        const Duration(seconds: 10),
      );
      _observeServerDate(response.headers);
      final code = response.statusCode;
      if ((code >= 200 && code < 300) || code == 404) {
        return (
          deletedOrAbsent: true,
          is412: false,
          statusCode: code,
          error: null,
          errorCategory: SyncErrorCategory.none,
        );
      }
      if (code == 412) {
        return (
          deletedOrAbsent: true,
          is412: true,
          statusCode: code,
          error: 'HTTP 412',
          errorCategory: SyncErrorCategory.preconditionFailed,
        );
      }
      return (
        deletedOrAbsent: false,
        is412: false,
        statusCode: code,
        error: 'HTTP $code',
        errorCategory: classifyHttpStatus(code),
      );
    } catch (e) {
      return (
        deletedOrAbsent: false,
        is412: false,
        statusCode: null,
        error: '$e',
        errorCategory: classifyNetworkError(e),
      );
    }
  }

  /// Purpose: Delete a remote file.
  /// Inputs: [name] remote file name; [etag] optional `If-Match` ETag.
  /// Returns: None.
  /// Side effects: Performs network I/O.
  /// Notes: feature-matrix §A17. Swallows all errors.
  Future<void> delete(String name, {String? etag}) async {
    await deleteWithResult(name, etag: etag);
  }

  /// Purpose: List direct child file names in a remote sub-directory via
  /// PROPFIND Depth:1, distinguishing 207 found, 404 absent, and failure.
  /// Inputs: [name] sub-directory name.
  /// Returns: [RemoteListingResult].
  /// Side effects: Performs network I/O.
  /// Notes: Parses multistatus XML with namespace, entity, status, and
  /// `<resourcetype><collection/></resourcetype>` awareness, with both body
  /// timeout and [maxPropfindBytes] cap.
  Future<RemoteListingResult> listSubDirDetailed(String name) async {
    try {
      final url = buildRequestUri('$name/');
      final streamed = await withRetry(() {
        final request = http.Request('PROPFIND', url);
        request.headers.addAll(authHeaders());
        request.headers['Depth'] = '1';
        request.headers['Content-Type'] = 'application/xml';
        request.body =
            '<?xml version="1.0"?><d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/></d:prop></d:propfind>';
        return _withAbortTimeout(
          () => _clientForCall().send(request),
          propfindTimeout,
        );
      }, shouldRetry: (r) => r.statusCode >= 500 && r.statusCode != 507);
      _observeServerDate(streamed.headers);
      if (streamed.statusCode == 404) {
        await _drainBody(streamed);
        return const RemoteListingResult(
          status: RemoteListingStatus.notFound,
          statusCode: 404,
          errorCategory: SyncErrorCategory.notFound,
        );
      }
      if (streamed.statusCode != 207) {
        await _drainBody(streamed);
        return RemoteListingResult(
          status: RemoteListingStatus.error,
          statusCode: streamed.statusCode,
          error: 'HTTP ${streamed.statusCode}',
          errorCategory: classifyHttpStatus(streamed.statusCode),
        );
      }

      final body = await _readStreamedUtf8Capped(
        streamed,
        timeout: propfindTimeout,
        maxBytes: maxPropfindBytes,
      );
      final names = parsePropfindMultistatus(
        body,
        collectionPath: url.path,
      );
      return RemoteListingResult(
        status: RemoteListingStatus.found,
        entries: names,
        statusCode: 207,
      );
    } catch (e) {
      return RemoteListingResult(
        status: RemoteListingStatus.error,
        error: '$e',
        errorCategory: classifyNetworkError(e),
      );
    }
  }

  /// Purpose: List file names in a remote sub-directory via PROPFIND Depth:1.
  /// Inputs: [name] sub-directory name.
  /// Returns: `Future<Set<String>?>` — file names, or `null` when the listing
  /// failed or the directory does not exist (unknown remote state).
  /// Side effects: Performs network I/O.
  /// Notes: Backward-compatible wrapper over [listSubDirDetailed].
  Future<Set<String>?> listSubDir(String name) async {
    final result = await listSubDirDetailed(name);
    return result.status == RemoteListingStatus.found ? result.entries : null;
  }

  // ── Remote upload-lock primitives ──

  /// Purpose: Read and parse the remote `.lock` file with corruption and
  /// server-date diagnostics.
  /// Inputs: None.
  /// Returns: [RemoteLockRead].
  /// Side effects: Performs network I/O.
  /// Notes: Distinguishes absent (404), corrupt JSON (`isCorrupt: true`), and
  /// transport error (`error != null`).
  Future<RemoteLockRead> readRemoteUploadLockDetailed() async {
    final remote = await download(lockFileName);
    if (remote.status == RemoteFileStatus.error) {
      return RemoteLockRead(
        error: remote.error,
        errorCategory: remote.errorCategory,
        serverDate: remote.serverDate,
        retryAfter: remote.retryAfter,
      );
    }
    if (remote.status == RemoteFileStatus.notFound || remote.content == null) {
      return RemoteLockRead(serverDate: remote.serverDate);
    }
    try {
      final json = jsonDecode(remote.content!) as Map<String, dynamic>;
      return RemoteLockRead(
        lock: WebDAVUploadLock.fromJson(json),
        etag: strongEtag(remote.etag),
        serverDate: remote.serverDate,
      );
    } catch (_) {
      return RemoteLockRead(
        etag: strongEtag(remote.etag),
        isCorrupt: true,
        serverDate: remote.serverDate,
      );
    }
  }

  /// Purpose: Read and parse the remote `.lock` file.
  /// Inputs: None.
  /// Returns: `({WebDAVUploadLock? lock, String? etag, String? error})`.
  /// Side effects: Performs network I/O.
  /// Notes: Backward-compatible wrapper over [readRemoteUploadLockDetailed].
  Future<({WebDAVUploadLock? lock, String? etag, String? error})>
  readRemoteUploadLock() async {
    final detailed = await readRemoteUploadLockDetailed();
    return (lock: detailed.lock, etag: detailed.etag, error: detailed.error);
  }

  /// Purpose: Write the remote `.lock` file with optional preconditions.
  /// Inputs: [lock] the lock value; [ifMatchEtag] optional `If-Match`;
  /// [ifNoneMatchAll] create-only flag.
  /// Returns: Upload result `({is412, error})`.
  /// Side effects: Performs network I/O; may create/replace `.lock`.
  /// Notes: feature-matrix §B10. Uses `retries: 0` so a retried create-only
  /// PUT cannot misreport lock contention (§D4).
  Future<({bool is412, String? error})> writeRemoteUploadLock(
    WebDAVUploadLock lock, {
    String? ifMatchEtag,
    bool ifNoneMatchAll = false,
  }) {
    return upload(
      lockFileName,
      jsonEncode(lock.toJson()),
      ifMatchEtag: ifMatchEtag,
      ifNoneMatchAll: ifNoneMatchAll,
      retries: 0,
    );
  }

  /// Purpose: Delete the remote `.lock` file.
  /// Inputs: [etag] optional `If-Match` ETag.
  /// Returns: None.
  /// Side effects: Performs network I/O.
  /// Notes: feature-matrix §A17/§B. Swallows all errors.
  Future<void> deleteRemoteUploadLock({String? etag}) {
    return delete(lockFileName, etag: etag);
  }

  // ── Heartbeat ──

  /// Purpose: Run a transfer while heartbeat-refreshing the held upload lock.
  /// Inputs: [refreshLock] closure that re-writes the remote/local lock;
  /// [operation] the in-flight transfer; optional [onRefreshError] invoked
  /// when [refreshLock] throws so callers can mark the lease lost and abort
  /// further writes.
  /// Returns: The operation's result.
  /// Side effects: Periodically calls [refreshLock] at [heartbeatInterval]
  /// until [operation] completes.
  /// Notes: feature-matrix §B6. Awaits any in-flight refresh before returning
  /// so a trailing refresh cannot re-create `.lock` after release. When
  /// [onRefreshError] is omitted, refresh exceptions stay swallowed (matching
  /// legacy behavior).
  Future<T> withLockHeartbeat<T>({
    required Future<void> Function() refreshLock,
    required Future<T> Function() operation,
    void Function(Object error)? onRefreshError,
  }) async {
    var refreshing = false;
    Future<void>? inFlight;
    final timer = Timer.periodic(heartbeatInterval, (_) {
      if (refreshing) return;
      refreshing = true;
      inFlight = () async {
        try {
          await refreshLock();
        } catch (error) {
          if (onRefreshError != null) {
            try {
              onRefreshError(error);
            } catch (_) {}
          }
        } finally {
          refreshing = false;
        }
      }();
    });
    try {
      return await operation();
    } finally {
      timer.cancel();
      await inFlight;
    }
  }
}

part of 'replica.dart';

/// A classified transport failure with no request body, URL or credentials.
final class ReplicaHttpException implements Exception {
  /// Purpose: Retain the HTTP status and optional server retry hint.
  /// Inputs: Status code and retry delay.
  /// Returns: A classified error.
  /// Side effects: None.
  /// Notes: Timed-out writes are reconciled from the durable outgoing batch.
  const ReplicaHttpException(this.status, this.retryAfter);
  final int status;
  final Duration? retryAfter;

  /// Purpose: Format a safe diagnostic.
  /// Inputs: None.
  /// Returns: Status only.
  /// Side effects: None.
  /// Notes: Never includes the server response body.
  @override
  String toString() => 'WebDAV HTTP $status';
}

typedef _Response = ({int status, Uint8List bytes, String? etag});

/// Purpose: Reject weak, absent or malformed validators for compare-and-set.
/// Inputs: Response containing a current representation.
/// Returns: A strong HTTP entity tag.
/// Side effects: None.
/// Notes: Never substitutes a wildcard for a missing validator.
String _strong(_Response response) {
  final tag = WebDavClient.strongEtag(response.etag);
  if (tag == null || !RegExp(r'^"[^"\x00-\x20\x7f]*"$').hasMatch(tag)) {
    throw UnsupportedError('Strong ETag required');
  }
  return tag;
}

/// Purpose: Resolve the configured application collection once, including explicit empty paths.
/// Inputs: Current endpoint and application path.
/// Returns: A canonical URI with a trailing slash.
/// Side effects: None.
/// Notes: Root paths do not inherit a second app name or a common parent.
Uri _applicationRoot(WebDAVConfig config) {
  final base = Uri.parse(config.serverUrl.trim());
  if (!config.isConfigured ||
      !{'http', 'https'}.contains(base.scheme) ||
      base.host.isEmpty ||
      base.userInfo.isNotEmpty ||
      base.hasQuery ||
      base.hasFragment) {
    throw ArgumentError('Invalid WebDAV endpoint');
  }
  final parts = [
    ...base.pathSegments.where((s) => s.isNotEmpty),
    ...config.remotePath.trim().split('/').where((s) => s.isNotEmpty),
  ];
  for (final part in parts) {
    if (part == '.' ||
        part == '..' ||
        part.contains(RegExp(r'[\\/\x00-\x1f]'))) {
      throw ArgumentError('Invalid collection path');
    }
  }
  return base.replace(pathSegments: [...parts, '']);
}

/// Purpose: Bind an installation to one normalized root and account.
/// Inputs: Endpoint configuration. Returns: A password-independent fingerprint.
/// Side effects: None. Notes: Password rotation preserves the binding.
String _endpoint(WebDAVConfig config) => sha256Hex(
  jsonEncode([_applicationRoot(config).toString(), config.username]),
);

/// Transport limited to static names, generated IDs and validated hashes under v2/.
final class _Dav {
  /// Purpose: Scope a session to a single app collection.
  /// Inputs: Authorized config and an HTTP client owned by the caller.
  /// Returns: Session transport.
  /// Side effects: None.
  /// Notes: Endpoint fingerprint excludes credentials apart from account identity.
  _Dav(this.config, this.client, this.token) : root = _applicationRoot(config);
  final WebDAVConfig config;
  final http.Client client;
  final SyncCancellationToken token;
  final Uri root;

  /// Purpose: Bind local progress to the exact resolved remote directory.
  /// Inputs: None.
  /// Returns: Credential-free digest.
  /// Side effects: None.
  /// Notes: The same application ID is independently checked in every descriptor.
  String get endpoint => _endpoint(config);

  /// Purpose: Issue a single bounded, non-redirecting WebDAV request.
  /// Inputs: Static relative target, method, optional validators, payload and allowed statuses.
  /// Returns: Bounded body and entity tag.
  /// Side effects: One authenticated request without implicit retries.
  /// Notes: Null target is reserved for creating the configured collection.
  Future<_Response> request(
    String verb,
    String? target, {
    List<int>? bytes,
    String? match,
    String? noneMatch,
    Set<int> accept = const {200},
    int limit = 262144,
    bool legacyRead = false,
  }) async {
    final Uri address;
    if (legacyRead) {
      if (verb != 'GET' || target == null || bytes != null) {
        throw ArgumentError('Read-only legacy source');
      }
      final parts = target.split('/');
      if (parts.length != 1 &&
          !(parts.length == 2 && parts.first == 'images')) {
        throw ArgumentError('Invalid legacy object');
      }
      _checkName(parts.last);
      address = root.replace(
        pathSegments: [
          ...root.pathSegments.where((part) => part.isNotEmpty),
          ...parts,
        ],
      );
    } else {
      address = target == null ? root : root.resolve('v2/$target');
    }
    token.throwIfCancelled();
    if (target != null &&
        (!address.path.startsWith(
              legacyRead ? root.path : root.resolve('v2/').path,
            ) ||
            address.origin != root.origin)) {
      throw ArgumentError('Invalid WebDAV object path');
    }
    final abort = Completer<void>();
    final request =
        http.AbortableRequest(verb, address, abortTrigger: abort.future)
          ..followRedirects = false
          ..headers.addAll({
            ...WebDavClient(config).authHeaders(),
            'Cache-Control': 'no-cache, no-store',
            'Accept-Encoding': 'identity',
            'If-Match': ?match,
            'If-None-Match': ?noneMatch,
          });
    if (bytes != null) request.bodyBytes = bytes;
    final timeout = Duration(
      seconds: limit > 262144 || (bytes?.length ?? 0) > 262144 ? 120 : 30,
    );
    void cancel() {
      if (!abort.isCompleted) abort.complete();
    }

    token.addListener(cancel);
    final timer = Timer(timeout, cancel);
    try {
      final response = await client.send(request).timeout(timeout);
      final sink = BytesBuilder(copy: false);
      await for (final chunk in response.stream.timeout(timeout)) {
        if (sink.length + chunk.length > limit) {
          throw const FormatException('Response too large');
        }
        sink.add(chunk);
      }
      if (!accept.contains(response.statusCode)) {
        throw ReplicaHttpException(
          response.statusCode,
          parseHttpRetryAfter(response.headers['retry-after']),
        );
      }
      token.throwIfCancelled();
      return (
        status: response.statusCode,
        bytes: sink.takeBytes(),
        etag: response.headers['etag'],
      );
    } finally {
      token.removeListener(cancel);
      timer.cancel();
      cancel();
    }
  }

  /// Purpose: Create an app-owned collection on initial setup only.
  /// Inputs: Relative directory.
  /// Returns: Completion.
  /// Side effects: Sends MKCOL.
  /// Notes: A subsequent probe validates an already present collection.
  Future<void> mkdir(String? path) async {
    await request('MKCOL', path, accept: const {201, 405});
  }

  /// Purpose: Compare-and-set or exclusively create one remote file.
  /// Inputs: Path, immutable bytes and optionally the observed strong ETag.
  /// Returns: False on competing publication.
  /// Side effects: Sends exactly one conditional PUT.
  /// Notes: A 412 is never interpreted as proof of a failed earlier write.
  Future<bool> put(String path, List<int> bytes, {String? match}) async {
    final result = await request(
      'PUT',
      path,
      bytes: bytes,
      match: match,
      noneMatch: match == null ? '*' : null,
      accept: const {200, 201, 204, 412},
    );
    return result.status != 412;
  }

  /// Purpose: Verify create-only semantics, competing writes and stale ETag rejection.
  /// Inputs: None.
  /// Returns: Completion only on a verified server.
  /// Side effects: Creates and removes a random disposable probe in v2/.
  /// Notes: A probe cannot certify crash atomicity on an arbitrary server.
  Future<void> probe() async {
    final name = 'probe-${_uuid.v4()}';
    const first = [1, 2, 3];
    // Same-sized writes expose servers whose tag depends only on length and
    // a low-resolution modification timestamp.
    const second = [4, 5, 6];
    const other = [7, 8, 9];
    var created = false;
    try {
      final createdResults = await Future.wait([
        put(name, first),
        put(name, second),
      ]);
      created = createdResults.any((v) => v);
      if (createdResults[0] == createdResults[1] || await put(name, other)) {
        throw UnsupportedError('Exclusive creation failed');
      }
      final initial = await request('GET', name);
      final expected = createdResults[0] ? first : second;
      if (sha256BytesHex(initial.bytes) != sha256BytesHex(expected)) {
        throw UnsupportedError('Create verification failed');
      }
      final etag = _strong(initial);
      final alternate = createdResults[0] ? second : first;
      final results = await Future.wait([
        put(name, alternate, match: etag),
        put(name, other, match: etag),
      ]);
      if (results[0] == results[1] || await put(name, first, match: etag)) {
        throw UnsupportedError('Conditional replacement failed');
      }
      final after = await request('GET', name);
      if (_strong(after) == etag ||
          sha256BytesHex(after.bytes) !=
              sha256BytesHex(results[0] ? alternate : other)) {
        throw UnsupportedError('Read-after-write verification failed');
      }
    } finally {
      if (created) {
        await request('DELETE', name, accept: const {200, 204, 404});
      }
    }
  }

  /// Purpose: Transfer and verify an immutable content-addressed object.
  /// Inputs: Owned directory, digest and optional upload bytes.
  /// Returns: Verified remote bytes.
  /// Side effects: Optional create-only PUT followed by GET.
  /// Notes: A truncated staging object may be repaired once with its exact validator.
  Future<Uint8List> object(String path, String hash, [Uint8List? bytes]) async {
    if (!_digestPattern.hasMatch(hash)) {
      throw const FormatException('Invalid object id');
    }
    if (bytes != null) {
      if (sha256BytesHex(bytes) != hash) {
        throw const FormatException('Local object mismatch');
      }
      await put('$path/$hash', bytes);
    }
    var response = await request('GET', '$path/$hash', limit: _maxObject);
    if (bytes != null && sha256BytesHex(response.bytes) != hash) {
      await put('$path/$hash', bytes, match: _strong(response));
      response = await request('GET', '$path/$hash', limit: _maxObject);
    }
    if (sha256BytesHex(response.bytes) != hash) {
      throw const FormatException('Invalid remote object');
    }
    return response.bytes;
  }
}

part of 'replica.dart';

/// A classified transport failure with no request body, URL or credentials.
final class ReplicaHttpException implements Exception {
  /// Purpose: Retain the HTTP status and optional server retry hint.
  /// Inputs: Status code, retry delay and optional HTTP verb.
  /// Returns: A classified error.
  /// Side effects: None.
  /// Notes: Timed-out writes are reconciled from the durable outgoing batch.
  const ReplicaHttpException(this.status, this.retryAfter, {this.method});
  final int status;
  final Duration? retryAfter;
  final String? method;

  /// Purpose: Format a safe diagnostic.
  /// Inputs: None.
  /// Returns: Status only.
  /// Side effects: None.
  /// Notes: Never includes the server response body.
  @override
  String toString() => 'WebDAV HTTP $status';
}

typedef _Response = ({
  int status,
  Uint8List bytes,
  String? etag,
  Stopwatch? readAge,
});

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

  /// Purpose: Address a parent within the user-selected directory hierarchy.
  /// Inputs: Number of trailing remotePath components to omit.
  /// Returns: Validated collection URI. Side effects: None.
  /// Notes: The server URL and its ancestors are never MKCOL targets.
  Uri _parent(int omit) {
    final depth = config.remotePath
        .trim()
        .split('/')
        .where((s) => s.isNotEmpty)
        .length;
    if (omit <= 0 || omit >= depth) throw ArgumentError('Invalid parent');
    final parts = root.pathSegments;
    return root.replace(
      pathSegments: [...parts.take(parts.length - 1 - omit), ''],
    );
  }

  /// Purpose: Issue a single bounded, non-redirecting WebDAV request.
  /// Inputs: Static relative target, method, optional validators, payload and allowed statuses.
  /// Returns: Bounded body and entity tag.
  /// Side effects: One authenticated request without implicit retries.
  /// Notes: Only MKCOL may address the configured collection or a parent in remotePath.
  Future<_Response> request(
    String verb,
    String? target, {
    List<int>? bytes,
    String? match,
    String? noneMatch,
    Set<int> accept = const {200},
    int limit = 262144,
    bool legacyRead = false,
    int omitFolders = 0,
  }) async {
    final Uri address;
    if (target == null) {
      if (verb != 'MKCOL' || legacyRead) {
        throw ArgumentError('Invalid collection request');
      }
      address = omitFolders == 0 ? root : _parent(omitFolders);
    } else if (legacyRead) {
      if (verb != 'GET' || bytes != null) {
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
      address = root.resolve('v2/$target');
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
          method: verb,
        );
      }
      token.throwIfCancelled();
      // A Nextcloud 304 can omit OC-ETag even when a 200 includes it.
      final nextcloudRead =
          verb == 'GET' &&
          !legacyRead &&
          (root.path.contains('/remote.php/') ||
              response.headers.containsKey('oc-etag') ||
              response.headers.containsKey('x-user-id'));
      return (
        status: response.statusCode,
        bytes: sink.takeBytes(),
        etag: response.headers['etag'],
        readAge: nextcloudRead ? (Stopwatch()..start()) : null,
      );
    } finally {
      token.removeListener(cancel);
      timer.cancel();
      cancel();
    }
  }

  /// Purpose: Keep Nextcloud from reusing a same-second validator on replacement.
  /// Inputs: Read that supplied or confirmed the precondition. Returns: Completion.
  /// Side effects: Waits only for the remaining interval, without network traffic.
  /// Notes: The caller still sends the original If-Match and checks the result.
  Future<void> beforeReplace(_Response previous) async {
    final age = previous.readAge;
    if (age == null) return;
    final remaining = const Duration(milliseconds: 1050) - age.elapsed;
    if (remaining > Duration.zero) {
      await Future.any([Future<void>.delayed(remaining), token.whenCancelled]);
    }
    token.throwIfCancelled();
  }

  /// Purpose: Create an app-owned collection on initial setup only.
  /// Inputs: Relative directory.
  /// Returns: Completion.
  /// Side effects: Sends MKCOL, resolving missing parents only after HTTP 409.
  /// Notes: A subsequent probe validates an already present collection.
  Future<void> mkdir(String? path) async {
    const accepted = {201, 405};
    try {
      await request('MKCOL', path, accept: accepted);
    } on ReplicaHttpException catch (error) {
      if (path != null || error.status != 409) rethrow;
      final depth = config.remotePath
          .trim()
          .split('/')
          .where((s) => s.isNotEmpty)
          .length;
      if (depth < 2) rethrow;
      for (var omit = depth - 1; omit >= 0; omit--) {
        await request('MKCOL', null, omitFolders: omit, accept: accepted);
      }
    }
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
  /// Notes: Nextcloud can lock both writers. A lock never proves a precondition.
  Future<void> probe() async {
    final name = 'probe-${_uuid.v4()}';
    const first = [1, 2, 3];
    // Same-sized writes expose servers whose tag depends only on length and
    // a low-resolution modification timestamp.
    const second = [4, 5, 6];
    const other = [7, 8, 9];
    var created = false;

    /// Purpose: Determine the sole successful conditional writer, if any.
    /// Inputs: Distinct payloads and the original precondition. Returns: Whether the left writer won.
    /// Side effects: Writes only the random probe and records ownership for cleanup.
    /// Notes: Wait for both replies. If both were locked, retry one alone once.
    Future<bool> race(List<int> left, List<int> right, {String? match}) async {
      Duration delay = const Duration(milliseconds: 150);
      ReplicaHttpException? missing;

      /// Purpose: Distinguish lock contention from rejection of a stale write.
      /// Inputs: Probe bytes. Returns: Success, rejection or null on contention.
      /// Side effects: One PUT. Notes: A 404 is provisional only during concurrent creation.
      Future<bool?> attempt(List<int> value) async {
        try {
          final won = await put(name, value, match: match);
          if (won && match == null) created = true;
          return won;
        } on ReplicaHttpException catch (error) {
          if (match == null && error.status == 404) {
            missing = error;
            return null;
          }
          if (error.status != 423) rethrow;
          final retry = error.retryAfter;
          if (retry != null && retry > delay) {
            if (retry > const Duration(seconds: 1)) rethrow;
            delay = retry;
          }
          return null;
        }
      }

      final results = await Future.wait([attempt(left), attempt(right)]);
      if (missing != null && !created) throw missing!;
      if (results.every((v) => v == null)) {
        await Future<void>.delayed(delay);
        final won = await put(name, left, match: match);
        if (won && match == null) created = true;
        if (!won) throw UnsupportedError('No verified conditional writer');
        return true;
      }
      if ((results.first == true) == (results.last == true)) {
        throw UnsupportedError('Expected one conditional writer');
      }
      return results.first == true;
    }

    try {
      final firstWon = await race(first, second);
      if (await put(name, other)) {
        throw UnsupportedError('Exclusive creation failed');
      }
      final initial = await request('GET', name);
      final expected = firstWon ? first : second;
      if (sha256BytesHex(initial.bytes) != sha256BytesHex(expected)) {
        throw UnsupportedError('Create verification failed');
      }
      final etag = _strong(initial);
      final alternate = firstWon ? second : first;
      await beforeReplace(initial);
      final alternateWon = await race(alternate, other, match: etag);
      if (await put(name, first, match: etag)) {
        throw UnsupportedError('Conditional replacement failed');
      }
      final after = await request('GET', name);
      if (_strong(after) == etag ||
          sha256BytesHex(after.bytes) !=
              sha256BytesHex(alternateWon ? alternate : other)) {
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
      final tag = _strong(response);
      await beforeReplace(response);
      await put('$path/$hash', bytes, match: tag);
      response = await request('GET', '$path/$hash', limit: _maxObject);
    }
    if (sha256BytesHex(response.bytes) != hash) {
      throw const FormatException('Invalid remote object');
    }
    return response.bytes;
  }
}

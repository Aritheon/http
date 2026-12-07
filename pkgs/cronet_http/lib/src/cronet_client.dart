// Copyright (c) 2022, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'dart:async';
import 'dart:typed_data';

import 'package:http/http.dart';
import 'package:http_profile/http_profile.dart';
import 'package:jni/jni.dart';
import 'package:jni_flutter/jni_flutter.dart';

import 'jni/jni_bindings.dart' as jb;

final _digitRegex = RegExp(r'^\d+$');
const _bufferSize = 10 * 1024; // The size of the Cronet read buffer.

/// A [ClientException] generated from a Java [`CronetException`][1].
///
/// [1]: https://developer.android.com/develop/connectivity/cronet/reference/org/chromium/net/CronetException.html
class CronetException extends ClientException {
  CronetException(super.message, Uri super.uri);

  @override
  String toString() => 'CronetClientException: $message, uri=$uri';
}

/// A [ClientException] generated from a Java [`CallbackException`][1].
///
/// [1]: https://developer.android.com/develop/connectivity/cronet/reference/org/chromium/net/CallbackException.html
class CallbackException extends CronetException {
  CallbackException._(super.message, super.uri);

  @override
  String toString() => 'CallbackException: $message, uri=$uri';
}

/// A [ClientException] generated from a Java [`NetworkException`][1].
///
/// [1]: https://developer.android.com/develop/connectivity/cronet/reference/org/chromium/net/NetworkException.html
class NetworkException extends CronetException {
  /// The Cronet internal error code.
  ///
  /// This may provide more specific error diagnosis than [errorCode].
  ///
  /// The list of possible value is contained in [net_error_list.h][1].
  ///
  /// [1]: https://chromium.googlesource.com/chromium/src/+/main/net/base/net_error_list.h
  final int cronetInternalErrorCode;

  /// The error code associated with the failure, which is one of the `ERROR_*`
  /// constants defined in [`NetworkException`][1].
  ///
  /// For example, a value of `6` corresponds to `ERROR_CONNECTION_TIMED_OUT`.
  ///
  /// [1]: https://developer.android.com/develop/connectivity/cronet/reference/org/chromium/net/NetworkException.html#constants
  final int errorCode;

  /// Whether retrying this request right away might succeed.
  ///
  /// For example, this is `true` when [errorCode] is `ERROR_NETWORK_CHANGED`
  /// because trying the request might succeed using the new network
  /// configuration.
  final bool immediatelyRetryable;

  NetworkException._(
    super.message,
    super.uri, {
    required this.cronetInternalErrorCode,
    required this.errorCode,
    required this.immediatelyRetryable,
  });

  @override
  String toString() =>
      'NetworkClientException: $message, uri=$uri, '
      'errorCode=$errorCode, cronetInternalErrorCode=$cronetInternalErrorCode, '
      'immediatelyRetryable=$immediatelyRetryable';
}

/// A [ClientException] generated from a Java [`QuicException`][1].
///
/// [1]: https://developer.android.com/develop/connectivity/cronet/reference/org/chromium/net/QuicException.html
class QuicException extends NetworkException {
  /// The QUIC error code, which is a value from [`QuicErrorCode`][1].
  ///
  /// [1]: https://source.chromium.org/chromium/chromium/src/+/main:net/third_party/quiche/src/quiche/quic/core/quic_error_codes.h
  final int quicDetailedErrorCode;

  QuicException._(
    super.message,
    super.uri, {
    required this.quicDetailedErrorCode,
    required super.errorCode,
    required super.cronetInternalErrorCode,
    required super.immediatelyRetryable,
  }) : super._();

  @override
  String toString() =>
      'QuicException: $message, uri=$uri, '
      'errorCode=$errorCode, cronetInternalErrorCode=$cronetInternalErrorCode, '
      'immediatelyRetryable=$immediatelyRetryable, '
      'quicDetailedErrorCode=$quicDetailedErrorCode';
}

ClientException _convertCronetException(jb.CronetException? e, Uri uri) {
  if (e == null) {
    return CronetException('unknown exception', uri);
  }
  final message =
      e.message?.toDartString(releaseOriginal: true) ?? 'unknown exception';

  if (e.isA(jb.QuicException.type)) {
    return e
        .as(jb.QuicException.type, releaseOriginal: true)
        .use(
          (quicException) => QuicException._(
            message,
            uri,
            quicDetailedErrorCode: quicException.quicDetailedErrorCode,
            errorCode: quicException.errorCode,
            cronetInternalErrorCode: quicException.cronetInternalErrorCode,
            immediatelyRetryable: quicException.immediatelyRetryable(),
          ),
        );
  }
  if (e.isA(jb.NetworkException.type)) {
    return e
        .as(jb.NetworkException.type, releaseOriginal: true)
        .use(
          (networkException) => NetworkException._(
            message,
            uri,
            cronetInternalErrorCode: networkException.cronetInternalErrorCode,
            errorCode: networkException.errorCode,
            immediatelyRetryable: networkException.immediatelyRetryable(),
          ),
        );
  }

  if (e.isA(jb.CallbackException.type)) {
    return CallbackException._(message, uri);
  }

  return CronetException(message, uri);
}

/// This class can be removed when `package:http` v2 is released.
class _StreamedResponseWithUrl extends StreamedResponse
    implements BaseResponseWithUrl {
  @override
  final Uri url;

  _StreamedResponseWithUrl(
    super.stream,
    super.statusCode, {
    required this.url,
    super.contentLength,
    super.request,
    super.headers,
    super.isRedirect,
    super.reasonPhrase,
  });
}

/// An HTTP response from the Cronet network stack.
///
/// The response body is received asynchronously after the headers have been
/// received.
class CronetStreamedResponse extends _StreamedResponseWithUrl {
  /// The protocol (for example `'quic/1+spdy/3'`) negotiated with the server.
  ///
  /// It will be the empty string or `'unknown'` if no protocol was negotiated,
  /// the protocol is not known, or when using plain HTTP or HTTPS.
  final String negotiatedProtocol;

  /// The minimum count of bytes received from the network to process this
  /// request.
  ///
  /// This count may ignore certain overheads (for example IP and TCP/UDP
  /// framing, SSL handshake and framing, proxy handling). This count is taken
  /// prior to decompression (for example GZIP) and includes headers and data
  /// from all redirects. This value may change as more response data is
  /// received from the network.
  final int receivedByteCount;

  /// Whether the response came from the cache.
  ///
  /// Is `true` for requests that were revalidated over the network before being
  /// retrieved from the cache
  final bool wasCached;

  CronetStreamedResponse._(
    super.stream,
    super.statusCode, {
    required this.negotiatedProtocol,
    required this.receivedByteCount,
    required this.wasCached,
    required super.url,
    super.contentLength,
    super.request,
    super.headers,
    super.isRedirect,
    super.reasonPhrase,
  });
}

/// The type of caching to use when making HTTP requests.
enum CacheMode { disabled, memory, diskNoHttp, disk }

/// An environment that can be used to make HTTP requests.
class CronetEngine {
  late final jb.CronetEngine _engine;
  bool _isClosed = false;

  CronetEngine._(this._engine);

  /// Construct a new [CronetEngine] with the given configuration.
  ///
  /// [cacheMode] controls the type of caching that should be used by the
  /// engine. If [cacheMode] is not [CacheMode.disabled] then [cacheMaxSize]
  /// must be set. If [cacheMode] is [CacheMode.disk] or [CacheMode.diskNoHttp]
  /// then [storagePath] must be set.
  ///
  /// [cacheMaxSize] is the maximum amount of data that should be cached, in
  /// bytes.
  ///
  /// [enableBrotli] controls whether
  /// [Brotli compression](https://www.rfc-editor.org/rfc/rfc7932) can be used.
  ///
  /// [enableHttp2] controls whether the HTTP/2 protocol can be used.
  ///
  /// [enablePublicKeyPinningBypassForLocalTrustAnchors] enables or disables
  /// public key pinning bypass for local trust anchors. Disabling the bypass
  /// for local trust anchors is highly discouraged since it may prohibit the
  /// app from communicating with the pinned hosts. E.g., a user may want to
  /// send all traffic through an SSL enabled proxy by changing the device
  /// proxy settings and adding the proxy certificate to the list of local
  /// trust anchor.
  ///
  /// [enableQuic] controls whether the [QUIC](https://www.chromium.org/quic/)
  /// protocol can be used.
  ///
  /// [storagePath] sets the path of an existing directory where HTTP data can
  /// be cached and where cookies can be stored. NOTE: a unique [storagePath]
  /// should be used per [CronetEngine].
  ///
  /// [userAgent] controls the `User-Agent` header.
  ///
  /// [quicHints] adds a list of hosts that support QUIC. Each hint is a tuple
  /// of (host, port, alternativePort) that indicates that the host supports
  /// QUIC. Note that [CacheMode.disk] or [CacheMode.diskNoHttp] is needed to
  /// take advantage of 0-RTT connection establishment between sessions.
  ///
  /// [useBuiltInDnsResolver] controls whether the engine uses Cronet's
  /// built-in DNS resolver instead of the system resolver. The built-in
  /// resolver is only used when QUIC is enabled, which it is by default.
  /// Setting this to `false` forces the system resolver, which can work
  /// around host resolution failures (`ERROR_HOSTNAME_NOT_RESOLVED`).
  ///
  /// [enableStaleDns] controls whether the engine may use stale (expired)
  /// entries from its host cache while a new DNS resolution is performed in
  /// the background.
  ///
  /// [persistHostCache] controls whether the engine's host cache is
  /// persisted to disk so that a freshly created engine (for example in a
  /// newly spawned isolate) can resolve recently used hosts without a live
  /// DNS query. Requires [storagePath] to be set.
  ///
  /// [persistHostCachePeriod] sets how often the host cache is written to
  /// disk when [persistHostCache] is `true`.
  ///
  /// [useStaleOnNameNotResolved] lets a request fall back to an expired host
  /// cache entry when a fresh DNS lookup fails to resolve the host, instead
  /// of failing the request with `ERROR_HOSTNAME_NOT_RESOLVED`. Only takes
  /// effect when [enableStaleDns] is `true`.
  ///
  /// [allowCrossNetworkUsage] lets a stale host cache entry resolved on a
  /// different network (e.g. Wi-Fi) be used after the device switches
  /// networks (e.g. to cellular). Only takes effect when [enableStaleDns] is
  /// `true`.
  ///
  /// [maxStaleDnsExpiredDelay] sets the maximum time a host cache entry may
  /// have been expired for and still be eligible for stale-DNS use. Only
  /// takes effect when [enableStaleDns] is `true`.
  ///
  /// See [DnsOptions](https://developer.android.com/develop/connectivity/cronet/reference/org/chromium/net/DnsOptions)
  /// for details on the DNS configuration options.
  static CronetEngine build({
    CacheMode? cacheMode,
    int? cacheMaxSize,
    bool? enableBrotli,
    bool? enableHttp2,
    bool? enablePublicKeyPinningBypassForLocalTrustAnchors,
    bool? enableQuic,
    String? storagePath,
    String? userAgent,
    List<(String, int, int)>? quicHints,
    bool? useBuiltInDnsResolver,
    bool? enableStaleDns,
    bool? persistHostCache,
    Duration? persistHostCachePeriod,
    bool? useStaleOnNameNotResolved,
    bool? allowCrossNetworkUsage,
    Duration? maxStaleDnsExpiredDelay,
  }) {
    try {
      return using((arena) {
        final builder = jb.CronetEngine$Builder(
          (androidApplicationContext as jb.Context)..releasedBy(arena),
        )..releasedBy(arena);

        if (storagePath != null) {
          builder
              .setStoragePath(storagePath.toJString()..releasedBy(arena))
              ?.release();
        }

        if (cacheMode == CacheMode.disabled) {
          builder
              .enableHttpCache(0, 0)
              ?.release(); // HTTP_CACHE_DISABLED, 0 bytes
        } else if (cacheMode != null && cacheMaxSize != null) {
          builder.enableHttpCache(cacheMode.index, cacheMaxSize)?.release();
        }

        if (enableBrotli != null) {
          builder.enableBrotli(enableBrotli)?.release();
        }

        if (enableHttp2 != null) {
          builder.enableHttp2(enableHttp2)?.release();
        }

        if (enablePublicKeyPinningBypassForLocalTrustAnchors != null) {
          builder
              .enablePublicKeyPinningBypassForLocalTrustAnchors(
                enablePublicKeyPinningBypassForLocalTrustAnchors,
              )
              ?.release();
        }

        if (enableQuic != null) {
          builder.enableQuic(enableQuic)?.release();
        }

        if (userAgent != null) {
          builder
              .setUserAgent(userAgent.toJString()..releasedBy(arena))
              ?.release();
        }

        if (quicHints != null) {
          for (final (host, port, alternativePort) in quicHints) {
            builder
                .addQuicHint(
                  host.toJString()..releasedBy(arena),
                  port,
                  alternativePort,
                )
                ?.release();
          }
        }

        if (useBuiltInDnsResolver != null ||
            enableStaleDns != null ||
            persistHostCache != null ||
            persistHostCachePeriod != null ||
            useStaleOnNameNotResolved != null ||
            allowCrossNetworkUsage != null ||
            maxStaleDnsExpiredDelay != null) {
          if (jb.DnsOptions.builder() case final dnsOptionsBuilder?) {
            dnsOptionsBuilder.releasedBy(arena);
            if (useBuiltInDnsResolver != null) {
              dnsOptionsBuilder
                  .useBuiltInDnsResolver(useBuiltInDnsResolver)
                  ?.release();
            }
            if (enableStaleDns != null) {
              dnsOptionsBuilder.enableStaleDns(enableStaleDns)?.release();
            }
            if (persistHostCache != null) {
              dnsOptionsBuilder.persistHostCache(persistHostCache)?.release();
            }
            if (persistHostCachePeriod != null) {
              dnsOptionsBuilder
                  .setPersistHostCachePeriodMillis(
                    persistHostCachePeriod.inMilliseconds,
                  )
                  ?.release();
            }
            if (useStaleOnNameNotResolved != null ||
                allowCrossNetworkUsage != null ||
                maxStaleDnsExpiredDelay != null) {
              if (jb.DnsOptions$StaleDnsOptions.builder()
                  case final staleDnsOptionsBuilder?) {
                staleDnsOptionsBuilder.releasedBy(arena);
                if (useStaleOnNameNotResolved != null) {
                  staleDnsOptionsBuilder
                      .useStaleOnNameNotResolved(useStaleOnNameNotResolved)
                      ?.release();
                }
                if (allowCrossNetworkUsage != null) {
                  staleDnsOptionsBuilder
                      .allowCrossNetworkUsage(allowCrossNetworkUsage)
                      ?.release();
                }
                if (maxStaleDnsExpiredDelay != null) {
                  staleDnsOptionsBuilder
                      .setMaxExpiredDelayMillis(
                        maxStaleDnsExpiredDelay.inMilliseconds,
                      )
                      ?.release();
                }
                if (staleDnsOptionsBuilder.build()
                    case final staleDnsOptions?) {
                  staleDnsOptions.releasedBy(arena);
                  dnsOptionsBuilder
                      .setStaleDnsOptions(staleDnsOptions)
                      ?.release();
                }
              }
            }
            if (dnsOptionsBuilder.build() case final dnsOptions?) {
              dnsOptions.releasedBy(arena);
              builder.setDnsOptions(dnsOptions)?.release();
            }
          }
        }

        return CronetEngine._(builder.build()!);
      });
    } on JThrowable catch (e) {
      // TODO: Decode this exception in a better way when
      // https://github.com/dart-lang/jnigen/issues/239 is fixed.
      if (e.message.contains('java.lang.IllegalArgumentException:')) {
        final message = e.message
            .split('java.lang.IllegalArgumentException:')
            .last;
        e.release();
        throw ArgumentError(message);
      }
      rethrow;
    }
  }

  void close() {
    if (!_isClosed) {
      _engine
        ..shutdown()
        ..release();
    }
    _isClosed = true;
  }

  /// Starts NetLog logging to a file.
  ///
  /// The NetLog is meant for debugging and will contain events emitted by
  /// all live CronetEngines.
  ///
  /// NetLog can files can be viewed at https://netlog-viewer.appspot.com/
  ///
  /// If [logAll] is `false` then only basic event information will be logged.
  /// If it is `true`, then user cookies, credentials and all transferred bytes
  /// will appear in the log.
  ///
  /// > [!CAUTION]
  /// > Setting [logAll] to `true` presents a privacy risk, since it exposes the
  /// > user's credentials, and should only be used with the user's consent and
  /// > in situations where the log won't be public.
  void startNetLogToFile(String fileName, bool logAll) {
    using((arena) {
      _engine.startNetLogToFile(
        fileName.toJString()..releasedBy(arena),
        logAll,
      );
    });
  }

  /// Stops NetLog logging and flushes the data to disk.
  ///
  /// This method does nothing if NetLog was not started.
  void stopNetLog() {
    _engine.stopNetLog();
  }
}

/// Owns the [jb.UrlRequest] global reference created in [CronetClient.send] so
/// it can be cancelled or released from `abortTrigger`,
/// `StreamController.onCancel`, or Cronet callbacks without double-releasing
/// or capturing [CronetClient.send]'s local variables in a closure context.
final class _ActiveUrlRequest {
  jb.UrlRequest? _request;

  /// The request body being streamed to Cronet, if any. Stopped when the
  /// request ends, however it ends.
  _StreamingUpload? upload;

  void attach(jb.UrlRequest request) {
    assert(_request == null);
    _request = request;
  }

  void release() {
    upload?.stop();
    final request = _request;
    if (request == null) return;
    _request = null;
    request.release();
  }

  void cancelAndRelease() {
    final request = _request;
    if (request == null) {
      upload?.stop();
      return;
    }
    _request = null;
    try {
      // Cancel before stopping the upload: stopping answers a read Cronet is
      // waiting on with an error, which would fail the request instead.
      request.cancel();
    } finally {
      upload?.stop();
      request.release();
    }
  }
}

Map<String, String> _cronetToClientHeaders(
  JMap<JString?, JList<JString?>?> cronetHeaders,
) => using((arena) {
  cronetHeaders.releasedBy(arena);
  final headers = <String, String>{};
  final keys = cronetHeaders.keySet()!..releasedBy(arena);
  final iterator = keys.iterator()!..releasedBy(arena);
  while (iterator.hasNext()) {
    final key = iterator.next()!..releasedBy(arena);
    final values = cronetHeaders.get(key)!..releasedBy(arena);
    final count = values.size();
    final dartValues = [
      for (var i = 0; i < count; i++)
        values.get(i)!.toDartString(releaseOriginal: true),
    ];
    headers[key.toDartString().toLowerCase()] = dartValues.join(',');
  }
  return headers;
});

jb.UrlRequestCallbackProxy$UrlRequestCallbackInterface _urlRequestCallbacks(
  BaseRequest request,
  Completer<CronetStreamedResponse> responseCompleter,
  HttpClientRequestProfile? profile,
  _ActiveUrlRequest activeRequest,
  Arena requestArena,
) {
  StreamController<List<int>>? responseStream;
  // Each call to `JByteBuffer.asUint8List` creates a new JNI global reference
  // that is only deleted when the returned `Uint8List` is garbage collected.
  // So the view is created once per response, rather than once per chunk of
  // response data, to avoid overflowing the JNI global reference table.
  Uint8List? jByteBufferView;
  var numRedirects = 0;
  var responseStreamCancelled = false;

  // The order of callbacks generated by Cronet is documented here:
  // https://developer.android.com/guide/topics/connectivity/cronet/lifecycle
  final implementer = JImplementer()..releasedBy(requestArena);
  jb.UrlRequestCallbackProxy$UrlRequestCallbackInterface.implementIn(
    implementer,
    // All of the variables in the interface are non-nullable with the
    // exception of onFailed's UrlResponseInfo as specified in:
    // https://source.chromium.org/chromium/chromium/src/+/main:components/cronet/android/api/src/org/chromium/net/UrlRequest.java;l=232
    jb.$UrlRequestCallbackProxy$UrlRequestCallbackInterface(
      onResponseStarted$async: true,
      onResponseStarted: (urlRequest, responseInfo) {
        using((arena) {
          urlRequest?.releasedBy(arena);
          responseInfo?.releasedBy(arena);
          if (responseStreamCancelled) return;

          final responseHeaders = _cronetToClientHeaders(
            responseInfo!.allHeaders!,
          );
          int? contentLength;
          if (responseHeaders['content-length']
              case final contentLengthHeader?) {
            contentLength = int.tryParse(contentLengthHeader);
            if (!_digitRegex.hasMatch(contentLengthHeader) ||
                contentLength == null) {
              final error = ClientException(
                'Invalid content-length header [$contentLengthHeader].',
                request.url,
              );
              responseStreamCancelled = true;
              activeRequest.cancelAndRelease();
              responseCompleter.completeError(error);
              profile?.requestData.closeWithError(error.toString());
              return;
            }
          }

          responseStream = StreamController(
            onCancel: () {
              // The user did `response.stream.cancel()`. We can just pretend
              // that the response completed normally.
              if (responseStreamCancelled) return;
              responseStreamCancelled = true;
              activeRequest.cancelAndRelease();
              responseStream!.sink.close();
              jByteBufferView = null;
              profile?.responseData.close();
            },
          );
          final reasonPhrase = responseInfo.httpStatusText!.toDartString(
            releaseOriginal: true,
          );
          responseCompleter.complete(
            CronetStreamedResponse._(
              responseStream!.stream,
              responseInfo.httpStatusCode,
              negotiatedProtocol: responseInfo.negotiatedProtocol!.toDartString(
                releaseOriginal: true,
              ),
              receivedByteCount: responseInfo.receivedByteCount,
              wasCached: responseInfo.wasCached(),
              url: Uri.parse(
                responseInfo.url!.toDartString(releaseOriginal: true),
              ),
              contentLength: contentLength,
              reasonPhrase: reasonPhrase,
              request: request,
              isRedirect: false,
              headers: responseHeaders,
            ),
          );

          profile?.requestData.close();
          profile?.responseData
            ?..contentLength = contentLength
            ..headersCommaValues = responseHeaders
            ..isRedirect = false
            ..reasonPhrase = reasonPhrase
            ..startTime = DateTime.now()
            ..statusCode = responseInfo.httpStatusCode;
          final jByteBuffer = JByteBuffer.allocateDirect(_bufferSize)
            ..releasedBy(arena);
          jByteBufferView = jByteBuffer.asUint8List();
          urlRequest?.read(jByteBuffer);
        });
      },
      onRedirectReceived$async: true,
      onRedirectReceived: (urlRequest, responseInfo, newLocationUrl) {
        using((arena) {
          urlRequest?.releasedBy(arena);
          responseInfo?.releasedBy(arena);
          newLocationUrl?.releasedBy(arena);
          if (responseStreamCancelled) return;

          if (!request.followRedirects) {
            final responseHeaders = _cronetToClientHeaders(
              responseInfo!.allHeaders!,
            );
            final reasonPhrase = responseInfo.httpStatusText!.toDartString(
              releaseOriginal: true,
            );
            responseStreamCancelled = true;
            activeRequest.cancelAndRelease();
            responseCompleter.complete(
              CronetStreamedResponse._(
                const Stream.empty(), // Cronet provides no body for redirects.
                responseInfo.httpStatusCode,
                negotiatedProtocol: responseInfo.negotiatedProtocol!
                    .toDartString(releaseOriginal: true),
                receivedByteCount: responseInfo.receivedByteCount,
                wasCached: responseInfo.wasCached(),
                url: Uri.parse(
                  responseInfo.url!.toDartString(releaseOriginal: true),
                ),
                contentLength: 0,
                reasonPhrase: reasonPhrase,
                request: request,
                isRedirect: true,
                headers: responseHeaders,
              ),
            );

            profile?.requestData.close();
            profile?.responseData
              ?..headersCommaValues = responseHeaders
              ..isRedirect = true
              ..reasonPhrase = reasonPhrase
              ..startTime = DateTime.now()
              ..statusCode = responseInfo.httpStatusCode
              ..close();

            return;
          }
          ++numRedirects;
          if (numRedirects <= request.maxRedirects) {
            profile?.responseData.addRedirect(
              HttpProfileRedirectData(
                statusCode: responseInfo!.httpStatusCode,
                // This method is not correct for status codes 303 to 307.
                // Cronet does not seem to have a way to get the method so
                // we'd have to calculate it according to the rules in
                // RFC-7231.
                method: 'GET',
                location: newLocationUrl!.toDartString(),
              ),
            );
            urlRequest!.followRedirect();
          } else {
            final error = ClientException(
              'Redirect limit exceeded',
              request.url,
            );
            responseStreamCancelled = true;
            activeRequest.cancelAndRelease();
            responseCompleter.completeError(error);
            profile?.requestData.closeWithError(error.toString());
          }
        });
      },
      onReadCompleted$async: true,
      onReadCompleted: (urlRequest, responseInfo, byteBuffer) {
        using((arena) {
          urlRequest?.releasedBy(arena);
          responseInfo?.releasedBy(arena);
          byteBuffer?.releasedBy(arena);
          if (responseStreamCancelled) return;
          byteBuffer!.flip();
          final data = jByteBufferView!.sublist(0, byteBuffer.remaining);
          responseStream!.add(data);
          profile?.responseData.bodySink.add(data);

          byteBuffer.clear();
          urlRequest!.read(byteBuffer);
        });
      },
      onSucceeded$async: true,
      onSucceeded: (urlRequest, responseInfo) {
        using((arena) {
          urlRequest?.releasedBy(arena);
          responseInfo?.releasedBy(arena);
          activeRequest.release();
          if (responseStreamCancelled) return;
          responseStreamCancelled = true;
          responseStream!.sink.close();
          jByteBufferView = null;
          profile?.responseData.close();
        });
      },
      onFailed$async: true,
      onFailed: (urlRequest, responseInfo /* can be null */, cronetException) {
        using((arena) {
          urlRequest?.releasedBy(arena);
          responseInfo?.releasedBy(arena);
          cronetException?.releasedBy(arena);
          activeRequest.release();
          if (responseStreamCancelled) return;
          responseStreamCancelled = true;
          final error =
              activeRequest.upload?.bodyError(request.url) ??
              _convertCronetException(cronetException, request.url);

          if (responseStream == null) {
            responseCompleter.completeError(error);
          } else {
            responseStream!.addError(error);
            responseStream!.close();
          }

          if (profile != null) {
            if (profile.requestData.endTime == null) {
              profile.requestData.closeWithError(error.toString());
            } else {
              profile.responseData.closeWithError(error.toString());
            }
          }
          jByteBufferView = null;
        });
      },
      onCanceled$async: true,
      // Will always be the last callback invoked.
      // See https://developer.android.com/develop/connectivity/cronet/reference/org/chromium/net/UrlRequest#cancel()
      onCanceled: (urlRequest, urlResponseInfo /* can be null */) {
        using((arena) {
          urlRequest?.releasedBy(arena);
          urlResponseInfo?.releasedBy(arena);
          activeRequest.release();
          if (responseStreamCancelled) return;
          responseStreamCancelled = true;
          final error = RequestAbortedException(request.url);
          if (responseStream == null) {
            responseCompleter.completeError(error);
          } else {
            if (!responseStream!.isClosed) {
              responseStream!.sink.addError(error);
              responseStream!.close();
            }
          }
          if (profile != null) {
            if (profile.requestData.endTime == null) {
              profile.requestData.closeWithError(error.toString());
            } else {
              profile.responseData.closeWithError(error.toString());
            }
          }
          jByteBufferView = null;
        });
      },
    ),
  );
  return implementer
      .implement<jb.UrlRequestCallbackProxy$UrlRequestCallbackInterface>();
}

/// A HTTP [Client] based on the
/// [Cronet](https://developer.android.com/guide/topics/connectivity/cronet)
/// network stack.
class CronetClient extends BaseClient {
  static final _executor = jb.Executors.newCachedThreadPool();
  CronetEngine? _engine;
  bool _isClosed = false;

  /// Indicates that [CronetClient] is responsible for closing [_engine].
  final bool _closeEngine;

  CronetClient._(this._engine, this._closeEngine);

  /// A [CronetClient] that will be initialized with a new [CronetEngine].
  factory CronetClient.defaultCronetEngine() => CronetClient._(null, true);

  /// A [CronetClient] configured with a [CronetEngine].
  ///
  /// If [closeEngine] is `true`, then [engine] will be closed when [close] is
  /// called on this [CronetClient]. This can simplify lifetime management if
  /// [engine] is only used in one [CronetClient].
  factory CronetClient.fromCronetEngine(
    CronetEngine engine, {
    bool closeEngine = false,
  }) => CronetClient._(engine, closeEngine);

  /// A [CronetClient] configured with a [Future] containing a [CronetEngine].
  ///
  /// This can be useful in circumstances where a non-Future [CronetClient] is
  /// required but you want to configure the [CronetClient] with a custom
  /// [CronetEngine]. For example:
  /// ```
  /// void main() {
  ///   Client clientFactory() {
  ///     final engine = CronetEngine.build(
  ///         cacheMode: CacheMode.memory, userAgent: 'Package Client');
  ///     return CronetClient.fromCronetEngineFuture(engine);
  ///   }
  ///
  ///   runWithClient(() => runApp(const PackageDetailsApp()), clientFactory);
  /// }
  /// ```
  @override
  void close() {
    if (!_isClosed && _closeEngine) {
      _engine?.close();
    }
    _isClosed = true;
  }

  HttpClientRequestProfile? _createProfile(BaseRequest request) =>
      HttpClientRequestProfile.profile(
        requestStartTime: DateTime.now(),
        requestMethod: request.method,
        requestUri: request.url.toString(),
      );

  /// Sends an HTTP request and asynchronously returns the response.
  @override
  Future<CronetStreamedResponse> send(BaseRequest request) async {
    if (_isClosed) {
      throw ClientException(
        'HTTP request failed. Client is already closed.',
        request.url,
      );
    }

    final engine = _engine ?? CronetEngine.build();
    _engine = engine;

    if (engine._isClosed) {
      throw ClientException(
        'HTTP request failed. CronetEngine is already closed.',
        request.url,
      );
    }

    final profile = _createProfile(request);
    profile?.connectionInfo = {
      'package': 'package:cronet_http',
      'client': 'CronetHttp',
    };
    profile?.requestData
      ?..contentLength = request.contentLength
      ..followRedirects = request.followRedirects
      ..headersCommaValues = request.headers
      ..maxRedirects = request.maxRedirects;
    if (profile != null && request.contentLength != null) {
      profile.requestData.headersListValues = {
        'Content-Length': ['${request.contentLength}'],
        ...profile.requestData.headers!,
      };
    }

    final responseCompleter = Completer<CronetStreamedResponse>();
    await _startRequest(engine, request, responseCompleter, profile);
    return responseCompleter.future;
  }

  Future<void> _startRequest(
    CronetEngine engine,
    BaseRequest request,
    Completer<CronetStreamedResponse> responseCompleter,
    HttpClientRequestProfile? profile,
  ) async {
    // A body that ends within `_StreamingUpload.replayable` bytes is sent
    // from memory, as before, so Cronet can rewind it (to follow a 307/308 or
    // retry on a stale connection). A larger one is sent as it is produced.
    final upload = _StreamingUpload(request.finalize(), profile);
    if (request case Abortable(:final abortTrigger?)) {
      // A tear-off, not a closure: a closure here would share this method's
      // context and keep `request` (and its body) alive until the trigger
      // completes, which may be never.
      unawaited(abortTrigger.whenComplete(upload.stopUnlessSending));
    }
    final Uint8List? small;
    try {
      small = await upload.readSmallBody();
    } catch (e) {
      upload.stop();
      final error = ClientException('Request body failed: $e', request.url);
      unawaited(profile?.requestData.closeWithError(error.toString()));
      throw error;
    }
    if (small != null &&
        request.contentLength != null &&
        request.contentLength != small.length) {
      final error = ClientException(
        'Request body has ${small.length} bytes but its content length is '
        '${request.contentLength}.',
        request.url,
      );
      unawaited(profile?.requestData.closeWithError(error.toString()));
      throw error;
    }
    if (upload.isStopped) {
      final error = RequestAbortedException(request.url);
      unawaited(profile?.requestData.closeWithError(error.toString()));
      throw error;
    }
    if (_isClosed) {
      upload.stop();
      final error = ClientException(
        'HTTP request failed. Client is already closed.',
        request.url,
      );
      unawaited(profile?.requestData.closeWithError(error.toString()));
      throw error;
    }
    if (engine._isClosed) {
      upload.stop();
      final error = ClientException(
        'HTTP request failed. CronetEngine is already closed.',
        request.url,
      );
      unawaited(profile?.requestData.closeWithError(error.toString()));
      throw error;
    }

    final activeRequest = _ActiveUrlRequest();
    final jb.UrlRequest cronetRequest;
    try {
      cronetRequest = using((arena) {
        final jUrl = request.url.toString().toJString()..releasedBy(arena);
        final jMethod = request.method.toJString()..releasedBy(arena);
        final callbacks = _urlRequestCallbacks(
          request,
          responseCompleter,
          profile,
          activeRequest,
          arena,
        )..releasedBy(arena);
        final callbackProxy = jb.UrlRequestCallbackProxy(callbacks)
          ..releasedBy(arena);
        final builder = engine._engine.newUrlRequestBuilder(
          jUrl,
          callbackProxy,
          _executor as jb.Executor,
        )!..releasedBy(arena);
        builder.setHttpMethod(jMethod)?.release();

        var headers = request.headers;
        final hasBody = small == null || small.isNotEmpty;
        if (hasBody &&
            !headers.keys.any((h) => h.toLowerCase() == 'content-type')) {
          // Cronet requires that requests containing upload data set a
          // 'Content-Type' header.
          headers = {...headers, 'content-type': 'application/octet-stream'};
        }
        headers.forEach(
          (k, v) => builder
              .addHeader(
                k.toJString()..releasedBy(arena),
                v.toJString()..releasedBy(arena),
              )
              ?.release(),
        );

        if (small != null && small.isNotEmpty) {
          profile?.requestData.bodySink.add(small);
          final data = small.toJByteBuffer()..releasedBy(arena);
          builder
              .setUploadDataProvider(
                jb.UploadDataProviders.create$2(data)!..releasedBy(arena),
                _executor as jb.Executor,
              )
              ?.release();
        } else if (small == null) {
          builder
              .setUploadDataProvider(
                upload.createProvider(request.contentLength ?? -1, arena),
                _executor as jb.Executor,
              )
              ?.release();
        }

        return builder.build()!;
      });
    } catch (_) {
      upload.stop();
      rethrow;
    }

    activeRequest
      ..attach(cronetRequest)
      ..upload = upload;
    try {
      cronetRequest.start();
    } catch (_) {
      activeRequest.release();
      rethrow;
    }
    if (small == null) unawaited(upload.send());
    if (request case Abortable(:final abortTrigger?)) {
      unawaited(abortTrigger.whenComplete(activeRequest.cancelAndRelease));
    }
  }
}

/// Feeds a request body to Cronet as it is produced, through a
/// `StreamingUploadDataProvider`, so a body of any size is sent without being
/// collected into memory first.
///
/// The body is pulled one chunk at a time ([StreamIterator] keeps its
/// subscription paused in between), written in slices of at most [_slice]
/// bytes, and pulling stops while Cronet has [_capacity] bytes queued. So the
/// producer runs at most 1 MiB ahead of the network.
final class _StreamingUpload {
  static const _slice = 64 * 1024;
  static const _capacity = 1024 * 1024 - _slice;

  /// Bodies up to this size are sent from memory, so they can be rewound.
  static const replayable = 1024 * 1024;

  _StreamingUpload(Stream<List<int>> body, this._profile)
    : _body = StreamIterator(body);

  final StreamIterator<List<int>> _body;
  // Dropped by [stop]: an abort trigger that never completes keeps this
  // object alive, and the profile holds every byte of the body.
  HttpClientRequestProfile? _profile;
  jb.StreamingUploadDataProvider? _provider;
  Completer<void>? _space;
  Object? _error;
  var _stopped = false;

  var _sending = false;

  bool get isStopped => _stopped;

  /// [stop] before the request starts sending. Once it has, the request's
  /// own cancel (`_ActiveUrlRequest.cancelAndRelease`) handles an abort.
  void stopUnlessSending() {
    if (!_sending) stop();
  }

  Uint8List _prefix = Uint8List(0);

  /// The whole body if it ends within [replayable] bytes (or the upload was
  /// stopped while reading it), else `null`: then [send] sends the bytes read
  /// so far, followed by the rest of the body.
  Future<Uint8List?> readSmallBody() async {
    final read = BytesBuilder(copy: false);
    while (await _body.moveNext()) {
      if (_stopped) return Uint8List(0);
      read.add(_body.current);
      if (read.length > replayable) {
        _prefix = read.takeBytes();
        return null;
      }
    }
    return read.takeBytes();
  }

  /// The provider to hand to Cronet. [length] is the body length in bytes,
  /// or -1 to send the body chunked.
  jb.StreamingUploadDataProvider createProvider(int length, Arena arena) {
    final implementer = JImplementer()..releasedBy(arena);
    jb.StreamingUploadDataProvider$Listener.implementIn(
      implementer,
      jb.$StreamingUploadDataProvider$Listener(
        onSpaceAvailable$async: true,
        onSpaceAvailable: () {
          final space = _space;
          _space = null;
          space?.complete();
        },
      ),
    );
    final listener =
        implementer.implement<jb.StreamingUploadDataProvider$Listener>()
          ..releasedBy(arena);
    return _provider = jb.StreamingUploadDataProvider(
      length,
      _capacity,
      listener,
    );
  }

  /// Sends the bytes [readSmallBody] read and the rest of the body, then marks
  /// it complete. A body that fails fails the request with its error (see
  /// [bodyError]).
  Future<void> send() async {
    _sending = true;
    try {
      List<int> chunk = _prefix;
      _prefix = Uint8List(0);
      while (true) {
        if (!await _write(chunk)) return;
        if (!await _body.moveNext() || _stopped) break;
        chunk = _body.current;
      }
      if (!_stopped) _provider!.finish();
    } catch (e) {
      if (_stopped) return;
      _error = e;
      final message = 'Request body failed: $e'.toJString();
      _provider!.fail(message);
      message.release();
    }
  }

  Future<bool> _write(List<int> chunk) async {
    final profile = _profile;
    if (profile != null && profile.requestData.endTime == null) {
      profile.requestData.bodySink.add(chunk);
    }
    for (var start = 0; start < chunk.length; start += _slice) {
      if (_stopped) return false;
      final length = (chunk.length - start < _slice)
          ? chunk.length - start
          : _slice;
      final bytes = JByteArray(length)..setRange(0, length, chunk, start);
      final bool more;
      try {
        more = _provider!.write(bytes);
      } finally {
        bytes.release();
      }
      if (!more) {
        // Cronet's next read that frees space completes this. `stop` does
        // too, when the request ends first.
        final space = _space = Completer<void>();
        await space.future;
      }
    }
    return !_stopped;
  }

  /// The error to report when the request failed because its body did.
  ClientException? bodyError(Uri url) {
    final error = _error;
    return error == null
        ? null
        : ClientException('Request body failed: $error', url);
  }

  /// Stops pulling the body and releases the provider. Idempotent.
  void stop() {
    if (_stopped) return;
    _stopped = true;
    unawaited(_body.cancel());
    final space = _space;
    _space = null;
    space?.complete();
    // Answers a read Cronet is waiting on, so it can close the provider.
    _provider?.cancel();
    _provider?.release();
    _provider = null;
    _profile = null;
    _prefix = Uint8List(0);
  }
}

/// A test-only class that makes the [HttpClientRequestProfile] data available.
class CronetClientWithProfile extends CronetClient {
  HttpClientRequestProfile? profile;

  @override
  HttpClientRequestProfile? _createProfile(BaseRequest request) =>
      profile = super._createProfile(request);

  CronetClientWithProfile._(super._engine, super._closeEngine) : super._();

  factory CronetClientWithProfile.defaultCronetEngine() =>
      CronetClientWithProfile._(null, true);
}

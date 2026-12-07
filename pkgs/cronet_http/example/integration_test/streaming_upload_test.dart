// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cronet_http/cronet_http.dart';
// ignore: implementation_imports
import 'package:cronet_http/src/jni/jni_bindings.dart' as jb;
import 'package:http/http.dart';
import 'package:integration_test/integration_test.dart';
import 'package:jni/jni.dart';
import 'package:test/test.dart';

const _chunk = 64 * 1024;
const _mib = 1024 * 1024;

/// Streamed request bodies are sent as they are produced, with backpressure,
/// instead of being collected into one byte array first.
void testStreamingUpload() {
  group('streaming upload', () {
    late HttpServer server;
    late Uri url;
    var received = 0;
    String? transferEncoding;

    setUp(() async {
      received = 0;
      transferEncoding = null;
      server = (await HttpServer.bind(InternetAddress.loopbackIPv4, 0))
        ..listen((request) async {
          if (request.uri.path == '/307') {
            // Following a 307 resends the body, which needs a rewind.
            request.response
              ..statusCode = 307
              ..headers.set('location', '/');
            await request.response.close();
            return;
          }
          transferEncoding = request.headers.value('transfer-encoding');
          try {
            await for (final data in request) {
              received += data.length;
            }
            request.response.write('$received');
          } on Object {
            // The client went away mid-body (abort, short body).
          }
          await request.response.close();
        });
      url = Uri.http('localhost:${server.port}', '');
    });
    tearDown(() => server.close(force: true));

    test(
      'a large body is never produced far ahead of the network',
      () async {
        const total = 256 * _mib;
        var produced = 0;
        var maxAhead = 0;
        Stream<List<int>> body() async* {
          while (produced < total) {
            produced += _chunk;
            maxAhead = max(maxAhead, produced - received);
            yield Uint8List(_chunk);
          }
        }

        final client = CronetClient.defaultCronetEngine();
        final request = StreamedRequest('POST', url)..contentLength = total;
        unawaited(
          request.sink.addStream(body()).then((_) => request.sink.close()),
        );
        final response = await client.send(request);
        final text = await response.stream.bytesToString();
        client.close();

        expect(response.statusCode, 200);
        expect(text, '$total');
        // The upload queue holds at most 1 MiB; the rest is socket buffers on
        // both ends of the loopback connection. Buffering the whole body would
        // put this at 256 MiB.
        expect(maxAhead, lessThanOrEqualTo(16 * _mib));
        // ignore: avoid_print
        print('STREAM maxAhead=${maxAhead ~/ 1024} KiB');
      },
      timeout: const Timeout(Duration(minutes: 5)),
    );

    test('a body of unknown length is sent chunked', () async {
      const total = 3 * _mib + 17;
      final client = CronetClient.defaultCronetEngine();
      final request = StreamedRequest('POST', url);
      unawaited(() async {
        for (var sent = 0; sent < total; sent += _chunk) {
          request.sink.add(Uint8List(min(_chunk, total - sent)));
          await Future<void>.delayed(Duration.zero);
        }
        await request.sink.close();
      }());
      final response = await client.send(request);
      expect(await response.stream.bytesToString(), '$total');
      expect(transferEncoding, 'chunked');
      client.close();
    });

    test('aborting mid-upload stops the producer', () async {
      var produced = 0;
      var stopped = false;
      Stream<List<int>> endless() async* {
        while (!stopped) {
          produced += _chunk;
          yield Uint8List(_chunk);
        }
      }

      final abort = Completer<void>();
      final client = CronetClient.defaultCronetEngine();
      final request = AbortableStreamedRequest(
        'POST',
        url,
        abortTrigger: abort.future,
      );
      unawaited(request.sink.addStream(endless()));
      final response = client.send(request);
      while (received < 8 * _mib) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      abort.complete();
      await expectLater(response, throwsA(isA<RequestAbortedException>()));
      final atAbort = produced;
      await Future<void>.delayed(const Duration(milliseconds: 500));
      // The body is no longer pulled once the request is aborted.
      expect(produced - atAbort, lessThanOrEqualTo(2 * _chunk));
      stopped = true;
      client.close();
    });

    test('an error in the body fails the request', () async {
      final client = CronetClient.defaultCronetEngine();
      final request = StreamedRequest('POST', url);
      unawaited(() async {
        request.sink.add(Uint8List(_chunk));
        await Future<void>.delayed(const Duration(milliseconds: 50));
        request.sink.addError(StateError('disk went away'));
        await request.sink.close();
      }());
      await expectLater(
        client.send(request).then((r) => r.stream.drain<void>()),
        throwsA(
          isA<ClientException>().having(
            (e) => e.message,
            'message',
            contains('disk went away'),
          ),
        ),
      );
      client.close();
    });

    test(
      'a body shorter than its content length fails the request',
      () async {
        final client = CronetClient.defaultCronetEngine();
        final request = StreamedRequest('POST', url)
          ..contentLength = 2 * _chunk;
        request.sink.add(Uint8List(_chunk));
        unawaited(request.sink.close());
        await expectLater(
          client.send(request).then((r) => r.stream.drain<void>()),
          throwsA(isA<ClientException>()),
        );
        client.close();
      },
      timeout: const Timeout(Duration(seconds: 30)),
    );

    test(
      'a small body is replayed to follow a 307 (and to retry)',
      () async {
        final client = CronetClient.defaultCronetEngine();
        final request = StreamedRequest('POST', url.replace(path: '/307'))
          ..contentLength = _chunk;
        request.sink.add(Uint8List(_chunk));
        unawaited(request.sink.close());
        final response = await client.send(request);
        expect(await response.stream.bytesToString(), '$_chunk');
        client.close();
      },
      timeout: const Timeout(Duration(seconds: 30)),
    );

    test('a redirect that resends a large streamed body fails: it cannot be '
        'rewound', () async {
      final client = CronetClient.defaultCronetEngine();
      final request = StreamedRequest('POST', url.replace(path: '/307'))
        ..contentLength = 2 * _mib;
      unawaited(() async {
        for (var i = 0; i < 32; i++) {
          request.sink.add(Uint8List(_chunk));
        }
        await request.sink.close();
      }());
      await expectLater(
        client.send(request).then((r) => r.stream.drain<void>()),
        throwsA(isA<ClientException>()),
      );
      client.close();
    }, timeout: const Timeout(Duration(seconds: 30)));

    test(
      'a body longer than its content length fails the request',
      () async {
        final client = CronetClient.defaultCronetEngine();
        final request = StreamedRequest('POST', url)..contentLength = 2 * _mib;
        unawaited(() async {
          for (var i = 0; i < 48; i++) {
            request.sink.add(Uint8List(_chunk));
            await Future<void>.delayed(Duration.zero);
          }
          await request.sink.close();
        }());
        await expectLater(
          client.send(request).then((r) => r.stream.drain<void>()),
          throwsA(isA<ClientException>()),
        );
        client.close();
      },
      timeout: const Timeout(Duration(seconds: 30)),
    );

    test(
      'aborting while Cronet waits for the body releases the provider',
      () async {
        final before = jb.StreamingUploadDataProvider.openCount();
        var stopped = false;
        Stream<List<int>> slow() async* {
          while (!stopped) {
            yield Uint8List(_chunk);
            // Slower than the network: Cronet's next read finds the queue
            // empty.
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
        }

        final abort = Completer<void>();
        final client = CronetClient.defaultCronetEngine();
        final request = AbortableStreamedRequest(
          'POST',
          url,
          abortTrigger: abort.future,
        );
        unawaited(request.sink.addStream(slow()));
        final response = client.send(request);
        while (received < 2 * _mib) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        abort.complete();
        await expectLater(response, throwsA(isA<RequestAbortedException>()));
        stopped = true;
        for (
          var i = 0;
          i < 100 && jb.StreamingUploadDataProvider.openCount() > before;
          i++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 30));
        }
        expect(jb.StreamingUploadDataProvider.openCount(), before);
        client.close();
      },
      timeout: const Timeout(Duration(seconds: 30)),
    );

    test('a request that cannot be built stops pulling its body', () async {
      final cancelled = Completer<void>();
      final body = StreamController<List<int>>(
        onCancel: () {
          if (!cancelled.isCompleted) cancelled.complete();
        },
      );
      final client = CronetClient.defaultCronetEngine();
      final request = StreamedRequest('POST', url)..headers['bad name'] = 'x';
      unawaited(request.sink.addStream(body.stream));
      for (var i = 0; i < 40; i++) {
        body.add(Uint8List(_chunk));
      }
      await expectLater(client.send(request), throwsA(anything));
      await cancelled.future.timeout(const Duration(seconds: 2));
      client.close();
    });

    test('an empty streamed body sends no upload data', () async {
      final client = CronetClient.defaultCronetEngine();
      final request = StreamedRequest('GET', url);
      unawaited(request.sink.close());
      final response = await client.send(request);
      expect(await response.stream.bytesToString(), '0');
      client.close();
    });
  });
}

void testProviderBound() {
  test('StreamingUploadDataProvider refuses writes once its queue is full', () {
    final implementer = JImplementer();
    jb.StreamingUploadDataProvider$Listener.implementIn(
      implementer,
      jb.$StreamingUploadDataProvider$Listener(onSpaceAvailable: () {}),
    );
    final listener = implementer
        .implement<jb.StreamingUploadDataProvider$Listener>();
    final provider = jb.StreamingUploadDataProvider(-1, 3, listener);
    expect(provider.write(JByteArray.of([1, 2])), isTrue);
    expect(provider.write(JByteArray.of([3, 4])), isFalse);
    provider.finish();
    expect(provider.write(JByteArray.of([5])), isFalse);
    provider.release();
    listener.release();
    implementer.release();
  });
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testProviderBound();
  testStreamingUpload();
}

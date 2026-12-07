// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

// An `UploadDataProvider` that Dart feeds as the request body is produced, so
// a body of any size is sent without first being collected into one array.
//
// `package:jnigen` cannot subclass the abstract `UploadDataProvider` in Dart
// (see https://github.com/dart-lang/jnigen/issues/348), so Dart calls
// [write]/[finish]/[fail] here and listens through [Listener].
//
// Backpressure: [write] returns `false` once [capacity] bytes are queued. Dart
// then stops writing until [Listener.onSpaceAvailable], which Cronet's reads
// trigger. The queue never holds more than `capacity` plus one written chunk.
//
// Cronet calls `read` on its executor. When the queue is empty the read is
// parked (never blocking a thread) and completed by the next [write],
// [finish] or [fail], on the caller's thread.

package io.flutter.plugins.cronet_http

import androidx.annotation.Keep
import org.chromium.net.UploadDataProvider
import org.chromium.net.UploadDataSink
import java.io.IOException
import java.nio.ByteBuffer
import java.util.concurrent.atomic.AtomicInteger

@Keep
class StreamingUploadDataProvider(
    /** The body length in bytes, or -1 to send it chunked. */
    private val length: Long,
    private val capacity: Int,
    private val listener: Listener,
) : UploadDataProvider() {
    @Keep
    interface Listener {
        /** The queue has room again after [write] returned `false`. */
        fun onSpaceAvailable()
    }

    companion object {
        private val open = AtomicInteger()

        /** Providers not yet closed by Cronet (for tests: leaks show here). */
        @JvmStatic
        fun openCount(): Int = open.get()
    }

    init {
        open.incrementAndGet()
    }

    private val lock = Any()
    private val chunks = ArrayDeque<ByteArray>()
    private var offset = 0 // Bytes of chunks.first() already sent.
    private var queued = 0L
    private var written = 0L // Bytes accepted by write(), in total.
    private var finished = false
    private var error: String? = null
    private var closed = false
    private var closedByCronet = false
    private var waitingForSpace = false
    private var parkedSink: UploadDataSink? = null
    private var parkedBuffer: ByteBuffer? = null

    override fun getLength(): Long = length

    /**
     * Queues [bytes]. Returns `false` when the queue is full (or closed): stop
     * writing until [Listener.onSpaceAvailable].
     */
    fun write(bytes: ByteArray): Boolean {
        var parked: UploadDataSink? = null
        var finalChunk = false
        var overflow: String? = null
        val more: Boolean
        synchronized(lock) {
            if (closed || finished || error != null) return false
            if (bytes.isEmpty()) return queued < capacity
            if (length >= 0 && written + bytes.size > length) {
                // Cronet would stop at `length` and send a truncated body.
                overflow = "The request body is longer than its declared length of $length bytes."
                error = overflow
                chunks.clear()
                queued = 0
                more = false
            } else {
                written += bytes.size
                chunks.addLast(bytes)
                queued += bytes.size
                if (parkedSink != null) finalChunk = fill(parkedBuffer!!)
                more = queued < capacity
                if (!more) waitingForSpace = true
            }
            parked = parkedSink
            parkedSink = null
            parkedBuffer = null
        }
        val sink = parked ?: return more
        val message = overflow
        if (message != null) {
            sink.onReadError(IOException(message))
        } else {
            sink.onReadSucceeded(finalChunk)
        }
        return more
    }

    /** The body is complete. */
    fun finish() {
        val sink: UploadDataSink
        val buffer: ByteBuffer
        synchronized(lock) {
            if (closed || finished || error != null) return
            finished = true
            sink = parkedSink ?: return
            buffer = parkedBuffer!!
            parkedSink = null
            parkedBuffer = null
        }
        // A read is parked only while the queue is empty.
        complete(sink, buffer)
    }

    /** Producing the body failed; the request fails with [message]. */
    fun fail(message: String) {
        val sink: UploadDataSink
        synchronized(lock) {
            if (closed || finished || error != null) return
            error = message
            chunks.clear()
            queued = 0
            sink = parkedSink ?: return
            parkedSink = null
            parkedBuffer = null
        }
        sink.onReadError(IOException(message))
    }

    override fun read(uploadDataSink: UploadDataSink, byteBuffer: ByteBuffer) {
        var wrote = false
        var finalChunk = false
        var signal = false
        val failure: String?
        synchronized(lock) {
            if (chunks.isNotEmpty()) {
                wrote = true
                finalChunk = fill(byteBuffer)
                signal = waitingForSpace && queued < capacity
                if (signal) waitingForSpace = false
                failure = null
            } else if (error == null && !finished) {
                parkedSink = uploadDataSink
                parkedBuffer = byteBuffer
                return
            } else {
                failure = error
            }
        }
        when {
            wrote -> {
                if (signal) listener.onSpaceAvailable()
                uploadDataSink.onReadSucceeded(finalChunk)
            }
            failure != null -> uploadDataSink.onReadError(IOException(failure))
            else -> complete(uploadDataSink, byteBuffer)
        }
    }

    override fun rewind(uploadDataSink: UploadDataSink) {
        // The body was consumed as it was sent, so it cannot be replayed (for
        // example to follow a 307/308 redirect or to retry).
        uploadDataSink.onRewindError(
            UnsupportedOperationException("A streamed request body cannot be rewound.")
        )
    }

    /**
     * The request ended (cancelled, failed or answered early): drop the body
     * and answer a parked read, which Cronet waits for before it can close.
     */
    fun cancel() {
        val sink: UploadDataSink
        synchronized(lock) {
            if (closed) return
            closed = true
            chunks.clear()
            queued = 0
            sink = parkedSink ?: return
            parkedSink = null
            parkedBuffer = null
        }
        sink.onReadError(IOException("The request ended before its body was sent."))
    }

    override fun close() {
        synchronized(lock) {
            if (!closedByCronet) open.decrementAndGet()
            closedByCronet = true
            closed = true
            chunks.clear()
            queued = 0
            parkedSink = null
            parkedBuffer = null
        }
    }

    /**
     * Answers a read that found the queue empty after [finish]: the final
     * (empty) chunk when chunked, or an error when the body was shorter than
     * its declared length (Cronet stops reading once [length] bytes arrive).
     */
    private fun complete(sink: UploadDataSink, buffer: ByteBuffer) {
        if (length < 0) {
            sink.onReadSucceeded(true)
        } else {
            sink.onReadError(
                IOException("The request body ended before its declared length of $length bytes.")
            )
        }
    }

    /**
     * Moves queued bytes into [buffer]. Returns whether this is the final
     * chunk of a chunked body. Call with [lock] held and the queue non-empty.
     */
    private fun fill(buffer: ByteBuffer): Boolean {
        while (buffer.hasRemaining() && chunks.isNotEmpty()) {
            val head = chunks.first()
            val n = minOf(buffer.remaining(), head.size - offset)
            buffer.put(head, offset, n)
            offset += n
            queued -= n
            if (offset == head.size) {
                chunks.removeFirst()
                offset = 0
            }
        }
        return length < 0 && finished && chunks.isEmpty()
    }
}

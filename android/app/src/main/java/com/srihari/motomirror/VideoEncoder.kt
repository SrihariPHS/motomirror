package com.srihari.motomirror

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.view.Surface
import java.nio.ByteBuffer

/**
 * H.264 encoder (PLAN §2.2): MediaCodec video/avc, KEY_COLOR_FORMAT_SURFACE.
 *
 * Explicit sizes only — 720/1080/1440/1920 long edge, never native size
 * (Moto encoder error, same discipline as MirrorPreset). The encoded size
 * preserves the screen aspect ratio at or below the long-edge cap.
 * KEY_I_FRAME_INTERVAL 2 s. SPS/PPS are emitted with every keyframe:
 * MediaCodec delivers them as BUFFER_FLAG_CODEC_CONFIG; we cache them and
 * prepend them to every IDR so the Mac's VTDecompressionSession always has
 * them in-band (protocol §1, PLAN risk 4).
 *
 * Output frames are delivered to [onFrame] as (ptsMs, keyframe, annexB bytes).
 */
class VideoEncoder {
    private var codec: MediaCodec? = null
    private var running = false
    private var spsPps: ByteArray? = null

    val inputSurface: Surface? get() = codec?.createInputSurface()
    val isRunning: Boolean get() = running

    data class Size(val width: Int, val height: Int)

    /** Long-edge cap → encoded size preserving aspect ratio. */
    fun targetSize(screenW: Int, screenH: Int, maxSize: Int): Size {
        require(maxSize in Protocol.VALID_MAX_SIZES) { "maxSize must be one of ${Protocol.VALID_MAX_SIZES}" }
        val longEdge = maxOf(screenW, screenH)
        val scale = if (longEdge <= maxSize) 1.0 else maxSize.toDouble() / longEdge
        var w = ((screenW * scale) / 2).toInt() * 2
        var h = ((screenH * scale) / 2).toInt() * 2
        if (w < 2) w = 2
        if (h < 2) h = 2
        return Size(w, h)
    }

    fun start(screenW: Int, screenH: Int, quality: Protocol.Quality): Size {
        val size = targetSize(screenW, screenH, quality.maxSize)
        val base = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, size.width, size.height).apply {
            setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
            setInteger(MediaFormat.KEY_BIT_RATE, (quality.bitrateMbps * 1_000_000).toInt())
            setInteger(MediaFormat.KEY_FRAME_RATE, quality.maxFps)
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 2)
        }
        // Prefer High profile; some encoders (including some Moto ones)
        // reject it — fall back to a fresh encoder with the default profile.
        val high = MediaFormat(base).apply {
            setInteger(MediaFormat.KEY_PROFILE, MediaCodecInfo.CodecProfileLevel.AVCProfileHigh)
            setInteger(MediaFormat.KEY_LEVEL, MediaCodecInfo.CodecProfileLevel.AVCLevel41)
        }
        val c = try {
            MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC).also {
                it.configure(high, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            }
        } catch (e: Exception) {
            MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC).also {
                it.configure(base, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            }
        }
        c.start()
        codec = c
        running = true
        return size
    }

    /** Request an immediate keyframe (Mac `keyframe` message). */
    fun requestKeyframe() {
        try {
            codec?.setParameters(android.os.Bundle().apply {
                putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0)
            })
        } catch (_: Exception) {}
    }

    /**
     * Drain available output buffers once. Call repeatedly from the service's
     * encoder thread. Annex B: MediaCodec already emits start codes
     * (00 00 00 01) in BUFFER_FLAG_CODEC_CONFIG / keyframes on most devices;
     * we normalise by prepending SPS/PPS to every keyframe regardless.
     */
    fun drain(onFrame: (ptsMs: Long, keyframe: Boolean, annexB: ByteArray) -> Unit) {
        val c = codec ?: return
        val info = MediaCodec.BufferInfo()
        while (true) {
            val idx = try { c.dequeueOutputBuffer(info, 0) } catch (_: Exception) { return }
            if (idx < 0) return
            try {
                val buf: ByteBuffer = c.getOutputBuffer(idx) ?: continue
                val bytes = ByteArray(info.size)
                buf.position(info.offset); buf.limit(info.offset + info.size)
                buf.get(bytes)
                val isConfig = (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0
                val isKeyframe = (info.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME) != 0
                val ptsMs = info.presentationTimeUs / 1000
                if (isConfig) {
                    spsPps = bytes
                    // Config-only buffer carries no frame.
                } else if (info.size > 0) {
                    val out = if (isKeyframe && spsPps != null && !startsWithSps(bytes)) {
                        spsPps!! + bytes
                    } else bytes
                    onFrame(ptsMs, isKeyframe, out)
                }
            } finally {
                try { c.releaseOutputBuffer(idx, false) } catch (_: Exception) {}
            }
        }
    }

    private fun startsWithSps(bytes: ByteArray): Boolean {
        // Annex B start code + NAL type 7 (SPS).
        if (bytes.size < 5) return false
        val off = if (bytes[0] == 0.toByte() && bytes[1] == 0.toByte() && bytes[2] == 0.toByte() && bytes[3] == 1.toByte()) 4
            else if (bytes.size >= 6 && bytes[0] == 0.toByte() && bytes[1] == 0.toByte() && bytes[2] == 0.toByte() && bytes[3] == 0.toByte() && bytes[4] == 1.toByte()) 5
            else return false
        return (bytes[off].toInt() and 0x1F) == 7
    }

    fun stop() {
        running = false
        try { codec?.stop() } catch (_: Exception) {}
        try { codec?.release() } catch (_: Exception) {}
        codec = null
        spsPps = null
    }
}

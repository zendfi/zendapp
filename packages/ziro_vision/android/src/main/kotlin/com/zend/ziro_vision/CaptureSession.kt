package com.zend.ziro_vision

import android.content.Context
import android.graphics.Bitmap
import android.hardware.camera2.CaptureRequest
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Base64
import android.util.Size
import androidx.camera.camera2.interop.Camera2Interop
import androidx.camera.camera2.interop.Camera2CameraControl
import androidx.camera.camera2.interop.CaptureRequestOptions
import androidx.camera.core.Camera
import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.core.resolutionselector.ResolutionStrategy
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.core.content.ContextCompat
import androidx.lifecycle.LifecycleOwner
import com.google.mediapipe.framework.image.BitmapImageBuilder
import com.google.mediapipe.tasks.core.BaseOptions
import com.google.mediapipe.tasks.core.Delegate
import com.google.mediapipe.tasks.vision.core.RunningMode
import com.google.mediapipe.tasks.vision.facedetector.FaceDetector
import com.google.mediapipe.tasks.vision.handlandmarker.HandLandmarker
import io.flutter.FlutterInjector
import io.flutter.view.TextureRegistry
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

/**
 * One camera session: preview texture, hand landmarks, quality gate, templates and the flash
 * clip. Everything runs on [worker]; events go out on the main thread. Full frames stay in this
 * class and are dropped after each analysis callback.
 */
/** Palm width (|P5−P17|) as a share of the frame's short side, below which we ask to come closer. */
private const val MIN_PALM_WIDTH = 0.12
/** Placeholder for frames kept without palm details (`embed` false). */
private val NO_EMBEDDING = FloatArray(0)

class CaptureSession(
    private val ctx: Context,
    private val textures: TextureRegistry,
    private val emit: (Map<String, Any?>) -> Unit,
) {
    private val worker: ExecutorService = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private var provider: ProcessCameraProvider? = null
    private var camera: Camera? = null
    private var surface: TextureRegistry.SurfaceProducer? = null
    private var hands: HandLandmarker? = null
    private var faces: FaceDetector? = null
    private val palm = Embedder(ctx, "palm_embedding", Stub.PALM_SEED, 256, "palm-0")
    private val face = Embedder(ctx, "face_embedding", Stub.FACE_SEED, 512, "face-0")
    private var faceAvailable = false
    /** "front" or "back", set by [openPreview]. Frames are mirrored to the selfie view either
     * way, so templates are the same from both cameras. The colour flash and the face only work
     * with the front camera (the screen and the face are on that side). */
    @Volatile private var facing = "front"

    // Capture state (worker thread only).
    private enum class Phase { IDLE, NEUTRAL, FLASH, DONE }
    private var phase = Phase.IDLE
    private var mode = "pay"
    private var wantHands = mutableListOf("left", "right")
    /// Pay mode reads every hand in [wantHands] before the flash (a tag check reads both).
    private var allHands = false
    private var wantFace = false
    private var colours = 0
    private var colourMs = 120
    private var deadlineMs = 0L
    private val good = mutableListOf<Pair<Double, FloatArray>>()
    private val geometry = mutableListOf<DoubleArray>()
    private val palmsDone = mutableListOf<Map<String, Any>>()
    /** `clahe_crops`: how many of each hand's sharpest crops to return, CLAHE'd. */
    private var claheCrops = 0
    /** False: frames aren't run through the palm model (payments send crops only). */
    private var embed = true
    private val neutralCrops = mutableListOf<String>()
    private val flashFrames = mutableListOf<Map<String, String>>()
    private val landmarkTrack = mutableListOf<Map<String, String>>()
    private val shown = mutableListOf<Map<String, Any>>()
    private var faceEmbeddings = mutableListOf<FloatArray>()
    // Study only (`samples: true`): the raw crops behind the templates, for the consented study.
    private var samples = false
    private val goodCrops = mutableListOf<Pair<Double, ByteArray>>()
    private val sampleHands = mutableListOf<Map<String, Any>>()
    private val faceCrops = mutableListOf<String>()
    private var flashStartUs = 0L
    private var lastGuide = ""
    private var lastQuad: List<ImageMath.P>? = null
    /** MediaPipe's left/right label for the hand already captured (enroll), to spot the same
     * hand shown twice. Labels are only compared with each other, never trusted as truth. */
    private var firstLabel: String? = null
    /** Held still, palm-side grace, spacing of kept frames (PalmGate.kt). */
    private val pace = PalmPace()
    /** First-load step times for [prepare], in ms. */
    private val prepTimings = linkedMapOf<String, Long>()
    /** For each palm's `quality`: MediaPipe's guess and the palm's size on kept frames. */
    private var handGuess = ""
    private val keptSize = mutableListOf<Double>()

    private fun assetPath(name: String) =
        FlutterInjector.instance().flutterLoader().getLookupKeyForAsset("packages/ziro_vision/assets/models/$name")

    private fun post(m: Map<String, Any?>) = main.post { emit(m) }

    /** [palmModel] false: only the hand finder (for captures with `embed` false). */
    @Synchronized
    fun prepare(palmModel: Boolean = true): Map<String, Any?> {
        // How long each step took the first time it ran (ms), sent with scans for the enclave log.
        fun ms(t0: Long) = SystemClock.elapsedRealtime() - t0
        if (hands == null) {
            val base = BaseOptions.builder().setModelAssetPath(assetPath("hand_landmarker.task"))
            var t0 = SystemClock.elapsedRealtime()
            hands = try {
                HandLandmarker.createFromOptions(ctx, HandLandmarker.HandLandmarkerOptions.builder()
                    .setBaseOptions(base.setDelegate(Delegate.GPU).build())
                    .setRunningMode(RunningMode.VIDEO).setNumHands(1).build())
                    .also { prepTimings["hands_gpu_ms"] = ms(t0) }
            } catch (_: Exception) {
                prepTimings["hands_gpu_failed_ms"] = ms(t0)
                t0 = SystemClock.elapsedRealtime()
                HandLandmarker.createFromOptions(ctx, HandLandmarker.HandLandmarkerOptions.builder()
                    .setBaseOptions(BaseOptions.builder().setModelAssetPath(assetPath("hand_landmarker.task")).setDelegate(Delegate.CPU).build())
                    .setRunningMode(RunningMode.VIDEO).setNumHands(1).build())
                    .also { prepTimings["hands_cpu_ms"] = ms(t0) }
            }
            t0 = SystemClock.elapsedRealtime()
            faceAvailable = try {
                faces = FaceDetector.createFromOptions(ctx, FaceDetector.FaceDetectorOptions.builder()
                    .setBaseOptions(BaseOptions.builder().setModelAssetPath(assetPath("blaze_face_short_range.tflite")).build())
                    .setRunningMode(RunningMode.VIDEO).build())
                true
            } catch (_: Exception) { false }
            prepTimings["face_ms"] = ms(t0)
        }
        if (palmModel && !palm.loaded) {
            var t0 = SystemClock.elapsedRealtime()
            palm.load()
            prepTimings["palm_load_ms"] = ms(t0)
            // Warm the embedder on a blank crop so the first real frame is fast. Once.
            t0 = SystemClock.elapsedRealtime()
            palm.embed(ByteArray(ImageMath.ROI * ImageMath.ROI))
            prepTimings["palm_warm_ms"] = ms(t0)
        }
        if (faceAvailable) face.load()
        return mapOf("model_version" to palm.version, "face_model_version" to if (faceAvailable) face.version else null, "timings_ms" to HashMap(prepTimings))
    }

    fun openPreview(owner: LifecycleOwner, requested: String, reply: (Map<String, Any?>?, String?) -> Unit) {
        val want = if (requested == "back") "back" else "front"
        val future = ProcessCameraProvider.getInstance(ctx)
        future.addListener({
            try {
                val p = future.get()
                provider = p
                val sp = surface ?: textures.createSurfaceProducer().also { surface = it }
                val res = ResolutionSelector.Builder().setResolutionStrategy(
                    ResolutionStrategy(Size(1280, 720), ResolutionStrategy.FALLBACK_RULE_CLOSEST_HIGHER_THEN_LOWER)).build()
                val preview = Preview.Builder().setResolutionSelector(res).build()
                preview.setSurfaceProvider { req ->
                    sp.setSize(req.resolution.width, req.resolution.height)
                    req.provideSurface(sp.surface, ContextCompat.getMainExecutor(ctx)) {}
                }
                val analysisRes = ResolutionSelector.Builder().setResolutionStrategy(
                    // 1280×720: the palm crop keeps its crease detail (at 640×480 a palm was often
                    // ~100 px wide before being enlarged to 224).
                    ResolutionStrategy(Size(1280, 720), ResolutionStrategy.FALLBACK_RULE_CLOSEST_HIGHER_THEN_LOWER)).build()
                val ab = ImageAnalysis.Builder().setResolutionSelector(analysisRes)
                    .setOutputImageFormat(ImageAnalysis.OUTPUT_IMAGE_FORMAT_RGBA_8888)
                    .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
                Camera2Interop.Extender(ab).setCaptureRequestOption(CaptureRequest.CONTROL_AE_TARGET_FPS_RANGE, android.util.Range(30, 30))
                val analysis = ab.build()
                analysis.setAnalyzer(worker) { img -> analyze(img) }
                p.unbindAll()
                val selector = if (want == "back") CameraSelector.DEFAULT_BACK_CAMERA else CameraSelector.DEFAULT_FRONT_CAMERA
                val cam = p.bindToLifecycle(owner, selector, preview, analysis)
                camera = cam
                facing = want
                // Upright = rotate by the sensor orientation; the front preview is then mirrored.
                val turns = (cam.cameraInfo.sensorRotationDegrees / 90) % 4
                reply(mapOf("texture_id" to sp.id(), "width" to 1280, "height" to 720, "quarter_turns" to turns,
                    "mirror" to (want == "front"), "facing" to want, "torch" to cam.cameraInfo.hasFlashUnit()), null)
            } catch (e: SecurityException) {
                reply(null, "camera_denied")
            } catch (e: Exception) {
                reply(null, "camera_failed")
            }
        }, ContextCompat.getMainExecutor(ctx))
    }

    /** The camera's light, steady. Replies true once it's in the state asked for. */
    fun setTorch(on: Boolean, reply: (Boolean) -> Unit) {
        val cam = camera
        if (cam == null || !cam.cameraInfo.hasFlashUnit()) { reply(false); return }
        val f = cam.cameraControl.enableTorch(on)
        f.addListener({ reply(try { f.get(); true } catch (_: Exception) { false }) }, ContextCompat.getMainExecutor(ctx))
    }

    fun closePreview() {
        if (phase == Phase.NEUTRAL || phase == Phase.FLASH) return
        provider?.unbindAll()
        camera = null
    }

    fun start(args: Map<String, Any?>) = worker.execute {
        mode = args["mode"] as? String ?: "pay"
        @Suppress("UNCHECKED_CAST")
        wantHands = ((args["hands"] as? List<String>) ?: listOf("left", "right")).toMutableList()
        allHands = args["all_hands"] as? Boolean ?: false
        wantFace = (args["face"] as? Boolean ?: false) && faceAvailable && facing == "front"
        @Suppress("UNCHECKED_CAST")
        colours = (args["colours"] as? List<String>)?.size ?: 0
        colourMs = (args["colour_ms"] as? Number)?.toInt() ?: 120
        deadlineMs = SystemClock.elapsedRealtime() + ((args["timeout_ms"] as? Number)?.toLong() ?: 30_000L)
        samples = args["samples"] as? Boolean ?: false
        claheCrops = ((args["clahe_crops"] as? Number)?.toInt() ?: 0).coerceIn(0, 8)
        embed = args["embed"] as? Boolean ?: true
        // A capture that needs palm details on a session prepared without the palm model.
        if (embed) palm.load()
        resetBuffers()
        pace.resetHand()
        palmsDone.clear()
        firstLabel = null
        lockExposure(false)
        phase = Phase.NEUTRAL
    }

    fun flashShown(index: Int) {
        val t = SystemClock.elapsedRealtimeNanos() / 1000
        worker.execute {
            if (index == -1 && flashStartUs == 0L) flashStartUs = t
            shown.add(mapOf("index" to index, "t_us" to t.toString()))
        }
    }

    fun stop() = worker.execute {
        phase = Phase.IDLE
        resetBuffers()
        lockExposure(false)
    }

    fun dispose() {
        stop()
        main.post { provider?.unbindAll(); surface?.release(); surface = null }
        worker.execute { hands?.close(); faces?.close(); palm.close(); face.close() }
        worker.shutdown()
    }

    private fun resetBuffers() {
        good.clear(); geometry.clear(); neutralCrops.clear(); flashFrames.clear(); landmarkTrack.clear(); shown.clear()
        faceEmbeddings.clear(); flashStartUs = 0L; lastGuide = ""; lastQuad = null
        goodCrops.clear(); sampleHands.clear(); faceCrops.clear()
    }

    /** Frames a hand needs, and the sharpness a frame needs (Laplacian variance of the
     * enlarged 224×224 crop; enlarging a ~100 px palm smooths it, so this is low). */
    private val needFrames = 8
    private val minSharpness = 8.0

    private fun lockExposure(lock: Boolean) {
        val cam = camera ?: return
        val opts = CaptureRequestOptions.Builder()
            .setCaptureRequestOption(CaptureRequest.CONTROL_AE_LOCK, lock)
            .setCaptureRequestOption(CaptureRequest.CONTROL_AWB_LOCK, lock)
            .build()
        Camera2CameraControl.from(cam.cameraControl).setCaptureRequestOptions(opts)
    }

    private fun guide(code: String) {
        if (code != lastGuide) { lastGuide = code; post(mapOf("type" to "guide", "code" to code)) }
    }

    /** Frame time in the elapsedRealtime domain (µs), whatever clock the sensor uses. */
    private fun frameUs(img: ImageProxy): Long {
        val ts = img.imageInfo.timestamp
        val rt = SystemClock.elapsedRealtimeNanos()
        val up = SystemClock.uptimeMillis() * 1_000_000L
        val t = if (abs(ts - rt) <= abs(ts - up)) ts else ts + (rt - up)
        return t / 1000
    }

    /** Upright, mirrored RGB copy of the frame (selfie view for both cameras, so MediaPipe's
     * handedness and the palm crop are the same whichever camera took it). */
    private fun upright(img: ImageProxy): Triple<ByteArray, Int, Int> {
        val plane = img.planes[0]
        val buf = plane.buffer
        val w = img.width; val h = img.height
        val stride = plane.rowStride
        val rot = img.imageInfo.rotationDegrees
        val (ow, oh) = if (rot == 90 || rot == 270) h to w else w to h
        val out = ByteArray(ow * oh * 3)
        val row = ByteArray(stride)
        for (y in 0 until h) {
            buf.position(y * stride)
            buf.get(row, 0, min(stride, buf.remaining()))
            for (x in 0 until w) {
                val (ux, uy) = when (rot) {
                    90 -> (h - 1 - y) to x
                    180 -> (w - 1 - x) to (h - 1 - y)
                    270 -> y to (w - 1 - x)
                    else -> x to y
                }
                val mx = ow - 1 - ux // mirror: selfie view, as MediaPipe handedness expects
                val o = (uy * ow + mx) * 3
                out[o] = row[x * 4]; out[o + 1] = row[x * 4 + 1]; out[o + 2] = row[x * 4 + 2]
            }
        }
        return Triple(out, ow, oh)
    }

    private fun toBitmap(rgb: ByteArray, w: Int, h: Int): Bitmap {
        val px = IntArray(w * h) { i ->
            (0xFF shl 24) or ((rgb[i * 3].toInt() and 0xFF) shl 16) or ((rgb[i * 3 + 1].toInt() and 0xFF) shl 8) or (rgb[i * 3 + 2].toInt() and 0xFF)
        }
        return Bitmap.createBitmap(px, w, h, Bitmap.Config.ARGB_8888)
    }

    private fun analyze(img: ImageProxy) {
        try {
            if (phase == Phase.IDLE || phase == Phase.DONE) return
            if (SystemClock.elapsedRealtime() > deadlineMs) {
                phase = Phase.IDLE
                lockExposure(false)
                post(mapOf("type" to "error", "code" to "timeout"))
                return
            }
            val tUs = frameUs(img)
            val (rgb, w, h) = upright(img)
            val mp = BitmapImageBuilder(toBitmap(rgb, w, h)).build()
            val res = hands?.detectForVideo(mp, tUs / 1000) ?: return
            if (res.landmarks().isEmpty()) {
                pace.lost()
                if (phase == Phase.NEUTRAL) guide("show_palm")
                if (phase == Phase.FLASH) flashFrame(tUs, rgb, w, h, null)
                return
            }
            val lm = res.landmarks()[0]
            val pts = lm.map { ImageMath.P(it.x() * w.toDouble(), it.y() * h.toDouble()) }
            val handed = res.handedness().firstOrNull()?.firstOrNull()?.categoryName()?.lowercase() ?: ""
            val track = FloatArray(63).also { a -> lm.forEachIndexed { i, p -> a[i * 3] = p.x(); a[i * 3 + 1] = p.y(); a[i * 3 + 2] = p.z() } }
            when (phase) {
                Phase.NEUTRAL -> neutral(tUs, rgb, w, h, pts, handed, mp)
                Phase.FLASH -> flashFrame(tUs, rgb, w, h, pts, track)
                else -> {}
            }
        } catch (e: Exception) {
            post(mapOf("type" to "error", "code" to "model_failed"))
        } finally {
            img.close()
        }
    }

    private fun gray(rgb: ByteArray, w: Int, h: Int) = ByteArray(w * h) { i ->
        ImageMath.luma(rgb[i * 3].toInt() and 0xFF, rgb[i * 3 + 1].toInt() and 0xFF, rgb[i * 3 + 2].toInt() and 0xFF).toByte()
    }

    private fun neutral(tUs: Long, rgb: ByteArray, w: Int, h: Int, pts: List<ImageMath.P>, handed: String, mp: com.google.mediapipe.framework.image.MPImage) {
        val target = wantHands.firstOrNull() ?: return
        if ((mode == "enroll" || allHands) && handed.isNotEmpty() && handed == firstLabel) { guide("other_hand"); return }
        // Always, so a hand that has just moved has to settle again.
        val steady = pace.steady(pts, tUs)
        val widthPx = kotlin.math.hypot(pts[5].x - pts[17].x, pts[5].y - pts[17].y)
        if (widthPx < MIN_PALM_WIDTH * min(w, h)) { guide("move_closer"); return }
        if (widthPx > 0.6 * min(w, h)) { guide("move_back"); return }
        PalmGate.shape(pts, w, h)?.let { guide(it); return }
        // Set-up knows the hand it asked for; paying, MediaPipe's left/right guess (a short nudge).
        val enrol = mode == "enroll"
        if (!pace.palmSide(pts, if (enrol) target else handed, tUs, enrol)) { guide("palm_side"); return }
        if (!steady) { guide("hold_still"); return }
        if (!pace.due(tUs)) return
        val quad = ImageMath.palmQuad(pts)
        val g = gray(rgb, w, h)
        val crop = ImageMath.warpGray(g, w, h, quad, ImageMath.ROI) ?: return
        val level = ImageMath.mean(crop)
        if (level < 40) { guide("too_dark"); return }
        if (ImageMath.saturatedFraction(crop) > 0.08) { guide("too_bright"); return }
        val sharp = ImageMath.laplacianVariance(crop, ImageMath.ROI, ImageMath.ROI)
        if (sharp < minSharpness) { guide("hold_still"); return }
        guide("ok")
        pace.keep(tUs)
        handGuess = handed
        keptSize.add(widthPx / min(w, h))
        lastQuad = quad
        good.add(sharp to if (embed) palm.embed(crop) else NO_EMBEDDING)
        if (samples || claheCrops > 0) goodCrops.add(sharp to crop.copyOf())
        geometry.add(ImageMath.handGeometry(pts))
        if (wantFace && faceEmbeddings.size < 4) captureFace(rgb, w, h, mp, tUs)
        if (mode == "pay" && facing == "front" && neutralCrops.size < 2) {
            ImageMath.warpRgb(rgb, w, h, quad, ImageMath.FLASH)?.let { neutralCrops.add(b64(it)) }
        }
        post(mapOf("type" to "progress", "hand" to target, "good" to good.size, "need" to needFrames))
        if (good.size < needFrames) return
        if (firstLabel == null && handed.isNotEmpty()) firstLabel = handed
        val best = good.sortedByDescending { it.first }.take(needFrames).map { it.second }
        // Labelled by the order the customer was asked for (left, then right).
        val done = mutableMapOf<String, Any>("hand" to target, "embedding" to if (embed) b64(F16.encode(Stub.average(best))) else "")
        if (claheCrops > 0) {
            done["crops"] = goodCrops.sortedByDescending { it.first }.take(claheCrops).map { b64(ImageMath.clahe(it.second)) }
        }
        // How good the crops sent are; numbers only, for the scan log (same as capture_engine.dart).
        if (goodCrops.isNotEmpty()) {
            val top = goodCrops.sortedByDescending { it.first }.take(if (claheCrops > 0) claheCrops else needFrames)
            done["quality"] = mapOf(
                "sharp" to Math.round(top.map { it.first }.average()).toInt(),
                "sharp_min" to Math.round(top.minOf { it.first }).toInt(),
                "light" to Math.round(top.map { ImageMath.mean(it.second) }.average()).toInt(),
                "size" to Math.round((if (keptSize.isEmpty()) 0.0 else keptSize.average()) * 100).toInt(),
                "hand" to handGuess,
            )
        }
        keptSize.clear()
        palmsDone.add(done)
        if (!samples) { goodCrops.forEach { it.second.fill(0) }; goodCrops.clear() }
        if (samples) {
            val crops = goodCrops.sortedByDescending { it.first }.take(needFrames).map { b64(it.second) }
            sampleHands.add(mapOf("hand" to target, "crops" to crops))
            goodCrops.clear()
        }
        good.clear()
        wantHands.removeAt(0)
        pace.resetHand()
        if (mode == "enroll") {
            post(mapOf("type" to "hand_done", "hand" to target))
            if (wantHands.isEmpty()) finish(null) else lastGuide = ""
            return
        }
        if (allHands && wantHands.isNotEmpty()) {
            post(mapOf("type" to "hand_done", "hand" to target))
            lastGuide = ""
            return
        }
        // Pay: one hand is enough. The back camera can't see the screen, so there is no colour
        // flash: the scan goes without one and the enclave asks for the PIN.
        if (facing != "front" || colours == 0) { finish(null); return }
        // Hold exposure steady for the flash, then let Dart paint.
        lockExposure(true)
        phase = Phase.FLASH
        post(mapOf("type" to "ready_for_flash"))
    }

    private fun captureFace(rgb: ByteArray, w: Int, h: Int, mp: com.google.mediapipe.framework.image.MPImage, tUs: Long) {
        val det = faces?.detectForVideo(mp, tUs / 1000)?.detections()?.firstOrNull() ?: return
        val b = det.boundingBox()
        val s = max(b.width(), b.height()).toDouble() * 1.2
        val cx = b.centerX().toDouble(); val cy = b.centerY().toDouble()
        val quad = listOf(
            ImageMath.P(cx - s / 2, cy - s / 2), ImageMath.P(cx + s / 2, cy - s / 2),
            ImageMath.P(cx + s / 2, cy + s / 2), ImageMath.P(cx - s / 2, cy + s / 2),
        )
        val crop = ImageMath.warpGray(gray(rgb, w, h), w, h, quad, ImageMath.ROI) ?: return
        if (samples) faceCrops.add(b64(crop))
        faceEmbeddings.add(face.embed(crop))
    }

    private fun flashFrame(tUs: Long, rgb: ByteArray, w: Int, h: Int, pts: List<ImageMath.P>?, track: FloatArray? = null) {
        val quad = pts?.let { ImageMath.palmQuad(it) }?.also { lastQuad = it } ?: lastQuad ?: return
        if (flashStartUs != 0L && tUs >= flashStartUs) {
            ImageMath.warpRgb(rgb, w, h, quad, ImageMath.FLASH)?.let { flashFrames.add(mapOf("t_us" to tUs.toString(), "rgb" to b64(it))) }
            if (track != null) landmarkTrack.add(mapOf("t_us" to tUs.toString(), "points" to b64(F16.encode(track))))
        }
        val endUs = flashStartUs + (colours + 1) * colourMs * 1000L + 250_000L
        if (flashStartUs != 0L && (tUs > endUs || flashFrames.size >= 30)) finish(mapOf(
            "neutral" to neutralCrops.toList(),
            "frames" to flashFrames.toList(),
            "shown" to shown.toList(),
            "landmarks" to landmarkTrack.toList(),
        ))
    }

    private fun finish(flash: Map<String, Any?>?) {
        phase = Phase.DONE
        lockExposure(false)
        val geo = DoubleArray(24)
        for (g in geometry) for (i in 0 until 24) geo[i] += g[i] / geometry.size
        val faceVec = if (faceEmbeddings.isNotEmpty()) b64(F16.encode(Stub.average(faceEmbeddings))) else null
        val version = palm.version + (if (faceVec != null) "+${face.version}" else "")
        val ev = mutableMapOf<String, Any?>(
            "type" to "captured", "model_version" to version, "palms" to palmsDone.toList(),
            "geometry" to b64(F16.encode(FloatArray(24) { geo[it].toFloat() })), "face" to faceVec,
        )
        if (flash != null) ev["flash"] = flash
        if (samples) ev["samples"] = mapOf("palms" to sampleHands.toList(), "face" to faceCrops.toList())
        post(ev)
        resetBuffers()
    }

    private fun b64(b: ByteArray) = Base64.encodeToString(b, Base64.NO_WRAP)
}

/** IEEE-754 half floats, little-endian (contracts §0). */
object F16 {
    fun encode(v: FloatArray): ByteArray {
        val out = ByteArray(v.size * 2)
        for (i in v.indices) {
            val h = android.util.Half.toHalf(v[i]).toInt()
            out[i * 2] = (h and 0xFF).toByte(); out[i * 2 + 1] = ((h shr 8) and 0xFF).toByte()
        }
        return out
    }
}

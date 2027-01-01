package com.example.sonora_flutter

import com.metrolist.innertubex.InnerTube
import com.metrolist.innertubex.models.YouTubeClient
import com.metrolist.innertubex.models.response.PlayerResponse
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.ktor.client.HttpClient
import io.ktor.client.call.body
import io.ktor.client.engine.okhttp.OkHttp
import io.ktor.client.plugins.HttpTimeout
import io.ktor.client.plugins.contentnegotiation.ContentNegotiation
import io.ktor.serialization.kotlinx.json.json
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.runInterruptible
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.Json
import okhttp3.OkHttpClient
import okhttp3.RequestBody.Companion.toRequestBody
import org.schabi.newpipe.extractor.MediaFormat
import org.schabi.newpipe.extractor.NewPipe
import org.schabi.newpipe.extractor.ServiceList
import org.schabi.newpipe.extractor.downloader.Downloader
import org.schabi.newpipe.extractor.downloader.Request
import org.schabi.newpipe.extractor.downloader.Response
import org.schabi.newpipe.extractor.exceptions.AgeRestrictedContentException
import org.schabi.newpipe.extractor.exceptions.PrivateContentException
import org.schabi.newpipe.extractor.exceptions.ReCaptchaException
import org.schabi.newpipe.extractor.stream.DeliveryMethod

/** Pemutaran publik mengikuti masa hidup mesin Flutter, termasuk saat UI ditutup. */
class PublicAudioPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private lateinit var channel: MethodChannel
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val client = lazy {
        InnerTube(HttpClient(OkHttp) {
            install(ContentNegotiation) {
                json(Json { ignoreUnknownKeys = true; explicitNulls = false; encodeDefaults = true })
            }
            install(HttpTimeout) {
                connectTimeoutMillis = 5_000
                requestTimeoutMillis = 9_000
            }
        })
    }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel = MethodChannel(binding.binaryMessenger, "sonora/public_audio")
        channel.setMethodCallHandler(this)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        scope.cancel()
        if (client.isInitialized()) {
            client.value.close()
            client.value.httpClient.close()
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val id = call.argument<String>("videoId").orEmpty()
        if (!id.matches(Regex("[A-Za-z0-9_-]{11}"))) {
            result.error("INVALID_VIDEO_ID", "ID video tidak valid", null)
            return
        }
        if (call.method != "InnerTubeX" && call.method != "NewPipe") {
            result.notImplemented()
            return
        }
        scope.launch {
            val response = try {
                withTimeoutOrNull(if (call.method == "InnerTubeX") 12_000L else 20_000L) {
                    withContext(Dispatchers.IO) {
                        if (call.method == "InnerTubeX") fromInnerTube(id) else NewPipeAudio.load(id)
                    }
                } ?: mapOf("status" to "TIMEOUT")
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                val restricted = generateSequence<Throwable>(e) { it.cause }.take(8).any {
                    it is ReCaptchaException || it is AgeRestrictedContentException ||
                        it is PrivateContentException
                }
                mapOf(
                    "status" to if (restricted) "LOGIN_REQUIRED" else "ERROR",
                    "type" to e.javaClass.simpleName,
                )
            } catch (e: LinkageError) {
                mapOf("status" to "UNSUPPORTED", "type" to e.javaClass.simpleName)
            }
            result.success(response)
        }
    }

    private suspend fun fromInnerTube(id: String): Map<String, Any> {
        val api = client.value
        val profile = YouTubeClient.ANDROID
        val visitor = api.fetchFreshVisitorData(api.sessionSnapshot())
        val response = api.player(profile, id, requestVisitorData = visitor)
        if (response.status.value != 200) {
            val status = if (response.status.value == 401) "LOGIN_REQUIRED" else "HTTP_${response.status.value}"
            return mapOf("status" to status)
        }
        val player = response.body<PlayerResponse>()
        val status = player.playabilityStatus.status
        if (status != "OK") return mapOf("status" to status)
        val data = player.streamingData
        val formats = data?.adaptiveFormats.orEmpty().mapNotNull { format ->
            val url = format.url ?: return@mapNotNull null
            if (!format.mimeType.startsWith("audio/")) return@mapNotNull null
            mapOf("url" to url, "mimeType" to format.mimeType, "bitrate" to format.bitrate)
        }
        // MP4 dengan suara berada di daftar formats, terpisah dari audio adaptif.
        val muxed = data?.formats.orEmpty().mapNotNull { format ->
            val url = format.url ?: return@mapNotNull null
            if (!format.mimeType.startsWith("video/mp4")) return@mapNotNull null
            if (format.audioChannels == null && format.audioQuality == null &&
                !format.mimeType.contains("mp4a")) return@mapNotNull null
            mapOf("url" to url, "bitrate" to format.bitrate)
        }
        return mapOf(
            "status" to status,
            "adaptiveFormats" to formats,
            "muxedFormats" to muxed,
            "userAgent" to profile.userAgent,
            "hlsManifestUrl" to data?.hlsManifestUrl.orEmpty(),
        )
    }
}

/** NewPipe berbagi pengunduh dan status internal di seluruh proses Android. */
private object NewPipeAudio : Downloader() {
    private val lock = Mutex()
    private val http = OkHttpClient.Builder()
        .connectTimeout(5, TimeUnit.SECONDS)
        .callTimeout(10, TimeUnit.SECONDS)
        .build()

    init {
        NewPipe.init(this)
    }

    suspend fun load(id: String): Map<String, Any> = lock.withLock {
        runInterruptible {
            val extractor = ServiceList.YouTube.getStreamExtractor("https://www.youtube.com/watch?v=$id")
            extractor.fetchPage()
            val formats = extractor.audioStreams.orEmpty().mapNotNull { stream ->
                if (!stream.isUrl || stream.deliveryMethod != DeliveryMethod.PROGRESSIVE_HTTP) {
                    return@mapNotNull null
                }
                val mime = stream.format?.mimeType ?: return@mapNotNull null
                mapOf(
                    "url" to stream.content,
                    "mimeType" to mime,
                    "bitrate" to (stream.bitrate.takeIf { it > 0 } ?: (stream.averageBitrate * 1000)),
                )
            }
            // Format tambahan bersifat opsional. Pertahankan audio yang sudah terbaca.
            val muxed = try {
                extractor.videoStreams.orEmpty().mapNotNull { stream ->
                    if (!stream.isUrl || stream.isVideoOnly || stream.format != MediaFormat.MPEG_4 ||
                        stream.deliveryMethod != DeliveryMethod.PROGRESSIVE_HTTP) {
                        return@mapNotNull null
                    }
                    mapOf("url" to stream.content, "bitrate" to stream.bitrate)
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                if (formats.isEmpty() || e is ReCaptchaException) throw e
                emptyList()
            }
            mapOf("status" to "OK", "adaptiveFormats" to formats, "muxedFormats" to muxed)
        }
    }

    override fun execute(request: Request): Response {
        val builder = okhttp3.Request.Builder()
            .url(request.url())
            .method(request.httpMethod(), request.dataToSend()?.toRequestBody())
        request.headers().forEach { (name, values) ->
            values.forEach { value -> builder.addHeader(name, value) }
        }
        return http.newCall(builder.build()).execute().use { response ->
            if (response.code == 429) throw ReCaptchaException("Verifikasi diperlukan", request.url())
            Response(
                response.code,
                response.message,
                response.headers.toMultimap(),
                response.body.string(),
                response.request.url.toString(),
            )
        }
    }
}

package com.example.sonora_flutter

import android.graphics.Color
import android.util.Base64
import android.util.Log
import android.os.Handler
import android.os.Looper
import android.webkit.JavascriptInterface
import android.view.View
import android.view.ViewGroup
import android.webkit.WebChromeClient
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.widget.FrameLayout
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import com.ryanheise.audioservice.AudioServiceActivity

/**
 * Shares a single Flutter engine with the audio_service background service so
 * the media notification and the UI observe the same [SonoraAudioHandler].
 */
class MainActivity : AudioServiceActivity() {
    private val channelName = "sonora/youtube_webview"
    private var resolver: YouTubeWebViewResolver? = null
    private var botGuard: BotGuardTokenResolver? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // Mesin audio dapat dipakai lagi ketika Activity dibuat ulang.
        if (!flutterEngine.plugins.has(PublicAudioPlugin::class.java)) {
            flutterEngine.plugins.add(PublicAudioPlugin())
        }
        resolver = YouTubeWebViewResolver(this)
        botGuard = BotGuardTokenResolver(this)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                if (call.method == "mintPoTokens") {
                    val videoId = call.argument<String>("videoId")?.trim().orEmpty()
                    val visitorData = call.argument<String>("visitorData")?.trim().orEmpty()
                    if (videoId.isEmpty()) {
                        result.error("INVALID_VIDEO_ID", "ID video kosong", null)
                    } else {
                        botGuard?.mint(videoId, visitorData, result)
                            ?: result.success(null)
                    }
                    return@setMethodCallHandler
                }
                if (call.method == "visitorData") {
                    resolver?.visitorData(result) ?: result.success(null)
                    return@setMethodCallHandler
                }
                if (call.method != "resolve") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val videoId = call.argument<String>("videoId")?.trim().orEmpty()
                if (videoId.isEmpty()) {
                    result.error("INVALID_VIDEO_ID", "ID video kosong", null)
                    return@setMethodCallHandler
                }
                resolver?.resolve(videoId, result)
                    ?: result.error("WEBVIEW_UNAVAILABLE", "WebView belum siap", null)
            }
    }

    override fun onDestroy() {
        botGuard?.dispose()
        botGuard = null
        resolver?.dispose()
        resolver = null
        super.onDestroy()
    }
}

/** Minter BotGuard yang dipakai BitChord untuk mendapatkan PO token secara direct. */
private class BotGuardTokenResolver(private val activity: MainActivity) {
    private val main = Handler(Looper.getMainLooper())
    private var webView: WebView? = null
    private var initialized = false
    private var initializing = false
    private var pending: MethodChannel.Result? = null
    private var pendingVideoId = ""
    private var pendingVisitor = ""
    private var tokenStage = 0
    private val bridgeName = "PoTokenWebView"
    private var minterExpiresAt = 0L
    private var recreatingAfterMintFailure = false

    fun mint(videoId: String, visitorData: String, result: MethodChannel.Result) {
        main.post {
            if (pending != null) {
                result.success(null)
                return@post
            }
            pending = result
            pendingVideoId = videoId
            pendingVisitor = visitorData.ifEmpty { videoId }
            recreatingAfterMintFailure = false
            ensureWebView()
            if (initialized && !minterExpired()) {
                mintNextToken()
            } else {
                initialized = false
                streamingToken = ""
                initializing = true
                loadBotGuardPage()
            }
            main.postDelayed({
                if (pending != null && !initialized) finish(null)
            }, 45_000L)
        }
    }

    private fun ensureWebView() {
        if (webView != null) return
        val view = WebView(activity)
        view.visibility = View.INVISIBLE
        view.setBackgroundColor(Color.TRANSPARENT)
        view.settings.javaScriptEnabled = true
        view.settings.domStorageEnabled = true
        view.settings.userAgentString =
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) " +
                "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.3"
        view.settings.blockNetworkLoads = true
        view.addJavascriptInterface(this, bridgeName)
        activity.addContentView(view, FrameLayout.LayoutParams(1, 1))
        webView = view
    }

    private fun loadBotGuardPage() {
        val html = activity.assets.open("po_token.html").bufferedReader().use { it.readText() }
        val injected = html.replaceFirst(
            "</script>",
            "\n$bridgeName.downloadAndRunBotguard()</script>",
        )
        webView?.loadDataWithBaseURL(
            "https://www.youtube.com",
            injected,
            "text/html",
            "utf-8",
            null,
        )
    }

    @JavascriptInterface
    fun downloadAndRunBotguard() {
        postBotGuard("https://www.youtube.com/api/jnn/v1/Create", "[\"O43z0dpjhgX20SCx4KAo\"]") { body ->
            if (body == null) {
                main.post { finish(null) }
                return@postBotGuard
            }
            val raw = JSONObject.quote(body)
            val script = """
                (function() {
                  try {
                    var scrambled = JSON.parse($raw);
                    function b64(s) {
                      s = s.replace(/-/g, '+').replace(/_/g, '/').replace(/\./g, '=');
                      while (s.length % 4) s += '=';
                      var bin = atob(s), out = [];
                      for (var i = 0; i < bin.length; i++) out.push(bin.charCodeAt(i));
                      return out;
                    }
                    function descramble(s) {
                      var bytes = b64(s), out = '';
                      for (var i = 0; i < bytes.length; i++) out += String.fromCharCode((bytes[i] + 97) & 255);
                      return out;
                    }
                    var challenge = (scrambled.length > 1 && typeof scrambled[1] === 'string')
                      ? JSON.parse(descramble(scrambled[1])) : scrambled[0];
                    var data = {
                      messageId: challenge[0],
                      interpreterJavascript: {
                        privateDoNotAccessOrElseSafeScriptWrappedValue:
                          challenge[1] ? challenge[1].find(function(x) { return typeof x === 'string'; }) : null,
                        privateDoNotAccessOrElseTrustedResourceUrlWrappedValue:
                          challenge[2] ? challenge[2].find(function(x) { return typeof x === 'string'; }) : null
                      },
                      interpreterHash: challenge[3], program: challenge[4], globalName: challenge[5],
                      clientExperimentsStateBlob: challenge[7]
                    };
                    runBotGuard(data).then(function(result) {
                      this.webPoSignalOutput = result.webPoSignalOutput;
                      $bridgeName.onRunBotguardResult(result.botguardResponse);
                    }, function(error) {
                      $bridgeName.onJsError(String(error));
                    });
                  } catch (error) { $bridgeName.onJsError(String(error)); }
                })()
            """.trimIndent()
            main.post { webView?.evaluateJavascript(script, null) }
        }
    }

    @JavascriptInterface
    fun onRunBotguardResult(botguardResponse: String) {
        val body = "[\"O43z0dpjhgX20SCx4KAo\",${JSONObject.quote(botguardResponse)}]"
        postBotGuard("https://www.youtube.com/api/jnn/v1/GenerateIT", body) { response ->
            if (response == null) {
                main.post { finish(null) }
                return@postBotGuard
            }
            val raw = JSONObject.quote(response)
            val script = """
                (function() {
                  try {
                    var data = JSON.parse($raw);
                    var s = data[0].replace(/-/g, '+').replace(/_/g, '/').replace(/\./g, '=');
                    while (s.length % 4) s += '=';
                    var bin = atob(s), bytes = [];
                    for (var i = 0; i < bin.length; i++) bytes.push(bin.charCodeAt(i));
                    var integrityToken = new Uint8Array(bytes);
                    var lifetimeSeconds = Number(data[1]) || 0;
                    this.integrityToken = integrityToken;
                    createPoTokenMinter(webPoSignalOutput, integrityToken).then(function() {
                      $bridgeName.onMinterCreated(lifetimeSeconds);
                    }, function(error) { $bridgeName.onJsError(String(error)); });
                  } catch (error) { $bridgeName.onJsError(String(error)); }
                })()
            """.trimIndent()
            main.post { webView?.evaluateJavascript(script, null) }
        }
    }

    @JavascriptInterface
    fun onMinterCreated(lifetimeSeconds: Long) {
        main.post {
            initialized = true
            initializing = false
            // GenerateIT memberi lifetime dalam detik. Margin satu menit
            // mencegah token dipakai saat sudah mendekati batas server.
            val safeLifetime = (lifetimeSeconds - 60L).coerceAtLeast(1L)
            minterExpiresAt = System.currentTimeMillis() + safeLifetime * 1_000L
            if (pending != null) mintNextToken()
        }
    }

    @JavascriptInterface
    fun onJsError(message: String) {
        Log.w("SonoraBotGuard", message.take(240))
        main.post {
            initializing = false
            // Minter yang sudah hidup dapat mati atau menolak mint baru.
            // Buat ulang satu kali untuk request yang sama, seperti BitChord.
            if (pending != null && initialized && !recreatingAfterMintFailure) {
                recreatingAfterMintFailure = true
                initialized = false
                minterExpiresAt = 0L
                streamingToken = ""
                initializing = true
                loadBotGuardPage()
            } else {
                finish(null)
            }
        }
    }

    @JavascriptInterface
    fun onToken(stage: Int, bytes: String) {
        main.post {
            val token = runCatching {
                val values = bytes.split(',').filter { it.isNotEmpty() }.map { it.toInt().toByte() }.toByteArray()
                Base64.encodeToString(values, Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING)
            }.getOrNull()
            if (token == null) {
                finish(null)
            } else if (stage == 0) {
                streamingToken = token
                mintNextToken(token)
            } else {
                finish(JSONObject().put("playerRequestPoToken", streamingToken).put("streamingDataPoToken", token).toString())
            }
        }
    }

    private var streamingToken = ""

    private fun minterExpired(): Boolean =
        minterExpiresAt == 0L || System.currentTimeMillis() >= minterExpiresAt

    private fun mintNextToken(previous: String? = null) {
        if (previous != null) streamingToken = previous
        val identifier = if (streamingToken.isEmpty()) pendingVisitor else pendingVideoId
        val stage = if (streamingToken.isEmpty()) 0 else 1
        val quoted = JSONObject.quote(identifier)
        val script = """
            (function() {
              try {
                var u = new TextEncoder().encode($quoted);
                obtainPoToken(u).then(function(v) {
                  $bridgeName.onToken($stage, v.join(','));
                }, function(error) { $bridgeName.onJsError(String(error)); });
              } catch (error) { $bridgeName.onJsError(String(error)); }
            })()
        """.trimIndent()
        webView?.evaluateJavascript(script, null)
    }

    private fun postBotGuard(url: String, body: String, callback: (String?) -> Unit) {
        Thread {
            val result = runCatching {
                val connection = URL(url).openConnection() as HttpURLConnection
                connection.requestMethod = "POST"
                connection.connectTimeout = 15_000
                connection.readTimeout = 20_000
                connection.doOutput = true
                connection.setRequestProperty("User-Agent", "Mozilla/5.0 (Windows NT 10.0; Win64; x64) Chrome/131.0.0.0")
                connection.setRequestProperty("Accept", "application/json")
                connection.setRequestProperty("Content-Type", "application/json+protobuf")
                connection.setRequestProperty("x-goog-api-key", "AIzaSyDyT5W0Jh49F30Pqqtyfdf7pDLFKLJoAnw")
                connection.setRequestProperty("x-user-agent", "grpc-web-javascript/0.1")
                connection.outputStream.use { it.write(body.toByteArray(Charsets.UTF_8)) }
                if (connection.responseCode != 200) null
                else connection.inputStream.bufferedReader().use { it.readText() }
            }.getOrNull()
            callback(result)
        }.start()
    }

    private fun finish(value: String?) {
        val result = pending ?: return
        pending = null
        pendingVideoId = ""
        pendingVisitor = ""
        streamingToken = ""
        recreatingAfterMintFailure = false
        result.success(value)
    }

    fun dispose() {
        main.post {
            pending?.success(null)
            pending = null
            webView?.destroy()
            webView = null
            initialized = false
            initializing = false
            minterExpiresAt = 0L
            recreatingAfterMintFailure = false
        }
    }
}

/** Resolver direct yang memberi kesempatan WebView menyelesaikan BotGuard. */
private class YouTubeWebViewResolver(private val activity: MainActivity) {
    private val main = Handler(Looper.getMainLooper())
    private var webView: WebView? = null
    private var pending: MethodChannel.Result? = null
    private var readingVisitor = false
    private val deadline = Runnable { finish(null) }

    fun resolve(videoId: String, result: MethodChannel.Result) {
        main.post {
            if (pending != null) {
                result.error("WEBVIEW_BUSY", "Resolver WebView sedang dipakai", null)
                return@post
            }
            pending = result
            val view = createWebView()
            // Lepaskan WebView sebelum batas tunggu Flutter (18 detik).
            main.postDelayed(deadline, 16_000L)
            view.loadUrl("https://www.youtube.com/watch?v=$videoId&hl=en")
            main.postDelayed({ evaluatePlayerResponse(view, 0) }, 3500L)
        }
    }

    fun visitorData(result: MethodChannel.Result) {
        main.post {
            if (pending != null) {
                result.success(null)
                return@post
            }
            pending = result
            readingVisitor = true
            val view = createWebView()
            main.postDelayed(deadline, 13_000L)
            view.loadUrl("https://www.youtube.com/")
            main.postDelayed({ evaluateVisitorData(view, 0) }, 1000L)
        }
    }

    private fun createWebView(): WebView {
        val view = WebView(activity)
        view.setBackgroundColor(Color.TRANSPARENT)
        view.visibility = View.INVISIBLE
        view.webChromeClient = WebChromeClient()
        view.settings.javaScriptEnabled = true
        view.settings.domStorageEnabled = true
        view.settings.mediaPlaybackRequiresUserGesture = false
        view.settings.cacheMode = WebSettings.LOAD_DEFAULT
        view.settings.userAgentString =
            "Mozilla/5.0 (Linux; Android 11) AppleWebKit/537.36 " +
                "Chrome/131.0.0.0 Mobile Safari/537.36"
        view.webViewClient = object : WebViewClient() {
            override fun onPageFinished(view: WebView, url: String) {
                if (view !== webView || readingVisitor) return
                startPlayback(view)
            }

            override fun shouldInterceptRequest(
                view: WebView,
                request: WebResourceRequest,
            ): WebResourceResponse? {
                captureAudioUrl(view, request.url.toString())
                return super.shouldInterceptRequest(view, request)
            }
        }
        activity.addContentView(
            view,
            FrameLayout.LayoutParams(1, 1),
        )
        webView = view
        return view
    }

    private fun startPlayback(view: WebView) {
        view.evaluateJavascript(
            """
            (function() {
              var video = document.querySelector('video');
              if (video) {
                video.muted = true;
                var play = video.play();
                if (play && play.catch) play.catch(function() {});
              }
              var player = document.getElementById('movie_player');
              if (player && player.playVideo) player.playVideo();
              return !!video;
            })()
            """.trimIndent(),
            null,
        )
    }

    private fun evaluateVisitorData(view: WebView, attempt: Int) {
        if (view !== webView) return
        val script = """
            (function() {
              try {
                var v = '';
                if (window.ytcfg) {
                  if (window.ytcfg.get) v = window.ytcfg.get('VISITOR_DATA') || '';
                  if (!v && window.ytcfg.data_) v = window.ytcfg.data_.VISITOR_DATA || '';
                }
                return v;
              } catch (e) { return ''; }
            })()
        """.trimIndent()
        view.evaluateJavascript(script) { encoded ->
            if (view !== webView) return@evaluateJavascript
            val value = encoded.removePrefix("\"").removeSuffix("\"")
                .replace("\\u003d", "=")
                .replace("\\/", "/")
            if (value.isNotEmpty() && value != "null") {
                finish(value)
            } else if (attempt < 7) {
                main.postDelayed({ evaluateVisitorData(view, attempt + 1) }, 1500L)
            } else {
                finish(null)
            }
        }
    }

    private fun captureAudioUrl(view: WebView, rawUrl: String) {
        val uri = android.net.Uri.parse(rawUrl)
        val host = uri.host.orEmpty()
        val query = uri.toString().lowercase()
        val isAudio = host.endsWith(".googlevideo.com") &&
            (query.contains("mime=audio") || query.contains("itag=140") ||
                query.contains("itag=251") || query.contains("type=audio"))
        if (!isAudio) return
        main.post {
            if (view === webView && !readingVisitor) finish(rawUrl)
        }
    }

    private fun evaluatePlayerResponse(view: WebView, attempt: Int) {
        if (view !== webView) return
        val script = """
            (function() {
              var p = window.ytInitialPlayerResponse;
              if (!p && window.ytplayer && window.ytplayer.config && window.ytplayer.config.args) {
                try { p = JSON.parse(window.ytplayer.config.args.player_response || '{}'); } catch (e) {}
              }
              if (!p || !p.streamingData) return '';
              var formats = (p.streamingData.adaptiveFormats || []).concat(p.streamingData.formats || []);
              formats.sort(function(a, b) {
                var aa = (a.mimeType || '').indexOf('audio/mp4') === 0 ? 1 : 0;
                var bb = (b.mimeType || '').indexOf('audio/mp4') === 0 ? 1 : 0;
                return bb - aa || (b.bitrate || 0) - (a.bitrate || 0);
              });
              for (var i = 0; i < formats.length; i++) {
                var u = formats[i].url || '';
                if (u.indexOf('https://') === 0 && u.indexOf('.googlevideo.com/') >= 0 &&
                    (formats[i].mimeType || '').indexOf('audio/') === 0) return u;
              }
              return '';
            })()
        """.trimIndent()
        view.evaluateJavascript(script) { encoded ->
            if (view !== webView) return@evaluateJavascript
            val url = encoded
                .removePrefix("\"")
                .removeSuffix("\"")
                .replace("\\u003d", "=")
                .replace("\\u0026", "&")
                .replace("\\/", "/")
            if (url.startsWith("https://") && url.contains(".googlevideo.com/")) {
                finish(url)
            } else if (attempt < 8) {
                main.postDelayed({ evaluatePlayerResponse(view, attempt + 1) }, 1500L)
            } else {
                finish(null)
            }
        }
    }

    private fun finish(value: String?) {
        val result = pending ?: return
        pending = null
        readingVisitor = false
        main.removeCallbacks(deadline)
        // Callback halaman lama tidak boleh menjawab permintaan lagu berikutnya.
        val view = webView
        webView = null
        if (view != null) {
            view.stopLoading()
            (view.parent as? ViewGroup)?.removeView(view)
            view.destroy()
        }
        result.success(value)
    }

    fun dispose() {
        main.post { finish(null) }
    }
}

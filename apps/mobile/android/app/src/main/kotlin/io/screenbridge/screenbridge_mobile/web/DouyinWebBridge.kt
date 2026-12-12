package io.screenbridge.screenbridge_mobile.web

import android.annotation.SuppressLint
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject

/**
 * 抖音分享页加载桥（v0.19）。
 *
 * 为什么需要它：抖音 Web 接口要求浏览器实时计算 a_bogus 签名，
 * 服务端模拟签名已被风控封死。这里只做一件事——用系统 WebView
 * 打开用户自己粘贴的分享链接，让页面自己的 JS 正常运行，
 * 然后把渲染后的 HTML 交回 Dart 侧提取页面已暴露的播放地址。
 * 不伪造签名、不注入脚本改页面、不导出 Cookie。
 * WebView 用完即销毁；Cookie 只留在 WebView 默认会话里（用户自己
 * 登录过才有，我们不读取、不落盘）。
 */
class DouyinWebBridge(private val context: Context) : MethodChannel.MethodCallHandler {

    companion object {
        const val CHANNEL = "screenbridge/douyin_web"
        private const val MOBILE_UA =
            "Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 " +
                "(KHTML, like Gecko) Chrome/120.0.6099.230 Mobile Safari/537.36"
        private const val MAX_HTML_CHARS = 2_000_000
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private var activeWebView: WebView? = null

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "fetchPage" -> {
                val url = call.argument<String>("url") ?: ""
                val timeoutMs = call.argument<Int>("timeoutMs") ?: 25_000
                if (!url.startsWith("http")) {
                    result.error("BAD_URL", "url must be http(s)", null)
                    return
                }
                fetchPage(url, timeoutMs.toLong(), result)
            }
            else -> result.notImplemented()
        }
    }

    @SuppressLint("SetJavaScriptEnabled")
    private fun fetchPage(url: String, timeoutMs: Long, result: MethodChannel.Result) {
        // 同一时刻只跑一个解析：新的请求先拆掉旧的，避免泄漏与串话。
        destroyActive()

        val webView = WebView(context)
        activeWebView = webView
        var finished = false

        fun finish(payload: Map<String, Any?>?, errorCode: String?, errorMsg: String?) {
            if (finished) return
            finished = true
            mainHandler.post {
                if (activeWebView === webView) activeWebView = null
                try {
                    webView.stopLoading()
                    webView.webViewClient = WebViewClient()
                    webView.destroy()
                } catch (_: Exception) {
                }
                if (errorCode != null) {
                    result.error(errorCode, errorMsg, null)
                } else {
                    result.success(payload)
                }
            }
        }

        with(webView.settings) {
            javaScriptEnabled = true
            domStorageEnabled = true
            userAgentString = MOBILE_UA
            loadsImagesAutomatically = false
            mediaPlaybackRequiresUserGesture = true
            cacheMode = WebSettings.LOAD_DEFAULT
        }

        val deadline = System.currentTimeMillis() + timeoutMs

        // 页面加载完成后轮询：页面数据（_ROUTER_DATA / RENDER_DATA /
        // play_addr）出现即回传 HTML；到截止时间仍没有也回传最后一版
        // HTML，由 Dart 侧如实判定登录墙/已删除/提取失败。
        fun poll() {
            if (finished) return
            val js = """
                (function() {
                  var html = document.documentElement ? document.documentElement.outerHTML : '';
                  return JSON.stringify({href: location.href, html: html});
                })()
            """.trimIndent()
            webView.evaluateJavascript(js) { raw ->
                if (finished) return@evaluateJavascript
                var href = webView.url ?: url
                var html = ""
                try {
                    if (raw != null && raw != "null") {
                        val obj = JSONObject(raw)
                        href = obj.optString("href", href)
                        html = obj.optString("html", "")
                    }
                } catch (_: Exception) {
                }
                val hasData = html.contains("play_addr") ||
                    html.contains("_ROUTER_DATA") ||
                    html.contains("RENDER_DATA")
                if (hasData || System.currentTimeMillis() >= deadline) {
                    val capped =
                        if (html.length > MAX_HTML_CHARS) html.substring(0, MAX_HTML_CHARS) else html
                    finish(mapOf("finalUrl" to href, "html" to capped), null, null)
                } else {
                    mainHandler.postDelayed({ poll() }, 800)
                }
            }
        }

        webView.webViewClient = object : WebViewClient() {
            override fun onPageFinished(view: WebView?, pageUrl: String?) {
                poll()
            }

            override fun onReceivedError(
                view: WebView?,
                request: WebResourceRequest?,
                error: WebResourceError?,
            ) {
                // 只关心主文档失败；子资源失败不影响页面数据提取。
                if (request?.isForMainFrame == true) {
                    if (System.currentTimeMillis() >= deadline) {
                        finish(null, "LOAD_FAILED", error?.description?.toString() ?: "load failed")
                    } else {
                        mainHandler.postDelayed({ poll() }, 800)
                    }
                }
            }
        }

        // 硬超时兜底：页面迟迟不触发 onPageFinished 时也回传/报错。
        mainHandler.postDelayed({
            if (!finished) poll()
        }, timeoutMs)

        webView.loadUrl(url)
    }

    private fun destroyActive() {
        val old = activeWebView ?: return
        activeWebView = null
        try {
            old.stopLoading()
            old.destroy()
        } catch (_: Exception) {
        }
    }
}

package io.screenbridge.screenbridge_mobile.web

import android.annotation.SuppressLint
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.os.Handler
import android.os.Looper
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebSettings
import android.webkit.CookieManager
import android.webkit.WebView
import android.webkit.WebViewClient
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject

/**
 * 分享页加载桥（v0.19 抖音首用，v0.20 泛化到各平台分享页）。
 *
 * 为什么需要它：抖音 Web 接口要求浏览器实时计算 a_bogus 签名，
 * 服务端模拟签名已被风控封死。这里只做一件事——用系统 WebView
 * 打开用户自己粘贴的分享链接，让页面自己的 JS 正常运行，
 * 然后把页面自身数据交回 Dart 侧提取播放地址。
 * 不伪造签名、不改页面行为、不导出 Cookie；探针只读评估
 * 全局变量/<video>/已加载资源列表。
 * WebView 用完即销毁；Cookie 只留在 WebView 默认会话里（用户自己
 * 登录过才有，我们不读取、不落盘）。
 */
class DouyinWebBridge(private val activity: Activity) : MethodChannel.MethodCallHandler {

    private val context: Context get() = activity.applicationContext
    private var loginResult: MethodChannel.Result? = null
    private var cookieLoginResult: MethodChannel.Result? = null

    companion object {
        const val CHANNEL = "screenbridge/douyin_web"
        private const val LOGIN_REQUEST_CODE = 0x5B17
        private const val COOKIE_LOGIN_REQUEST_CODE = 0x5B18
        private const val DEFAULT_UA =
            "Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 " +
                "(KHTML, like Gecko) Chrome/120.0.6099.230 Mobile Safari/537.36"
        private const val MAX_HTML_CHARS = 1_500_000

        // 只读探针：与 web_page.dart 的 webPageProbeJs 同一份，
        // 两边改动必须同步。
        private const val PROBE_JS = """
(function(){function cap(s,n){return s&&s.length>n?s.slice(0,n):(s||'');}
function g(name){try{var v=window[name];if(v==null)return '';
return cap(typeof v==='string'?v:JSON.stringify(v),600000);}catch(e){return '';}}
var html=document.documentElement?document.documentElement.outerHTML:'';
var vs='';try{var vids=document.querySelectorAll('video');
for(var i=0;i<vids.length;i++){var s=vids[i].currentSrc||vids[i].src||'';
if(s.indexOf('http')===0){vs=s;break;}if(!vs)vs=s;}}catch(e){}
var res=[];try{var es=performance.getEntriesByType('resource');
for(var i=0;i<es.length;i++){var n=es[i].name;var l=n.toLowerCase();
if(l.indexOf('.mp4')>=0||l.indexOf('.m3u8')>=0||
l.indexOf('douyinvod')>=0||l.indexOf('bytecdn')>=0||
l.indexOf('/aweme/v1/play')>=0||l.indexOf('video.twimg.com')>=0||
l.indexOf('v.redd.it')>=0)res.push(n);}}catch(e){}
var globals={_ROUTER_DATA:g('_ROUTER_DATA'),RENDER_DATA:g('RENDER_DATA'),
__UNIVERSAL_DATA_FOR_REHYDRATION__:g('__UNIVERSAL_DATA_FOR_REHYDRATION__'),
__INITIAL_STATE__:g('__INITIAL_STATE__'),__NEXT_DATA__:g('__NEXT_DATA__')};
var all=html;for(var k in globals)all+=globals[k];
var playable=(vs.indexOf('http')===0)||res.length>0||
all.indexOf('"play_addr"')>=0||all.indexOf('og:video')>=0;
return JSON.stringify({href:location.href,title:document.title||'',
html:cap(html,1500000),videoSrc:vs,globals:globals,
resources:res.slice(0,30),playable:playable});})()
"""
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private var activeWebView: WebView? = null

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "fetchPage" -> {
                val url = call.argument<String>("url") ?: ""
                val timeoutMs = call.argument<Int>("timeoutMs") ?: 20_000
                val userAgent = call.argument<String>("userAgent") ?: DEFAULT_UA
                if (!url.startsWith("http")) {
                    result.error("BAD_URL", "url must be http(s)", null)
                    return
                }
                fetchPage(url, timeoutMs.toLong(), userAgent, result)
            }
            "evalOnPage" -> {
                // 在页面上下文执行 JS 取回字符串（视频号解析：在
                // 腾讯元宝页面里以用户自己的登录态调元宝解析接口，
                // Cookie 由 WebView 会话自动携带，不读取不导出）。
                val url = call.argument<String>("url") ?: ""
                val timeoutMs = call.argument<Int>("timeoutMs") ?: 30_000
                val userAgent = call.argument<String>("userAgent") ?: DEFAULT_UA
                val js = call.argument<String>("js") ?: ""
                if (!url.startsWith("http") || js.isEmpty()) {
                    result.error("BAD_ARGS", "url/js required", null)
                    return
                }
                evalOnPage(url, timeoutMs.toLong(), userAgent, js, result)
            }
            "openLoginPage" -> {
                // 可见的官方登录页：用户用自己的账号登录，登录态
                // 只留在 WebView 会话里（与隐藏桥共用）。
                val url = call.argument<String>("url") ?: ""
                val userAgent = call.argument<String>("userAgent") ?: DEFAULT_UA
                if (!url.startsWith("http")) {
                    result.error("BAD_URL", "url must be http(s)", null)
                    return
                }
                loginResult?.success(false)
                loginResult = result
                val intent = Intent(activity, WebLoginActivity::class.java)
                    .putExtra(WebLoginActivity.EXTRA_URL, url)
                    .putExtra(WebLoginActivity.EXTRA_UA, userAgent)
                activity.startActivityForResult(intent, LOGIN_REQUEST_CODE)
            }
            "openCookieLoginPage" -> {
                // 自建零门槛：用户在官方页登录自己的账号，点
                // 完成回传该站 Cookie 头；Dart 侧经用户显式
                // 同意后只发往用户自己的网关。
                val url = call.argument<String>("url") ?: ""
                val userAgent = call.argument<String>("userAgent") ?: DEFAULT_UA
                if (!url.startsWith("http")) {
                    result.error("BAD_URL", "url must be http(s)", null)
                    return
                }
                cookieLoginResult?.success("")
                cookieLoginResult = result
                val intent = Intent(activity, WebLoginActivity::class.java)
                    .putExtra(WebLoginActivity.EXTRA_URL, url)
                    .putExtra(WebLoginActivity.EXTRA_UA, userAgent)
                    .putExtra(WebLoginActivity.EXTRA_EXPORT_COOKIES, true)
                activity.startActivityForResult(intent, COOKIE_LOGIN_REQUEST_CODE)
            }
            else -> result.notImplemented()
        }
    }

    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent? = null) {
        if (requestCode == COOKIE_LOGIN_REQUEST_CODE) {
            val r = cookieLoginResult ?: return
            cookieLoginResult = null
            val cookie = if (resultCode == Activity.RESULT_OK) {
                data?.getStringExtra(WebLoginActivity.EXTRA_COOKIE_HEADER) ?: ""
            } else ""
            r.success(cookie)
            return
        }
        if (requestCode != LOGIN_REQUEST_CODE) return
        val r = loginResult ?: return
        loginResult = null
        r.success(resultCode == Activity.RESULT_OK)
    }

    @SuppressLint("SetJavaScriptEnabled")
    private fun evalOnPage(
        url: String,
        timeoutMs: Long,
        userAgent: String,
        js: String,
        result: MethodChannel.Result,
    ) {
        destroyActive()
        val webView = WebView(context)
        activeWebView = webView
        var finished = false
        var started = false
        var polling = false
        val deadline = System.currentTimeMillis() + timeoutMs

        fun finish(text: String?, errorCode: String?, errorMsg: String?) {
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
                if (errorCode != null) result.error(errorCode, errorMsg, null)
                else result.success(text ?: "")
            }
        }

        // 与登录页一致放行第三方 Cookie，登录态跨域才带得上。
        CookieManager.getInstance().setAcceptCookie(true)
        CookieManager.getInstance()
            .setAcceptThirdPartyCookies(webView, true)
        with(webView.settings) {
            javaScriptEnabled = true
            domStorageEnabled = true
            userAgentString = userAgent
            loadsImagesAutomatically = false
            mediaPlaybackRequiresUserGesture = true
            cacheMode = WebSettings.LOAD_DEFAULT
        }

        fun poll() {
            if (finished || polling) return
            polling = true
            val script = if (!started) {
                // 页面就绪后注入表达式，结果存 window.__sbEval。
                "(function(){if(document.readyState!=='interactive'&&" +
                    "document.readyState!=='complete')return 'wait';" +
                    "window.__sbEval={done:false,text:'',error:''};" +
                    "Promise.resolve().then(function(){return ($js);})" +
                    ".then(function(v){window.__sbEval={done:true," +
                    "text:String(v==null?'':v),error:''};})" +
                    ".catch(function(e){window.__sbEval={done:true,text:''," +
                    "error:String(e&&e.message?e.message:e)};});" +
                    "return 'started';})()"
            } else {
                "JSON.stringify(window.__sbEval||null)"
            }
            webView.evaluateJavascript(script) { raw ->
                polling = false
                if (finished) return@evaluateJavascript
                try {
                    if (raw != null && raw != "null") {
                        val decoded = JSONArray("[" + raw + "]").optString(0, "")
                        if (!started) {
                            if (decoded == "started") started = true
                        } else if (decoded.isNotEmpty()) {
                            val obj = JSONObject(decoded)
                            if (obj.optBoolean("done", false)) {
                                val err = obj.optString("error", "")
                                if (err.isNotEmpty()) {
                                    finish(null, "EVAL_FAILED", err)
                                } else {
                                    finish(obj.optString("text", ""), null, null)
                                }
                                return@evaluateJavascript
                            }
                        }
                    }
                } catch (_: Exception) {
                }
                if (System.currentTimeMillis() >= deadline) {
                    finish(null, "EVAL_TIMEOUT", "page eval timed out")
                } else {
                    mainHandler.postDelayed({ poll() }, 500)
                }
            }
        }

        webView.webViewClient = object : WebViewClient() {
            override fun onPageFinished(view: WebView?, pageUrl: String?) {
                poll()
            }
        }
        fun tick() {
            if (finished) return
            poll()
            mainHandler.postDelayed({ tick() }, 1_500)
        }
        mainHandler.postDelayed({ tick() }, 1_500)
        webView.loadUrl(url)
    }

    @SuppressLint("SetJavaScriptEnabled")
    private fun fetchPage(
        url: String,
        timeoutMs: Long,
        userAgent: String,
        result: MethodChannel.Result,
    ) {
        // 同一时刻只跑一个解析：新的请求先拆掉旧的，避免泄漏与串话。
        destroyActive()

        val webView = WebView(context)
        activeWebView = webView
        var finished = false
        var polling = false
        val startedAt = System.currentTimeMillis()
        val deadline = startedAt + timeoutMs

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

        // 与登录页一致放行第三方 Cookie，登录态跨域才带得上。
        CookieManager.getInstance().setAcceptCookie(true)
        CookieManager.getInstance()
            .setAcceptThirdPartyCookies(webView, true)
        with(webView.settings) {
            javaScriptEnabled = true
            domStorageEnabled = true
            userAgentString = userAgent
            loadsImagesAutomatically = false
            mediaPlaybackRequiresUserGesture = true
            cacheMode = WebSettings.LOAD_DEFAULT
        }

        // 轮询只读探针：可播放数据出现即回传；页面已渲染但约 9 秒
        // 仍无数据（瘦身壳页/落错形态）也回传，Dart 侧换策略重试；
        // 硬超时回传最后一版，由 Dart 如实判定原因。
        fun poll() {
            if (finished || polling) return
            polling = true
            webView.evaluateJavascript(PROBE_JS) { raw ->
                polling = false
                if (finished) return@evaluateJavascript
                var payload: Map<String, Any?> = mapOf(
                    "finalUrl" to (webView.url ?: url),
                    "html" to "",
                )
                var playable = false
                var htmlLength = 0
                try {
                    // evaluateJavascript 的回调值是 JSON 编码的：
                    // JS 返回字符串时，这里拿到的是带引号转义的
                    // JSON 字符串字面量，必须先解一层再当对象解析
                    // （v0.19.0 直接 JSONObject(raw) 恒抛异常，
                    // html 永远为空，是真机提取失败的根因）。
                    if (raw != null && raw != "null") {
                        val decoded = JSONArray("[" + raw + "]").optString(0, "")
                        if (decoded.isNotEmpty()) {
                            val obj = JSONObject(decoded)
                            val html = obj.optString("html", "")
                            htmlLength = html.length
                            playable = obj.optBoolean("playable", false)
                            val globals = mutableMapOf<String, String>()
                            val rawGlobals = obj.optJSONObject("globals")
                            if (rawGlobals != null) {
                                val keys = rawGlobals.keys()
                                while (keys.hasNext()) {
                                    val k = keys.next()
                                    val v = rawGlobals.optString(k, "")
                                    if (v.isNotEmpty()) globals[k] = v
                                }
                            }
                            val resources = mutableListOf<String>()
                            val rawRes = obj.optJSONArray("resources")
                            if (rawRes != null) {
                                for (idx in 0 until rawRes.length()) {
                                    val r = rawRes.optString(idx, "")
                                    if (r.isNotEmpty()) resources.add(r)
                                }
                            }
                            payload = mapOf(
                                "finalUrl" to obj.optString("href", webView.url ?: url),
                                "title" to obj.optString("title", ""),
                                "html" to if (html.length > MAX_HTML_CHARS) {
                                    html.substring(0, MAX_HTML_CHARS)
                                } else {
                                    html
                                },
                                "videoSrc" to obj.optString("videoSrc", ""),
                                "globals" to globals,
                                "resources" to resources,
                            )
                        }
                    }
                } catch (_: Exception) {
                }
                val now = System.currentTimeMillis()
                val shellEarlyExit = htmlLength > 0 && now - startedAt > 9_000
                if (playable || shellEarlyExit || now >= deadline) {
                    finish(payload, null, null)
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

        // 兜底轮询：短链跳转链上 onPageFinished 可能只在中间页触发，
        // 定时探针保证最终页也被读到；硬超时由 poll 内部判定。
        fun tick() {
            if (finished) return
            poll()
            mainHandler.postDelayed({ tick() }, 1_500)
        }
        mainHandler.postDelayed({ tick() }, 1_500)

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

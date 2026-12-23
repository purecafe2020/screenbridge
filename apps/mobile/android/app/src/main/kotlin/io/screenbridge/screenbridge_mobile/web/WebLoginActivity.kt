package io.screenbridge.screenbridge_mobile.web

import android.annotation.SuppressLint
import android.app.Activity
import android.app.AlertDialog
import android.content.ActivityNotFoundException
import android.content.Intent
import android.os.Bundle
import android.os.Message
import android.view.Gravity
import android.view.ViewGroup
import android.webkit.CookieManager
import android.webkit.WebChromeClient
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast

/**
 * 可见的官方登录页（YouTube / 地区平台 / 腾讯元宝 /
 * 取 Cookie 共用）。
 *
 * 用户在这里用自己的账号登录官方页面；登录态只留在
 * WebView 默认 Cookie 会话里（与隐藏解析桥共用同一会话），
 * App 不读取、不导出 Cookie（取 Cookie 流程经用户显式
 * 同意后例外，见 EXTRA_EXPORT_COOKIES）。点「登录完成」
 * 先弱校验确认再关闭回传；按返回键先走 WebView 历史，
 * 无历史才视为取消。
 *
 * 2026-12-23 全平台登录审计补齐同类问题：
 * - OAuth 弹窗：Google/Facebook/Naver/Kakao/LINE 等第三方
 *   登录普遍 window.open 弹窗，原实现没开多窗口支持，
 *   弹窗被 WebView 直接丢弃、点登录没反应。现支持多窗口，
 *   弹窗 WebView 全屏叠加、window.close 自动回收。
 * - 第三方 Cookie：OAuth 跨域写 Cookie 必须放行（与隐藏
 *   桥一致），主窗与弹窗都放行。
 * - 深链：KakaoTalk/LINE/微信等「用 App 登录」按钮跳
 *   intent:// 等非 http 协议，原实现落到未知协议错误页；
 *   现尝试拉起对应 App，拉不起如实提示改用网页登录。
 * - 误点弱校验：与 Windows 登录页一致，点完成先确认
 *   已看到账号/头像，避免假登录标记。
 */
class WebLoginActivity : Activity() {

    private var webView: WebView? = null
    private var popupWebView: WebView? = null
    private var container: FrameLayout? = null
    private var hintView: TextView? = null
    private var loginUserAgent: String? = null

    @SuppressLint("SetJavaScriptEnabled")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val url = intent.getStringExtra(EXTRA_URL) ?: "https://yuanbao.tencent.com/"
        loginUserAgent = intent.getStringExtra(EXTRA_UA)

        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = ViewGroup.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT,
            )
        }
        val bar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(32, 16, 16, 16)
        }
        val hint = TextView(this).apply {
            text = if (url.contains("youtube.com"))
                    "在 YouTube 官方页面登录后，点右侧「登录完成」"
                else "在官方页面登录后，点右侧「登录完成」"
            textSize = 14f
            layoutParams = LinearLayout.LayoutParams(
                0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f,
            )
        }
        hintView = hint
        val done = Button(this).apply {
            text = "登录完成"
            setOnClickListener { confirmDone() }
        }
        bar.addView(hint)
        bar.addView(done)
        root.addView(bar)

        val frame = FrameLayout(this).apply {
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f,
            )
        }
        container = frame
        val wv = createWebView()
        webView = wv
        frame.addView(wv)
        root.addView(frame)
        setContentView(root)
        wv.loadUrl(url)
    }

    /** 弱校验：误点不直接算登录完成、落假标记。 */
    private fun confirmDone() {
        AlertDialog.Builder(this)
            .setTitle("确认登录成功？")
            .setMessage(
                "请确认已在官方页面用自己的账号登录成功" +
                    "（页面能看到你的账号/头像）。还没登录就取消，继续登录。"
            )
            .setNegativeButton("还没登录", null)
            .setPositiveButton("已登录成功") { _, _ -> finishDone() }
            .show()
    }

    private fun finishDone() {
        // 确保登录 Cookie 落盘，隐藏解析桥随后能带上同一会话。
        CookieManager.getInstance().flush()
        val data = Intent()
        // 自建零门槛：仅当调用方显式要求导出（用户已在
        // App 内同意把 Cookie 发往自己的网关）才回传
        // 该站点 Cookie；默认不读取、不导出。
        if (intent.getBooleanExtra(EXTRA_EXPORT_COOKIES, false)) {
            val url = intent.getStringExtra(EXTRA_URL) ?: ""
            val cookie = CookieManager.getInstance()
                .getCookie(url) ?: ""
            data.putExtra(EXTRA_COOKIE_HEADER, cookie)
        }
        setResult(RESULT_OK, data)
        finish()
    }

    @SuppressLint("SetJavaScriptEnabled")
    private fun createWebView(): WebView {
        return WebView(this).apply {
            layoutParams = FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT,
            )
            settings.javaScriptEnabled = true
            settings.domStorageEnabled = true
            settings.javaScriptCanOpenWindowsAutomatically = true
            // OAuth 弹窗（window.open）必须开多窗口支持，
            // 否则弹窗被丢弃、第三方登录点了一点反应没有。
            settings.setSupportMultipleWindows(true)
            // 桌面 UA 的登录页按桌面版式缩放适配手机屏；
            // 移动 UA（国内取 Cookie）保持移动版式不动。
            val ua = loginUserAgent
            if (!ua.isNullOrEmpty() && !ua.contains("Mobile")) {
                settings.useWideViewPort = true
                settings.loadWithOverviewMode = true
            }
            // 验证码/小字表单允许双指缩放，不显示缩放按钮。
            settings.setSupportZoom(true)
            settings.builtInZoomControls = true
            settings.displayZoomControls = false
            // Google 等 OAuth 跨域写 Cookie，必须放行第三方
            // Cookie，否则登录态落不了盘、隐藏解析桥带不上
            // 会话。主窗与弹窗共用同一 CookieManager。
            CookieManager.getInstance().setAcceptCookie(true)
            CookieManager.getInstance()
                .setAcceptThirdPartyCookies(this, true)
            if (!ua.isNullOrEmpty()) settings.userAgentString = ua
            webViewClient = loginWebViewClient()
            webChromeClient = loginChromeClient()
        }
    }

    private fun loginWebViewClient(): WebViewClient {
        return object : WebViewClient() {
            override fun shouldOverrideUrlLoading(
                view: WebView?,
                request: WebResourceRequest?,
            ): Boolean {
                val target = request?.url ?: return false
                val scheme = target.scheme?.lowercase() ?: return false
                if (scheme == "http" || scheme == "https" ||
                    scheme == "about" || scheme == "data"
                ) {
                    return false
                }
                // KakaoTalk/LINE/微信等 App 登录深链：尝试
                // 拉起对应 App；没装或拉不起如实提示改用
                // 账号密码等网页登录方式，不落错误页。
                return try {
                    val intent = if (scheme == "intent") {
                        Intent.parseUri(
                            target.toString(),
                            Intent.URI_INTENT_SCHEME,
                        )
                    } else {
                        Intent(Intent.ACTION_VIEW, target)
                    }
                    intent.addCategory(Intent.CATEGORY_BROWSABLE)
                    intent.component = null
                    startActivity(intent)
                    true
                } catch (_: ActivityNotFoundException) {
                    Toast.makeText(
                        this@WebLoginActivity,
                        "未安装对应 App，请改用账号密码等网页方式登录",
                        Toast.LENGTH_LONG,
                    ).show()
                    true
                } catch (_: Exception) {
                    Toast.makeText(
                        this@WebLoginActivity,
                        "无法打开该登录方式，请改用账号密码等网页方式登录",
                        Toast.LENGTH_LONG,
                    ).show()
                    true
                }
            }

            override fun onReceivedError(
                view: WebView?,
                request: WebResourceRequest?,
                error: WebResourceError?,
            ) {
                // 主文档加载失败给明确下一步，不留白屏猜。
                if (request?.isForMainFrame == true) {
                    hintView?.text =
                        "页面加载失败，请检查网络（或地区网络）后返回重试"
                }
            }
        }
    }

    private fun loginChromeClient(): WebChromeClient {
        return object : WebChromeClient() {
            override fun onCreateWindow(
                view: WebView?,
                isDialog: Boolean,
                isUserGesture: Boolean,
                resultMsg: Message?,
            ): Boolean {
                // OAuth 弹窗：新建 WebView 全屏叠加在主窗上，
                // 共用同一 Cookie 会话；window.close 回收。
                val popup = createWebView()
                popupWebView?.let { old ->
                    container?.removeView(old)
                    old.destroy()
                }
                popupWebView = popup
                container?.addView(popup)
                val transport = resultMsg?.obj as? WebView.WebViewTransport
                    ?: return false
                transport.webView = popup
                resultMsg.sendToTarget()
                return true
            }

            override fun onCloseWindow(window: WebView?) {
                if (window != null && window === popupWebView) {
                    container?.removeView(window)
                    window.destroy()
                    popupWebView = null
                    // OAuth 弹窗关闭后登录态已写回主会话，
                    // 立即落盘防进程被杀丢会话。
                    CookieManager.getInstance().flush()
                }
            }
        }
    }

    @Deprecated("Deprecated in Java")
    override fun onBackPressed() {
        // 先走页面历史（OAuth 多步跳转里误触返回不该直接
        // 取消整个登录）；弹窗无历史先关弹窗；主窗无历史
        // 才取消登录。
        val popup = popupWebView
        if (popup != null) {
            if (popup.canGoBack()) {
                popup.goBack()
            } else {
                container?.removeView(popup)
                popup.destroy()
                popupWebView = null
            }
            return
        }
        val wv = webView
        if (wv != null && wv.canGoBack()) {
            wv.goBack()
            return
        }
        @Suppress("DEPRECATION")
        super.onBackPressed()
    }

    override fun onPause() {
        super.onPause()
        // 切后台/被系统回收前把登录 Cookie 落盘。
        CookieManager.getInstance().flush()
    }

    override fun onDestroy() {
        CookieManager.getInstance().flush()
        popupWebView?.destroy()
        popupWebView = null
        webView?.destroy()
        webView = null
        super.onDestroy()
    }

    companion object {
        const val EXTRA_URL = "url"
        const val EXTRA_UA = "userAgent"
        const val EXTRA_EXPORT_COOKIES = "exportCookies"
        const val EXTRA_COOKIE_HEADER = "cookieHeader"
    }
}

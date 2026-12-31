package com.alok.hobee

import android.annotation.SuppressLint
import android.app.Activity
import android.content.ContentValues
import android.content.Intent
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaMuxer
import android.media.MediaScannerConnection
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.app.Dialog
import android.graphics.Color
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.webkit.WebChromeClient
import android.widget.ImageButton
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.TextView
import android.webkit.CookieManager
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.JavascriptInterface
import android.webkit.WebViewClient
import org.json.JSONObject
import android.widget.Button
import android.widget.FrameLayout
import android.net.http.SslError
import android.webkit.WebResourceResponse
import android.webkit.WebResourceRequest
import android.webkit.WebResourceError
import android.webkit.SslErrorHandler
import android.util.Base64
import android.os.Message
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.nio.ByteBuffer
import java.util.ArrayDeque
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

class MainActivity : FlutterActivity() {
    companion object {
        private const val REQ_PICK_FOLDER = 9104
    }

    private var pendingFolderResult: MethodChannel.Result? = null
    private data class WebFetchTask(val jsonUrl: String, val pageUrl: String, val ua: String, val timeoutMs: Long, val result: MethodChannel.Result)
    private val webFetchQueue = ArrayDeque<WebFetchTask>()
    private var webFetchBusy = false
    private var pooledWebView: WebView? = null
    private var pooledWarmed = false
    private val webFetchSeq = AtomicInteger(1)
    private var activeFetchCallback: ((Int, Int, String, String) -> Unit)? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "hobee/media").setMethodCallHandler { call, result ->
            when (call.method) {
                "pickFolder" -> {
                    if (pendingFolderResult != null) {
                        result.error("BUSY", "Folder picker already open", null)
                        return@setMethodCallHandler
                    }
                    pendingFolderResult = result
                    val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
                        addFlags(
                            Intent.FLAG_GRANT_READ_URI_PERMISSION or
                                Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                                Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or
                                Intent.FLAG_GRANT_PREFIX_URI_PERMISSION
                        )
                    }
                    try {
                        @Suppress("DEPRECATION")
                        startActivityForResult(intent, REQ_PICK_FOLDER)
                    } catch (e: Exception) {
                        pendingFolderResult = null
                        result.error("ERR", e.toString(), null)
                    }
                }
                "openFolder" -> {
                    val uriStr = call.argument<String>("uri")
                    if (uriStr.isNullOrEmpty()) {
                        result.success(false)
                        return@setMethodCallHandler
                    }
                    try {
                        val treeUri = Uri.parse(uriStr)
                        val docId = DocumentsContract.getTreeDocumentId(treeUri)
                        val docUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, docId)
                        val intent = Intent(Intent.ACTION_VIEW).apply {
                            setDataAndType(docUri, DocumentsContract.Document.MIME_TYPE_DIR)
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        startActivity(intent)
                        result.success(true)
                    } catch (_: Exception) {
                        result.success(false)
                    }
                }
                else -> Thread {
                    try {
                        when (call.method) {
                            "sdk" -> runOnUiThread { result.success(Build.VERSION.SDK_INT) }
                            "mux" -> {
                                mux(call.argument<String>("video")!!, call.argument<String>("audio")!!, call.argument<String>("out")!!)
                                runOnUiThread { result.success(true) }
                            }
                            "checkFolder" -> {
                                val ok = checkTreeFolder(call.argument<String>("uri") ?: "")
                                runOnUiThread { result.success(ok) }
                            }
                            "saveToTree" -> {
                                val savedName = saveToTree(
                                    call.argument<String>("treeUri")!!,
                                    call.argument<String>("path")!!,
                                    call.argument<String>("name")!!,
                                    call.argument<String>("mime")!!,
                                )
                                runOnUiThread { result.success(savedName) }
                            }
                            "save" -> {
                                val uri = save(call.argument<String>("path")!!, call.argument<String>("name")!!,
                                    call.argument<String>("mime")!!, call.argument<Boolean>("video")!!)
                                runOnUiThread { result.success(uri) }
                            }
                            else -> runOnUiThread { result.notImplemented() }
                        }
                    } catch (e: Exception) {
                        runOnUiThread { result.error("ERR", e.toString(), null) }
                    }
                }.start()
            }
        }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "hobee/cookies").setMethodCallHandler { call, result ->
            when (call.method) {
                "getCookies" -> {
                    val url = call.argument<String>("url") ?: "https://www.reddit.com"
                    try {
                        val cm = CookieManager.getInstance()
                        cm.flush()
                        result.success(cm.getCookie(url) ?: "")
                    } catch (e: Exception) {
                        result.error("ERR", e.toString(), null)
                    }
                }
                "clearCookies" -> {
                    try {
                        val cm = CookieManager.getInstance()
                        cm.removeAllCookies {
                            cm.flush()
                            result.success(true)
                        }
                    } catch (e: Exception) {
                        result.error("ERR", e.toString(), null)
                    }
                }
                "openRedditLogin" -> {
                    val ua = call.argument<String>("userAgent") ?: ""
                    val initialUrl = call.argument<String>("initialUrl") ?: "https://www.reddit.com/login/"
                    openRedditLoginDialog(ua, initialUrl, result)
                }
                "webViewFetch" -> {
                    val jsonUrl = call.argument<String>("jsonUrl") ?: ""
                    val pageUrl = call.argument<String>("pageUrl") ?: ""
                    val ua = call.argument<String>("userAgent") ?: ""
                    val timeoutMs = (call.argument<Int>("timeoutMs") ?: 18000).toLong()
                    if (jsonUrl.isEmpty() && pageUrl.isEmpty()) {
                        result.success(mapOf("status" to 400, "kind" to "error", "body" to "Missing URL"))
                        return@setMethodCallHandler
                    }
                    enqueueWebViewFetch(WebFetchTask(jsonUrl, pageUrl, ua, timeoutMs, result))
                }
                "solveBotCheck" -> {
                    val origin = call.argument<String>("origin") ?: ""
                    val timeoutMs = (call.argument<Int>("timeoutMs") ?: 12000).toLong()
                    if (origin.isEmpty() || !origin.startsWith("http")) {
                        result.success("")
                        return@setMethodCallHandler
                    }
                    solveBotCheckHidden(origin, timeoutMs, result)
                }
                else -> result.notImplemented()
            }
        }
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == REQ_PICK_FOLDER) {
            val res = pendingFolderResult
            pendingFolderResult = null
            if (res == null) return
            val treeUri = if (resultCode == Activity.RESULT_OK) data?.data else null
            if (treeUri == null) {
                res.success(null)
                return
            }
            try {
                val flags = Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
                contentResolver.takePersistableUriPermission(treeUri, flags)
            } catch (_: Exception) {
                // Some providers grant read/write without persistable flag; still return the URI.
            }
            res.success(mapOf("uri" to treeUri.toString(), "label" to folderLabel(treeUri)))
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    private fun folderLabel(treeUri: Uri): String {
        return try {
            val docId = DocumentsContract.getTreeDocumentId(treeUri)
            val afterColon = docId.substringAfter(':', docId).trim('/')
            if (afterColon.isNotEmpty()) afterColon else "Selected folder"
        } catch (_: Exception) {
            "Selected folder"
        }
    }

    private fun checkTreeFolder(uriStr: String): Boolean {
        if (uriStr.isEmpty()) return false
        return try {
            val treeUri = Uri.parse(uriStr)
            val hasPerm = contentResolver.persistedUriPermissions.any {
                it.uri == treeUri && it.isWritePermission
            }
            if (!hasPerm) return false
            val docId = DocumentsContract.getTreeDocumentId(treeUri)
            val docUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, docId)
            contentResolver.query(
                docUri,
                arrayOf(DocumentsContract.Document.COLUMN_DOCUMENT_ID),
                null,
                null,
                null
            )?.use { it.moveToFirst() } ?: false
        } catch (_: Exception) {
            false
        }
    }

    private fun existingNamesInTree(treeUri: Uri, parentDocId: String): Set<String> {
        val names = HashSet<String>()
        val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, parentDocId)
        try {
            contentResolver.query(
                childrenUri,
                arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME),
                null,
                null,
                null
            )?.use { cursor ->
                val idx = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_DISPLAY_NAME)
                if (idx >= 0) {
                    while (cursor.moveToNext()) {
                        cursor.getString(idx)?.let { names.add(it) }
                    }
                }
            }
        } catch (_: Exception) {
        }
        return names
    }

    /** Writes directly into the user-chosen SAF folder without touching MediaStore gallery. */
    private fun saveToTree(treeUriStr: String, path: String, base: String, mime: String): String {
        val treeUri = Uri.parse(treeUriStr)
        val parentDocId = DocumentsContract.getTreeDocumentId(treeUri)
        val parentUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, parentDocId)
        val takenNames = existingNamesInTree(treeUri, parentDocId)
        val name = freeName(base) { takenNames.contains(it) }
        val created = DocumentsContract.createDocument(contentResolver, parentUri, mime, name)
            ?: throw Exception("Could not create file in chosen folder")
        contentResolver.openOutputStream(created)?.use { out ->
            FileInputStream(path).use { input -> input.copyTo(out) }
        } ?: throw Exception("Could not write to chosen folder")
        return name
    }


    /** Sanitize User-Agent so Android WebView markers ("; wv", "Version/4.0") are never sent to Reddit/Google. */
    private fun sanitizeMobileChromeUa(rawUa: String): String {
        val fallback = "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Mobile Safari/537.36"
        val trimmed = rawUa.trim()
        if (trimmed.isEmpty()) return fallback
        val cleaned = trimmed
            .replace(Regex(";\\s*wv\\b"), "")
            .replace(Regex("\\bVersion/\\d+(?:\\.\\d+)*\\s*"), "")
            .replace(Regex("\\s{2,}"), " ")
            .trim()
        return if (cleaned.contains("Chrome/") && !cleaned.contains("Reddit")) cleaned else fallback
    }

    /** Decode token_v2 JWT payload and verify it belongs to a signed-in user (not a guest/loid token). */
    private fun isLoggedInTokenV2(jwt: String?): Boolean {
        if (jwt.isNullOrBlank()) return false
        val parts = jwt.trim().split('.')
        if (parts.size < 2) return false
        return try {
            val decoded = Base64.decode(parts[1], Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING)
            val obj = JSONObject(String(decoded, Charsets.UTF_8))
            if (obj.has("logged_in")) {
                return obj.optBoolean("logged_in", false)
            }
            val loid = obj.optString("loid", "")
            val sub = obj.optString("sub", "").trim()
            if (sub.isNotEmpty() &&
                sub != "loid" &&
                !sub.startsWith("loid") &&
                sub != "t2_0" &&
                !sub.startsWith("guest") &&
                (loid.isEmpty() || sub != loid)
            ) {
                return true
            }
            val user = obj.optString("user", "").trim()
            val username = obj.optString("username", "").trim()
            val userId = obj.optString("user_id", "").trim()
            user.isNotEmpty() || username.isNotEmpty() || userId.isNotEmpty()
        } catch (_: Exception) {
            false
        }
    }

    private fun parseCookieString(raw: String?): LinkedHashMap<String, String> {
        val out = LinkedHashMap<String, String>()
        if (raw.isNullOrBlank()) return out
        for (part in raw.split(';')) {
            val eq = part.indexOf('=')
            if (eq <= 0) continue
            val k = part.substring(0, eq).trim()
            val v = part.substring(eq + 1).trim()
            if (k.isNotEmpty()) out[k] = v
        }
        return out
    }

    private fun collectRedditCookies(cm: CookieManager): LinkedHashMap<String, String> {
        cm.flush()
        val merged = LinkedHashMap<String, String>()
        val urls = listOf(
            "https://oauth.reddit.com",
            "https://old.reddit.com",
            "https://reddit.com",
            "https://www.reddit.com",
        )
        for (u in urls) {
            for ((k, v) in parseCookieString(cm.getCookie(u))) {
                if (v.isNotEmpty() || !merged.containsKey(k)) {
                    merged[k] = v
                }
            }
        }
        return merged
    }

    private fun hasLoggedInRedditSession(cookies: Map<String, String>): Boolean {
        val sess = cookies["reddit_session"]?.trim() ?: ""
        if (sess.isNotEmpty() && sess != "deleted" && sess != "\"\"") {
            return true
        }
        return isLoggedInTokenV2(cookies["token_v2"])
    }

    /** Native themed full-screen in-app WebView dialog for optional Reddit sign-in (no browser chrome). */
    @SuppressLint("SetJavaScriptEnabled")
    private fun openRedditLoginDialog(ua: String, initialUrl: String, result: MethodChannel.Result) {
        runOnUiThread {
            val handler = Handler(Looper.getMainLooper())
            val done = AtomicBoolean(false)
            val capturing = AtomicBoolean(false)
            val cleanUa = sanitizeMobileChromeUa(ua)
            val navHeaders = mapOf("X-Requested-With" to "")
            val night = (resources.configuration.uiMode and android.content.res.Configuration.UI_MODE_NIGHT_MASK) ==
                android.content.res.Configuration.UI_MODE_NIGHT_YES
            val bgColor = if (night) Color.parseColor("#141416") else Color.WHITE
            val fgColor = if (night) Color.WHITE else Color.parseColor("#141416")
            val errBg = if (night) Color.parseColor("#3B1B1B") else Color.parseColor("#FDECEC")
            val errFg = if (night) Color.parseColor("#FFB4AB") else Color.parseColor("#8C1D18")
            val dp = resources.displayMetrics.density
            fun px(v: Int) = (v * dp).toInt()

            val dialog = Dialog(this, android.R.style.Theme_DeviceDefault_NoActionBar_Fullscreen)
            val root = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL
                setBackgroundColor(bgColor)
                layoutParams = ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
            }

            val topBar = LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                setBackgroundColor(bgColor)
                setPadding(px(6), px(6), px(8), px(6))
                layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, px(52))
            }

            val errorBanner = TextView(this).apply {
                visibility = View.GONE
                setBackgroundColor(errBg)
                setTextColor(errFg)
                textSize = 13f
                setPadding(px(14), px(10), px(14), px(10))
                layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
            }

            val webContainer = FrameLayout(this).apply {
                layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f)
            }

            val cm = CookieManager.getInstance()
            cm.setAcceptCookie(true)

            val popups = ArrayList<WebView>()
            lateinit var wv: WebView
            lateinit var pollRunnable: Runnable

            fun showError(msg: String) {
                if (done.get()) return
                errorBanner.text = msg
                errorBanner.visibility = View.VISIBLE
            }

            fun hideError() {
                errorBanner.visibility = View.GONE
            }

            var submitHintRunnable: Runnable? = null
            fun cancelSubmitHint() {
                submitHintRunnable?.let { handler.removeCallbacks(it) }
                submitHintRunnable = null
            }

            fun finish(payload: Map<String, String>) {
                if (!done.compareAndSet(false, true)) return
                handler.removeCallbacksAndMessages(null)
                for (p in popups) {
                    try {
                        webContainer.removeView(p)
                        p.stopLoading()
                        p.loadUrl("about:blank")
                        p.destroy()
                    } catch (_: Exception) {}
                }
                popups.clear()
                try {
                    wv.stopLoading()
                    wv.loadUrl("about:blank")
                    wv.destroy()
                } catch (_: Exception) {}
                try {
                    if (dialog.isShowing) dialog.dismiss()
                } catch (_: Exception) {}
                result.success(payload)
            }

            fun checkAndCaptureSession() {
                if (done.get() || capturing.get()) return
                val cookies = collectRedditCookies(cm)
                if (!hasLoggedInRedditSession(cookies)) return
                if (!capturing.compareAndSet(false, true)) return
                // Brief 350ms settle so back-to-back reddit_session + token_v2 writes both flush.
                handler.postDelayed({
                    if (done.get()) return@postDelayed
                    val finalCookies = collectRedditCookies(cm)
                    if (hasLoggedInRedditSession(finalCookies)) {
                        val header = finalCookies.entries.joinToString("; ") { "${it.key}=${it.value}" }
                        finish(mapOf("status" to "ok", "cookies" to header))
                    } else {
                        capturing.set(false)
                    }
                }, 350)
            }

            @SuppressLint("SetJavaScriptEnabled")
            fun configureWebView(target: WebView) {
                target.settings.apply {
                    javaScriptEnabled = true
                    domStorageEnabled = true
                    databaseEnabled = true
                    javaScriptCanOpenWindowsAutomatically = true
                    setSupportMultipleWindows(true)
                    mixedContentMode = WebSettings.MIXED_CONTENT_COMPATIBILITY_MODE
                    loadWithOverviewMode = true
                    useWideViewPort = true
                    mediaPlaybackRequiresUserGesture = false
                    cacheMode = WebSettings.LOAD_DEFAULT
                    userAgentString = cleanUa
                }
                cm.setAcceptThirdPartyCookies(target, true)
            }

            var usingClassic = initialUrl.contains("old.reddit.com")

            val closeBtn = ImageButton(this).apply {
                setImageResource(android.R.drawable.ic_menu_close_clear_cancel)
                setColorFilter(fgColor)
                setBackgroundColor(Color.TRANSPARENT)
                contentDescription = "Close"
                setOnClickListener { finish(mapOf("status" to "cancelled")) }
            }
            val titleView = TextView(this).apply {
                text = "Sign in to Reddit"
                textSize = 17f
                setTextColor(fgColor)
                setPadding(px(8), 0, px(8), 0)
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
            }
            val modeBtn = Button(this, null, android.R.attr.borderlessButtonStyle).apply {
                text = if (usingClassic) "Standard" else "Classic login"
                isAllCaps = false
                textSize = 13f
                setTextColor(fgColor)
                setPadding(px(10), 0, px(10), 0)
                setOnClickListener {
                    usingClassic = !usingClassic
                    text = if (usingClassic) "Standard" else "Classic login"
                    hideError()
                    for (p in popups.toList()) {
                        try {
                            webContainer.removeView(p)
                            p.stopLoading()
                            p.destroy()
                        } catch (_: Exception) {}
                        popups.remove(p)
                    }
                    val nextUrl = if (usingClassic) "https://old.reddit.com/login" else "https://www.reddit.com/login/"
                    wv.loadUrl(nextUrl, navHeaders)
                }
            }
            val backBtn = ImageButton(this).apply {
                setImageResource(android.R.drawable.ic_menu_revert)
                setColorFilter(fgColor)
                setBackgroundColor(Color.TRANSPARENT)
                contentDescription = "Back"
                visibility = View.GONE
                setOnClickListener {
                    if (popups.isNotEmpty()) {
                        val top = popups.last()
                        if (top.canGoBack()) {
                            top.goBack()
                        } else {
                            webContainer.removeView(top)
                            top.destroy()
                            popups.removeAt(popups.size - 1)
                            visibility = if (popups.isNotEmpty() || wv.canGoBack()) View.VISIBLE else View.GONE
                        }
                    } else if (wv.canGoBack()) {
                        wv.goBack()
                    }
                }
            }
            topBar.addView(closeBtn)
            topBar.addView(titleView)
            topBar.addView(modeBtn)
            topBar.addView(backBtn)

            val progress = ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal).apply {
                max = 100
                layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, px(3))
            }

            fun makeWebViewClient(isPopup: Boolean): WebViewClient = object : WebViewClient() {
                override fun shouldOverrideUrlLoading(view: WebView?, request: WebResourceRequest?): Boolean {
                    val u = request?.url?.toString() ?: return false
                    if (u.startsWith("http://") || u.startsWith("https://")) {
                        return false
                    }
                    // Block non-http app-intent redirects (e.g. reddit:// or intent://) from hijacking login,
                    // and immediately check cookies in case Reddit already completed sign-in.
                    checkAndCaptureSession()
                    return true
                }

                override fun onPageStarted(view: WebView?, url: String?, favicon: android.graphics.Bitmap?) {
                    if (!isPopup) hideError()
                }

                override fun doUpdateVisitedHistory(view: WebView?, url: String?, isReload: Boolean) {
                    backBtn.visibility = if (popups.isNotEmpty() || wv.canGoBack()) View.VISIBLE else View.GONE
                    checkAndCaptureSession()
                }

                override fun onPageFinished(view: WebView?, url: String?) {
                    backBtn.visibility = if (popups.isNotEmpty() || wv.canGoBack()) View.VISIBLE else View.GONE
                    checkAndCaptureSession()
                    if (!isPopup && url != null && url.contains("www.reddit.com/login")) {
                        view?.evaluateJavascript(
                            "(function(){if(window.__hbHook)return;window.__hbHook=1;" +
                            "var notify=function(){try{HobeeLoginBridge.onLoginSubmitted();}catch(e){}};" +
                            "document.addEventListener('submit',notify,true);" +
                            "document.addEventListener('click',function(e){" +
                            "var b=e.target&&e.target.closest&&e.target.closest('button,[role=button]');" +
                            "if(b&&/log\\s*in|sign\\s*in|continue/i.test(b.innerText||''))notify();" +
                            "},true);})();",
                            null
                        )
                    }
                }

                override fun onReceivedError(view: WebView?, request: WebResourceRequest?, error: WebResourceError?) {
                    if (request?.isForMainFrame == true && !isPopup) {
                        val desc = error?.description?.toString() ?: "network error"
                        showError("Could not load Reddit login ($desc). Try Classic login above.")
                    }
                }

                override fun onReceivedHttpError(view: WebView?, request: WebResourceRequest?, errorResponse: WebResourceResponse?) {
                    if (request?.isForMainFrame == true && !isPopup && (errorResponse?.statusCode ?: 200) >= 400) {
                        val code = errorResponse?.statusCode ?: 0
                        showError("Reddit returned HTTP $code. Try Classic login above.")
                    }
                }

                override fun onReceivedSslError(view: WebView?, sslHandler: SslErrorHandler?, error: SslError?) {
                    sslHandler?.cancel()
                    if (!isPopup) {
                        showError("Secure connection error. Check your device clock or network.")
                    }
                }
            }

            fun makeChromeClient(owner: WebView, isPopup: Boolean): WebChromeClient = object : WebChromeClient() {
                override fun onProgressChanged(view: WebView?, newProgress: Int) {
                    progress.progress = newProgress
                    progress.visibility = if (newProgress >= 100) View.GONE else View.VISIBLE
                }

                override fun onCreateWindow(view: WebView?, isDialog: Boolean, isUserGesture: Boolean, resultMsg: Message?): Boolean {
                    val transport = resultMsg?.obj as? WebView.WebViewTransport ?: return false
                    val popup = WebView(this@MainActivity).apply {
                        layoutParams = FrameLayout.LayoutParams(
                            FrameLayout.LayoutParams.MATCH_PARENT,
                            FrameLayout.LayoutParams.MATCH_PARENT,
                        )
                    }
                    configureWebView(popup)
                    popup.webViewClient = makeWebViewClient(isPopup = true)
                    popup.webChromeClient = makeChromeClient(popup, isPopup = true)
                    popups.add(popup)
                    webContainer.addView(popup)
                    backBtn.visibility = View.VISIBLE
                    transport.webView = popup
                    resultMsg.sendToTarget()
                    return true
                }

                override fun onCloseWindow(window: WebView?) {
                    if (isPopup) {
                        popups.remove(owner)
                        webContainer.removeView(owner)
                        try {
                            owner.stopLoading()
                            owner.destroy()
                        } catch (_: Exception) {}
                        backBtn.visibility = if (popups.isNotEmpty() || wv.canGoBack()) View.VISIBLE else View.GONE
                        checkAndCaptureSession()
                    }
                }
            }

            wv = WebView(this).apply {
                layoutParams = FrameLayout.LayoutParams(
                    FrameLayout.LayoutParams.MATCH_PARENT,
                    FrameLayout.LayoutParams.MATCH_PARENT,
                )
            }
            configureWebView(wv)
            wv.addJavascriptInterface(object {
                @JavascriptInterface
                fun onLoginSubmitted() {
                    handler.post {
                        if (done.get() || usingClassic) return@post
                        cancelSubmitHint()
                        val r = Runnable {
                            if (!done.get() && !usingClassic) {
                                checkAndCaptureSession()
                                if (!done.get() && !capturing.get()) {
                                    showError("Login didn't redirect yet. Tap here or Classic login above to sign in via old.reddit.com.")
                                    errorBanner.setOnClickListener { modeBtn.performClick() }
                                }
                            }
                        }
                        submitHintRunnable = r
                        handler.postDelayed(r, 10_000)
                    }
                }
            }, "HobeeLoginBridge")
            wv.webChromeClient = makeChromeClient(wv, isPopup = false)
            wv.webViewClient = makeWebViewClient(isPopup = false)
            webContainer.addView(wv)

            pollRunnable = object : Runnable {
                override fun run() {
                    if (done.get()) return
                    checkAndCaptureSession()
                    handler.postDelayed(this, 700)
                }
            }

            root.addView(topBar)
            root.addView(progress)
            root.addView(errorBanner)
            root.addView(webContainer)
            dialog.setContentView(root)
            dialog.setOnCancelListener { finish(mapOf("status" to "cancelled")) }
            dialog.show()

            // Clear stale Reddit/reCAPTCHA cookies before starting a fresh login so old guest
            // tokens or expired CSRF cookies cannot break sign-in.
            cm.removeAllCookies {
                cm.flush()
                if (!done.get()) {
                    wv.loadUrl(initialUrl, navHeaders)
                    handler.postDelayed(pollRunnable, 1200)
                }
            }
        }
    }

    /** Serialized queue for pooled hidden WebView Reddit fetches (avoids concurrent 429s). */
    private fun enqueueWebViewFetch(task: WebFetchTask) {
        runOnUiThread {
            webFetchQueue.addLast(task)
            if (!webFetchBusy) drainWebViewFetchQueue()
        }
    }

    @SuppressLint("SetJavaScriptEnabled")
    private fun getOrCreatePooledWebView(cleanUa: String): WebView {
        val existing = pooledWebView
        if (existing != null) {
            existing.settings.userAgentString = cleanUa
            return existing
        }
        val wv = WebView(applicationContext)
        wv.visibility = View.GONE
        wv.settings.apply {
            javaScriptEnabled = true
            domStorageEnabled = true
            databaseEnabled = true
            mixedContentMode = WebSettings.MIXED_CONTENT_COMPATIBILITY_MODE
            cacheMode = WebSettings.LOAD_DEFAULT
            userAgentString = cleanUa
        }
        val cm = CookieManager.getInstance()
        cm.setAcceptCookie(true)
        cm.setAcceptThirdPartyCookies(wv, true)
        wv.addJavascriptInterface(object {
            @JavascriptInterface
            fun onFetchResult(reqId: Int, status: Int, kind: String, body: String) {
                runOnUiThread {
                    activeFetchCallback?.invoke(reqId, status, kind, body)
                }
            }
        }, "HobeeFetchBridge")
        pooledWebView = wv
        pooledWarmed = false
        return wv
    }

    @SuppressLint("SetJavaScriptEnabled")
    private fun drainWebViewFetchQueue() {
        val task = webFetchQueue.pollFirst()
        if (task == null) {
            webFetchBusy = false
            return
        }
        webFetchBusy = true
        val handler = Handler(Looper.getMainLooper())
        val done = AtomicBoolean(false)
        val reqId = webFetchSeq.getAndIncrement()
        val cleanUa = sanitizeMobileChromeUa(task.ua)
        val wv = getOrCreatePooledWebView(cleanUa)
        val navHeaders = mapOf("X-Requested-With" to "")

        fun complete(status: Int, kind: String, body: String) {
            if (!done.compareAndSet(false, true)) return
            activeFetchCallback = null
            handler.removeCallbacksAndMessages(wv)
            task.result.success(mapOf("status" to status, "kind" to kind, "body" to body))
            handler.post { drainWebViewFetchQueue() }
        }

        val timeoutRunnable = Runnable {
            complete(504, "error", "WebView fetch timed out")
        }
        handler.postDelayed(timeoutRunnable, task.timeoutMs.coerceIn(5000L, 35000L))

        fun loadShredditFallback() {
            if (done.get()) return
            if (task.pageUrl.isEmpty()) {
                complete(403, "error", "JSON blocked and no pageUrl provided")
                return
            }
            wv.webViewClient = object : WebViewClient() {
                override fun onPageFinished(view: WebView?, url: String?) {
                    if (done.get()) return
                    handler.postDelayed({
                        if (done.get()) return@postDelayed
                        wv.evaluateJavascript(
                            "(function(){try{" +
                            "var els=document.querySelectorAll('shreddit-post');" +
                            "var out='';for(var i=0;i<els.length;i++){out+=els[i].outerHTML+'\n';}" +
                            "HobeeFetchBridge.onFetchResult(" + reqId + ",out.length>0?200:403,'shreddit_html',out);" +
                            "}catch(e){HobeeFetchBridge.onFetchResult(" + reqId + ",500,'error',String(e));}})();",
                            null
                        )
                    }, 900)
                }
            }
            wv.loadUrl(task.pageUrl, navHeaders)
        }

        fun runSameOriginJsonFetch() {
            if (done.get()) return
            if (task.jsonUrl.isEmpty()) {
                loadShredditFallback()
                return
            }
            val escapedUrl = JSONObject.quote(task.jsonUrl)
            wv.evaluateJavascript(
                "(function(){fetch(" + escapedUrl + ",{credentials:'include',headers:{'Accept':'application/json'}})" +
                ".then(function(r){return r.text().then(function(t){HobeeFetchBridge.onFetchResult(" + reqId + ",r.status,'json',t);});})" +
                ".catch(function(e){HobeeFetchBridge.onFetchResult(" + reqId + ",0,'error',String(e));});})();",
                null
            )
        }

        activeFetchCallback = { cbId, status, kind, body ->
            if (cbId == reqId && !done.get()) {
                val trimmed = body.trimStart()
                if (kind == "json" && status == 200 && (trimmed.startsWith("{") || trimmed.startsWith("["))) {
                    complete(200, "json", body)
                } else if (kind == "shreddit_html" && status == 200 && body.isNotEmpty()) {
                    complete(200, "shreddit_html", body)
                } else if (kind == "json" && task.pageUrl.isNotEmpty()) {
                    // Same-origin JSON was blocked; fall back to rendering normal www.reddit.com shreddit HTML.
                    loadShredditFallback()
                } else {
                    complete(if (status > 0) status else 500, "error", "WebView HTTP " + status)
                }
            }
        }

        if (pooledWarmed && (wv.url ?: "").startsWith("https://www.reddit.com")) {
            runSameOriginJsonFetch()
        } else {
            wv.webViewClient = object : WebViewClient() {
                override fun onPageFinished(view: WebView?, url: String?) {
                    if (done.get()) return
                    if (url != null && url.startsWith("https://www.reddit.com")) {
                        pooledWarmed = true
                        runSameOriginJsonFetch()
                    }
                }
            }
            wv.loadUrl("https://www.reddit.com/", navHeaders)
        }
    }

    /** Hidden offscreen WebView to solve Anubis/JS bot checks for public Redlib mirrors. */
    @SuppressLint("SetJavaScriptEnabled")
    private fun solveBotCheckHidden(origin: String, timeoutMs: Long, result: MethodChannel.Result) {
        val handler = Handler(Looper.getMainLooper())
        val done = AtomicBoolean(false)
        handler.post {
            val wv = WebView(applicationContext)
            wv.visibility = View.GONE
            wv.settings.apply {
                javaScriptEnabled = true
                domStorageEnabled = true
                databaseEnabled = true
                cacheMode = WebSettings.LOAD_DEFAULT
            }
            val cm = CookieManager.getInstance()
            cm.setAcceptCookie(true)
            cm.setAcceptThirdPartyCookies(wv, true)

            fun finish(cookie: String) {
                if (!done.compareAndSet(false, true)) return
                handler.removeCallbacksAndMessages(wv)
                try {
                    wv.stopLoading()
                    wv.loadUrl("about:blank")
                    wv.destroy()
                } catch (_: Exception) {
                }
                result.success(cookie)
            }

            wv.webViewClient = object : WebViewClient() {}
            val start = System.currentTimeMillis()
            val poll = object : Runnable {
                override fun run() {
                    if (done.get()) return
                    cm.flush()
                    val c = cm.getCookie(origin) ?: ""
                    if (c.contains("techaro.lol-anubis") || c.contains("cf_clearance")) {
                        finish(c)
                        return
                    }
                    if (System.currentTimeMillis() - start >= timeoutMs) {
                        finish("")
                        return
                    }
                    handler.postDelayed(this, 350)
                }
            }
            wv.loadUrl(origin)
            handler.postDelayed(poll, 500)
        }
    }

    /** Merge a video-only mp4 and an audio-only mp4 (Reddit DASH tracks) into one mp4, no re-encode. */
    private fun mux(video: String, audio: String, out: String) {
        val muxer = MediaMuxer(out, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
        val ve = MediaExtractor().apply { setDataSource(video) }
        val ae = MediaExtractor().apply { setDataSource(audio) }
        fun pick(ex: MediaExtractor, prefix: String): Int {
            for (i in 0 until ex.trackCount) {
                val m = ex.getTrackFormat(i).getString(android.media.MediaFormat.KEY_MIME) ?: ""
                if (m.startsWith(prefix)) { ex.selectTrack(i); return muxer.addTrack(ex.getTrackFormat(i)) }
            }
            return -1
        }
        val vt = pick(ve, "video/"); val at = pick(ae, "audio/")
        muxer.start()
        val buf = ByteBuffer.allocate(4 * 1024 * 1024)
        val info = MediaCodec.BufferInfo()
        for ((ex, t) in listOf(ve to vt, ae to at)) {
            if (t < 0) continue
            while (true) {
                val size = ex.readSampleData(buf, 0)
                if (size < 0) break
                info.offset = 0; info.size = size; info.presentationTimeUs = ex.sampleTime
                info.flags = if (ex.sampleFlags and MediaExtractor.SAMPLE_FLAG_SYNC != 0) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0
                muxer.writeSampleData(t, buf, info)
                ex.advance()
            }
        }
        muxer.stop(); muxer.release(); ve.release(); ae.release()
    }

    /** True if a file with this name already exists in Pictures/ or Movies/. */
    private fun taken(coll: Uri, dir: String, name: String): Boolean {
        contentResolver.query(coll, arrayOf(MediaStore.MediaColumns._ID),
            "${MediaStore.MediaColumns.DISPLAY_NAME}=? AND ${MediaStore.MediaColumns.RELATIVE_PATH}=?",
            arrayOf(name, "$dir/"), null)?.use { return it.count > 0 }
        return false
    }

    /** Adds _1, _2, ... before the extension until the name is free. */
    private fun freeName(base: String, exists: (String) -> Boolean): String {
        if (!exists(base)) return base
        val dot = base.lastIndexOf('.')
        val stem = if (dot > 0) base.substring(0, dot) else base
        val ext = if (dot > 0) base.substring(dot) else ""
        var n = 1
        while (exists("${stem}_$n$ext")) n++
        return "${stem}_$n$ext"
    }

    /** Legacy fallback save if no SAF tree is provided. */
    private fun save(path: String, base: String, mime: String, video: Boolean): String {
        val dir = if (video) Environment.DIRECTORY_MOVIES else Environment.DIRECTORY_PICTURES
        if (Build.VERSION.SDK_INT >= 29) {
            val coll = if (video) MediaStore.Video.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
                       else MediaStore.Images.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
            val name = freeName(base) { taken(coll, dir, it) }
            val v = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, name)
                put(MediaStore.MediaColumns.MIME_TYPE, mime)
                put(MediaStore.MediaColumns.RELATIVE_PATH, "$dir/")
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }
            val uri = contentResolver.insert(coll, v) ?: throw Exception("MediaStore insert failed")
            contentResolver.openOutputStream(uri)!!.use { o -> FileInputStream(path).use { it.copyTo(o) } }
            v.clear(); v.put(MediaStore.MediaColumns.IS_PENDING, 0)
            contentResolver.update(uri, v, null, null)
            return uri.toString()
        } else {
            @Suppress("DEPRECATION")
            val d = Environment.getExternalStoragePublicDirectory(dir).apply { mkdirs() }
            val f = File(d, freeName(base) { File(d, it).exists() })
            File(path).copyTo(f, overwrite = true)
            MediaScannerConnection.scanFile(this, arrayOf(f.absolutePath), arrayOf(mime), null)
            return f.absolutePath
        }
    }
}

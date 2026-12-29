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
import android.webkit.WebViewClient
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.nio.ByteBuffer
import java.util.concurrent.atomic.AtomicBoolean

class MainActivity : FlutterActivity() {
    companion object {
        private const val REQ_PICK_FOLDER = 9104
    }

    private var pendingFolderResult: MethodChannel.Result? = null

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
                    openRedditLoginDialog(ua, result)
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


    /** Native themed full-screen in-app WebView dialog for optional Reddit sign-in (no browser chrome). */
    @SuppressLint("SetJavaScriptEnabled")
    private fun openRedditLoginDialog(ua: String, result: MethodChannel.Result) {
        runOnUiThread {
            val done = AtomicBoolean(false)
            val night = (resources.configuration.uiMode and android.content.res.Configuration.UI_MODE_NIGHT_MASK) ==
                android.content.res.Configuration.UI_MODE_NIGHT_YES
            val bgColor = if (night) Color.parseColor("#141416") else Color.WHITE
            val fgColor = if (night) Color.WHITE else Color.parseColor("#141416")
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
                setPadding(px(8), px(8), px(8), px(8))
                layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, px(52))
            }

            lateinit var wv: WebView

            fun finish(cookie: String?) {
                if (!done.compareAndSet(false, true)) return
                try {
                    wv.stopLoading()
                    wv.loadUrl("about:blank")
                    wv.destroy()
                } catch (_: Exception) {}
                try {
                    if (dialog.isShowing) dialog.dismiss()
                } catch (_: Exception) {}
                result.success(cookie)
            }

            val closeBtn = ImageButton(this).apply {
                setImageResource(android.R.drawable.ic_menu_close_clear_cancel)
                setColorFilter(fgColor)
                setBackgroundColor(Color.TRANSPARENT)
                contentDescription = "Close"
                setOnClickListener { finish(null) }
            }
            val titleView = TextView(this).apply {
                text = "Sign in to Reddit"
                textSize = 18f
                setTextColor(fgColor)
                setPadding(px(12), 0, px(12), 0)
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
            }
            val backBtn = ImageButton(this).apply {
                setImageResource(android.R.drawable.ic_menu_revert)
                setColorFilter(fgColor)
                setBackgroundColor(Color.TRANSPARENT)
                contentDescription = "Back"
                visibility = View.GONE
                setOnClickListener { if (wv.canGoBack()) wv.goBack() }
            }
            topBar.addView(closeBtn)
            topBar.addView(titleView)
            topBar.addView(backBtn)

            val progress = ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal).apply {
                max = 100
                layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, px(3))
            }

            wv = WebView(this).apply {
                layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f)
                settings.apply {
                    javaScriptEnabled = true
                    domStorageEnabled = true
                    databaseEnabled = true
                    if (ua.isNotEmpty()) userAgentString = ua
                }
            }
            val cm = CookieManager.getInstance()
            cm.setAcceptCookie(true)
            cm.setAcceptThirdPartyCookies(wv, true)

            wv.webChromeClient = object : WebChromeClient() {
                override fun onProgressChanged(view: WebView?, newProgress: Int) {
                    progress.progress = newProgress
                    progress.visibility = if (newProgress >= 100) View.GONE else View.VISIBLE
                }
            }
            wv.webViewClient = object : WebViewClient() {
                override fun onPageFinished(view: WebView?, url: String?) {
                    backBtn.visibility = if (wv.canGoBack()) View.VISIBLE else View.GONE
                    val u = url ?: return
                    val host = Uri.parse(u).host ?: ""
                    val path = Uri.parse(u).path ?: ""
                    if (!host.endsWith("reddit.com")) return
                    cm.flush()
                    val cookies = cm.getCookie("https://www.reddit.com") ?: ""
                    if (cookies.contains("reddit_session=") && (!path.startsWith("/login") || cookies.contains("token_v2="))) {
                        finish(cookies)
                    }
                }
            }

            root.addView(topBar)
            root.addView(progress)
            root.addView(wv)
            dialog.setContentView(root)
            dialog.setOnCancelListener { finish(null) }
            dialog.show()
            wv.loadUrl("https://www.reddit.com/login")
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

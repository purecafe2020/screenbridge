package io.screenbridge.screenbridge_mobile.storage

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.net.Uri
import android.provider.DocumentsContract
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File

/**
 * Custom save folder via Android SAF (ACTION_OPEN_DOCUMENT_TREE).
 *
 * The user grants a folder once; we persist the URI permission and copy
 * screenshots / recordings there in addition to the gallery. No new Gradle
 * dependency: uses DocumentsContract + ContentResolver directly.
 */
class StorageBridge(private val activity: Activity) : MethodChannel.MethodCallHandler {

    companion object {
        const val CHANNEL = "io.screenbridge/storage"
        const val REQ_PICK_FOLDER = 8101
        private const val PREFS = "sb_storage"
        private const val KEY_TREE_URI = "tree_uri"
        private const val KEY_NAME = "name"
    }

    private val prefs: SharedPreferences =
        activity.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
    private var pendingResult: MethodChannel.Result? = null

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "pickFolder" -> {
                val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
                intent.addFlags(
                    Intent.FLAG_GRANT_READ_URI_PERMISSION or
                        Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                        Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or
                        Intent.FLAG_GRANT_PREFIX_URI_PERMISSION
                )
                pendingResult = result
                activity.startActivityForResult(intent, REQ_PICK_FOLDER)
            }

            "saveFile" -> {
                val path = call.argument<String>("path")
                result.success(if (path == null) false else copyToTree(path))
            }

            else -> result.notImplemented()
        }
    }

    /** Forwarded from MainActivity.onActivityResult. */
    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode != REQ_PICK_FOLDER) return
        val r = pendingResult ?: return
        pendingResult = null
        if (resultCode != Activity.RESULT_OK || data?.data == null) {
            r.success(null)
            return
        }
        val uri = data.data!!
        try {
            val flags = Intent.FLAG_GRANT_READ_URI_PERMISSION or
                Intent.FLAG_GRANT_WRITE_URI_PERMISSION
            activity.contentResolver.takePersistableUriPermission(uri, flags)
            val name = uri.lastPathSegment ?: "Custom folder"
            prefs.edit()
                .putString(KEY_TREE_URI, uri.toString())
                .putString(KEY_NAME, name)
                .apply()
            r.success(name)
        } catch (e: Exception) {
            r.error("SAF", e.message, null)
        }
    }

    private fun copyToTree(sourcePath: String): Boolean {
        val treeUriStr = prefs.getString(KEY_TREE_URI, null) ?: return false
        return try {
            val treeUri = Uri.parse(treeUriStr)
            val cr = activity.contentResolver
            val rootId = DocumentsContract.getTreeDocumentId(treeUri)
            val rootUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, rootId)
            val file = File(sourcePath)
            if (!file.exists()) return false
            val ext = file.extension.lowercase()
            val mime = when (ext) {
                "mp4" -> "video/mp4"
                "ts", "m2ts" -> "video/mp2t"
                "jpg", "jpeg" -> "image/jpeg"
                else -> "image/png"
            }
            val outName = "SB_" + System.currentTimeMillis() + "." + ext.ifEmpty { "png" }
            val destUri = DocumentsContract.createDocument(cr, rootUri, mime, outName)
                ?: return false
            cr.openOutputStream(destUri).use { out ->
                if (out == null) return false
                file.inputStream().use { inp -> inp.copyTo(out) }
            }
            true
        } catch (e: Exception) {
            false
        }
    }
}

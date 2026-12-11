package com.bluebubbles.messaging.services.backend_ui_interop

import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import androidx.core.app.RemoteInput
import androidx.work.Data
import com.bluebubbles.messaging.services.intents.InternalIntentReceiver
import java.util.UUID

/** Private Android ingress for the isolated single-part reply protocol. */
object ReplyHandoff {
    const val METHOD = "ReplyChat"
    const val VERSION = 1
    const val EPOCH_METHOD = "notification-reply-process-epoch"
    private const val WORK_VERSION = "nativeReplyHandoff"
    private const val INPUT = "text_reply"
    private const val TOKEN = "presentationToken"
    private const val GESTURE = "gestureId"
    private val uuid = Regex("[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}")

    // Not persisted: all Flutter engines in the default Android process see this value.
    val processEpoch: String = UUID.randomUUID().toString()

    private fun identity(context: Context, token: String): Uri =
        Uri.Builder().scheme("bubblebeam-reply").authority(context.packageName).appendPath(token).build()

    fun action(context: Context, id: Int, extras: Bundle): PendingIntent {
        val token = UUID.randomUUID().toString()
        extras.putString(TOKEN, token)
        return PendingIntent.getBroadcast(
            context, id,
            Intent(context, InternalIntentReceiver::class.java)
                .putExtras(extras)
                .putExtra("notificationId", id)
                .putExtra("protocolVersion", VERSION)
                .setDataAndType(identity(context, token), METHOD),
            PendingIntent.FLAG_MUTABLE
        )
    }

    fun capture(intent: Intent): Map<String, Any>? {
        if (intent.type != METHOD || intent.getIntExtra("protocolVersion", -1) != VERSION) return null
        val token = intent.getStringExtra(TOKEN)?.takeIf(uuid::matches) ?: return null
        val data = intent.data ?: return null
        if (data.scheme != "bubblebeam-reply" || data.authority != intent.component?.packageName ||
            data.pathSegments != listOf(token)) return null
        val text = RemoteInput.getResultsFromIntent(intent)?.getCharSequence(INPUT)?.toString()
            ?.takeIf(String::isNotEmpty) ?: return null
        val chat = intent.getStringExtra("chatGuid")?.takeIf(String::isNotEmpty) ?: return null
        val message = intent.getStringExtra("messageGuid")?.takeIf(String::isNotEmpty) ?: return null
        val tag = intent.getStringExtra("tag")?.takeIf(String::isNotEmpty) ?: return null
        if (!intent.hasExtra("notificationId")) return null
        return mapOf(
            GESTURE to UUID.randomUUID().toString(), TOKEN to token, "text" to text,
            "chatGuid" to chat, "messageGuid" to message, "tag" to tag,
            "notificationId" to intent.getIntExtra("notificationId", 0)
        )
    }

    fun workInput(envelope: Map<String, Any>): Data {
        // Bound before allocating the serialized Data. The real Data builder additionally
        // checks modified UTF-8 bytes and all entry overhead. Never use the cache spill.
        require((envelope["text"] as String).length <= 8 * 1024) { "Reply too long" }
        return try {
            Data.Builder().putAll(envelope).putString("method", METHOD).putInt(WORK_VERSION, VERSION).build()
        } catch (_: IllegalStateException) {
            throw IllegalArgumentException("Reply too long")
        }
    }

    fun workerPayload(data: Data, id: UUID): Map<String, Any>? {
        if (data.getString("method") != METHOD || data.getInt(WORK_VERSION, -1) != VERSION ||
            data.keyValueMap.containsKey("dataFile")) return null
        val payload = mutableMapOf<String, Any>("protocolVersion" to VERSION, "workId" to id.toString())
        for (key in listOf(GESTURE, TOKEN, "text", "chatGuid", "messageGuid", "tag")) {
            val value = data.getString(key)?.takeIf(String::isNotEmpty) ?: return null
            if ((key == GESTURE || key == TOKEN) && !uuid.matches(value)) return null
            payload[key] = value
        }
        payload["notificationId"] = data.keyValueMap["notificationId"] as? Int ?: return null
        return payload
    }
}

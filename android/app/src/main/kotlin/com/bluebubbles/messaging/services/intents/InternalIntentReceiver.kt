package com.bluebubbles.messaging.services.intents

import android.annotation.SuppressLint
import android.app.Notification
import android.app.NotificationManager
import android.app.PendingIntent
import android.os.Handler
import android.os.Looper
import android.widget.Toast
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.net.Uri
import com.bluebubbles.messaging.Constants
import com.bluebubbles.messaging.services.backend_ui_interop.DartWorkManager
import com.bluebubbles.messaging.services.backend_ui_interop.ReplyHandoff
import com.bluebubbles.messaging.services.network.HttpService
import com.bluebubbles.messaging.services.notifications.DeleteNotificationHandler
import com.bluebubbles.messaging.utils.PersistentLog
import java.util.UUID


class InternalIntentReceiver: BroadcastReceiver() {
    @SuppressLint("NewApi")
    override fun onReceive(context: Context?, intent: Intent?) {
        if (context == null || intent == null) return

        PersistentLog.d(context, Constants.logTag, "Received internal intent ${intent.type}, handling...")
        when (intent.type) {
            "DeleteNotification" -> {
                val notificationId: Int = intent.getIntExtra("notificationId", 0)
                val tag: String? = intent.getStringExtra("tag")
                DeleteNotificationHandler().deleteNotification(context, notificationId, tag)
            }
            "MarkChatRead", "ArchiveChat" -> {
                val method = intent.type!!
                val chatGuid = intent.getStringExtra("chatGuid")
                val messageGuid = intent.getStringExtra("messageGuid")
                if (chatGuid.isNullOrEmpty() || messageGuid.isNullOrEmpty() ||
                    !intent.hasExtra("notificationId")) return
                val tag = intent.getStringExtra("tag")
                val unreadGeneration = intent.getStringExtra("unreadGeneration")
                val readPresentation = intent.getStringExtra("readPresentation")
                if (method == "MarkChatRead" && (tag.isNullOrBlank() || unreadGeneration.isNullOrBlank() ||
                        readPresentation.isNullOrBlank())) return // Legacy action has no read authority.
                // Mark-read must keep this cold/background broadcast alive until
                // WorkManager durably commits the immutable action. Worker completion
                // remains asynchronous and owns the later notification dismissal.
                val pending = if (method == "MarkChatRead") goAsync() else null
                DartWorkManager.createWorker(context, method, hashMapOf<String, Any?>(
                    "chatGuid" to chatGuid,
                    "messageGuid" to messageGuid,
                    "notificationId" to intent.getIntExtra("notificationId", 0),
                    "tag" to tag
                ).apply {
                    if (method == "MarkChatRead") {
                        put("unreadGeneration", unreadGeneration)
                        put("readPresentation", readPresentation)
                    }
                }, onEnqueued = { committed ->
                    try {
                        if (!committed) PersistentLog.e(context, Constants.logTag,
                            "$method could not be committed to WorkManager")
                    } finally {
                        pending?.finish()
                    }
                }) { succeeded ->
                    if (!succeeded) PersistentLog.e(context, Constants.logTag,
                        "$method failed; notification was not dismissed by the action")
                }
            }
            ReplyHandoff.METHOD -> {
                val envelope = ReplyHandoff.capture(intent)
                if (envelope == null) {
                    Toast.makeText(context, "Reply unavailable. Open the conversation to reply.", Toast.LENGTH_SHORT).show()
                    return
                }
                val pending = goAsync()
                val app = context.applicationContext
                DartWorkManager.enqueueReply(app, envelope) { committed ->
                    try {
                        if (!committed) {
                            Handler(Looper.getMainLooper()).post {
                                Toast.makeText(app, "Reply could not be queued. Open the conversation to check.", Toast.LENGTH_SHORT).show()
                            }
                        }
                    } finally {
                        pending.finish()
                    }
                }
            }
            "LikeMessage" -> {
                val chatGuid = intent.getStringExtra("chatGuid")
                val messageGuid = intent.getStringExtra("messageGuid")
                val messageText = intent.getStringExtra("messageText")
                val reactionType = intent.getStringExtra("reactionType") ?: "like"
                val reactionSent = intent.getBooleanExtra("reactionSent", false)
                if (chatGuid.isNullOrEmpty() || messageGuid.isNullOrEmpty() || messageText.isNullOrEmpty()) {
                    PersistentLog.e(context, Constants.logTag, "Missing required parameters for LikeMessage")
                    return
                }

                // Look up (never create) the PendingIntent that delivered this legacy action.
                val app = context.applicationContext
                val notificationId = intent.getIntExtra("notificationId", 0)
                val original = if (intent.hasExtra("notificationId")) PendingIntent.getBroadcast(
                    app, notificationId + 1, intent,
                    PendingIntent.FLAG_NO_CREATE or
                        (if (intent.data == null) PendingIntent.FLAG_MUTABLE else PendingIntent.FLAG_IMMUTABLE)
                ) else null
                val sending = original?.let { redrawReaction(app, intent, it, reactionSent, "Sending...") }

                val reactionToSend = if (reactionSent) "-$reactionType" else reactionType
                val main = Handler(Looper.getMainLooper())
                HttpService(app).sendTapback(
                    chatGuid = chatGuid,
                    selectedMessageText = messageText,
                    selectedMessageGuid = messageGuid,
                    reaction = reactionToSend,
                    onSuccess = {
                        if (sending != null) main.post {
                            redrawReaction(app, intent, sending, !reactionSent)
                        }
                    },
                    onError = { error ->
                        PersistentLog.e(app, Constants.logTag, "Failed to send reaction: $error")
                        if (sending != null) main.post {
                            redrawReaction(app, intent, sending, reactionSent, "Error - Retry")
                        }
                    }
                )
            }
        }
    }

    // Receiver and callbacks run on Main, as does notification posting. The exact
    // action installed for Sending... pins completion to that redraw, not the slot.
    private fun redrawReaction(
        context: Context,
        intent: Intent,
        expectedAction: PendingIntent,
        reactionSent: Boolean,
        buttonText: String? = null
    ): PendingIntent? {
        val id = intent.getIntExtra("notificationId", 0)
        val tag = intent.getStringExtra("tag")
        val manager = context.getSystemService(NotificationManager::class.java)
        val notification = manager.activeNotifications.firstOrNull {
            it.id == id && it.tag == tag &&
                it.notification.extras.getString("chatGuid") == intent.getStringExtra("chatGuid") &&
                it.notification.extras.getString("messageGuid") == intent.getStringExtra("messageGuid")
        }?.notification ?: return null
        val actions = notification.actions ?: return null
        val index = actions.indexOfFirst { it.actionIntent == expectedAction }
        if (index < 0) return null

        val nextAction = PendingIntent.getBroadcast(context, id + 1,
            Intent(intent).putExtra("reactionSent", reactionSent)
                .setDataAndType(Uri.parse("bubblebeam-reaction:${UUID.randomUUID()}"), "LikeMessage"),
            PendingIntent.FLAG_IMMUTABLE)
        val title = buttonText ?: when (intent.getStringExtra("reactionType")) {
            "love" -> if (reactionSent) "Un-Love" else "Love"
            else -> if (reactionSent) "Un-Like" else "Like"
        }
        val replacement = Notification.Action.Builder(actions[index].getIcon(), title, nextAction).build()
        val builder = Notification.Builder.recoverBuilder(context, notification)
        builder.setActions(*actions.copyOf().apply { set(index, replacement) })
        builder.setOnlyAlertOnce(true)
        manager.notify(tag, id, builder.build())
        return nextAction
    }
}

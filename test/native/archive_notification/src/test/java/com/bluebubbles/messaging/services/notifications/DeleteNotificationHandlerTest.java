package com.bluebubbles.messaging.services.notifications;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.content.Context;
import java.util.Arrays;
import java.util.Objects;
import org.junit.Before;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.robolectric.RobolectricTestRunner;
import org.robolectric.RuntimeEnvironment;
import org.robolectric.annotation.Config;
import static org.junit.Assert.*;

@RunWith(RobolectricTestRunner.class)
@Config(manifest = Config.NONE, sdk = 35)
public class DeleteNotificationHandlerTest {
    private Context context;
    private NotificationManager manager;
    @Before public void setup() {
        context = RuntimeEnvironment.getApplication();
        manager = context.getSystemService(NotificationManager.class);
        manager.createNotificationChannel(new NotificationChannel("messages", "Messages", 3));
    }
    private void post(String tag, int id) {
        manager.notify(tag, id, new Notification.Builder(context, "messages")
            .setSmallIcon(android.R.drawable.ic_dialog_info).setContentTitle("fixture").build());
    }
    private boolean exists(String tag, int id) {
        return Arrays.stream(manager.getActiveNotifications())
            .anyMatch(n -> n.getId() == id && Objects.equals(n.getTag(), tag));
    }
    @Test public void sameIdDifferentTagsCancelsOnlyRequestedTargetAndItsSummary() {
        post("new_facetime", 42); post("new_message", 42);
        post("new_facetime", 0); post("new_message", 0);
        assertEquals(4, manager.getActiveNotifications().length);
        // Android makes no ordering promise: deliberately target the second ID collision.
        String[] tags = Arrays.stream(manager.getActiveNotifications()).filter(n -> n.getId() == 42)
            .map(n -> n.getTag()).toArray(String[]::new);
        String retained = tags[0], target = tags[1];
        assertTrue(new DeleteNotificationHandler().deleteNotification(context, 42, target));
        assertTrue("unrelated same-ID notification must survive", exists(retained, 42));
        assertTrue(exists(retained, 0));
        assertFalse(exists(target, 42));
        assertFalse(exists(target, 0));
    }
    @Test public void nullTagIsExactIdentityNotWildcard() {
        post("new_message", 42); post(null, 42);
        assertTrue(new DeleteNotificationHandler().deleteNotification(context, 42, null));
        assertTrue(exists("new_message", 42));
        assertFalse(exists(null, 42));
    }
    @Test public void missingExactTargetDoesNotCancelSameIdUnderOtherTag() {
        post("new_facetime", 42);
        assertTrue(new DeleteNotificationHandler().deleteNotification(context, 42, "new_message"));
        assertTrue(exists("new_facetime", 42));
    }
    @Test public void faceTimeIgnorePayloadDeletesOnlyFaceTimeWithSameId() {
        java.util.Map<String, Object> args = new java.util.HashMap<>();
        args.put("channel_id", "messages"); args.put("notification_id", 42);
        args.put("title", "Call"); args.put("body", "Incoming"); args.put("caller", "Fixture");
        new CreateIncomingFaceTimeNotification().handleMethodCall(
            new io.flutter.plugin.common.MethodCall("create-incoming-facetime-notification", args),
            org.mockito.Mockito.mock(io.flutter.plugin.common.MethodChannel.Result.class), context);
        String faceTime = com.bluebubbles.messaging.Constants.newFaceTimeNotificationTag;
        String message = com.bluebubbles.messaging.Constants.newMessageNotificationTag;
        post(message, 42);
        Notification notification = Arrays.stream(manager.getActiveNotifications())
            .filter(n -> faceTime.equals(n.getTag())).findFirst().get().getNotification();
        android.content.Intent payload = org.robolectric.Shadows.shadowOf(notification.actions[1].actionIntent).getSavedIntent();
        assertEquals("DeleteNotification", payload.getType());
        assertEquals(faceTime, payload.getStringExtra("tag"));
        assertTrue(new DeleteNotificationHandler().deleteNotification(context,
            payload.getIntExtra("notificationId", -1), payload.getStringExtra("tag")));
        assertFalse(exists(faceTime, 42)); assertTrue(exists(message, 42));
    }
    @Test public void remainingSiblingPreservesSummary() {
        post("new_message", 42); post("new_message", 43); post("new_message", 0);
        assertTrue(new DeleteNotificationHandler().deleteNotification(context, 42, "new_message"));
        assertFalse(exists("new_message", 42));
        assertTrue(exists("new_message", 43));
        assertTrue(exists("new_message", 0));
    }
}

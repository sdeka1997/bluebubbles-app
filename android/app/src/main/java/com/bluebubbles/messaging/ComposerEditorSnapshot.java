package com.bluebubbles.messaging;

import android.os.Looper;
import android.view.View;
import android.view.ViewGroup;
import java.lang.ref.WeakReference;
import java.lang.reflect.Field;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;

/** Read-only, bounded snapshot of the pinned embedding. Never reads editor contents.
 * Private-field mismatch (including R8) is explicitly unknown, not a missing client.
 */
public final class ComposerEditorSnapshot {
  private static final Slot[] identities = {new Slot(), new Slot(), new Slot(), new Slot()};
  private static final class Slot {
    WeakReference<Object> previous = new WeakReference<>(null);
    int generation;
    int identify(Object value) {
      if (value == null) return 0;
      if (previous.get() != value) {
        if (generation == Integer.MAX_VALUE) return -1;
        ++generation;
        previous = new WeakReference<>(value);
      }
      return generation;
    }
  }
  public static List<Integer> capture(View root) {
    List<Integer> row = new ArrayList<>(Collections.nCopies(16, -1));
    if (Looper.myLooper() != Looper.getMainLooper()) { row.set(0, 3); return row; }
    int[] budget = {64};
    View view = find(root, budget);
    row.set(15, budget[0] == 0 ? 1 : 0);
    if (view == null) { row.set(0, 1); return row; }
    row.set(1, view.isAttachedToWindow() ? 1 : 0);
    row.set(2, view.hasWindowFocus() ? 1 : 0);
    row.set(3, view.isFocused() ? 1 : 0);
    try {
      Object plugin = get(view, "textInputPlugin");
      row.set(13, identities[3].identify(view));
      row.set(12, identities[2].identify(plugin));
      if (plugin == null) { row.set(0, 4); return row; }
      Object target = get(plugin, "inputTarget");
      Object type = get(target, "type");
      String name = ((Enum<?>) type).name();
      int targetType = name.equals("NO_TARGET") ? 0 : name.equals("FRAMEWORK_CLIENT") ? 1 :
          name.equals("VIRTUAL_DISPLAY_PLATFORM_VIEW") ? 2 : name.equals("PHYSICAL_DISPLAY_PLATFORM_VIEW") ? 3 : -1;
      // An unknown enum is a schema mismatch, just like a missing private field.
      if (targetType == -1) throw new NoSuchFieldException();
      row.set(4, targetType);
      row.set(5, get(plugin, "configuration") == null ? 0 : 1);
      row.set(6, (Boolean) get(plugin, "mRestartInputPending") ? 1 : 0);
      Object connection = get(plugin, "lastInputConnection");
      Object editable = get(plugin, "mEditable");
      row.set(10, identities[0].identify(connection));
      row.set(11, identities[1].identify(editable));
      if (connection != null && isType(connection.getClass(), "io.flutter.plugin.editing.InputConnectionAdaptor")) {
        row.set(7, (Integer) get(connection, "batchEditNestDepth"));
      }
      if (editable != null) {
        row.set(8, (Integer) get(editable, "mBatchEditNestDepth"));
        row.set(9, (Integer) get(editable, "mChangeNotificationDepth"));
      }
      row.set(14, get(plugin, "mView") == view ? 1 : 0);
      row.set(0, 0);
    } catch (ReflectiveOperationException | RuntimeException | LinkageError unavailable) {
      // Do not export exception strings, class names or partially interpreted private fields.
      for (int i = 4; i < 15; i++) row.set(i, -1);
      row.set(0, 2);
    }
    return row;
  }
  private static View find(View view, int[] budget) {
    if (view == null || budget[0] == 0) return null;
    --budget[0];
    if (isType(view.getClass(), "io.flutter.embedding.android.FlutterView")) return view;
    if (view instanceof ViewGroup) {
      ViewGroup group = (ViewGroup) view;
      for (int i = 0; i < group.getChildCount() && budget[0] > 0; i++) {
        View found = find(group.getChildAt(i), budget);
        if (found != null) return found;
      }
    }
    return null;
  }
  private static boolean isType(Class<?> type, String name) {
    for (int i = 0; type != null && i < 16; i++, type = type.getSuperclass()) {
      if (type.getName().equals(name)) return true;
    }
    return false;
  }
  private static Object get(Object instance, String name) throws ReflectiveOperationException {
    if (instance == null) throw new NoSuchFieldException();
    Class<?> type = instance.getClass();
    for (int i = 0; type != null && i < 16; i++, type = type.getSuperclass()) {
      try {
        Field field = type.getDeclaredField(name);
        field.setAccessible(true);
        return field.get(instance);
      } catch (NoSuchFieldException missing) { /* bounded superclass search */ }
    }
    throw new NoSuchFieldException();
  }
}

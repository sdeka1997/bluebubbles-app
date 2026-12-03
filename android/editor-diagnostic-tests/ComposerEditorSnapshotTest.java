package io.flutter.plugin.editing;
import static org.junit.Assert.*;
import static org.mockito.Mockito.*;
import com.bluebubbles.messaging.ComposerEditorSnapshot;
import android.view.View;
import android.view.inputmethod.EditorInfo;
import io.flutter.embedding.android.FlutterView;
import io.flutter.embedding.android.KeyboardManager;
import io.flutter.embedding.engine.dart.DartExecutor;
import io.flutter.embedding.engine.systemchannels.TextInputChannel;
import io.flutter.embedding.engine.systemchannels.ScribeChannel;
import io.flutter.plugin.platform.PlatformViewsController;
import io.flutter.plugin.platform.PlatformViewsController2;
import java.util.List;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.robolectric.RobolectricTestRunner;
import org.robolectric.RuntimeEnvironment;
import org.robolectric.annotation.Config;
@RunWith(RobolectricTestRunner.class)
@Config(manifest=Config.NONE, sdk=35)
public class ComposerEditorSnapshotTest {
 // Shadow only the private schema: future embeddings may add an enum constant.
 public static class SchemaView extends FlutterView {
  Object textInputPlugin;
  public SchemaView(android.content.Context context) { super(context); }
 }
 private enum FutureTarget { UNKNOWN_FUTURE_TARGET }
 private static class TargetFixture { Object type = FutureTarget.UNKNOWN_FUTURE_TARGET; }
 private static class PluginFixture {
  Object inputTarget = new TargetFixture();
  Object configuration = new Object();
  boolean mRestartInputPending = true;
  Object lastInputConnection;
  Object mEditable;
  Object mView;
 }
 @Test public void unknownTargetMasksAllPrivateFieldsButPreservesPublicFlags() {
  assertSchemaFailureMasked(false);
 }
 @Test public void reflectionFailureMasksAllPrivateFieldsButPreservesPublicFlags() {
  assertSchemaFailureMasked(true);
 }
 private void assertSchemaFailureMasked(boolean missingTarget) {
  SchemaView view = mock(SchemaView.class);
  when(view.isAttachedToWindow()).thenReturn(true);
  when(view.hasWindowFocus()).thenReturn(true);
  when(view.isFocused()).thenReturn(true);
  PluginFixture plugin = new PluginFixture();
  plugin.mView = view;
  if (missingTarget) plugin.inputTarget = null;
  view.textInputPlugin = plugin;
  List<Integer> row = ComposerEditorSnapshot.capture(view);
  assertEquals(Integer.valueOf(2), row.get(0));
  for (int i = 1; i <= 3; i++) assertEquals(Integer.valueOf(1), row.get(i));
  assertEquals(Integer.valueOf(0), row.get(15));
  for (int i = 4; i < 15; i++) assertEquals("private field " + i, Integer.valueOf(-1), row.get(i));
 }
 @Test public void absentViewIsExplicitUnknown() {
  List<Integer> row = ComposerEditorSnapshot.capture(new View(RuntimeEnvironment.getApplication()));
  assertEquals(16,row.size()); assertEquals(Integer.valueOf(1),row.get(0));
  assertEquals(Integer.valueOf(-1),row.get(8));
 }
 @Test public void traversalIsBoundedAndMissingPluginIsExplicit() {
  android.widget.LinearLayout root = new android.widget.LinearLayout(RuntimeEnvironment.getApplication());
  for (int i=0;i<80;i++) root.addView(new View(RuntimeEnvironment.getApplication()));
  List<Integer> row = ComposerEditorSnapshot.capture(root);
  assertEquals(Integer.valueOf(1),row.get(15));
  assertEquals(Integer.valueOf(1),row.get(0));
  assertEquals(Integer.valueOf(4),ComposerEditorSnapshot.capture(mock(FlutterView.class)).get(0));
 }
 @Test public void readsRealBatchDepthsWithoutChangingThem() throws Exception {
  FlutterView view = mock(FlutterView.class);
  when(view.getContext()).thenReturn(RuntimeEnvironment.getApplication());
  TextInputPlugin plugin = new TextInputPlugin(view,new TextInputChannel(mock(DartExecutor.class)),new ScribeChannel(mock(DartExecutor.class)),mock(PlatformViewsController.class),mock(PlatformViewsController2.class));
  plugin.setTextInputClient(1,new TextInputChannel.Configuration(false,false,true,true,false,TextInputChannel.TextCapitalization.NONE,new TextInputChannel.InputType(TextInputChannel.TextInputType.TEXT,false,false),null,null,null,null,null,null));
  java.lang.reflect.Field field=FlutterView.class.getDeclaredField("textInputPlugin"); field.setAccessible(true); field.set(view,plugin);
  android.view.inputmethod.InputConnection connection=plugin.createInputConnection(view,mock(KeyboardManager.class),new EditorInfo());
  connection.beginBatchEdit(); connection.beginBatchEdit();
  List<Integer> first=ComposerEditorSnapshot.capture(view);
  assertEquals(Integer.valueOf(0),first.get(0));
  assertEquals(Integer.valueOf(2),first.get(7)); assertEquals(Integer.valueOf(2),first.get(8));
  assertEquals(first,ComposerEditorSnapshot.capture(view));
  connection.closeConnection();
  plugin.createInputConnection(view,mock(KeyboardManager.class),new EditorInfo());
  List<Integer> second=ComposerEditorSnapshot.capture(view);
  assertNotEquals(first.get(10),second.get(10)); assertEquals(first.get(11),second.get(11));
  assertEquals(Integer.valueOf(0),second.get(7)); assertEquals(Integer.valueOf(1),second.get(8));
 }
}

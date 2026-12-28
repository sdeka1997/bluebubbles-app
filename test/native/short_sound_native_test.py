#!/usr/bin/env python3
"""Compile/run production audio plugin/player code against synthetic platform edges.

No APK, emulator, network, message data or signing inputs are used. Supply the
existing JDK, Kotlin compiler-lib directory and Android platform jar explicitly.
The temporary compilation tree is retained for inspection.
"""
import argparse
import pathlib
import subprocess
import tempfile

parser = argparse.ArgumentParser()
parser.add_argument('--jdk-home', type=pathlib.Path, required=True)
parser.add_argument('--kotlin-lib', type=pathlib.Path, required=True)
parser.add_argument('--android-jar', type=pathlib.Path, required=True)
parser.add_argument('--source-root', type=pathlib.Path,
                    default=pathlib.Path(__file__).resolve().parents[2])
args = parser.parse_args()
work = pathlib.Path(tempfile.mkdtemp(prefix='bb-short-sound-native-'))
classes = work / 'classes'
classes.mkdir()

sources = {
    'Context.kt': '''package android.content
open class Context
''',
    'Activity.kt': '''package android.app
class Activity : android.content.Context() { val cacheDir = java.io.File("/synthetic-unused") }
''',
    'Os.kt': '''package android.os
class Looper { companion object { fun getMainLooper() = Looper() } }
class Handler(looper: Looper) {
    companion object { val pending = mutableSetOf<Runnable>() }
    fun post(runnable: Runnable) { pending.add(runnable) }
    fun postDelayed(runnable: Runnable, delay: Long) { pending.add(runnable) }
    fun removeCallbacks(runnable: Runnable) { pending.remove(runnable) }
}
object Build { object VERSION { const val SDK_INT = 35 }
    object VERSION_CODES { const val M=23; const val N=24; const val O=26; const val Q=29 } }
''',
    'Uri.kt': '''package android.net
class Uri { companion object { fun parse(value: String) = Uri() } }
''',
    'Recorder.kt': '''package android.media
class MediaRecorder { fun release() {}
    object OutputFormat { const val MPEG_4=2; const val AMR_NB=3; const val AMR_WB=4 } }
''',
    'Log.kt': '''package android.util
object Log { fun e(tag: String, message: String?) = 0 }
''',
    'Annotations.kt': '''package androidx.annotation
annotation class RequiresApi(val value: Int)
''',
    'Channel.kt': '''package io.flutter.plugin.common
class MethodChannel(messenger: Any, name: String) {
    companion object { val events = mutableListOf<Pair<String, Any?>>() }
    interface Result { fun success(value: Any?); fun error(code: String, message: String?, details: Any?); fun notImplemented() }
    interface MethodCallHandler { fun onMethodCall(call: MethodCall, result: Result) }
    fun invokeMethod(method: String, args: Any?) { events.add(method to args) }
    fun setMethodCallHandler(handler: MethodCallHandler?) {}
}
''',
    'Plugin.kt': '''package io.flutter.embedding.engine.plugins
interface FlutterPlugin {
    class FlutterPluginBinding(val applicationContext: android.content.Context, val binaryMessenger: Any)
    fun onAttachedToEngine(binding: FlutterPluginBinding)
    fun onDetachedFromEngine(binding: FlutterPluginBinding)
}
''',
    'ActivityAware.kt': '''package io.flutter.embedding.engine.plugins.activity
class ActivityPluginBinding(val activity: android.app.Activity) {
    val listeners = mutableSetOf<Any>()
    fun addRequestPermissionsResultListener(listener: Any) { listeners.add(listener) }
    fun removeRequestPermissionsResultListener(listener: Any) { listeners.remove(listener) }
}
interface ActivityAware {
    fun onAttachedToActivity(binding: ActivityPluginBinding)
    fun onDetachedFromActivityForConfigChanges()
    fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding)
    fun onDetachedFromActivity()
}
''',
    'ExoPlayer.kt': '''package com.google.android.exoplayer2
class PlaybackException(message: String) : Exception(message)
interface Player {
    companion object { const val STATE_READY=3; const val STATE_ENDED=4 }
    interface Listener {
        fun onPlayerError(error: PlaybackException) {}
        fun onPlayerStateChanged(isReady: Boolean, state: Int) {}
    }
}
class MediaItem { companion object { fun fromUri(uri: android.net.Uri) = MediaItem() } }
class ExoPlayer {
    companion object { val built = mutableListOf<ExoPlayer>(); var failPreparation=false }
    class Builder(context: android.content.Context) { fun build() = ExoPlayer().also { built.add(it) } }
    var volume=1F; var playWhenReady=false; var currentPosition=0L; var duration=100L
    var releases=0; var releaseThrows=false
    private val listeners = mutableListOf<Player.Listener>()
    val listenerCount get() = listeners.size
    fun clearMediaItems() {}
    fun setMediaItem(item: MediaItem) {}
    fun prepare() {}
    fun addListener(listener: Player.Listener) {
        listeners.add(listener)
        if (failPreparation) listener.onPlayerError(PlaybackException("synthetic preparation failure"))
        else listener.onPlayerStateChanged(true, Player.STATE_READY)
    }
    fun removeListener(listener: Player.Listener) { listeners.remove(listener) }
    fun play() {}
    fun pause() {}
    fun stop() {}
    fun seekTo(value: Long) { currentPosition=value }
    fun setPlaybackSpeed(value: Float) {}
    fun release() { releases++; if (releaseThrows) error("synthetic release failure") }
    fun complete() { listeners.toList().forEach { it.onPlayerStateChanged(true, Player.STATE_ENDED) } }
    fun fail() { listeners.toList().forEach { it.onPlayerError(PlaybackException("synthetic playback failure")) } }
}
''',
    'Unrelated.kt': '''package com.simform.audio_waveforms
import io.flutter.plugin.common.MethodChannel
class RecorderSettings(var path: String?) { companion object { fun fromJson(value: Map<*, *>) = RecorderSettings(null) } }
class AudioRecorder {
    var stops=0; var releases=0
    fun start(result: MethodChannel.Result) {}; fun stop(result: MethodChannel.Result) { stops++ }
    fun release() { releases++ }
    fun pause(result: MethodChannel.Result) {}; fun resume(result: MethodChannel.Result) {}
    fun checkPermission(result: MethodChannel.Result, activity: android.app.Activity?, callback: (Boolean) -> Unit) {}
    fun initRecorder(settings: RecorderSettings, channel: MethodChannel, result: MethodChannel.Result) {}
}
interface ExtractorCallBack { fun onProgress(value: Float) }
class WaveformExtractor(context: android.content.Context, methodChannel: MethodChannel, expectedPoints: Int,
    key: String, path: String?, result: MethodChannel.Result, val extractorCallBack: ExtractorCallBack) {
    companion object { val built=mutableListOf<WaveformExtractor>() }
    init { built.add(this) }
    var stops=0; var stopThrows=false
    val sampleData = listOf(0.0)
    fun stop() { stops++; if (stopThrows) error("synthetic extraction-stop failure") }
    fun startDecode() {}
}
''',
    'Main.kt': '''import com.simform.audio_waveforms.*
import com.google.android.exoplayer2.ExoPlayer
import io.flutter.plugin.common.*
import io.flutter.embedding.engine.plugins.FlutterPlugin
import android.os.Handler
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding

class Reply : MethodChannel.Result {
    var successes=0; var errors=0
    override fun success(value: Any?) { successes++ }
    override fun error(code: String, message: String?, details: Any?) { errors++ }
    override fun notImplemented() { error("Unexpected method") }
}
fun AudioWaveformsPlugin.call(method: String, key: String?, extra: Map<String, Any?> = emptyMap()): Reply {
    val reply=Reply()
    onMethodCall(MethodCall(method, mapOf("playerKey" to key, "path" to "/synthetic.wav") + extra), reply)
    return reply
}
fun size(plugin: AudioWaveformsPlugin): Int {
    val field = plugin.javaClass.getDeclaredField("audioPlayers"); field.isAccessible=true
    return (field.get(plugin) as Map<*, *>).size
}
fun plugin() = AudioWaveformsPlugin().also {
    it.onAttachedToEngine(FlutterPlugin.FlutterPluginBinding(android.content.Context(), Any()))
}
fun binding() = FlutterPlugin.FlutterPluginBinding(android.content.Context(), Any())
fun recorder(p: AudioWaveformsPlugin): AudioRecorder {
    val field=p.javaClass.getDeclaredField("record"); field.isAccessible=true
    return field.get(p) as AudioRecorder
}
fun main() {
    var passed=0; val failures=mutableListOf<String>()
    fun test(name: String, body: () -> Unit) {
        Handler.pending.clear(); MethodChannel.events.clear(); ExoPlayer.failPreparation=false
        try { body(); println("PASS $name"); passed++ }
        catch (error: Throwable) { println("FAIL $name: ${error.message}"); failures.add(name) }
    }
    test("100 completed sounds release native wrappers and timers") {
        val p=plugin()
        repeat(100) { i ->
            val key="sound-$i"; check(p.call("preparePlayer", key).successes==1)
            check(p.call("startPlayer", key).successes==1)
            ExoPlayer.built.last().complete()
            check(p.call("releasePlayer", key).successes==1)
            check(size(p)==0); check(Handler.pending.isEmpty())
        }
    }
    test("active release removes callbacks and repeating it replies successfully") {
        val p=plugin(); p.call("preparePlayer", "active"); val native=ExoPlayer.built.last()
        p.call("startPlayer", "active"); check(Handler.pending.size==1)
        check(p.call("releasePlayer", "active").successes==1)
        check(native.releases==1); check(native.listenerCount==0); check(Handler.pending.isEmpty())
        check(p.call("releasePlayer", "active").successes==1); check(native.releases==1); check(size(p)==0)
    }
    test("runtime failure emits keyed error without replying to preparation twice") {
        val p=plugin(); val prepared=p.call("preparePlayer", "error-owner")
        p.call("startPlayer", "error-owner"); ExoPlayer.built.last().fail()
        check(prepared.successes==1 && prepared.errors==0)
        val errors=MethodChannel.events.filter { it.first=="onPlayerError" }
        check(errors.size==1); check((errors.single().second as Map<*, *>)["playerKey"]=="error-owner")
        check(Handler.pending.isEmpty()); p.call("releasePlayer", "error-owner"); check(size(p)==0)
    }
    test("preparation failure replies once and is removable") {
        ExoPlayer.failPreparation=true
        val p=plugin(); val result=p.call("preparePlayer", "bad")
        check(result.successes==0 && result.errors==1)
        check(p.call("releasePlayer", "bad").successes==1); check(size(p)==0)
    }
    test("release failure unregisters wrapper and stops pending duration callbacks") {
        val p=plugin(); p.call("preparePlayer", "release-error"); p.call("startPlayer", "release-error")
        ExoPlayer.built.last().releaseThrows=true
        check(p.call("releasePlayer", "release-error").errors==1)
        check(size(p)==0); check(Handler.pending.isEmpty())
    }
    test("independent players and reusable pause-mode voice playback retain their ownership") {
        val p=plugin(); p.call("preparePlayer", "sound"); val first=ExoPlayer.built.last()
        p.call("preparePlayer", "voice"); val voice=ExoPlayer.built.last()
        p.call("finishMode", "voice", mapOf("finishType" to 1))
        p.call("startPlayer", "sound"); p.call("startPlayer", "voice")
        p.call("releasePlayer", "sound")
        check(size(p)==1); check(first.releases==1); check(voice.releases==0); check(Handler.pending.size==1)
        voice.complete(); check(voice.releases==0); check(size(p)==1); check(Handler.pending.isEmpty())
        p.call("startPlayer", "voice"); check(Handler.pending.size==1)
        p.call("releasePlayer", "voice"); check(voice.releases==1); check(size(p)==0); check(Handler.pending.isEmpty())
    }
    test("released controller key can prepare again without touching another key") {
        val p=plugin(); p.call("preparePlayer", "reused"); p.call("releasePlayer", "reused")
        check(p.call("preparePlayer", "reused").successes==1)
        p.call("startPlayer", "reused"); check(p.call("releasePlayer", "reused").successes==1)
        check(size(p)==0); check(Handler.pending.isEmpty())
    }
    test("activity detach preserves engine-owned player until explicit release") {
        val p=plugin(); val activity=ActivityPluginBinding(android.app.Activity())
        p.onAttachedToActivity(activity); p.call("preparePlayer", "owned"); p.call("startPlayer", "owned")
        val native=ExoPlayer.built.last()
        p.onDetachedFromActivity()
        check(activity.listeners.isEmpty()); check(size(p)==1); check(native.releases==0)
        check(Handler.pending.size==1)
        p.onAttachedToActivity(ActivityPluginBinding(android.app.Activity()))
        check(p.call("releasePlayer", "owned").successes==1)
        check(native.releases==1); check(size(p)==0); check(Handler.pending.isEmpty())
    }
    test("configuration changes transfer permission callback without stopping media") {
        val p=plugin(); val first=ActivityPluginBinding(android.app.Activity())
        val second=ActivityPluginBinding(android.app.Activity())
        p.onAttachedToActivity(first); p.call("preparePlayer", "voice")
        val native=ExoPlayer.built.last(); check(first.listeners.size==1)
        p.onDetachedFromActivityForConfigChanges(); check(first.listeners.isEmpty())
        p.onReattachedToActivityForConfigChanges(second); check(second.listeners.size==1)
        check(size(p)==1 && native.releases==0)
        p.onDetachedFromEngine(binding()); check(second.listeners.isEmpty())
        check(size(p)==0 && native.releases==1)
    }
    test("engine shutdown releases each player extractor and recorder exactly once") {
        val p=plugin(); val record=recorder(p)
        p.call("preparePlayer", "first"); p.call("startPlayer", "first")
        val first=ExoPlayer.built.last()
        p.call("preparePlayer", "second"); p.call("startPlayer", "second")
        val second=ExoPlayer.built.last()
        p.call("extractWaveformData", "extractor"); val extractor=WaveformExtractor.built.last()
        p.onDetachedFromEngine(binding()); p.onDetachedFromEngine(binding())
        check(size(p)==0); check(first.releases==1 && second.releases==1)
        check(extractor.stops==1); check(Handler.pending.isEmpty())
        check(record.stops==1 && record.releases==1)
    }
    test("one shutdown failure does not prevent releasing independent resources") {
        val p=plugin(); p.call("preparePlayer", "bad"); p.call("startPlayer", "bad")
        ExoPlayer.built.last().releaseThrows=true
        p.call("preparePlayer", "good"); p.call("startPlayer", "good")
        val good=ExoPlayer.built.last()
        p.call("extractWaveformData", "bad-extractor"); WaveformExtractor.built.last().stopThrows=true
        p.call("extractWaveformData", "good-extractor"); val extractor=WaveformExtractor.built.last()
        p.onDetachedFromEngine(binding())
        check(good.releases==1 && extractor.stops==1); check(size(p)==0); check(Handler.pending.isEmpty())
        check(recorder(p).releases==1)
    }
    test("shutdown rejects late methods and ignores prior-engine extraction completion") {
        val p=plugin(); val result=p.call("extractWaveformData", "key")
        val old=WaveformExtractor.built.last()
        p.onDetachedFromEngine(binding())
        check(p.call("preparePlayer", "late").errors==1); check(size(p)==0)
        p.onAttachedToEngine(binding()); p.call("extractWaveformData", "key")
        old.extractorCallBack.onProgress(1F)
        check(result.successes==0 && result.errors==0)
        p.onDetachedFromEngine(binding())
    }
    test("reattached engine gets a fresh recorder and cannot reuse prior capture state") {
        val p=plugin(); val old=recorder(p)
        p.onDetachedFromEngine(binding()); check(old.stops==1 && old.releases==1)
        p.onAttachedToEngine(binding()); val fresh=recorder(p)
        check(old !== fresh); check(fresh.stops==0 && fresh.releases==0)
        p.onDetachedFromEngine(binding())
        check(old.stops==1 && old.releases==1); check(fresh.stops==1 && fresh.releases==1)
    }
    println("$passed native lifecycle tests passed; ${failures.size} failed")
    check(failures.isEmpty()) { failures.joinToString() }
}
''',
}

for name, source in sources.items():
    (work / name).write_text(source)
java = work / 'MethodCall.java'
java.write_text('''package io.flutter.plugin.common;
public class MethodCall {
    public final String method; public final Object arguments;
    public MethodCall(String method, Object arguments) { this.method=method; this.arguments=arguments; }
    @SuppressWarnings("unchecked") public <T> T argument(String key) {
        return (T)((java.util.Map<?,?>)arguments).get(key);
    }
}
''')
subprocess.run([str(args.jdk_home / 'bin/javac'), '-d', str(classes), str(java)], check=True)
production = args.source_root / 'packages/audio_waveforms/android/src/main/kotlin/com/simform/audio_waveforms'
stdlib = args.kotlin_lib / 'kotlin-stdlib-2.0.21.jar'
compile_cp = ':'.join(map(str, [classes, stdlib, args.android_jar]))
command = [str(args.jdk_home / 'bin/java'), '-cp', str(args.kotlin_lib / '*'),
           'org.jetbrains.kotlin.cli.jvm.K2JVMCompiler', '-no-stdlib', '-no-reflect', '-nowarn',
           '-classpath', compile_cp, '-d', str(classes)]
command += [str(work / name) for name in sources]
command += [str(production / name) for name in ['AudioPlayer.kt', 'AudioWaveformsPlugin.kt', 'Utils.kt']]
print('Native synthetic compilation tree:', work, flush=True)
subprocess.run(command, check=True)
subprocess.run([str(args.jdk_home / 'bin/java'), '-cp', f'{classes}:{stdlib}', 'MainKt'], check=True)

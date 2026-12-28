package com.simform.audio_waveforms

import android.app.Activity
import android.content.Context
import android.os.Build
import android.util.Log
import androidx.annotation.RequiresApi
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
import io.flutter.plugin.common.MethodChannel.Result
import java.io.File
import java.io.IOException
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale


/** AudioWaveformsPlugin */
class AudioWaveformsPlugin : FlutterPlugin, MethodCallHandler, ActivityAware {
    private lateinit var channel: MethodChannel
    private var activity: Activity? = null
    private lateinit var audioRecorder: AudioRecorder
    private var recorderSettings = RecorderSettings(path = null)
    private lateinit var applicationContext: Context
    private var audioPlayers = mutableMapOf<String, AudioPlayer?>()
    private var extractors = mutableMapOf<String, WaveformExtractor?>()
    private var pluginBinding: ActivityPluginBinding? = null
    private lateinit var record: AudioRecorder
    private var engineAttached = false
    private var engineGeneration = 0

    private val teardownResult = object : Result {
        override fun success(result: Any?) {}
        override fun error(code: String, message: String?, details: Any?) {
            Log.e(Constants.LOG_TAG, "Audio engine cleanup failed ($code): $message")
        }
        override fun notImplemented() {}
    }

    override fun onAttachedToEngine(flutterPluginBinding: FlutterPlugin.FlutterPluginBinding) {
        engineGeneration++
        channel = MethodChannel(flutterPluginBinding.binaryMessenger, Constants.methodChannelName)
        audioRecorder = AudioRecorder()
        record = AudioRecorder()
        applicationContext = flutterPluginBinding.applicationContext
        engineAttached = true
        channel.setMethodCallHandler(this)
    }

    @RequiresApi(Build.VERSION_CODES.N)
    override fun onMethodCall(call: MethodCall, result: Result) {
        if (!engineAttached) {
            result.error(Constants.LOG_TAG, "Audio engine is detached", null)
            return
        }
        when (call.method) {
            Constants.initRecorder -> {
                val arguments = call.arguments
                if (arguments is Map<*, *>) {
                    recorderSettings = RecorderSettings.fromJson(arguments)
                    checkPathAndInitialiseRecorder(result, recorderSettings)
                } else {
                    result.error(
                        Constants.LOG_TAG, "Failed to initialise Recorder", "Invalid Arguments"
                    )
                }
            }

            Constants.startRecording -> record.start(result)

            Constants.stopRecording -> {
                record.stop(result)
            }

            Constants.pauseRecording -> record.pause(result)

            Constants.resumeRecording -> record.resume(result)
            Constants.checkPermission -> audioRecorder.checkPermission(
                result, activity, result::success
            )

            Constants.preparePlayer -> {
                val audioPath = call.argument(Constants.path) as String?
                val volume = call.argument(Constants.volume) as Double?
                val key = call.argument(Constants.playerKey) as String?
                val frequency = call.argument(Constants.updateFrequency) as Int?
                if (key != null) {
                    initPlayer(key)
                    audioPlayers[key]?.preparePlayer(
                        result,
                        audioPath,
                        volume?.toFloat(),
                        frequency?.toLong(),
                    )
                } else {
                    result.error(Constants.LOG_TAG, "Player key can't be null", "")
                }

            }

            Constants.startPlayer -> {
                val key = call.argument(Constants.playerKey) as String?
                if (key != null) {
                    audioPlayers[key]?.start(result)
                } else {
                    result.error(Constants.LOG_TAG, "Player key can't be null", "")
                }
            }

            Constants.stopPlayer -> {
                val key = call.argument(Constants.playerKey) as String?
                if (key != null) {
                    try {
                        audioPlayers[key]?.stop()
                        result.success(true)
                    } catch (e: Exception) {
                        result.error(Constants.LOG_TAG, "Failed to stop player", e.message)
                    }
                } else {
                    result.error(Constants.LOG_TAG, "Player key can't be null", "")
                }
            }

            Constants.pausePlayer -> {
                val key = call.argument(Constants.playerKey) as String?
                if (key != null) {
                    try {
                        audioPlayers[key]?.pause()
                        result.success(true)
                    } catch (e: Exception) {
                        result.error(Constants.LOG_TAG, "Failed to pause player", e.message)
                    }
                } else {
                    result.error(Constants.LOG_TAG, "Player key can't be null", "")
                }
            }

            Constants.releasePlayer -> {
                val key = call.argument(Constants.playerKey) as String?
                if (key == null) {
                    result.error(Constants.LOG_TAG, "Player key can't be null", "")
                } else {
                    val player = audioPlayers.remove(key)
                    if (player == null) result.success(true) else player.release(result)
                }
            }

            Constants.seekTo -> {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    val progress = call.argument(Constants.progress) as Int?
                    val key = call.argument(Constants.playerKey) as String?
                    if (key != null) {
                        audioPlayers[key]?.seekToPosition(result, progress?.toLong())
                    } else {
                        result.error(Constants.LOG_TAG, "Player key can't be null", "")
                    }
                } else {
                    Log.e(
                        Constants.LOG_TAG,
                        "Minimum android O is required for seekTo function to works"
                    )
                }
            }

            Constants.setVolume -> {
                val volume = call.argument(Constants.volume) as Double?
                val key = call.argument(Constants.playerKey) as String?
                if (key != null) {
                    audioPlayers[key]?.setVolume(volume?.toFloat(), result)
                } else {
                    result.error(Constants.LOG_TAG, "Player key can't be null", "")
                }
            }

            Constants.setRate -> {
                val rate = call.argument(Constants.rate) as Double?
                val key = call.argument(Constants.playerKey) as String?
                if (key != null) {
                    audioPlayers[key]?.setRate(rate?.toFloat(), result)
                } else {
                    result.error(Constants.LOG_TAG, "Player key can't be null", "")
                }
            }

            Constants.getDuration -> {
                val type =
                    if ((call.argument(Constants.durationType) as Int?) == 0) DurationType.Current else DurationType.Max
                val key = call.argument(Constants.playerKey) as String?
                if (key != null) {
                    audioPlayers[key]?.getDuration(result, type)
                } else {
                    result.error(Constants.LOG_TAG, "Player key can't be null", "")
                }
            }

            Constants.extractWaveformData -> {
                val key = call.argument(Constants.playerKey) as String?
                val path = call.argument(Constants.path) as String?
                val noOfSample = call.argument(Constants.noOfSamples) as Int?
                if (key != null) {
                    createOrUpdateExtractor(
                        playerKey = key,
                        result = result,
                        path = path,
                        noOfSamples = noOfSample ?: 100,
                    )
                } else {
                    result.error(Constants.LOG_TAG, "Waveform key can't be null", "")
                }
            }

            Constants.STOP_EXTRACTION -> {
                val key = call.argument(Constants.playerKey) as String?
                key?.let {
                    extractors[it]?.stop()
                    result.success(true)
                } ?: result.error(Constants.LOG_TAG, "Waveform key can't be null", "")
            }

            Constants.stopAllPlayers -> {
                stopAllPlayer(result)
            }

            Constants.finishMode -> {
                val releaseType = call.argument<Int?>(Constants.finishType)
                val key = call.argument<String?>(Constants.playerKey)
                key?.let {
                    audioPlayers[it]?.setFinishMode(result, releaseType)
                }
            }

            Constants.pauseAllPlayers -> {
                pauseAllPlayer(result)
            }

            else -> result.notImplemented()
        }
    }

    @RequiresApi(Build.VERSION_CODES.M)
    private fun checkPathAndInitialiseRecorder(
        result: Result, recorderSettings: RecorderSettings
    ) {
        if (recorderSettings.path == null) {
            val outputDir = activity?.cacheDir
            val outputFile: File?
            val dateTimeInstance = SimpleDateFormat(Constants.fileNameFormat, Locale.US)
            val currentDate = dateTimeInstance.format(Date())
            try {
                outputFile = File.createTempFile(currentDate, ".m4a", outputDir)
                recorderSettings.path = outputFile.path
            } catch (e: IOException) {
                result.error(Constants.LOG_TAG, "Failed to create file", e.message)
                return
            }
        }
        record.initRecorder(recorderSettings, channel, result)
    }

    private fun initPlayer(playerKey: String) {
        if (!audioPlayers.containsKey(playerKey)) {
            val newPlayer = AudioPlayer(
                context = applicationContext,
                channel = channel,
                playerKey = playerKey,
            )
            audioPlayers[playerKey] = newPlayer
        }
        return
    }

    private fun createOrUpdateExtractor(
        playerKey: String,
        noOfSamples: Int,
        path: String?,
        result: Result,
    ) {
        if (path == null) {
            result.error(Constants.LOG_TAG, "Path can't be null", "")
            return
        }
        val generation = engineGeneration
        extractors[playerKey]?.stop()
        extractors[playerKey] = WaveformExtractor(
            context = applicationContext,
            methodChannel = channel,
            expectedPoints = noOfSamples,
            key = playerKey,
            path = path,
            result = result,
            extractorCallBack = object : ExtractorCallBack {
                override fun onProgress(value: Float) {
                    if (value == 1.0F && engineAttached && generation == engineGeneration) {
                        result.success(extractors[playerKey]?.sampleData)
                    }
                }

            })
        extractors[playerKey]?.startDecode()
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        if (!engineAttached) return
        engineAttached = false
        engineGeneration++
        detachActivity()

        val players = audioPlayers.values.filterNotNull().toList()
        audioPlayers.clear()
        for (player in players) {
            try {
                player.release(teardownResult)
            } catch (error: Exception) {
                Log.e(Constants.LOG_TAG, "Failed to release audio player: ${error.message}")
            }
        }
        val pendingExtractors = extractors.values.filterNotNull().toList()
        extractors.clear()
        for (extractor in pendingExtractors) {
            try {
                extractor.stop()
            } catch (error: Exception) {
                Log.e(Constants.LOG_TAG, "Failed to stop waveform extractor: ${error.message}")
            }
        }
        try {
            record.stop(teardownResult)
        } catch (error: Exception) {
            Log.e(Constants.LOG_TAG, "Failed to stop audio recording: ${error.message}")
        } finally {
            try {
                record.release()
            } finally {
                channel.setMethodCallHandler(null)
            }
        }
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        detachActivity()
        activity = binding.activity
        pluginBinding = binding
        pluginBinding!!.addRequestPermissionsResultListener(this.audioRecorder)

    }

    override fun onDetachedFromActivityForConfigChanges() {
        detachActivity()
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        onAttachedToActivity(binding)
    }

    override fun onDetachedFromActivity() {
        // Media uses the engine's application context and remains addressable
        // until explicit release or engine shutdown, including headless periods.
        detachActivity()
    }

    private fun detachActivity() {
        pluginBinding?.removeRequestPermissionsResultListener(audioRecorder)
        pluginBinding = null
        activity = null
    }

    private fun stopAllPlayer(result: Result) {
        try {
            for ((key, _) in audioPlayers) {
                audioPlayers[key]?.stop()
                audioPlayers[key] = null
            }
            result.success(true)
        } catch (e: Exception) {
            result.error(Constants.LOG_TAG, "Failed to stop players", e.message)
        }
    }

    private fun pauseAllPlayer(result: Result) {
        try {
            for ((key, _) in audioPlayers) {
                audioPlayers[key]?.pause()
            }
            result.success(true)
        } catch (e: Exception) {
            result.error(Constants.LOG_TAG, "Failed to pause players", e.message)
        }
    }
}

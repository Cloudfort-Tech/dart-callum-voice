package ir.cloudfort.callum.voice

import androidx.annotation.NonNull
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
import io.flutter.plugin.common.MethodChannel.Result

class CallumVoicePlugin: FlutterPlugin, MethodCallHandler {
    private lateinit var channel: MethodChannel

    override fun onAttachedToEngine(@NonNull flutterPluginBinding: FlutterPlugin.FlutterPluginBinding) {
        channel = MethodChannel(flutterPluginBinding.binaryMessenger, "callum_voice")
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(@NonNull call: MethodCall, @NonNull result: Result) {
        when (call.method) {
            "getPlatformVersion" -> {
                result.success("Android ${android.os.Build.VERSION.RELEASE}")
            }
            "startAudioCapture" -> {
                // TODO: Implement audio capture using Android AudioRecord
                result.success(null)
            }
            "stopAudioCapture" -> {
                // TODO: Stop audio capture
                result.success(null)
            }
            "startAudioPlayback" -> {
                // TODO: Implement audio playback using Android AudioTrack
                result.success(null)
            }
            "stopAudioPlayback" -> {
                // TODO: Stop audio playback
                result.success(null)
            }
            "setSpeakerphoneOn" -> {
                val on = call.argument<Boolean>("on") ?: false
                // TODO: Implement speaker routing
                result.success(null)
            }
            else -> {
                result.notImplemented()
            }
        }
    }

    override fun onDetachedFromEngine(@NonNull binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
    }
}

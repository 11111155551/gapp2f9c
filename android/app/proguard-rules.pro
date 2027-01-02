-keep class com.google_mlkit_translation.** { *; }
-keep class com.google_mlkit_commons.** { *; }
-keep class com.google.mlkit.** { *; }
-keep class com.google.android.gms.internal.mlkit_translate.** { *; }
-keep class com.google.android.gms.internal.mlkit_common.** { *; }

# 2.1.2 R8 保守保留：Flutter 引擎按名加载插件注册表与嵌入层，
# 自有原生代码（ExoPlayer 桥/前台任务/文件选择）走反射与 JNI。
-keep class io.flutter.plugins.GeneratedPluginRegistrant { *; }
-keep class com.guoapp.** { *; }
-keep class com.arthenica.ffmpegkit.** { *; }
-dontwarn io.flutter.**

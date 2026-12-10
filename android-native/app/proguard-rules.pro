# Keep WebView JS bridge methods for DeepSeek one-click migration
-keepclassmembers class * {
    @android.webkit.JavascriptInterface <methods>;
}
-keep class com.rankchord.nuwa.nativeapp.platform.MigrationWebViewActivity$MigrationJsBridge { *; }
-keep class com.rankchord.nuwa.nativeapp.service.LegacyWebViewMigrator$LegacyJsBridge { *; }
-keep class com.rankchord.nuwa.nativeapp.platform.PlatformAuthActivity { *; }
-keep class com.rankchord.nuwa.nativeapp.platform.MigrationWebViewActivity { *; }
-keep class com.rankchord.nuwa.nativeapp.platform.StreamKeepAliveService { *; }

# Guard androidx.collection ScatterMap / Compose Semantics from R8 full-mode misoptimization
# (prevents ArrayIndexOutOfBoundsException in ScatterMap.get during AccessibilityNodeProvider traversal)
-keep class androidx.collection.** { *; }
-keep class androidx.compose.ui.semantics.** { *; }

# Keep OkHttp / Okio / Conscrypt optional warnings quiet
-dontwarn okhttp3.**
-dontwarn okio.**
-dontwarn javax.annotation.**
-dontwarn org.conscrypt.**
-dontwarn org.bouncycastle.**
-dontwarn org.openjsse.**

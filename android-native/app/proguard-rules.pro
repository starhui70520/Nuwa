# Keep WebView JS bridge methods for DeepSeek one-click migration
-keepclassmembers class * {
    @android.webkit.JavascriptInterface <methods>;
}
-keep class com.rankchord.nuwa.nativeapp.platform.MigrationWebViewActivity$MigrationJsBridge { *; }
-keep class com.rankchord.nuwa.nativeapp.service.LegacyWebViewMigrator$LegacyJsBridge { *; }
-keep class com.rankchord.nuwa.nativeapp.platform.PlatformAuthActivity { *; }
-keep class com.rankchord.nuwa.nativeapp.platform.MigrationWebViewActivity { *; }
-keep class com.rankchord.nuwa.nativeapp.platform.StreamKeepAliveService { *; }

# Guard androidx.collection ScatterMap / Compose Semantics & Runtime Changelist from R8 full-mode misoptimization
# (prevents ArrayIndexOutOfBoundsException / NPE in ScatterMap.get and Operations.executeAndFlushAllPendingOperations)
-keep class androidx.collection.** { *; }
-keep class androidx.compose.ui.semantics.** { *; }
-keep class androidx.compose.runtime.changelist.** { *; }
-keep class androidx.compose.runtime.SlotTable { *; }
-keep class androidx.compose.runtime.SlotWriter { *; }
-keep class androidx.compose.runtime.SlotReader { *; }

# Keep OkHttp / Okio / Conscrypt optional warnings quiet
-dontwarn okhttp3.**
-dontwarn okio.**
-dontwarn javax.annotation.**
-dontwarn org.conscrypt.**
-dontwarn org.bouncycastle.**
-dontwarn org.openjsse.**

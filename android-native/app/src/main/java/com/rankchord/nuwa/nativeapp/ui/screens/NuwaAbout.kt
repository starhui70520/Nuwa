package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.MenuBook
import androidx.compose.material.icons.outlined.History
import androidx.compose.material.icons.outlined.PrivacyTip
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.rankchord.nuwa.nativeapp.BuildConfig
import com.rankchord.nuwa.nativeapp.i18n.L10n
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.NuwaDefaults
import com.rankchord.nuwa.nativeapp.ui.components.ClassicWebViewIcons
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaTactileClickable

internal data class AboutLayout(
    val split: Boolean,
    val profileSize: Int,
    val wordmarkWidth: Int,
    val rowHeight: Int,
    val groupGap: Int,
    val sectionGap: Int,
    val grid: Boolean = false,
)

// Work with the actual app window, including split screen. Row heights are
// minimums: long translations can wrap and the settings sheet owns scrolling.
internal fun aboutLayout(widthDp: Float, heightDp: Float, fontScale: Float): AboutLayout {
    val split = widthDp > heightDp && widthDp >= 500f + 145f * (fontScale - 1f).coerceAtLeast(0f)
    if (split) {
        return when {
            heightDp < 340f -> AboutLayout(true, 84, 78, 72, 8, 16, grid = true)
            heightDp < 365f -> AboutLayout(true, 96, 88, 48, 8, 16)
            heightDp < 500f -> AboutLayout(true, 124, 106, 54, 12, 28)
            else -> AboutLayout(true, 154, 130, 58, 16, 36)
        }
    }
    return when {
        heightDp < 600f -> AboutLayout(false, 88, 82, 48, 10, 24)
        heightDp < 760f -> AboutLayout(false, 116, 102, 54, 12, 34)
        else -> AboutLayout(false, 150, 126, 58, 16, 48)
    }
}

@Composable
internal fun NuwaAboutPage(
    layout: AboutLayout,
    locale: AppLocale,
    checking: Boolean,
    onCheckUpdate: () -> Unit,
    onChangelog: () -> Unit,
    onOpenUrl: (String) -> Unit,
) {
    val actions = listOf(
        AboutLink(
            title = L10n.t(if (checking) "checkingUpdate" else "checkUpdate", locale),
            icon = ClassicWebViewIcons.DownloadOutline16,
            busy = checking,
            onClick = onCheckUpdate,
        ),
        AboutLink(L10n.t("releaseNotes", locale), Icons.Outlined.History, onClick = onChangelog),
        AboutLink(L10n.t("docs", locale), Icons.AutoMirrored.Outlined.MenuBook, external = true) {
            onOpenUrl(NuwaDefaults.API_DOCS_URL)
        },
        AboutLink(L10n.t("privacyPolicy", locale), Icons.Outlined.PrivacyTip, external = true) {
            onOpenUrl(NuwaDefaults.PRIVACY_POLICY_URL)
        },
    )
    val links: @Composable () -> Unit = {
        val gap = Arrangement.spacedBy(layout.groupGap.dp)
        Column(verticalArrangement = gap) {
            for (pair in actions.chunked(2)) {
                if (layout.grid) {
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = gap) {
                        for (link in pair) {
                            Box(Modifier.weight(1f)) { SettingsGroupCard { AboutAction(link, layout) } }
                        }
                    }
                } else {
                    SettingsGroupCard {
                        for ((index, link) in pair.withIndex()) {
                            if (index > 0) SettingsRowDivider()
                            AboutAction(link, layout)
                        }
                    }
                }
            }
        }
    }

    if (layout.split) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(layout.sectionGap.dp),
        ) {
            val brandWeight = if (layout.grid) .35f else .40f
            AboutIdentity(layout, locale, Modifier.weight(brandWeight))
            Box(Modifier.weight(1f - brandWeight), contentAlignment = Alignment.Center) { links() }
        }
    } else {
        Column(
            modifier = Modifier.fillMaxWidth(),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            AboutIdentity(layout, locale)
            Spacer(Modifier.height(layout.sectionGap.dp))
            Box(Modifier.widthIn(max = 472.dp)) { links() }
        }
    }
}

@Composable
private fun AboutIdentity(layout: AboutLayout, locale: AppLocale, modifier: Modifier = Modifier) {
    val palette = LocalNuwaPalette.current
    val version = "v${BuildConfig.VERSION_NAME} (${BuildConfig.VERSION_CODE})"
    val versionLabel = L10n.t("version", locale)
    Column(
        modifier = modifier,
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Canvas(Modifier.size(layout.profileSize.dp)) {
            drawWelcomeProfile(center, size.minDimension)
        }
        Spacer(Modifier.height(if (layout.profileSize < 100) 3.dp else 7.dp))
        LumenWordmark(width = layout.wordmarkWidth.dp)
        Spacer(Modifier.height(if (layout.profileSize < 100) 9.dp else 13.dp))
        Text(
            text = version,
            modifier = Modifier.semantics { contentDescription = "$versionLabel $version" },
            color = palette.labelSecondary,
            fontSize = 13.sp,
            lineHeight = 18.sp,
            letterSpacing = .25.sp,
            textAlign = TextAlign.Center,
        )
    }
}

private data class AboutLink(
    val title: String,
    val icon: ImageVector,
    val external: Boolean = false,
    val busy: Boolean = false,
    val onClick: () -> Unit,
)

@Composable
private fun AboutAction(link: AboutLink, layout: AboutLayout) {
    val palette = LocalNuwaPalette.current
    val ink = SettingsIconInk
    val target = Modifier.fillMaxWidth().heightIn(min = layout.rowHeight.dp)
        .nuwaTactileClickable(enabled = !link.busy, pressedScale = .985f, role = Role.Button, onClick = link.onClick)
    if (layout.grid) {
        Box(target, contentAlignment = Alignment.Center) {
            Column(
                Modifier.padding(horizontal = 7.dp, vertical = 6.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(5.dp),
            ) {
                if (link.busy) CircularProgressIndicator(Modifier.size(20.dp), color = ink, strokeWidth = 1.5.dp)
                else Icon(link.icon, null, Modifier.size(20.dp), tint = ink)
                Text(link.title, color = palette.labelPrimary, fontSize = 13.5.sp, lineHeight = 18.sp, textAlign = TextAlign.Center)
            }
            if (link.external) {
                Icon(
                    ClassicWebViewIcons.RightUpOutline14, null,
                    Modifier.align(Alignment.TopEnd).padding(9.dp).size(12.dp), tint = palette.labelTertiary,
                )
            }
        }
        return
    }
    SettingsLine(link.icon, link.title, modifier = target, minHeight = layout.rowHeight.dp) {
        if (link.busy) {
            CircularProgressIndicator(Modifier.size(16.dp), color = ink, strokeWidth = 1.5.dp)
        } else {
            Icon(
                if (link.external) ClassicWebViewIcons.RightUpOutline14 else ClassicWebViewIcons.ChevronRightOutline14,
                contentDescription = null,
                modifier = Modifier.size(14.dp),
                tint = palette.labelTertiary,
            )
        }
    }
}

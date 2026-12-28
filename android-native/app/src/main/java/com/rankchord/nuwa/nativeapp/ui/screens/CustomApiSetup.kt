package com.rankchord.nuwa.nativeapp.ui.screens

import android.content.ClipboardManager
import androidx.compose.animation.animateColorAsState
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.relocation.BringIntoViewRequester
import androidx.compose.foundation.relocation.bringIntoViewRequester
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.automirrored.outlined.HelpOutline
import androidx.compose.material.icons.outlined.Visibility
import androidx.compose.material.icons.outlined.VisibilityOff
import androidx.compose.material.icons.rounded.Cancel
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.password
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import com.rankchord.nuwa.nativeapp.R
import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import kotlinx.coroutines.delay

@Composable
internal fun CustomApiSetup(
    en: Boolean,
    onBack: () -> Unit,
    onHelp: () -> Unit,
    onPrivacy: () -> Unit,
    onVerify: suspend (ApiProtocol, String, String, String) -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val scope = rememberCoroutineScope()
    val draft = remember { CustomApiDraft() }
    val focus = LocalFocusManager.current
    val modelFocus = remember { FocusRequester() }
    val keyFocus = remember { FocusRequester() }
    val config = LocalConfiguration.current
    val context = LocalContext.current
    var pasteFailed by remember { mutableStateOf(false) }
    val scroll = rememberScrollState()
    DisposableEffect(draft) { onDispose { draft.discard() } }

    BoxWithConstraints(
        Modifier.fillMaxSize().background(palette.bgBase).statusBarsPadding()
            .displayCutoutPadding().navigationBarsPadding().imePadding(),
    ) {
        // The IME changes usable height. Keep field slots and their focus stable while it animates.
        val wide = maxWidth >= 600.dp && config.screenWidthDp > config.screenHeightDp
        val compact = config.screenHeightDp < 750 || LocalDensity.current.fontScale > 1.19f
        val keyboardOpen = WindowInsets.ime.getBottom(LocalDensity.current) > 0
        val tight = keyboardOpen || config.screenHeightDp < (if (wide) 380 else 686)
        val shortBar = wide || tight
        val margin = if (wide) 30.dp else if (maxWidth < 375.dp) 20.dp else 24.dp
        val pageWidth = if (wide) 880.dp else 468.dp
        val area = maxHeight
        val wideKeyboard = if (wide && keyboardOpen) area else null
        val barHeight = if (tight) 48.dp else if (wide) 52.dp else 56.dp
        val message = when {
            draft.error != null -> draft.error
            pasteFailed -> if (en) "No text to paste." else "剪贴板中没有可粘贴的文字"
            draft.keyCleared && !tight -> if (en) "The service changed. Enter the key for this address." else "服务地址已更换，请重新填写密钥"
            else -> null
        }
        Column(
            Modifier.align(Alignment.TopCenter).widthIn(max = pageWidth).fillMaxWidth()
                .verticalScroll(scroll).heightIn(min = area),
        ) {
            Row(
                Modifier.fillMaxWidth().padding(horizontal = margin - 12.dp).heightIn(min = barHeight),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                Box(Modifier.size(48.dp).clip(CircleShape).clickable(role = Role.Button, onClick = onBack),
                    contentAlignment = Alignment.Center) {
                    Icon(Icons.AutoMirrored.Rounded.ArrowBack, if (en) "Back" else "返回",
                        Modifier.size(24.dp), tint = palette.labelPrimary)
                }
                if (shortBar) ApiTitle(en, inline = true, small = true)
                else LumenWordmark(width = 57.dp)
                Box(Modifier.size(48.dp).clip(CircleShape).clickable(role = Role.Button, onClick = onHelp),
                    contentAlignment = Alignment.Center) {
                    Icon(Icons.AutoMirrored.Outlined.HelpOutline, if (en) "Help" else "帮助",
                        Modifier.size(22.dp), tint = palette.labelSecondary)
                }
            }
            Column(
                Modifier.fillMaxWidth().heightIn(min = (area - barHeight).coerceAtLeast(0.dp))
                    .padding(horizontal = margin),
                verticalArrangement = Arrangement.Center,
                horizontalAlignment = Alignment.CenterHorizontally,
            ) {
                if (!shortBar) {
                    Spacer(Modifier.height(if (compact) 12.dp else 22.dp))
                    ApiTitle(en, inline = compact, small = false)
                    Spacer(Modifier.height(if (compact) 21.dp else 33.dp))
                } else Spacer(Modifier.height(if (tight && wide) 2.dp else 8.dp))
                val gap = when {
                    tight && wide -> 9.dp
                    tight -> 12.dp
                    wide -> 15.dp
                    compact -> 16.dp
                    else -> 22.dp
                }
                ApiInputs(wide, gap) {
                    ApiProtocols(en, draft.protocol, tight) {
                        focus.clearFocus()
                        pasteFailed = false
                        draft.choose(it)
                    }
                    ApiInput(
                        label = if (en) "Base URL" else "服务地址", value = draft.provider.baseUrl,
                        placeholder = "https://…", keyboard = KeyboardType.Uri, en = en,
                        onValueChange = { pasteFailed = false; draft.editAddress(it) },
                        next = modelFocus, tight = tight, wideKeyboard = wideKeyboard,
                    )
                    ApiInput(
                        label = if (en) "Model" else "模型名称", value = draft.provider.model,
                        placeholder = if (en) "Enter the model ID" else "填写模型 ID", en = en,
                        onValueChange = draft::editModel, requester = modelFocus, next = keyFocus, tight = tight,
                    )
                    ApiInput(
                        label = if (en) "API key" else "API 密钥", value = draft.key,
                        placeholder = when {
                            tight && draft.keyCleared -> if (en) "Re-enter API key" else "地址已更换，请重填"
                            en -> "Enter your API key"
                            else -> "输入 API Key"
                        },
                        onValueChange = { pasteFailed = false; draft.editKey(it) },
                        keyboard = KeyboardType.Password, en = en, requester = keyFocus, tight = tight,
                        wideKeyboard = wideKeyboard,
                        onPaste = {
                            val text = runCatching {
                                context.getSystemService(ClipboardManager::class.java)?.primaryClip
                                    ?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.text?.toString()?.trim()
                            }.getOrNull()
                            pasteFailed = text.isNullOrBlank()
                            if (!text.isNullOrBlank()) draft.editKey(text)
                        },
                    )
                }
                if (message != null) {
                    val notice = remember { BringIntoViewRequester() }
                    LaunchedEffect(message) { if (!keyboardOpen) notice.bringIntoView() }
                    Text(message, Modifier.fillMaxWidth().padding(top = 10.dp)
                        .bringIntoViewRequester(notice).semantics { liveRegion = LiveRegionMode.Polite },
                        color = if (draft.error == null) palette.labelSecondary else palette.error,
                        fontSize = 13.sp, lineHeight = 19.sp)
                }
                Spacer(Modifier.height(when {
                    wideKeyboard != null -> 6.dp
                    tight && wide -> 10.dp
                    tight -> 17.dp
                    wide -> 21.dp
                    compact -> 24.dp
                    else -> 32.dp
                }))
                val action: @Composable () -> Unit = {
                    PrimaryCapsuleButton(
                        label = if (draft.busy) { if (en) "Verifying…" else "正在验证…" }
                            else { if (en) "Verify and continue" else "验证并继续" },
                        enabled = draft.ready, loading = draft.busy,
                    ) {
                        focus.clearFocus()
                        draft.submit(scope, onVerify)
                    }
                }
                if (wide) {
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(28.dp),
                        verticalAlignment = Alignment.CenterVertically) {
                        Box(Modifier.weight(1f), contentAlignment = Alignment.CenterStart) {
                            ApiPrivacy(en, onPrivacy)
                        }
                        Box(Modifier.weight(1f)) { action() }
                    }
                } else {
                    action()
                    Spacer(Modifier.height(if (tight) 5.dp else 10.dp))
                    ApiPrivacy(en, onPrivacy)
                }
                Spacer(Modifier.height(if (wideKeyboard != null) 3.dp else if (tight) 5.dp else if (wide || compact) 14.dp else 24.dp))
            }
        }
    }
}

@Composable
private fun ApiTitle(en: Boolean, inline: Boolean, small: Boolean) {
    val icon: @Composable () -> Unit = {
        Image(painterResource(R.drawable.nuwa_api_link), null,
            Modifier.size(if (small) 26.dp else if (inline) 35.dp else 54.dp))
    }
    val title: @Composable () -> Unit = {
        Text(if (en) "Custom API" else "自定义 API", Modifier.semantics { heading() },
            fontSize = if (small) 18.sp else 24.sp, fontWeight = FontWeight.SemiBold,
            color = LocalNuwaPalette.current.labelPrimary)
    }
    if (inline) Row(horizontalArrangement = Arrangement.spacedBy(9.dp), verticalAlignment = Alignment.CenterVertically) {
        icon()
        title()
    } else Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(9.dp)) {
        icon()
        title()
    }
}

/** Same four composition slots in both orientations. Keyboard traversal stays in reading order. */
@Composable
private fun ApiInputs(wide: Boolean, gap: Dp, content: @Composable () -> Unit) {
    Layout(modifier = Modifier.fillMaxWidth(), content = content) { children, constraints ->
        val gutter = if (wide) 28.dp.roundToPx() else 0
        val width = (constraints.maxWidth - gutter) / if (wide) 2 else 1
        val cells = children.map { it.measure(Constraints.fixedWidth(width)) }
        val rows = if (wide) 2 else cells.size
        val heights = IntArray(rows)
        cells.forEachIndexed { index, cell -> heights[index % rows] = maxOf(heights[index % rows], cell.height) }
        val spacing = gap.roundToPx()
        layout(constraints.maxWidth, heights.sum() + spacing * (rows - 1)) {
            cells.forEachIndexed { index, cell ->
                val row = index % rows
                val y = (0 until row).sumOf { heights[it] + spacing }
                cell.placeRelative((index / rows) * (width + gutter), y)
            }
        }
    }
}

@Composable
private fun ApiLabel(text: String, short: Boolean = false) {
    Text(text, Modifier.padding(start = 2.dp), fontSize = if (short) 13.sp else 14.sp,
        lineHeight = if (short) 16.sp else 20.sp,
        fontWeight = FontWeight.Medium, color = LocalNuwaPalette.current.labelPrimary)
}

@Composable
private fun ApiProtocols(en: Boolean, active: ApiProtocol, tight: Boolean, onPick: (ApiProtocol) -> Unit) {
    val palette = LocalNuwaPalette.current
    val selectedFill = if (palette.isDark) Color(0xFF2B4267) else palette.cardBg
    val selectedText = if (palette.isDark) Color(0xFFD7E7FF) else palette.brandText
    Column(verticalArrangement = Arrangement.spacedBy(if (tight) 5.dp else 8.dp)) {
        ApiLabel(if (en) "API format" else "接口协议")
        Row(Modifier.fillMaxWidth().selectableGroup().clip(RoundedCornerShape(15.dp))
            .background(if (palette.isDark) palette.controlFill else Color(0xFFF0F3F8)).padding(if (tight) 3.dp else 4.dp),
            verticalAlignment = Alignment.CenterVertically) {
            for (protocol in ApiProtocol.entries) {
                val selected = active == protocol
                val segment = RoundedCornerShape(11.dp)
                val label = when (protocol) {
                    ApiProtocol.OPENAI -> "OpenAI"
                    ApiProtocol.ANTHROPIC -> "Anthropic"
                    ApiProtocol.GEMINI -> "Gemini"
                }
                BoxWithConstraints(
                    Modifier.weight(1f).heightIn(min = if (tight) 42.dp else 44.dp)
                        .then(if (selected) Modifier.shadow(1.5.dp, segment).background(selectedFill, segment) else Modifier)
                        .clip(segment).selectable(selected, role = Role.Tab) { if (!selected) onPick(protocol) },
                    contentAlignment = Alignment.Center,
                ) {
                    val size = with(LocalDensity.current) { ((maxWidth - 6.dp) / 5.1f).toSp().value.coerceAtMost(14f).sp }
                    Text(label, fontSize = size, lineHeight = 19.sp, maxLines = 1,
                        fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Medium,
                        color = if (selected) selectedText else palette.labelSecondary,
                        textAlign = TextAlign.Center)
                }
            }
        }
    }
}

@Composable
private fun ApiInput(
    label: String, value: String, placeholder: String, en: Boolean, onValueChange: (String) -> Unit,
    tight: Boolean, wideKeyboard: Dp? = null,
    keyboard: KeyboardType = KeyboardType.Text, requester: FocusRequester = remember { FocusRequester() },
    next: FocusRequester? = null, onPaste: (() -> Unit)? = null,
) {
    val palette = LocalNuwaPalette.current
    val focus = LocalFocusManager.current
    val secret = keyboard == KeyboardType.Password
    var focused by remember { mutableStateOf(false) }
    var reveal by remember(LocalConfiguration.current.orientation) { mutableStateOf(false) }
    val shape = RoundedCornerShape(14.dp)
    val height = if (wideKeyboard != null) 44.dp else if (tight) 48.dp else 52.dp
    val border by animateColorAsState(if (focused) palette.brand else palette.controlBorder, label = "API focus")
    val anchor = remember { BringIntoViewRequester() }
    val density = LocalDensity.current
    val ime = WindowInsets.ime.getBottom(density)
    var fieldSize by remember { mutableStateOf(IntSize.Zero) }
    LaunchedEffect(focused, ime, fieldSize, wideKeyboard) {
        if (focused && ime > 0) {
            delay(75)
            // With a landscape IME, frame the second row and the action together if they fit.
            val clearance = with(density) {
                val actionHeight = (6.dp + 50.dp + 3.dp).roundToPx().toFloat()
                when {
                    wideKeyboard == null -> 12.dp.toPx()
                    fieldSize.height + actionHeight <= wideKeyboard.toPx() -> actionHeight
                    else -> 6.dp.toPx()
                }
            }
            anchor.bringIntoView(Rect(0f, 0f, fieldSize.width.toFloat(), fieldSize.height + clearance))
        }
    }
    if (secret) {
        LifecycleEventEffect(Lifecycle.Event.ON_PAUSE) { reveal = false }
        LaunchedEffect(value.isEmpty()) { if (value.isEmpty()) reveal = false }
    }
    Column(Modifier.fillMaxWidth().bringIntoViewRequester(anchor).onSizeChanged { fieldSize = it },
        verticalArrangement = Arrangement.spacedBy(if (wideKeyboard != null) 2.dp else if (tight) 5.dp else 8.dp)) {
        ApiLabel(label, short = wideKeyboard != null)
        Row(
            Modifier.fillMaxWidth().heightIn(min = height).clip(shape)
                .background(if (focused) palette.bgBase else if (palette.isDark) palette.controlFill else Color(0xFFF7F9FC))
                .border(if (focused) 1.35.dp else .75.dp, border, shape),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            BasicTextField(
                value = value, onValueChange = onValueChange, singleLine = true,
                textStyle = TextStyle(color = palette.labelPrimary, fontSize = 15.5.sp, lineHeight = 22.sp),
                cursorBrush = SolidColor(palette.brand),
                visualTransformation = if (secret && !reveal) PasswordVisualTransformation() else VisualTransformation.None,
                keyboardOptions = KeyboardOptions(keyboardType = keyboard, autoCorrectEnabled = false,
                    imeAction = if (next == null) ImeAction.Done else ImeAction.Next),
                keyboardActions = KeyboardActions(onNext = { next?.requestFocus() }, onDone = { focus.clearFocus() }),
                modifier = Modifier.weight(1f).focusRequester(requester).onFocusChanged {
                    focused = it.isFocused
                    if (!it.isFocused) reveal = false
                }.semantics { contentDescription = label; if (secret) password() },
                decorationBox = { inner ->
                    Box(Modifier.fillMaxWidth().heightIn(min = height).padding(start = 15.dp, end = 9.dp, top = 10.dp, bottom = 10.dp),
                        contentAlignment = Alignment.CenterStart) {
                        if (value.isEmpty()) Text(placeholder, color = palette.labelTertiary, fontSize = 15.sp,
                            maxLines = 1, overflow = TextOverflow.Ellipsis)
                        inner()
                    }
                },
            )
            when {
                secret && value.isEmpty() && onPaste != null -> Text(
                    if (en) "Paste" else "粘贴",
                    Modifier.padding(end = 4.dp).clip(RoundedCornerShape(10.dp))
                        .clickable(role = Role.Button, onClick = onPaste)
                        .padding(horizontal = 12.dp, vertical = if (wideKeyboard != null) 9.dp else 12.dp),
                    color = palette.brandText, fontSize = 14.sp, fontWeight = FontWeight.Medium,
                )
                secret || (focused && value.isNotEmpty()) -> Box(
                    Modifier.width(48.dp).height(if (wideKeyboard != null) 44.dp else 48.dp)
                        .clip(CircleShape).clickable(role = Role.Button) {
                        if (secret) reveal = !reveal else onValueChange("")
                    },
                    contentAlignment = Alignment.Center,
                ) {
                    val icon = when {
                        !secret -> Icons.Rounded.Cancel
                        reveal -> Icons.Outlined.VisibilityOff
                        else -> Icons.Outlined.Visibility
                    }
                    val description = when {
                        !secret -> if (en) "Clear $label" else "清空$label"
                        reveal -> if (en) "Hide API key" else "隐藏密钥"
                        else -> if (en) "Show API key" else "显示密钥"
                    }
                    Icon(icon, description, Modifier.size(if (secret) 21.dp else 17.dp), tint = palette.labelTertiary)
                }
            }
        }
    }
}

@Composable
private fun ApiPrivacy(en: Boolean, onPrivacy: () -> Unit) {
    val palette = LocalNuwaPalette.current
    Row(verticalAlignment = Alignment.CenterVertically) {
        Text(if (en) "Saved on this device · " else "凭据与对话保存在本机 · ",
            Modifier.weight(1f, fill = false), fontSize = 12.sp, lineHeight = 17.sp, color = palette.labelSecondary)
        Box(Modifier.heightIn(min = 44.dp).clip(RoundedCornerShape(8.dp))
            .clickable(role = Role.Button, onClick = onPrivacy), contentAlignment = Alignment.Center) {
            Text(if (en) "Privacy policy" else "隐私政策", fontSize = 12.sp, color = palette.brandText)
        }
    }
}

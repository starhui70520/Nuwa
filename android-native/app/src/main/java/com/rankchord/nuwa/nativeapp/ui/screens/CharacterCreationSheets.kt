package com.rankchord.nuwa.nativeapp.ui.screens

import com.rankchord.nuwa.nativeapp.service.CharacterCardImportOutcome
import com.rankchord.nuwa.nativeapp.service.DraftPortraits
import android.graphics.BitmapFactory
import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.MenuBook
import androidx.compose.material.icons.rounded.Add
import androidx.compose.material.icons.rounded.AutoAwesome
import androidx.compose.material.icons.rounded.Book
import androidx.compose.material.icons.rounded.Check
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.Delete
import androidx.compose.material.icons.rounded.Download
import androidx.compose.material.icons.rounded.Edit
import androidx.compose.material.icons.rounded.ExpandLess
import androidx.compose.material.icons.rounded.ExpandMore
import androidx.compose.material.icons.rounded.Forum
import androidx.compose.material.icons.rounded.Lock
import androidx.compose.material.icons.rounded.Person
import androidx.compose.material.icons.rounded.PersonAdd
import androidx.compose.material.icons.rounded.PhotoLibrary
import androidx.compose.material.icons.rounded.PlayArrow
import androidx.compose.material.icons.rounded.PushPin
import androidx.compose.material.icons.rounded.Search
import androidx.compose.material.icons.rounded.SupervisorAccount
import androidx.compose.material.icons.rounded.Upload
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.rankchord.nuwa.nativeapp.model.CharacterAvatarPreset
import com.rankchord.nuwa.nativeapp.model.CharacterCallStatus
import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CharacterInvocationRecord
import com.rankchord.nuwa.nativeapp.model.CharacterMemoryEntry
import com.rankchord.nuwa.nativeapp.model.CreationGroup
import com.rankchord.nuwa.nativeapp.model.CreationStudioUiState
import com.rankchord.nuwa.nativeapp.model.KnowledgeRetrievalResult
import com.rankchord.nuwa.nativeapp.model.LoreActivationMode
import com.rankchord.nuwa.nativeapp.model.LoreVisibilityScope
import com.rankchord.nuwa.nativeapp.model.SessionCreationBinding
import com.rankchord.nuwa.nativeapp.model.SessionRoleMode
import com.rankchord.nuwa.nativeapp.model.SessionSummary
import com.rankchord.nuwa.nativeapp.model.WorldbookEntry
import com.rankchord.nuwa.nativeapp.ui.components.NuwaPullDownSheetDialog
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaProvideFontScale
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaGlassSurface
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaPillSurface
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.File
import java.util.UUID

private val avatarBitmapCache = object : LinkedHashMap<String, ImageBitmap>(32, 0.75f, true) {
    override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, ImageBitmap>?): Boolean = size > 48
}

@Composable
private fun NuwaSelectChip(
    label: String,
    selected: Boolean,
    onClick: () -> Unit,
    leadingIcon: ImageVector? = null,
    modifier: Modifier = Modifier,
) {
    val palette = LocalNuwaPalette.current
    val contentColor = if (selected) palette.brandText else palette.labelSecondary
    Row(
        modifier = modifier
            .heightIn(min = 32.dp)
            .nuwaPillSurface(palette = palette, selected = selected, shape = CircleShape)
            .clickable(onClick = onClick)
            .padding(horizontal = 11.dp, vertical = 6.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(5.dp),
    ) {
        if (leadingIcon != null) {
            Icon(
                imageVector = leadingIcon,
                contentDescription = null,
                tint = if (selected) palette.brand else palette.labelTertiary,
                modifier = Modifier.size(14.dp),
            )
        }
        Text(
            text = label,
            fontSize = 12.sp,
            fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Medium,
            color = contentColor,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
        )
    }
}

@Composable
fun CharacterAvatarBadge(
    name: String,
    preset: CharacterAvatarPreset,
    avatarUri: String?,
    size: Dp = 38.dp,
    modifier: Modifier = Modifier,
) {
    val bitmap by produceState<ImageBitmap?>(initialValue = null, key1 = avatarUri) {
        val path = avatarUri?.takeIf { it.isNotBlank() } ?: run {
            value = null
            return@produceState
        }
        val cached = synchronized(avatarBitmapCache) { avatarBitmapCache[path] }
        if (cached != null) {
            value = cached
            return@produceState
        }
        val decoded = withContext(Dispatchers.IO) {
            runCatching {
                val f = File(path)
                if (!f.exists()) return@runCatching null
                val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
                BitmapFactory.decodeFile(f.absolutePath, bounds)
                val maxSide = maxOf(bounds.outWidth, bounds.outHeight)
                var sample = 1
                while (maxSide > 0 && (maxSide / (sample * 2)) >= 256) {
                    sample *= 2
                }
                val opts = BitmapFactory.Options().apply { inSampleSize = sample }
                BitmapFactory.decodeFile(f.absolutePath, opts)?.asImageBitmap()
            }.getOrNull()
        }
        if (decoded != null) {
            synchronized(avatarBitmapCache) { avatarBitmapCache[path] = decoded }
        }
        value = decoded
    }

    val brush = remember(preset) {
        Brush.linearGradient(
            colors = listOf(Color(preset.startColorHex), Color(preset.endColorHex))
        )
    }

    Box(
        modifier = modifier
            .size(size)
            .clip(CircleShape)
            .background(brush, CircleShape)
            .border(0.8.dp, Color.White.copy(alpha = 0.24f), CircleShape),
        contentAlignment = Alignment.Center,
    ) {
        val bmp = bitmap
        if (bmp != null) {
            Image(
                bitmap = bmp,
                contentDescription = name,
                contentScale = ContentScale.Crop,
                modifier = Modifier.matchParentSize(),
            )
        } else {
            val glyph = name.trim().firstOrNull()?.toString() ?: preset.badgeGlyph
            Text(
                text = glyph,
                color = Color.White,
                fontSize = (size.value * 0.42f).sp,
                fontWeight = FontWeight.Bold,
            )
        }
    }
}

// MARK: - 1. Sidebar Drawer Independent "角色与创作" Section

@Composable
fun DrawerCharacterCreationSection(
    studioState: CreationStudioUiState,
    allSummaries: List<SessionSummary>,
    activeSessionId: String?,
    onOpenCharacterHub: (CharacterCard?) -> Unit,
    onCreateCharacter: (String?) -> Unit,
    onStartCharacterChat: (String, String?) -> Unit,
    onOpenCreationGroupSheet: (CreationGroup?) -> Unit,
    onOpenNewInGroupChoice: (CreationGroup) -> Unit,
    onSelectSession: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val palette = LocalNuwaPalette.current
    var sectionExpanded by remember { mutableStateOf(true) }
    var expandedGroupIds by remember { mutableStateOf<Set<String>>(emptySet()) }

    // Auto-expand first group when demo or new group is created
    LaunchedEffect(studioState.creationGroups.size) {
        if (expandedGroupIds.isEmpty() && studioState.creationGroups.isNotEmpty()) {
            expandedGroupIds = setOf(studioState.creationGroups.first().id)
        }
    }

    val cardBg = palette.cardBg
    val borderCol = palette.controlBorder

    Column(
        modifier = modifier
            .fillMaxWidth()
            .padding(top = 2.dp, bottom = 8.dp)
            .clip(RoundedCornerShape(16.dp))
            .background(cardBg)
            .border(0.75.dp, borderCol, RoundedCornerShape(16.dp))
            .padding(horizontal = 11.dp, vertical = 9.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        // Section Header
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween,
        ) {
            Row(
                modifier = Modifier.clickable { sectionExpanded = !sectionExpanded },
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                Icon(
                    imageVector = Icons.Rounded.AutoAwesome,
                    contentDescription = null,
                    tint = palette.brand,
                    modifier = Modifier.size(16.dp),
                )
                Text(
                    text = "角色与创作空间",
                    fontSize = 13.5.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = palette.labelPrimary,
                )
                Icon(
                    imageVector = if (sectionExpanded) Icons.Rounded.ExpandLess else Icons.Rounded.ExpandMore,
                    contentDescription = null,
                    tint = palette.labelTertiary,
                    modifier = Modifier.size(16.dp),
                )
            }

            Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
                SmallDrawerActionPill(
                    label = "角色卡(${studioState.characters.size})",
                    accent = false,
                    onClick = { onOpenCharacterHub(null) },
                )
                SmallDrawerActionPill(
                    label = "+ 创作",
                    accent = true,
                    onClick = { onOpenCreationGroupSheet(null) },
                )
            }
        }

        AnimatedVisibility(
            visible = sectionExpanded,
            enter = fadeIn() + expandVertically(),
            exit = fadeOut() + shrinkVertically(),
        ) {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                if (studioState.characters.isEmpty() && studioState.creationGroups.isEmpty()) {
                    Column(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(12.dp))
                            .background(palette.brand.copy(alpha = if (palette.isDark) 0.14f else 0.08f))
                            .padding(10.dp),
                        verticalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        Text(
                            text = "独立角色卡 + 世界书 + 主会话调度角色接口",
                            fontSize = 12.5.sp,
                            fontWeight = FontWeight.Medium,
                            color = palette.labelPrimary,
                        )
                        Text(
                            text = "完全独立于旧版普通对话，支持本地 FTS4 轻量知识库与角色视角隔离。",
                            fontSize = 11.5.sp,
                            color = palette.labelSecondary,
                            lineHeight = 16.sp,
                        )
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            Box(
                                modifier = Modifier
                                    .clip(CircleShape)
                                    .background(palette.brand)
                                    .clickable { onCreateCharacter(null) }
                                    .padding(horizontal = 12.dp, vertical = 6.dp),
                            ) {
                                Text("+ 新建角色", fontSize = 12.sp, fontWeight = FontWeight.SemiBold, color = Color.White)
                            }
                            Box(
                                modifier = Modifier
                                    .clip(CircleShape)
                                    .border(0.75.dp, palette.controlBorder, CircleShape)
                                    .clickable { onOpenCreationGroupSheet(null) }
                                    .padding(horizontal = 11.dp, vertical = 6.dp),
                            ) {
                                Text("+ 新建项目", fontSize = 12.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary)
                            }
                        }
                    }
                } else {
                    // Horizontal Character Strip
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .horizontalScroll(rememberScrollState()),
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        for (charCard in studioState.characters) {
                            Row(
                                modifier = Modifier
                                    .clip(CircleShape)
                                    .background(if (palette.isDark) Color(0x1FFFFFFF) else Color(0xFFFFFFFF))
                                    .border(0.75.dp, borderCol, CircleShape)
                                    .clickable { onStartCharacterChat(charCard.id, null) }
                                    .padding(start = 4.dp, end = 9.dp, top = 4.dp, bottom = 4.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(6.dp),
                            ) {
                                CharacterAvatarBadge(
                                    name = charCard.name,
                                    preset = charCard.avatarPreset,
                                    avatarUri = charCard.avatarUri,
                                    size = 24.dp,
                                )
                                Text(
                                    text = charCard.name,
                                    fontSize = 12.5.sp,
                                    fontWeight = FontWeight.Medium,
                                    color = palette.labelPrimary,
                                    maxLines = 1,
                                )
                                Icon(
                                    imageVector = Icons.Rounded.Edit,
                                    contentDescription = "编辑角色",
                                    tint = palette.labelTertiary,
                                    modifier = Modifier
                                        .size(13.dp)
                                        .clickable { onOpenCharacterHub(charCard) },
                                )
                            }
                        }
                        Box(
                            modifier = Modifier
                                .clip(CircleShape)
                                .border(0.75.dp, borderCol, CircleShape)
                                .clickable { onCreateCharacter(null) }
                                .padding(horizontal = 10.dp, vertical = 5.dp),
                        ) {
                            Text("+ 角色", fontSize = 12.sp, color = palette.labelSecondary, fontWeight = FontWeight.Medium)
                        }
                    }

                    // Creation Groups ("创作" Session Group Type)
                    val summaryById = remember(allSummaries) { allSummaries.associateBy { it.id } }
                    for (group in studioState.creationGroups) {
                        val isGroupOpen = group.id in expandedGroupIds
                        val loreCount = studioState.worldbookByGroupId[group.id]?.size ?: 0
                        val groupSessions = remember(studioState.bindingsBySessionId, allSummaries, group.id) {
                            studioState.bindingsBySessionId.values
                                .filter { it.groupId == group.id }
                                .mapNotNull { b -> summaryById[b.sessionId]?.let { it to b } }
                                .sortedByDescending { it.first.updatedAt }
                        }

                        Column(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(RoundedCornerShape(12.dp))
                                .background(if (palette.isDark) Color(0x16000000) else Color(0x99FFFFFF))
                                .border(0.75.dp, borderCol, RoundedCornerShape(12.dp))
                                .padding(8.dp),
                            verticalArrangement = Arrangement.spacedBy(6.dp),
                        ) {
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                verticalAlignment = Alignment.CenterVertically,
                            ) {
                                Row(
                                    modifier = Modifier
                                        .weight(1f)
                                        .clickable {
                                            expandedGroupIds = if (isGroupOpen) expandedGroupIds - group.id else expandedGroupIds + group.id
                                        },
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                                ) {
                                    Icon(
                                        imageVector = Icons.AutoMirrored.Rounded.MenuBook,
                                        contentDescription = null,
                                        tint = palette.brand,
                                        modifier = Modifier.size(15.dp),
                                    )
                                    Column(modifier = Modifier.weight(1f)) {
                                        Text(
                                            text = group.name,
                                            fontSize = 13.sp,
                                            fontWeight = FontWeight.SemiBold,
                                            color = palette.labelPrimary,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                        )
                                        Text(
                                            text = "创作分组 · 世界书 $loreCount 条 · 角色 ${group.characterIds.size} 位",
                                            fontSize = 11.sp,
                                            color = palette.labelTertiary,
                                            maxLines = 1,
                                        )
                                    }
                                }
                                SmallDrawerActionPill(
                                    label = "世界书",
                                    accent = false,
                                    onClick = { onOpenCreationGroupSheet(group) },
                                )
                                Spacer(modifier = Modifier.width(4.dp))
                                SmallDrawerActionPill(
                                    label = "+ 新建",
                                    accent = true,
                                    onClick = { onOpenNewInGroupChoice(group) },
                                )
                            }

                            if (isGroupOpen) {
                                if (groupSessions.isEmpty()) {
                                    Text(
                                        text = "点击右上「+ 新建」可选择创建角色对话，或新建可调用角色接口的创作会话。",
                                        fontSize = 11.5.sp,
                                        color = palette.labelTertiary,
                                        lineHeight = 16.sp,
                                        modifier = Modifier.padding(horizontal = 4.dp, vertical = 2.dp),
                                    )
                                } else {
                                    Column(verticalArrangement = Arrangement.spacedBy(3.dp)) {
                                        for ((sum, binding) in groupSessions) {
                                            val isSelected = sum.id == activeSessionId
                                            val roleBadge = if (binding.mode == SessionRoleMode.CHARACTER_CHAT) {
                                                studioState.characterById(binding.characterId)?.name ?: "角色"
                                            } else {
                                                "创作主控"
                                            }
                                            Row(
                                                modifier = Modifier
                                                    .fillMaxWidth()
                                                    .clip(RoundedCornerShape(10.dp))
                                                    .background(
                                                        if (isSelected) palette.brand.copy(alpha = 0.16f)
                                                        else Color.Transparent
                                                    )
                                                    .clickable { onSelectSession(sum.id) }
                                                    .padding(horizontal = 8.dp, vertical = 6.dp),
                                                verticalAlignment = Alignment.CenterVertically,
                                                horizontalArrangement = Arrangement.spacedBy(6.dp),
                                            ) {
                                                Text(
                                                    text = roleBadge,
                                                    fontSize = 10.5.sp,
                                                    fontWeight = FontWeight.SemiBold,
                                                    color = palette.brandText,
                                                    modifier = Modifier
                                                        .clip(RoundedCornerShape(6.dp))
                                                        .background(palette.brand.copy(alpha = 0.13f))
                                                        .padding(horizontal = 5.dp, vertical = 2.dp),
                                                )
                                                Text(
                                                    text = sum.title.ifBlank { "未命名创作会话" },
                                                    fontSize = 13.sp,
                                                    color = palette.labelPrimary,
                                                    fontWeight = if (isSelected) FontWeight.SemiBold else FontWeight.Normal,
                                                    maxLines = 1,
                                                    overflow = TextOverflow.Ellipsis,
                                                    modifier = Modifier.weight(1f),
                                                )
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun SmallDrawerActionPill(
    label: String,
    accent: Boolean,
    onClick: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    Box(
        modifier = Modifier
            .clip(CircleShape)
            .background(
                if (accent) palette.brand.copy(alpha = if (palette.isDark) 0.24f else 0.14f)
                else if (palette.isDark) Color(0x1AFFFFFF) else Color(0x0F000000)
            )
            .clickable(onClick = onClick)
            .padding(horizontal = 8.5.dp, vertical = 4.dp),
        contentAlignment = Alignment.Center,
    ) {
        Text(
            text = label,
            fontSize = 11.5.sp,
            fontWeight = FontWeight.Medium,
            color = if (accent) palette.brandText else palette.labelSecondary,
        )
    }
}

// MARK: - 2. "在创作分组中新建：选角色还是会话" Choice Dialog

@Composable
fun NewInCreationGroupChoiceDialog(
    group: CreationGroup,
    charactersInGroup: List<CharacterCard>,
    allCharacters: List<CharacterCard>,
    onDismiss: () -> Unit,
    onStartCreationSession: (String) -> Unit,
    onStartCharacterChat: (characterId: String, groupId: String) -> Unit,
    onCreateNewCharacterForGroup: (groupId: String) -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val candidates = if (group.characterIds.isEmpty()) allCharacters else charactersInGroup

    AlertDialog(
        onDismissRequest = onDismiss,
        title = {
            NuwaProvideFontScale {
                Text("在「${group.name}」中新建", fontSize = 17.sp, fontWeight = FontWeight.SemiBold)
            }
        },
        text = {
            NuwaProvideFontScale {
            Column(
                modifier = Modifier.verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                // Option A: Main Creation Session (normal session + Worldbook + can call Character Dialogue API!)
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(14.dp))
                        .background(palette.toggleActiveFill)
                        .border(1.dp, palette.toggleActiveBorder.takeIf { it != Color.Transparent } ?: palette.brand.copy(alpha = 0.35f), RoundedCornerShape(14.dp))
                        .clickable {
                            onDismiss()
                            onStartCreationSession(group.id)
                        }
                        .padding(12.dp),
                    verticalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        Icon(Icons.Rounded.Forum, contentDescription = null, tint = palette.brand, modifier = Modifier.size(18.dp))
                        Text("新建创作主会话", fontSize = 14.5.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                    }
                    Text(
                        text = "挂载本项目世界书，可按需调用角色接口并整合正文。",
                        fontSize = 12.sp,
                        color = palette.labelSecondary,
                        lineHeight = 17.sp,
                    )
                }

                // Option B: Create / Pick Character
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(14.dp))
                        .background(palette.cardBg)
                        .border(0.75.dp, palette.controlBorder, RoundedCornerShape(14.dp))
                        .padding(12.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.SpaceBetween,
                    ) {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                            modifier = Modifier.weight(1f),
                        ) {
                            Icon(Icons.Rounded.Person, contentDescription = null, tint = palette.labelPrimary, modifier = Modifier.size(18.dp))
                            Text("角色 1v1 对话", fontSize = 14.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        }
                        Text(
                            text = "+ 创建角色",
                            fontSize = 12.sp,
                            fontWeight = FontWeight.SemiBold,
                            color = palette.brandText,
                            modifier = Modifier
                                .clip(CircleShape)
                                .background(palette.toggleActiveFill)
                                .clickable {
                                    onDismiss()
                                    onCreateNewCharacterForGroup(group.id)
                                }
                                .padding(horizontal = 9.dp, vertical = 4.dp),
                        )
                    }

                    if (candidates.isEmpty()) {
                        Text("暂无角色卡，点击右上角立即创建。", fontSize = 12.sp, color = palette.labelTertiary)
                    } else {
                        for (c in candidates) {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clip(RoundedCornerShape(10.dp))
                                    .background(palette.sheetBg)
                                    .clickable {
                                        onDismiss()
                                        onStartCharacterChat(c.id, group.id)
                                    }
                                    .padding(horizontal = 10.dp, vertical = 7.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                            ) {
                                CharacterAvatarBadge(name = c.name, preset = c.avatarPreset, avatarUri = c.avatarUri, size = 30.dp)
                                Column(modifier = Modifier.weight(1f)) {
                                    Text(c.name, fontSize = 13.5.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                    Text(c.combinedPersona, fontSize = 11.5.sp, color = palette.labelSecondary, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                }
                                Text("直聊", fontSize = 12.sp, fontWeight = FontWeight.SemiBold, color = palette.brandText)
                            }
                        }
                    }
                }
            }
            }
        },
        confirmButton = {
            NuwaProvideFontScale {
                TextButton(onClick = onDismiss) { Text("关闭") }
            }
        },
    )
}

// MARK: - 3. Character Card Hub & Editor Sheet (名称 / 头像 / 性格 / 设定 / 角色记忆)

@OptIn(ExperimentalMaterial3Api::class, ExperimentalLayoutApi::class)
@Composable
fun CharacterStudioSheet(
    studioState: CreationStudioUiState,
    initialEditingCharacter: CharacterCard?,
    createNewImmediately: Boolean,
    attachToGroupIdOnSave: String?,
    hasActiveSessionMessages: Boolean,
    onDismiss: () -> Unit,
    onSaveCharacter: (CharacterCard, String?, List<WorldbookEntry>, String) -> Unit,
    onDeleteCharacter: (String) -> Unit,
    onImportAvatarUri: (Uri, (String) -> Unit) -> Unit,
    onCancelCardImport: () -> Unit,
    onDiscardPortraits: (Set<String>) -> Unit,
    onImportCharacterCardUri: (
        Uri,
        (String) -> Unit,
        (CharacterCardImportOutcome) -> Unit,
    ) -> Unit,
    onSaveMemory: (CharacterMemoryEntry) -> Unit,
    onDeleteMemory: (String) -> Unit,
    onExtractMemoriesFromSession: (String) -> Unit,
    onStartChatWithCharacter: (String) -> Unit,
) {
    val palette = LocalNuwaPalette.current

    var editingCardId by remember(initialEditingCharacter, createNewImmediately) {
        mutableStateOf(
            when {
                initialEditingCharacter != null -> initialEditingCharacter.id
                createNewImmediately -> "__new__"
                else -> null
            }
        )
    }
    var pendingAutoImportUri by remember { mutableStateOf<Uri?>(null) }
    var rosterSearchQuery by remember { mutableStateOf("") }
    val scrollRef = remember {
        object {
            var provider: () -> Int = { 0 }
        }
    }

    val rosterCardImportPicker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri: Uri? ->
        if (uri != null) {
            pendingAutoImportUri = uri
            editingCardId = "__new__"
        }
    }

    val liveEditingCard = remember(editingCardId, studioState.characters, initialEditingCharacter) {
        when (editingCardId) {
            null -> null
            "__new__" -> CharacterCard(name = "", personality = "", persona = "")
            else -> studioState.characters.firstOrNull { it.id == editingCardId } ?: initialEditingCharacter
        }
    }

    NuwaPullDownSheetDialog(
        onDismiss = onDismiss,
        topMarginDp = 18.dp,
        scrollPositionPxProvider = { scrollRef.provider() },
        onBackOverride = {
            if (editingCardId != null && initialEditingCharacter == null && !createNewImmediately) {
                editingCardId = null
                true
            } else {
                false
            }
        },
    ) { dismissSmooth, headerDragModifier ->
        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(top = 4.dp, start = 16.dp, end = 16.dp),
        ) {
            if (editingCardId == null) {
                // Character Roster List View
                val rosterListState = rememberLazyListState()
                SideEffect {
                    scrollRef.provider = {
                        if (rosterListState.firstVisibleItemIndex > 0) 10_000
                        else rosterListState.firstVisibleItemScrollOffset
                    }
                }
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .then(headerDragModifier)
                        .padding(bottom = 12.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text("角色卡中心", fontSize = 18.sp, fontWeight = FontWeight.Bold, color = palette.labelPrimary, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        Text("管理角色设定与长期关键记忆", fontSize = 12.sp, color = palette.labelSecondary, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    }
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Row(
                            modifier = Modifier
                                .heightIn(min = 34.dp)
                                .nuwaPillSurface(palette)
                                .clickable {
                                    rosterCardImportPicker.launch(
                                        arrayOf("image/png", "image/jpeg", "image/webp", "image/*", "application/json", "application/octet-stream")
                                    )
                                }
                                .padding(horizontal = 11.dp, vertical = 6.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(4.dp),
                        ) {
                            Icon(Icons.Rounded.Upload, contentDescription = null, tint = palette.labelPrimary, modifier = Modifier.size(14.dp))
                            Text("导入", fontSize = 12.5.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary, maxLines = 1)
                        }
                        Row(
                            modifier = Modifier
                                .heightIn(min = 34.dp)
                                .clip(CircleShape)
                                .background(palette.brand)
                                .clickable { editingCardId = "__new__" }
                                .padding(horizontal = 12.dp, vertical = 6.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(4.dp),
                        ) {
                            Icon(Icons.Rounded.PersonAdd, contentDescription = null, tint = Color.White, modifier = Modifier.size(15.dp))
                            Text("新建", fontSize = 12.5.sp, fontWeight = FontWeight.SemiBold, color = Color.White, maxLines = 1)
                        }
                        Box(
                            modifier = Modifier
                                .size(34.dp)
                                .nuwaGlassSurface(palette, CircleShape, elevation = 3.dp)
                                .clickable(onClick = dismissSmooth),
                            contentAlignment = Alignment.Center,
                        ) {
                            Icon(Icons.Rounded.Close, contentDescription = "关闭", tint = palette.labelPrimary, modifier = Modifier.size(17.dp))
                        }
                    }
                }

                if (studioState.characters.isEmpty()) {
                    Box(
                        modifier = Modifier.fillMaxWidth().weight(1f),
                        contentAlignment = Alignment.Center,
                    ) {
                        Text("暂无角色卡，点击右上角「新建」创建第一位角色。", fontSize = 14.sp, color = palette.labelTertiary)
                    }
                } else {
                    val searchFocus = remember { FocusRequester() }
                    val trimmedRosterQuery = rosterSearchQuery.trim()
                    val filteredRoster = remember(studioState.characters, trimmedRosterQuery) {
                        if (trimmedRosterQuery.isEmpty()) studioState.characters
                        else studioState.characters.filter { card ->
                            card.name.contains(trimmedRosterQuery, ignoreCase = true) ||
                                card.aliases.any { it.contains(trimmedRosterQuery, ignoreCase = true) } ||
                                card.combinedPersona.contains(trimmedRosterQuery, ignoreCase = true) ||
                                card.openingGreeting.contains(trimmedRosterQuery, ignoreCase = true) ||
                                card.memories.any { m ->
                                    m.content.contains(trimmedRosterQuery, ignoreCase = true) ||
                                        m.keywords.any { it.contains(trimmedRosterQuery, ignoreCase = true) }
                                }
                        }
                    }
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(bottom = 10.dp)
                            .heightIn(min = 40.dp)
                            .clip(CircleShape)
                            .background(palette.sidebarSearchFill)
                            .border(0.75.dp, palette.controlBorder, CircleShape)
                            .clickable(
                                interactionSource = remember { MutableInteractionSource() },
                                indication = null,
                                onClick = { searchFocus.requestFocus() },
                            )
                            .padding(horizontal = 13.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Icon(
                            imageVector = Icons.Rounded.Search,
                            contentDescription = null,
                            tint = palette.labelTertiary,
                            modifier = Modifier.size(17.dp),
                        )
                        BasicTextField(
                            value = rosterSearchQuery,
                            onValueChange = { rosterSearchQuery = it },
                            singleLine = true,
                            textStyle = TextStyle(color = palette.labelPrimary, fontSize = 14.sp),
                            cursorBrush = SolidColor(palette.brand),
                            modifier = Modifier
                                .weight(1f)
                                .focusRequester(searchFocus),
                            decorationBox = { inner ->
                                if (rosterSearchQuery.isEmpty()) {
                                    Text("搜索角色名称、别名、设定或记忆…", fontSize = 14.sp, color = palette.labelTertiary, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                }
                                inner()
                            },
                        )
                        if (rosterSearchQuery.isNotEmpty()) {
                            Icon(
                                imageVector = Icons.Rounded.Close,
                                contentDescription = "清空搜索",
                                tint = palette.labelTertiary,
                                modifier = Modifier
                                    .size(16.dp)
                                    .clickable { rosterSearchQuery = "" },
                            )
                        }
                    }

                    if (filteredRoster.isEmpty()) {
                        Box(
                            modifier = Modifier.fillMaxWidth().weight(1f),
                            contentAlignment = Alignment.Center,
                        ) {
                            Text("没有找到匹配「$trimmedRosterQuery」的角色卡", fontSize = 14.sp, color = palette.labelTertiary)
                        }
                    } else {
                    LazyColumn(
                        state = rosterListState,
                        modifier = Modifier.weight(1f),
                        verticalArrangement = Arrangement.spacedBy(10.dp),
                        contentPadding = PaddingValues(bottom = 24.dp),
                    ) {
                        items(filteredRoster, key = { it.id }) { card ->
                            Column(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clip(RoundedCornerShape(18.dp))
                                    .background(palette.cardBg)
                                    .border(0.75.dp, palette.controlBorder, RoundedCornerShape(18.dp))
                                    .padding(14.dp),
                                verticalArrangement = Arrangement.spacedBy(8.dp),
                            ) {
                                Row(
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                                ) {
                                    CharacterAvatarBadge(
                                        name = card.name,
                                        preset = card.avatarPreset,
                                        avatarUri = card.avatarUri,
                                        size = 44.dp,
                                    )
                                    Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                            Text(card.name, fontSize = 15.5.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                            if (card.aliases.isNotEmpty()) {
                                                Text(
                                                    text = card.aliases.take(2).joinToString("/"),
                                                    fontSize = 11.5.sp,
                                                    color = palette.labelTertiary,
                                                    maxLines = 1,
                                                    overflow = TextOverflow.Ellipsis,
                                                )
                                            }
                                        }
                                        Text(
                                            text = "关键记忆 ${card.memories.size} 条 · 常驻 ${card.pinnedMemoryCount} 条",
                                            fontSize = 12.sp,
                                            color = palette.brandText,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                        )
                                    }
                                    Box(
                                        modifier = Modifier
                                            .heightIn(min = 32.dp)
                                            .nuwaPillSurface(palette)
                                            .clickable { editingCardId = card.id }
                                            .padding(horizontal = 11.dp, vertical = 6.dp),
                                        contentAlignment = Alignment.Center,
                                    ) {
                                        Text("编辑", fontSize = 12.5.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary, maxLines = 1)
                                    }
                                    Box(
                                        modifier = Modifier
                                            .heightIn(min = 32.dp)
                                            .clip(CircleShape)
                                            .background(palette.brand)
                                            .clickable {
                                                dismissSmooth()
                                                onStartChatWithCharacter(card.id)
                                            }
                                            .padding(horizontal = 12.dp, vertical = 6.dp),
                                        contentAlignment = Alignment.Center,
                                    ) {
                                        Text("对话", fontSize = 12.5.sp, fontWeight = FontWeight.SemiBold, color = Color.White, maxLines = 1)
                                    }
                                }
                                if (card.combinedPersona.isNotBlank()) {
                                    Text(
                                        text = card.combinedPersona,
                                        fontSize = 12.5.sp,
                                        color = palette.labelSecondary,
                                        lineHeight = 18.sp,
                                        maxLines = 2,
                                        overflow = TextOverflow.Ellipsis,
                                    )
                                }
                            }
                        }
                    }
                    }
                }
            } else if (liveEditingCard != null) {
                val isNew = editingCardId == "__new__"
                val cardId = remember(editingCardId) { if (isNew) UUID.randomUUID().toString() else liveEditingCard.id }
                var name by remember(cardId) { mutableStateOf(liveEditingCard.name) }
                var aliasesRaw by remember(cardId) { mutableStateOf(liveEditingCard.aliases.joinToString("、")) }
                var avatarPreset by remember(cardId) { mutableStateOf(liveEditingCard.avatarPreset) }
                var avatarUri by remember(cardId) { mutableStateOf(liveEditingCard.avatarUri) }
                var persona by remember(cardId) { mutableStateOf(liveEditingCard.combinedPersona) }
                var openingGreeting by remember(cardId) { mutableStateOf(liveEditingCard.openingGreeting) }
                var localNewMemories by remember(cardId) { mutableStateOf(liveEditingCard.memories) }
                var confirmDeleteCard by remember(cardId) { mutableStateOf(false) }
                if (confirmDeleteCard) {
                    AlertDialog(
                        onDismissRequest = { confirmDeleteCard = false },
                        title = { NuwaProvideFontScale { Text("删除角色「${liveEditingCard.name}」") } },
                        text = { NuwaProvideFontScale {
                            Text("将删除此角色卡、全部角色记忆和单聊记录（含项目内的单聊）。项目创作会话会保留。此操作不可撤销。")
                        } },
                        confirmButton = {
                            TextButton(onClick = {
                                confirmDeleteCard = false
                                onDeleteCharacter(cardId)
                                if (initialEditingCharacter != null) dismissSmooth() else editingCardId = null
                            }) { Text("删除", color = palette.error) }
                        },
                        dismissButton = { TextButton(onClick = { confirmDeleteCard = false }) { Text("取消") } },
                    )
                }

                // Sync live memories when already persisted in DB (e.g. after AI extraction completes!)
                val displayedMemories = if (isNew) localNewMemories else liveEditingCard.memories
                var newMemoryDraft by remember { mutableStateOf("") }
                var newMemoryKeywordsDraft by remember { mutableStateOf("") }
                var newMemoryCategory by remember { mutableStateOf(CharacterMemoryEntry.DEFAULT_CATEGORY) }
                var newMemoryPinned by remember { mutableStateOf(false) }
                var editingMemoryItem by remember { mutableStateOf<CharacterMemoryEntry?>(null) }

                // Two-tier character card import state (PNG V1/V2/V3 + CHARX + JSON + AI Vision fallback)
                val draftPortraits = remember(cardId) { DraftPortraits(onDiscardPortraits) }
                androidx.compose.runtime.DisposableEffect(cardId) {
                    onDispose {
                        onCancelCardImport()
                        draftPortraits.close()
                    }
                }
                var pendingVision by remember(cardId) { mutableStateOf<CharacterCardImportOutcome.AskVision?>(null) }
                pendingVision?.let { request ->
                    fun finish(allow: Boolean) {
                        pendingVision = null
                        request.decide(allow)
                    }
                    androidx.compose.runtime.DisposableEffect(request) {
                        onDispose { request.decide(false) }
                    }
                    AlertDialog(
                        onDismissRequest = { finish(false) },
                        title = { Text("使用当前模型识别截图？") },
                        text = {
                            Text("没有找到本地角色卡数据。继续会将压缩后的整张图片发送至 ${request.host} 识别人设，可能产生模型费用。")
                        },
                        confirmButton = { TextButton(onClick = { finish(true) }) { Text("发送并识别") } },
                        dismissButton = { TextButton(onClick = { finish(false) }) { Text("取消") } },
                    )
                }
                var cardImportRunning by remember(cardId) { mutableStateOf(false) }
                var cardImportProgress by remember(cardId) { mutableStateOf("") }
                var cardImportNotice by remember(cardId) { mutableStateOf<String?>(null) }
                var cardImportError by remember(cardId) { mutableStateOf<String?>(null) }
                var candidateScreenshotAvatarPath by remember(cardId) { mutableStateOf<String?>(null) }
                var importedAltGreetings by remember(cardId) { mutableStateOf<List<String>>(emptyList()) }
                var importedEmbeddedLore by remember(cardId) { mutableStateOf<List<WorldbookEntry>>(emptyList()) }
                var importedLoreName by remember(cardId) { mutableStateOf("") }
                var includeImportedLoreOnSave by remember(cardId) { mutableStateOf(true) }

                val triggerCardImport: (Uri) -> Unit = { uri ->
                    cardImportRunning = true
                    cardImportProgress = "正在读取并解析角色卡…"
                    cardImportNotice = null
                    cardImportError = null
                    candidateScreenshotAvatarPath = null
                    onImportCharacterCardUri(
                        uri,
                        { stepMsg -> cardImportProgress = stepMsg },
                        { outcome ->
                            cardImportRunning = outcome is CharacterCardImportOutcome.AskVision
                            pendingVision = outcome as? CharacterCardImportOutcome.AskVision
                            cardImportProgress = ""
                            when (outcome) {
                                is CharacterCardImportOutcome.AskVision -> Unit
                                is CharacterCardImportOutcome.Success -> {
                                    draftPortraits.track(outcome.savedAvatarPath)
                                    draftPortraits.track(outcome.candidateAvatarPath)
                                    val d = outcome.draft
                                    if (d.name.isNotBlank()) name = d.name
                                    if (d.aliases.isNotEmpty()) aliasesRaw = d.aliases.joinToString("、")
                                    if (d.persona.isNotBlank()) persona = d.persona
                                    if (d.openingGreeting.isNotBlank()) openingGreeting = d.openingGreeting
                                    if (!outcome.savedAvatarPath.isNullOrBlank()) {
                                        avatarUri = outcome.savedAvatarPath
                                    } else if (!outcome.candidateAvatarPath.isNullOrBlank()) {
                                        candidateScreenshotAvatarPath = outcome.candidateAvatarPath
                                    }
                                    importedAltGreetings = buildList {
                                        if (d.openingGreeting.isNotBlank()) add(d.openingGreeting)
                                        addAll(d.alternateGreetings)
                                    }.distinct()
                                    importedEmbeddedLore = d.embeddedWorldbook
                                    importedLoreName = d.worldbookName
                                    includeImportedLoreOnSave = d.embeddedWorldbook.isNotEmpty()
                                    val loreSuffix = if (d.embeddedWorldbook.isNotEmpty()) {
                                        " · 含 ${d.embeddedWorldbook.size} 条内嵌世界书"
                                    } else ""
                                    cardImportNotice = "已导入：${d.sourceKind.label}$loreSuffix，可核对微调后点右上角保存"
                                }
                                is CharacterCardImportOutcome.Failure -> {
                                    cardImportError = outcome.message
                                }
                            }
                        },
                    )
                }

                androidx.compose.runtime.LaunchedEffect(pendingAutoImportUri, cardId) {
                    val uri = pendingAutoImportUri
                    if (uri != null) {
                        pendingAutoImportUri = null
                        triggerCardImport(uri)
                    }
                }

                val photoPicker = rememberLauncherForActivityResult(ActivityResultContracts.GetContent()) { uri: Uri? ->
                    if (uri != null) {
                        onImportAvatarUri(uri) { savedPath ->
                            draftPortraits.track(savedPath)
                            avatarUri = savedPath
                        }
                    }
                }
                val cardImportPicker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri: Uri? ->
                    if (uri != null) {
                        triggerCardImport(uri)
                    }
                }

                val editorScrollState = rememberScrollState()
                SideEffect {
                    scrollRef.provider = { editorScrollState.value }
                }
                // Editor Top Bar (draggable header + unified Nuwa glass close button + crisp title + pill save)
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .then(headerDragModifier)
                        .padding(bottom = 10.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    if (initialEditingCharacter != null || createNewImmediately) {
                        Box(
                            modifier = Modifier
                                .size(34.dp)
                                .nuwaGlassSurface(palette, CircleShape, elevation = 3.dp)
                                .clickable(onClick = dismissSmooth),
                            contentAlignment = Alignment.Center,
                        ) {
                            Icon(Icons.Rounded.Close, contentDescription = "关闭", tint = palette.labelPrimary, modifier = Modifier.size(17.dp))
                        }
                    } else {
                        Box(
                            modifier = Modifier
                                .heightIn(min = 34.dp)
                                .nuwaPillSurface(palette)
                                .clickable { editingCardId = null }
                                .padding(horizontal = 12.dp, vertical = 6.dp),
                            contentAlignment = Alignment.Center,
                        ) {
                            Text("返回", fontSize = 13.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary, maxLines = 1)
                        }
                    }
                    Text(
                        text = if (isNew) "创建角色卡" else "编辑 · ${liveEditingCard.name}",
                        fontSize = 16.5.sp,
                        fontWeight = FontWeight.SemiBold,
                        color = palette.labelPrimary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f),
                    )
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                        if (!isNew) {
                            Box(
                                modifier = Modifier
                                    .size(34.dp)
                                    .nuwaPillSurface(palette, destructive = true)
                                    .clickable { confirmDeleteCard = true },
                                contentAlignment = Alignment.Center,
                            ) {
                                Icon(
                                    imageVector = Icons.Rounded.Delete,
                                    contentDescription = "删除角色",
                                    tint = palette.error,
                                    modifier = Modifier.size(17.dp),
                                )
                            }
                        }
                        Box(
                            modifier = Modifier
                                .heightIn(min = 34.dp)
                                .clip(CircleShape)
                                .background(if (name.trim().isNotEmpty() && !cardImportRunning) palette.brand else palette.controlBorder)
                                .clickable(enabled = name.trim().isNotEmpty() && !cardImportRunning) {
                                    val aliases = aliasesRaw.split(Regex("""[、,，/｜|\s]+""")).map { it.trim() }.filter { it.isNotEmpty() }
                                    val built = CharacterCard(
                                        id = cardId,
                                        name = name.trim(),
                                        aliases = aliases,
                                        avatarPreset = avatarPreset,
                                        avatarUri = avatarUri,
                                        personality = "",
                                        persona = persona.trim(),
                                        openingGreeting = openingGreeting.trim(),
                                        memories = displayedMemories,
                                        createdAt = liveEditingCard.createdAt,
                                        updatedAt = System.currentTimeMillis(),
                                    )
                                    val loreToSave = if (includeImportedLoreOnSave) importedEmbeddedLore else emptyList()
                                    draftPortraits.handOff(built.avatarUri)
                                    onSaveCharacter(built, attachToGroupIdOnSave, loreToSave, importedLoreName)
                                    if (initialEditingCharacter != null || createNewImmediately) dismissSmooth() else editingCardId = null
                                }
                                .padding(horizontal = 16.dp, vertical = 7.dp),
                            contentAlignment = Alignment.Center,
                        ) {
                            Text("保存", fontSize = 13.5.sp, fontWeight = FontWeight.SemiBold, color = Color.White, maxLines = 1)
                        }
                    }
                }
                if (editorScrollState.value > 4) {
                    HorizontalDivider(thickness = 0.6.dp, color = palette.rowDivider)
                }

                val editorBottomFade = remember(palette.sheetBg) {
                    Brush.verticalGradient(
                        0.0f to Color.Transparent,
                        0.60f to palette.sheetBg.copy(alpha = 0.80f),
                        1.0f to palette.sheetBg,
                    )
                }
                Box(modifier = Modifier.weight(1f).fillMaxWidth()) {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .verticalScroll(editorScrollState),
                    verticalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    // 1. Clean centered clickable Avatar (no redundant "角色头像" label)
                    Column(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(vertical = 4.dp),
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Box(
                            modifier = Modifier
                                .size(76.dp)
                                .clickable { photoPicker.launch("image/*") },
                            contentAlignment = Alignment.Center,
                        ) {
                            CharacterAvatarBadge(
                                name = name.ifBlank { "角" },
                                preset = avatarPreset,
                                avatarUri = avatarUri,
                                size = 72.dp,
                            )
                            Box(
                                modifier = Modifier
                                    .align(Alignment.BottomEnd)
                                    .size(24.dp)
                                    .clip(CircleShape)
                                    .background(palette.brand)
                                    .border(1.5.dp, palette.sheetBg, CircleShape),
                                contentAlignment = Alignment.Center,
                            ) {
                                Icon(
                                    imageVector = Icons.Rounded.PhotoLibrary,
                                    contentDescription = "选择头像",
                                    tint = Color.White,
                                    modifier = Modifier.size(13.dp),
                                )
                            }
                        }
                        if (!avatarUri.isNullOrBlank()) {
                            Text(
                                text = "移除图片",
                                fontSize = 12.sp,
                                color = palette.labelTertiary,
                                modifier = Modifier
                                    .clip(CircleShape)
                                    .clickable { avatarUri = null }
                                    .padding(horizontal = 10.dp, vertical = 3.dp),
                            )
                        }
                    }

                    // 1.5 Two-Tier Character Card Import Banner (PNG V1/V2/V3 + CHARX + JSON + AI Vision Screenshot)
                    Column(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(16.dp))
                            .background(palette.cardBg)
                            .border(0.75.dp, palette.controlBorder, RoundedCornerShape(16.dp))
                            .padding(horizontal = 14.dp, vertical = 12.dp),
                        verticalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        FlowRow(
                            modifier = Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.SpaceBetween,
                            verticalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            Column(modifier = Modifier.widthIn(min = 160.dp)) {
                                Text(
                                    text = "从图片 / 角色卡快速填入",
                                    fontSize = 14.sp,
                                    fontWeight = FontWeight.SemiBold,
                                    color = palette.labelPrimary,
                                )
                                Text(
                                    text = "支持 PNG / JSON / CHARX 角色卡或人设截图 AI 识图",
                                    fontSize = 12.sp,
                                    color = palette.labelSecondary,
                                    lineHeight = 17.sp,
                                )
                            }
                            Row(
                                modifier = Modifier
                                    .heightIn(min = 34.dp)
                                    .nuwaPillSurface(palette, selected = !cardImportRunning)
                                    .clickable(enabled = !cardImportRunning) {
                                        cardImportPicker.launch(
                                            arrayOf("image/png", "image/jpeg", "image/webp", "image/*", "application/json", "application/octet-stream")
                                        )
                                    }
                                    .padding(horizontal = 12.dp, vertical = 6.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(5.dp),
                            ) {
                                if (cardImportRunning) {
                                    CircularProgressIndicator(
                                        modifier = Modifier.size(14.dp),
                                        strokeWidth = 2.dp,
                                        color = palette.brand,
                                    )
                                    Text("识别中…", fontSize = 12.5.sp, fontWeight = FontWeight.SemiBold, color = palette.brandText, maxLines = 1)
                                } else {
                                    Icon(Icons.Rounded.AutoAwesome, contentDescription = null, tint = palette.brand, modifier = Modifier.size(14.dp))
                                    Text("选择图片/卡", fontSize = 12.5.sp, fontWeight = FontWeight.SemiBold, color = palette.brandText, maxLines = 1)
                                }
                            }
                        }

                        if (cardImportRunning && cardImportProgress.isNotBlank()) {
                            Text(
                                text = cardImportProgress,
                                fontSize = 12.sp,
                                color = palette.brandText,
                            )
                        }

                        cardImportNotice?.let { notice ->
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clip(RoundedCornerShape(10.dp))
                                    .background(palette.brand.copy(alpha = 0.10f))
                                    .padding(horizontal = 10.dp, vertical = 7.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(6.dp),
                            ) {
                                Icon(Icons.Rounded.Check, contentDescription = null, tint = palette.brand, modifier = Modifier.size(15.dp))
                                Text(
                                    text = notice,
                                    fontSize = 12.sp,
                                    color = palette.brandText,
                                    modifier = Modifier.weight(1f),
                                )
                            }
                        }

                        if (!candidateScreenshotAvatarPath.isNullOrBlank() && avatarUri.isNullOrBlank()) {
                            Row(
                                modifier = Modifier
                                    .clip(CircleShape)
                                    .border(0.75.dp, palette.controlBorder, CircleShape)
                                    .clickable {
                                        avatarUri = candidateScreenshotAvatarPath
                                        candidateScreenshotAvatarPath = null
                                    }
                                    .padding(horizontal = 10.dp, vertical = 5.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(5.dp),
                            ) {
                                Icon(Icons.Rounded.PhotoLibrary, contentDescription = null, tint = palette.labelSecondary, modifier = Modifier.size(13.dp))
                                Text("将刚选的截图也设为头像", fontSize = 12.sp, color = palette.labelSecondary)
                            }
                        }

                        if (importedEmbeddedLore.isNotEmpty()) {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clip(RoundedCornerShape(10.dp))
                                    .clickable { includeImportedLoreOnSave = !includeImportedLoreOnSave }
                                    .padding(vertical = 2.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                            ) {
                                Box(
                                    modifier = Modifier
                                        .size(18.dp)
                                        .clip(RoundedCornerShape(5.dp))
                                        .background(if (includeImportedLoreOnSave) palette.brand else Color.Transparent)
                                        .border(1.dp, if (includeImportedLoreOnSave) palette.brand else palette.controlBorder, RoundedCornerShape(5.dp)),
                                    contentAlignment = Alignment.Center,
                                ) {
                                    if (includeImportedLoreOnSave) {
                                        Icon(Icons.Rounded.Check, contentDescription = null, tint = Color.White, modifier = Modifier.size(13.dp))
                                    }
                                }
                                Text(
                                    text = "保存时同时将内嵌的 ${importedEmbeddedLore.size} 条世界书建为创作项目",
                                    fontSize = 12.sp,
                                    color = palette.labelPrimary,
                                )
                            }
                        }

                        if (importedAltGreetings.size > 1) {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .horizontalScroll(rememberScrollState()),
                                horizontalArrangement = Arrangement.spacedBy(6.dp),
                                verticalAlignment = Alignment.CenterVertically,
                            ) {
                                Text("切换开场白：", fontSize = 11.5.sp, color = palette.labelTertiary)
                                importedAltGreetings.forEachIndexed { idx, greet ->
                                    val selected = openingGreeting == greet
                                    Box(
                                        modifier = Modifier
                                            .clip(CircleShape)
                                            .background(if (selected) palette.brand.copy(alpha = 0.16f) else Color.Transparent)
                                            .border(0.75.dp, if (selected) palette.brand else palette.controlBorder, CircleShape)
                                            .clickable { openingGreeting = greet }
                                            .padding(horizontal = 9.dp, vertical = 4.dp),
                                    ) {
                                        Text(
                                            text = if (idx == 0) "默认" else "备选 ${idx + 1}",
                                            fontSize = 11.5.sp,
                                            color = if (selected) palette.brandText else palette.labelSecondary,
                                        )
                                    }
                                }
                            }
                        }

                        cardImportError?.let { errMsg ->
                            Text(
                                text = errMsg,
                                fontSize = 12.sp,
                                color = palette.error,
                                lineHeight = 17.sp,
                            )
                        }
                    }

                    // 2. Name & Aliases
                    OutlinedTextField(
                        value = name,
                        onValueChange = { name = it },
                        label = { Text("角色名称（必填）") },
                        placeholder = { Text("例如：林澈") },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth(),
                    )
                    OutlinedTextField(
                        value = aliasesRaw,
                        onValueChange = { aliasesRaw = it },
                        label = { Text("别名 / 触发称呼（选填，顿号分隔）") },
                        placeholder = { Text("例如：小澈、阿澈") },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth(),
                    )

                    // 3. Unified Persona (性格 + 设定合并)
                    OutlinedTextField(
                        value = persona,
                        onValueChange = { persona = it },
                        label = { Text("角色设定（性格语气、口癖、身世背景、行为底线）") },
                        placeholder = { Text("描述角色的性格底色、说话语气口癖、身份来历、人际关系与核心行为动机…") },
                        minLines = 5,
                        maxLines = 12,
                        modifier = Modifier.fillMaxWidth(),
                    )

                    // 4. Opening Greeting (行业标准：锚定角色口吻与首轮入戏感)
                    OutlinedTextField(
                        value = openingGreeting,
                        onValueChange = { openingGreeting = it },
                        label = { Text("角色开场白（选填 · 新对话首次出现）") },
                        placeholder = { Text("例如：（抬头望向你）这么晚了，怎么还没歇息？") },
                        minLines = 2,
                        maxLines = 6,
                        modifier = Modifier.fillMaxWidth(),
                    )

                    // 5. Character Memories ("角色记忆：自动沉淀 + 分类 + 常驻/按需")
                    Column(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(16.dp))
                            .background(palette.cardBg)
                            .border(0.75.dp, palette.controlBorder, RoundedCornerShape(16.dp))
                            .padding(14.dp),
                        verticalArrangement = Arrangement.spacedBy(10.dp),
                    ) {
                        FlowRow(
                            modifier = Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.SpaceBetween,
                            verticalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            Column(modifier = Modifier.widthIn(min = 140.dp)) {
                                Text(
                                    text = "角色记忆（${displayedMemories.size} 条）",
                                    fontSize = 14.5.sp,
                                    fontWeight = FontWeight.SemiBold,
                                    color = palette.labelPrimary,
                                )
                                Text(
                                    text = "对话中自动沉淀，常驻必带、普通按需唤醒",
                                    fontSize = 12.sp,
                                    color = palette.labelSecondary,
                                )
                            }
                            if (!isNew && hasActiveSessionMessages) {
                                val isExtracting = studioState.extractingMemoryCharacterId == cardId
                                Row(
                                    modifier = Modifier
                                        .heightIn(min = 32.dp)
                                        .clip(CircleShape)
                                        .background(palette.brand)
                                        .clickable(enabled = !isExtracting) { onExtractMemoriesFromSession(cardId) }
                                        .padding(horizontal = 11.dp, vertical = 6.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                                ) {
                                    if (isExtracting) {
                                        CircularProgressIndicator(modifier = Modifier.size(12.dp), strokeWidth = 1.8.dp, color = Color.White)
                                    } else {
                                        Icon(Icons.Rounded.AutoAwesome, contentDescription = null, tint = Color.White, modifier = Modifier.size(13.dp))
                                    }
                                    Text(
                                        text = if (isExtracting) "提炼中…" else "从会话提炼",
                                        fontSize = 12.sp,
                                        fontWeight = FontWeight.SemiBold,
                                        color = Color.White,
                                        maxLines = 1,
                                    )
                                }
                            }
                        }

                        // Quick Add New Memory Box
                        Column(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(RoundedCornerShape(12.dp))
                                .background(palette.sheetBg)
                                .border(0.6.dp, palette.controlBorder, RoundedCornerShape(12.dp))
                                .padding(10.dp),
                            verticalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            OutlinedTextField(
                                value = newMemoryDraft,
                                onValueChange = { newMemoryDraft = it },
                                label = { Text("新增角色关键记忆") },
                                placeholder = { Text("例如：答应在危急时刻绝不抛下对方…") },
                                minLines = 2,
                                maxLines = 4,
                                modifier = Modifier.fillMaxWidth(),
                            )
                            FlowRow(
                                horizontalArrangement = Arrangement.spacedBy(6.dp),
                                verticalArrangement = Arrangement.spacedBy(6.dp),
                            ) {
                                for (cat in CharacterMemoryEntry.CATEGORIES) {
                                    NuwaSelectChip(
                                        label = cat,
                                        selected = newMemoryCategory == cat,
                                        onClick = { newMemoryCategory = cat },
                                    )
                                }
                            }
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                            ) {
                                OutlinedTextField(
                                    value = newMemoryKeywordsDraft,
                                    onValueChange = { newMemoryKeywordsDraft = it },
                                    label = { Text("检索关键词") },
                                    singleLine = true,
                                    modifier = Modifier.weight(1f),
                                )
                                NuwaSelectChip(
                                    label = if (newMemoryPinned) "常驻" else "按需",
                                    selected = newMemoryPinned,
                                    onClick = { newMemoryPinned = !newMemoryPinned },
                                )
                                Box(
                                    modifier = Modifier
                                        .heightIn(min = 34.dp)
                                        .clip(CircleShape)
                                        .background(if (newMemoryDraft.trim().isNotEmpty()) palette.brand else palette.controlBorder)
                                        .clickable(enabled = newMemoryDraft.trim().isNotEmpty()) {
                                            val kws = newMemoryKeywordsDraft.split(Regex("""[、,，/｜|\s]+""")).map { it.trim() }.filter { it.isNotEmpty() }
                                            val entry = CharacterMemoryEntry(
                                                characterId = cardId,
                                                content = newMemoryDraft.trim(),
                                                keywords = kws,
                                                category = newMemoryCategory,
                                                isPinned = newMemoryPinned,
                                            )
                                            if (isNew) {
                                                localNewMemories = listOf(entry) + localNewMemories
                                            } else {
                                                onSaveMemory(entry)
                                            }
                                            newMemoryDraft = ""
                                            newMemoryKeywordsDraft = ""
                                        }
                                        .padding(horizontal = 13.dp, vertical = 7.dp),
                                    contentAlignment = Alignment.Center,
                                ) {
                                    Text("添加", fontSize = 12.5.sp, fontWeight = FontWeight.SemiBold, color = Color.White, maxLines = 1)
                                }
                            }
                        }

                        // Memory List (Editable & Deletable by User)
                        for (mem in displayedMemories) {
                            Column(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clip(RoundedCornerShape(12.dp))
                                    .background(palette.sheetBg)
                                    .border(0.6.dp, palette.controlBorder, RoundedCornerShape(12.dp))
                                    .padding(11.dp),
                                verticalArrangement = Arrangement.spacedBy(5.dp),
                            ) {
                                Row(
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.SpaceBetween,
                                    modifier = Modifier.fillMaxWidth(),
                                ) {
                                    Row(
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                                        modifier = Modifier.clickable {
                                            val toggled = mem.copy(isPinned = !mem.isPinned)
                                            if (isNew) {
                                                localNewMemories = localNewMemories.map { if (it.id == mem.id) toggled else it }
                                            } else {
                                                onSaveMemory(toggled)
                                            }
                                        },
                                    ) {
                                        Text(
                                            text = mem.category,
                                            fontSize = 10.5.sp,
                                            fontWeight = FontWeight.SemiBold,
                                            color = palette.brandText,
                                            modifier = Modifier
                                                .clip(RoundedCornerShape(5.dp))
                                                .background(palette.brand.copy(alpha = 0.13f))
                                                .padding(horizontal = 5.dp, vertical = 1.5.dp),
                                        )
                                        Icon(
                                            imageVector = Icons.Rounded.PushPin,
                                            contentDescription = null,
                                            tint = if (mem.isPinned) palette.brand else palette.labelTertiary,
                                            modifier = Modifier.size(13.dp),
                                        )
                                        Text(
                                            text = if (mem.slotKey.isNotBlank()) "实时槽位·${mem.slotKey}"
                                            else if (mem.isPinned) "常驻" else "按需唤醒",
                                            fontSize = 11.sp,
                                            fontWeight = FontWeight.SemiBold,
                                            color = if (mem.isPinned || mem.slotKey.isNotBlank()) palette.brandText else palette.labelTertiary,
                                        )
                                    }
                                    Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                                        Icon(
                                            imageVector = Icons.Rounded.Edit,
                                            contentDescription = "编辑记忆",
                                            tint = palette.labelSecondary,
                                            modifier = Modifier.size(15.dp).clickable { editingMemoryItem = mem },
                                        )
                                        Icon(
                                            imageVector = Icons.Rounded.Delete,
                                            contentDescription = "删除记忆",
                                            tint = palette.error,
                                            modifier = Modifier.size(15.dp).clickable {
                                                if (isNew) {
                                                    localNewMemories = localNewMemories.filterNot { it.id == mem.id }
                                                } else {
                                                    onDeleteMemory(mem.id)
                                                }
                                            },
                                        )
                                    }
                                }
                                Text(mem.content, fontSize = 13.sp, color = palette.labelPrimary, lineHeight = 18.sp)
                                if (mem.keywords.isNotEmpty()) {
                                    Text(
                                        text = "关键词：${mem.keywords.joinToString(" · ")}",
                                        fontSize = 11.sp,
                                        color = palette.labelTertiary,
                                    )
                                }
                            }
                        }
                    }

                    Spacer(modifier = Modifier.height(28.dp))
                }
                Box(
                    modifier = Modifier
                        .align(Alignment.BottomCenter)
                        .fillMaxWidth()
                        .height(18.dp)
                        .background(editorBottomFade),
                )
                }

                // Inline Memory Edit Dialog
                editingMemoryItem?.let { targetMem ->
                    var editContent by remember(targetMem.id) { mutableStateOf(targetMem.content) }
                    var editKws by remember(targetMem.id) { mutableStateOf(targetMem.keywords.joinToString("、")) }
                    var editCat by remember(targetMem.id) { mutableStateOf(targetMem.category) }
                    AlertDialog(
                        onDismissRequest = { editingMemoryItem = null },
                        title = { NuwaProvideFontScale { Text("修改角色记忆", fontSize = 16.sp, fontWeight = FontWeight.SemiBold) } },
                        text = {
                            NuwaProvideFontScale {
                            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                                FlowRow(
                                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                                    verticalArrangement = Arrangement.spacedBy(6.dp),
                                ) {
                                    for (cat in CharacterMemoryEntry.CATEGORIES) {
                                        NuwaSelectChip(
                                            label = cat,
                                            selected = editCat == cat,
                                            onClick = { editCat = cat },
                                        )
                                    }
                                }
                                OutlinedTextField(
                                    value = editContent,
                                    onValueChange = { editContent = it },
                                    label = { Text("记忆内容") },
                                    minLines = 3,
                                    modifier = Modifier.fillMaxWidth(),
                                )
                                OutlinedTextField(
                                    value = editKws,
                                    onValueChange = { editKws = it },
                                    label = { Text("关键词（顿号分隔）") },
                                    singleLine = true,
                                    modifier = Modifier.fillMaxWidth(),
                                )
                            }
                            }
                        },
                        confirmButton = {
                            NuwaProvideFontScale {
                            TextButton(
                                enabled = editContent.trim().isNotEmpty(),
                                onClick = {
                                    val kws = editKws.split(Regex("""[、,，/｜|\s]+""")).map { it.trim() }.filter { it.isNotEmpty() }
                                    val updated = targetMem.copy(content = editContent.trim(), keywords = kws, category = editCat)
                                    if (isNew) {
                                        localNewMemories = localNewMemories.map { if (it.id == updated.id) updated else it }
                                    } else {
                                        onSaveMemory(updated)
                                    }
                                    editingMemoryItem = null
                                },
                            ) { Text("保存") }
                            }
                        },
                        dismissButton = {
                            NuwaProvideFontScale {
                            TextButton(onClick = { editingMemoryItem = null }) { Text("取消") }
                            }
                        },
                    )
                }
            }
        }
    }
}

// MARK: - 4. Creation Group & Worldbook + Local Knowledge Engine Live Sandbox Sheet

@OptIn(ExperimentalMaterial3Api::class, ExperimentalLayoutApi::class)
@Composable
fun CreationGroupWorldbookSheet(
    studioState: CreationStudioUiState,
    initialGroup: CreationGroup?,
    onDismiss: () -> Unit,
    onSaveGroup: (CreationGroup) -> Unit,
    onDeleteGroup: (String) -> Unit,
    onSaveWorldbookEntry: (WorldbookEntry) -> Unit,
    onDeleteWorldbookEntry: (String) -> Unit,
    onRequestCreateCharacterForGroup: (String) -> Unit,
    onStartCreationSession: (String) -> Unit,
    onPreviewKnowledge: suspend (groupId: String, query: String, characterId: String?) -> KnowledgeRetrievalResult,
    onExportPackage: (String) -> Unit = {},
    onImportPackageUri: (Uri, String?) -> Unit = { _, _ -> },
) {
    val palette = LocalNuwaPalette.current
    val scrollRef = remember {
        object {
            var provider: () -> Int = { 0 }
        }
    }

    val isCreatingNewGroup = initialGroup == null
    val groupId = remember(initialGroup) { initialGroup?.id ?: UUID.randomUUID().toString() }
    val liveGroup = studioState.creationGroups.firstOrNull { it.id == groupId } ?: initialGroup

    var groupName by remember(groupId) { mutableStateOf(liveGroup?.name.orEmpty()) }
    var groupDesc by remember(groupId) { mutableStateOf(liveGroup?.description.orEmpty()) }
    var selectedCharIds by remember(groupId, liveGroup?.characterIds) {
        mutableStateOf(liveGroup?.characterIds?.toSet() ?: studioState.characters.map { it.id }.toSet())
    }
    var activeTab by remember(isCreatingNewGroup) { mutableIntStateOf(if (isCreatingNewGroup) 0 else 1) }

    val entries = studioState.worldbookByGroupId[groupId].orEmpty()
    var editingLore by remember { mutableStateOf<WorldbookEntry?>(null) }
    var creatingNewLore by remember { mutableStateOf(false) }
    var selectedLoreCategory by remember(groupId) { mutableStateOf<String?>(null) }
    var confirmDeleteGroup by remember { mutableStateOf(false) }
    var confirmDeleteLore by remember { mutableStateOf<WorldbookEntry?>(null) }

    val jsonImportLauncher = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri: Uri? ->
        if (uri != null) {
            onImportPackageUri(uri, if (liveGroup != null) groupId else null)
        }
    }

    // Dynamic default test query tailored to the current project's worldbook & cast
    val defaultSandboxQuery = remember(groupId, entries.size) {
        when {
            entries.isNotEmpty() -> {
                val kws = entries.flatMap { it.keywords }.distinct().take(6)
                if (kws.isNotEmpty()) "当前剧情提到了 ${kws.joinToString("、")}，看看各角色各自能回忆起什么设定？"
                else "测试「${liveGroup?.name.orEmpty()}」世界书的触发与信息迷雾隔离效果。"
            }
            else -> "输入包含世界书关键词或角色记忆的测试句子，实时检验本地召回与机密屏蔽效果。"
        }
    }
    var sandboxQuery by remember(groupId) { mutableStateOf(defaultSandboxQuery) }
    var sandboxPerspectiveCharId by remember { mutableStateOf<String?>(null) } // null = Director Main Session
    var sandboxResult by remember { mutableStateOf<KnowledgeRetrievalResult?>(null) }

    LaunchedEffect(activeTab, sandboxQuery, sandboxPerspectiveCharId, entries, liveGroup, studioState.characters) {
        if (activeTab == 2 && liveGroup != null) {
            sandboxResult = onPreviewKnowledge(groupId, sandboxQuery, sandboxPerspectiveCharId)
        }
    }

    NuwaPullDownSheetDialog(
        onDismiss = onDismiss,
        topMarginDp = 18.dp,
        scrollPositionPxProvider = { scrollRef.provider() },
        onBackOverride = {
            if (creatingNewLore || editingLore != null) {
                creatingNewLore = false
                editingLore = null
                true
            } else {
                false
            }
        },
    ) { dismissSmooth, headerDragModifier ->
        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(top = 4.dp, start = 16.dp, end = 16.dp),
        ) {
            // Header (always pull-to-dismiss even when body is scrolled)
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .then(headerDragModifier)
                    .padding(bottom = 12.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                    Text(
                        text = if (isCreatingNewGroup && liveGroup == null) "新建项目" else (liveGroup?.name ?: groupName),
                        fontSize = 17.5.sp,
                        fontWeight = FontWeight.Bold,
                        color = palette.labelPrimary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    Text(
                        text = "世界书、登场角色与视角隔离",
                        fontSize = 12.sp,
                        color = palette.labelSecondary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                    if (liveGroup != null) {
                        Box(
                            modifier = Modifier
                                .size(34.dp)
                                .nuwaPillSurface(palette, destructive = true)
                                .clickable { confirmDeleteGroup = true },
                            contentAlignment = Alignment.Center,
                        ) {
                            Icon(
                                imageVector = Icons.Rounded.Delete,
                                contentDescription = "删除项目",
                                tint = palette.error,
                                modifier = Modifier.size(16.dp),
                            )
                        }
                        Box(
                            modifier = Modifier
                                .heightIn(min = 34.dp)
                                .clip(CircleShape)
                                .background(palette.brand)
                                .clickable {
                                    dismissSmooth()
                                    onStartCreationSession(groupId)
                                }
                                .padding(horizontal = 12.dp, vertical = 6.dp),
                            contentAlignment = Alignment.Center,
                        ) {
                            Text("开始创作", fontSize = 12.5.sp, fontWeight = FontWeight.SemiBold, color = Color.White, maxLines = 1)
                        }
                    }
                    Box(
                        modifier = Modifier
                            .size(34.dp)
                            .nuwaGlassSurface(palette, CircleShape, elevation = 3.dp)
                            .clickable(onClick = dismissSmooth),
                        contentAlignment = Alignment.Center,
                    ) {
                        Icon(Icons.Rounded.Close, contentDescription = "关闭", tint = palette.labelPrimary, modifier = Modifier.size(17.dp))
                    }
                }
            }

            // Segmented Tabs
            if (liveGroup != null) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(bottom = 12.dp)
                        .clip(RoundedCornerShape(14.dp))
                        .background(palette.controlFill)
                        .border(0.75.dp, palette.controlBorder, RoundedCornerShape(14.dp))
                        .padding(3.dp),
                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    val tabs = listOf("项目与角色", "世界书 (${entries.size})", "知识库实测")
                    tabs.forEachIndexed { idx, title ->
                        val sel = activeTab == idx
                        Box(
                            modifier = Modifier
                                .weight(1f)
                                .heightIn(min = 34.dp)
                                .clip(RoundedCornerShape(10.dp))
                                .background(if (sel) palette.brand else Color.Transparent)
                                .clickable { activeTab = idx }
                                .padding(horizontal = 4.dp, vertical = 7.dp),
                            contentAlignment = Alignment.Center,
                        ) {
                            Text(
                                text = title,
                                fontSize = 12.5.sp,
                                fontWeight = if (sel) FontWeight.SemiBold else FontWeight.Medium,
                                color = if (sel) Color.White else palette.labelSecondary,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                    }
                }
            }

            when (activeTab) {
                0 -> {
                    val infoScrollState = rememberScrollState()
                    SideEffect { scrollRef.provider = { infoScrollState.value } }
                    Column(
                        modifier = Modifier.weight(1f).verticalScroll(infoScrollState),
                        verticalArrangement = Arrangement.spacedBy(12.dp),
                    ) {
                        // Quick JSON Import / Export Row
                        FlowRow(
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                            verticalArrangement = Arrangement.spacedBy(6.dp),
                        ) {
                            Row(
                                modifier = Modifier
                                    .heightIn(min = 32.dp)
                                    .nuwaPillSurface(palette)
                                    .clickable { jsonImportLauncher.launch(arrayOf("application/json", "text/*", "*/*")) }
                                    .padding(horizontal = 11.dp, vertical = 6.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(4.dp),
                            ) {
                                Icon(Icons.Rounded.Upload, contentDescription = null, tint = palette.labelPrimary, modifier = Modifier.size(14.dp))
                                Text("导入项目/世界书 JSON", fontSize = 12.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary)
                            }
                            if (liveGroup != null) {
                                Row(
                                    modifier = Modifier
                                        .heightIn(min = 32.dp)
                                        .nuwaPillSurface(palette)
                                        .clickable { onExportPackage(groupId) }
                                        .padding(horizontal = 11.dp, vertical = 6.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                                ) {
                                    Icon(Icons.Rounded.Download, contentDescription = null, tint = palette.labelPrimary, modifier = Modifier.size(14.dp))
                                    Text("导出本项目 JSON", fontSize = 12.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary)
                                }
                            }
                        }

                        OutlinedTextField(
                            value = groupName,
                            onValueChange = { groupName = it },
                            label = { Text("项目名称（必填）") },
                            placeholder = { Text("例如：我的长篇创作项目") },
                            singleLine = true,
                            modifier = Modifier.fillMaxWidth(),
                        )
                        OutlinedTextField(
                            value = groupDesc,
                            onValueChange = { groupDesc = it },
                            label = { Text("世界观基调 / 企划简介") },
                            placeholder = { Text("简述故事时代背景、核心冲突或文风基调…") },
                            minLines = 2,
                            maxLines = 5,
                            modifier = Modifier.fillMaxWidth(),
                        )

                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.SpaceBetween,
                        ) {
                            Text("挂载至本项目的角色卡", fontSize = 14.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                            Text(
                                text = "+ 新建角色卡",
                                fontSize = 12.sp,
                                fontWeight = FontWeight.SemiBold,
                                color = palette.brandText,
                                modifier = Modifier
                                    .clip(CircleShape)
                                    .background(palette.brand.copy(alpha = 0.14f))
                                    .clickable {
                                        if (groupName.trim().isNotEmpty() && liveGroup == null) {
                                            onSaveGroup(
                                                CreationGroup(
                                                    id = groupId,
                                                    name = groupName.trim(),
                                                    description = groupDesc.trim(),
                                                    characterIds = selectedCharIds.toList(),
                                                )
                                            )
                                        }
                                        onRequestCreateCharacterForGroup(groupId)
                                    }
                                    .padding(horizontal = 10.dp, vertical = 4.5.dp),
                            )
                        }

                        val missing = remember(selectedCharIds, studioState.characters) {
                            selectedCharIds - studioState.characters.mapTo(hashSetOf()) { it.id }
                        }
                        if (missing.isNotEmpty()) {
                            Text(
                                "有 ${missing.size} 位指定角色已不可用。请重新选择角色，或移除失效关联。清空名单并保存后，项目可使用全部角色。",
                                fontSize = 12.5.sp,
                                color = palette.labelSecondary,
                            )
                            TextButton(onClick = { selectedCharIds = selectedCharIds - missing }) {
                                Text(if (missing.size == selectedCharIds.size) "改为允许全部角色" else "移除失效关联")
                            }
                        } else if (selectedCharIds.isEmpty()) {
                            Text("未指定角色时，项目可使用全部角色。", fontSize = 12.5.sp, color = palette.labelSecondary)
                        }
                        if (studioState.characters.isEmpty()) {
                            Text("暂无角色卡，保存项目后可随时新建角色并挂载。", fontSize = 12.5.sp, color = palette.labelTertiary)
                        } else {
                            for (c in studioState.characters) {
                                val checked = c.id in selectedCharIds
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .clip(RoundedCornerShape(14.dp))
                                        .background(if (checked) palette.toggleActiveFill else palette.cardBg)
                                        .border(
                                            width = if (checked) 1.dp else 0.75.dp,
                                            color = if (checked) palette.brand else palette.controlBorder,
                                            shape = RoundedCornerShape(14.dp),
                                        )
                                        .clickable {
                                            selectedCharIds = if (checked) selectedCharIds - c.id else selectedCharIds + c.id
                                        }
                                        .padding(11.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                                ) {
                                    CharacterAvatarBadge(name = c.name, preset = c.avatarPreset, avatarUri = c.avatarUri, size = 36.dp)
                                    Column(modifier = Modifier.weight(1f)) {
                                        Text(c.name, fontSize = 14.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                                        Text(c.combinedPersona, fontSize = 12.sp, color = palette.labelSecondary, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                    }
                                    if (checked) {
                                        Icon(Icons.Rounded.Check, contentDescription = "已关联", tint = palette.brand, modifier = Modifier.size(18.dp))
                                    }
                                }
                            }
                        }

                        Box(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(RoundedCornerShape(12.dp))
                                .background(if (groupName.trim().isNotEmpty()) palette.brand else palette.controlBorder)
                                .clickable(enabled = groupName.trim().isNotEmpty()) {
                                    onSaveGroup(
                                        CreationGroup(
                                            id = groupId,
                                            name = groupName.trim(),
                                            description = groupDesc.trim(),
                                            characterIds = selectedCharIds.toList(),
                                            createdAt = liveGroup?.createdAt ?: System.currentTimeMillis(),
                                        )
                                    )
                                    if (isCreatingNewGroup) activeTab = 1
                                }
                                .padding(vertical = 12.dp),
                            contentAlignment = Alignment.Center,
                        ) {
                            Text(
                                text = if (liveGroup == null) "创建项目并进入世界书配置" else "保存项目设置",
                                fontSize = 14.sp,
                                fontWeight = FontWeight.SemiBold,
                                color = Color.White,
                            )
                        }
                        Spacer(modifier = Modifier.height(24.dp))
                    }
                }

                1 -> {
                    // Worldbook Entries Tab
                    if (creatingNewLore || editingLore != null) {
                        val base = editingLore
                        var title by remember(base) { mutableStateOf(base?.title.orEmpty()) }
                        var category by remember(base) { mutableStateOf(base?.category ?: "设定") }
                        var keywordsRaw by remember(base) { mutableStateOf(base?.keywords?.joinToString("、").orEmpty()) }
                        var content by remember(base) { mutableStateOf(base?.content.orEmpty()) }
                        var activation by remember(base) { mutableStateOf(base?.activationMode ?: LoreActivationMode.KEYWORD) }
                        var visibility by remember(base) { mutableStateOf(base?.visibilityScope ?: LoreVisibilityScope.ALL_CHARACTERS) }
                        var allowedChars by remember(base) { mutableStateOf(base?.allowedCharacterIds?.toSet().orEmpty()) }
                        var priority by remember(base) { mutableIntStateOf(base?.priority ?: 70) }
                        var enabled by remember(base) { mutableStateOf(base?.enabled ?: true) }

                        val loreEditorScroll = rememberScrollState()
                        SideEffect { scrollRef.provider = { loreEditorScroll.value } }
                        Column(
                            modifier = Modifier.weight(1f).verticalScroll(loreEditorScroll),
                            verticalArrangement = Arrangement.spacedBy(10.dp),
                        ) {
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                horizontalArrangement = Arrangement.SpaceBetween,
                                verticalAlignment = Alignment.CenterVertically,
                            ) {
                                TextButton(onClick = {
                                    creatingNewLore = false
                                    editingLore = null
                                }) { Text("取消") }
                                Text(if (base == null) "新增世界书词条" else "编辑世界书词条", fontSize = 15.5.sp, fontWeight = FontWeight.Bold)
                                TextButton(
                                    enabled = title.trim().isNotEmpty() && content.trim().isNotEmpty(),
                                    onClick = {
                                        val kws = keywordsRaw.split(Regex("""[、,，/｜|\s]+""")).map { it.trim() }.filter { it.isNotEmpty() }
                                        onSaveWorldbookEntry(
                                            WorldbookEntry(
                                                id = base?.id ?: UUID.randomUUID().toString(),
                                                createdAt = base?.createdAt ?: System.currentTimeMillis(),
                                                groupId = groupId,
                                                title = title.trim(),
                                                category = category.trim().ifEmpty { "设定" },
                                                content = content.trim(),
                                                keywords = kws,
                                                activationMode = activation,
                                                visibilityScope = visibility,
                                                allowedCharacterIds = allowedChars.toList(),
                                                priority = priority,
                                                enabled = enabled,
                                            )
                                        )
                                        creatingNewLore = false
                                        editingLore = null
                                    },
                                ) { Text("保存词条", fontWeight = FontWeight.Bold) }
                            }

                            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                OutlinedTextField(
                                    value = title,
                                    onValueChange = { title = it },
                                    label = { Text("词条标题") },
                                    singleLine = true,
                                    modifier = Modifier.weight(1.6f),
                                )
                                OutlinedTextField(
                                    value = category,
                                    onValueChange = { category = it },
                                    label = { Text("分类") },
                                    singleLine = true,
                                    modifier = Modifier.weight(1f),
                                )
                            }

                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.SpaceBetween,
                            ) {
                                Column {
                                    Text("启用该词条", fontSize = 13.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                                    Text("临时关闭后不参与检索，保留设定正文", fontSize = 11.5.sp, color = palette.labelTertiary)
                                }
                                Switch(checked = enabled, onCheckedChange = { enabled = it })
                            }

                            Text("触发与装载策略", fontSize = 13.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                                for (mode in LoreActivationMode.entries) {
                                    NuwaSelectChip(
                                        label = mode.labelZh,
                                        selected = activation == mode,
                                        onClick = { activation = mode },
                                    )
                                }
                            }

                            Text("注入优先级（预算满时优先保留高优先级）", fontSize = 13.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                                listOf(35 to "低 (35)", 70 to "常规 (70)", 95 to "最高 (95)").forEach { (valP, lbl) ->
                                    NuwaSelectChip(
                                        label = lbl,
                                        selected = (valP == 35 && priority < 55) || (valP == 70 && priority in 55..85) || (valP == 95 && priority > 85),
                                        onClick = { priority = valP },
                                    )
                                }
                            }

                            if (activation != LoreActivationMode.ALWAYS) {
                                OutlinedTextField(
                                    value = keywordsRaw,
                                    onValueChange = { keywordsRaw = it },
                                    label = { Text("触发关键词 / 别名（顿号分隔）") },
                                    placeholder = { Text("例如：核心道具、组织名称、关键地点") },
                                    singleLine = true,
                                    modifier = Modifier.fillMaxWidth(),
                                )
                            }

                            Text("角色知情权限（信息迷雾隔离）", fontSize = 13.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                                for (scope in LoreVisibilityScope.entries) {
                                    NuwaSelectChip(
                                        label = scope.labelZh,
                                        selected = visibility == scope,
                                        onClick = { visibility = scope },
                                    )
                                }
                            }

                            if (visibility == LoreVisibilityScope.SPECIFIC_CHARACTERS) {
                                FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                                    for (c in studioState.characters) {
                                        val ok = c.id in allowedChars
                                        NuwaSelectChip(
                                            label = c.name,
                                            selected = ok,
                                            onClick = { allowedChars = if (ok) allowedChars - c.id else allowedChars + c.id },
                                        )
                                    }
                                }
                            }

                            OutlinedTextField(
                                value = content,
                                onValueChange = { content = it },
                                label = { Text("世界书设定正文") },
                                placeholder = { Text("输入该设定的具体规则、背景渊源或隐藏伏笔…") },
                                minLines = 4,
                                maxLines = 10,
                                modifier = Modifier.fillMaxWidth(),
                            )
                            Spacer(modifier = Modifier.height(24.dp))
                        }
                    } else {
                        val categories = remember(entries) { entries.map { it.category }.distinct() }
                        val filteredEntries = remember(entries, selectedLoreCategory) {
                            if (selectedLoreCategory == null) entries else entries.filter { it.category == selectedLoreCategory }
                        }
                        val enabledCount = remember(entries) { entries.count { it.enabled } }

                        Row(
                            modifier = Modifier.fillMaxWidth().padding(bottom = 8.dp),
                            horizontalArrangement = Arrangement.SpaceBetween,
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Text("已启用 $enabledCount / ${entries.size} 条", fontSize = 12.5.sp, color = palette.labelSecondary, maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f))
                            Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                                Box(
                                    modifier = Modifier
                                        .heightIn(min = 32.dp)
                                        .nuwaPillSurface(palette)
                                        .clickable { jsonImportLauncher.launch(arrayOf("application/json", "text/*", "*/*")) }
                                        .padding(horizontal = 11.dp, vertical = 6.dp),
                                    contentAlignment = Alignment.Center,
                                ) {
                                    Text("导入", fontSize = 12.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary, maxLines = 1)
                                }
                                Row(
                                    modifier = Modifier
                                        .heightIn(min = 32.dp)
                                        .clip(CircleShape)
                                        .background(palette.brand)
                                        .clickable { creatingNewLore = true }
                                        .padding(horizontal = 12.dp, vertical = 6.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                                ) {
                                    Icon(Icons.Rounded.Add, contentDescription = null, tint = Color.White, modifier = Modifier.size(15.dp))
                                    Text("新增词条", fontSize = 12.5.sp, fontWeight = FontWeight.SemiBold, color = Color.White, maxLines = 1)
                                }
                            }
                        }

                        if (categories.size > 1) {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(bottom = 8.dp)
                                    .horizontalScroll(rememberScrollState()),
                                horizontalArrangement = Arrangement.spacedBy(6.dp),
                            ) {
                                NuwaSelectChip(
                                    label = "全部 (${entries.size})",
                                    selected = selectedLoreCategory == null,
                                    onClick = { selectedLoreCategory = null },
                                )
                                for (cat in categories) {
                                    NuwaSelectChip(
                                        label = cat,
                                        selected = selectedLoreCategory == cat,
                                        onClick = { selectedLoreCategory = if (selectedLoreCategory == cat) null else cat },
                                    )
                                }
                            }
                        }

                        val loreListState = rememberLazyListState()
                        SideEffect {
                            scrollRef.provider = {
                                if (loreListState.firstVisibleItemIndex > 0) 10_000
                                else loreListState.firstVisibleItemScrollOffset
                            }
                        }
                        LazyColumn(
                            state = loreListState,
                            modifier = Modifier.weight(1f),
                            verticalArrangement = Arrangement.spacedBy(10.dp),
                            contentPadding = PaddingValues(bottom = 24.dp),
                        ) {
                            items(filteredEntries, key = { it.id }) { entry ->
                                Column(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .alpha(if (entry.enabled) 1f else 0.52f)
                                        .clip(RoundedCornerShape(16.dp))
                                        .background(palette.cardBg)
                                        .border(0.75.dp, palette.controlBorder, RoundedCornerShape(16.dp))
                                        .clickable { editingLore = entry }
                                        .padding(14.dp),
                                    verticalArrangement = Arrangement.spacedBy(6.dp),
                                ) {
                                    Row(
                                        modifier = Modifier.fillMaxWidth(),
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.SpaceBetween,
                                    ) {
                                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp), modifier = Modifier.weight(1f)) {
                                            Text(
                                                text = entry.category,
                                                fontSize = 10.5.sp,
                                                fontWeight = FontWeight.SemiBold,
                                                color = palette.brandText,
                                                modifier = Modifier
                                                    .clip(RoundedCornerShape(6.dp))
                                                    .background(palette.toggleActiveFill)
                                                    .padding(horizontal = 6.dp, vertical = 2.dp),
                                            )
                                            Text(entry.title, fontSize = 14.5.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                        }
                                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                            Text(
                                                text = if (entry.enabled) "启用" else "停用",
                                                fontSize = 11.sp,
                                                fontWeight = FontWeight.Medium,
                                                color = if (entry.enabled) palette.brandText else palette.labelTertiary,
                                                modifier = Modifier
                                                    .clip(CircleShape)
                                                    .background(if (entry.enabled) palette.toggleActiveFill else palette.controlFill)
                                                    .clickable { onSaveWorldbookEntry(entry.copy(enabled = !entry.enabled)) }
                                                    .padding(horizontal = 8.dp, vertical = 3.dp),
                                            )
                                            Icon(
                                                imageVector = Icons.Rounded.Delete,
                                                contentDescription = "删除词条",
                                                tint = palette.error,
                                                modifier = Modifier.size(16.dp).clickable { confirmDeleteLore = entry },
                                            )
                                        }
                                    }
                                    val metaSummary = buildString {
                                        append(entry.activationMode.labelZh)
                                        append(" · ")
                                        append(entry.visibilityScope.labelZh)
                                        if (entry.keywords.isNotEmpty()) {
                                            append(" · ")
                                            append(entry.keywords.take(4).joinToString("、"))
                                        }
                                    }
                                    Text(
                                        text = metaSummary,
                                        fontSize = 11.5.sp,
                                        color = palette.labelTertiary,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                    )
                                    Text(entry.content, fontSize = 13.sp, color = palette.labelSecondary, maxLines = 2, overflow = TextOverflow.Ellipsis, lineHeight = 19.sp)
                                }
                            }
                        }
                    }
                }

                2 -> {
                    // Live Local Knowledge Engine Sandbox
                    val sandboxScrollState = rememberScrollState()
                    SideEffect { scrollRef.provider = { sandboxScrollState.value } }
                    Column(
                        modifier = Modifier.weight(1f).verticalScroll(sandboxScrollState),
                        verticalArrangement = Arrangement.spacedBy(10.dp),
                    ) {
                        Text(
                            text = "输入剧情句子并切换视角，实时检验世界书与记忆召回效果：",
                            fontSize = 12.5.sp,
                            color = palette.labelSecondary,
                            lineHeight = 18.sp,
                        )
                        OutlinedTextField(
                            value = sandboxQuery,
                            onValueChange = { sandboxQuery = it },
                            label = { Text("模拟输入剧情或对话") },
                            minLines = 2,
                            maxLines = 4,
                            modifier = Modifier.fillMaxWidth(),
                        )

                        Text("检视视角", fontSize = 12.5.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                        FlowRow(
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                            verticalArrangement = Arrangement.spacedBy(6.dp),
                        ) {
                            NuwaSelectChip(
                                label = "主会话 (导演视角)",
                                selected = sandboxPerspectiveCharId == null,
                                leadingIcon = Icons.Rounded.SupervisorAccount,
                                onClick = { sandboxPerspectiveCharId = null },
                            )
                            val groupChars = if (selectedCharIds.isEmpty()) studioState.characters
                                else studioState.characters.filter { it.id in selectedCharIds }
                            for (c in groupChars) {
                                NuwaSelectChip(
                                    label = "${c.name} 视角",
                                    selected = sandboxPerspectiveCharId == c.id,
                                    leadingIcon = Icons.Rounded.Person,
                                    onClick = { sandboxPerspectiveCharId = c.id },
                                )
                            }
                        }

                        val res = sandboxResult
                        if (res != null) {
                            KnowledgeBucketCard(
                                title = "常驻核心与实时状态（${res.pinnedLore.size + res.pinnedMemories.size + res.activeStateMemories.size} 项）",
                                items = res.pinnedLore.map { "【世界书】${it.title}：${it.content}" } +
                                    res.pinnedMemories.map { "【角色常驻·${it.category}】${it.content}" } +
                                    res.activeStateMemories.map { "【实时状态·${it.slotKey}】${it.content}" },
                                accentColor = palette.brand,
                            )
                            KnowledgeBucketCard(
                                title = "关键词规则触发（${res.triggeredLore.size} 项）",
                                items = res.triggeredLore.map { "【${it.category}】${it.title}：${it.content}" },
                                accentColor = palette.amber,
                            )
                            KnowledgeBucketCard(
                                title = "本地全文检索唤醒（${res.ftsRecalledLore.size + res.recalledMemories.size} 项）",
                                items = res.ftsRecalledLore.map { "【世界书】${it.title}：${it.content}" } +
                                    res.recalledMemories.map { "【角色记忆·${it.category}】${it.content}" },
                                accentColor = palette.brandText,
                            )
                            if (res.blockedSecretTitles.isNotEmpty()) {
                                KnowledgeBucketCard(
                                    title = "信息迷雾已拦截（无权获知的机密：${res.blockedSecretTitles.size} 项）",
                                    items = res.blockedSecretTitles.map { "已对当前角色屏蔽：《$it》" },
                                    accentColor = palette.error,
                                    leadingIcon = Icons.Rounded.Lock,
                                )
                            }
                        }
                        Spacer(modifier = Modifier.height(24.dp))
                    }
                }
            }
        }
    }

    if (confirmDeleteGroup) {
        AlertDialog(
            onDismissRequest = { confirmDeleteGroup = false },
            title = { NuwaProvideFontScale { Text("删除项目「${liveGroup?.name ?: groupName}」") } },
            text = { NuwaProvideFontScale { Text("确定删除该项目及其全部世界书词条？已有角色卡与聊天记录不会被删除。") } },
            confirmButton = {
                NuwaProvideFontScale {
                TextButton(onClick = {
                    confirmDeleteGroup = false
                    onDeleteGroup(groupId)
                    onDismiss()
                }) { Text("删除", color = palette.error) }
                }
            },
            dismissButton = {
                NuwaProvideFontScale {
                TextButton(onClick = { confirmDeleteGroup = false }) { Text("取消") }
                }
            },
        )
    }

    confirmDeleteLore?.let { targetLore ->
        AlertDialog(
            onDismissRequest = { confirmDeleteLore = null },
            title = { NuwaProvideFontScale { Text("删除世界书词条") } },
            text = { NuwaProvideFontScale { Text("确认删除《${targetLore.title}》？如果只是暂时不用，可以先点击「启用/停用」关闭它。") } },
            confirmButton = {
                NuwaProvideFontScale {
                TextButton(onClick = {
                    onDeleteWorldbookEntry(targetLore.id)
                    confirmDeleteLore = null
                }) { Text("删除", color = palette.error) }
                }
            },
            dismissButton = {
                NuwaProvideFontScale {
                TextButton(onClick = { confirmDeleteLore = null }) { Text("取消") }
                }
            },
        )
    }
}

@Composable
private fun KnowledgeBucketCard(
    title: String,
    items: List<String>,
    accentColor: Color,
    leadingIcon: ImageVector? = null,
) {
    val palette = LocalNuwaPalette.current
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(14.dp))
            .background(palette.cardBg)
            .border(0.75.dp, accentColor.copy(alpha = 0.35f), RoundedCornerShape(14.dp))
            .padding(12.dp),
        verticalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            if (leadingIcon != null) {
                Icon(leadingIcon, contentDescription = null, tint = accentColor, modifier = Modifier.size(14.dp))
            } else {
                Box(modifier = Modifier.size(7.dp).clip(CircleShape).background(accentColor))
            }
            Text(title, fontSize = 12.5.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
        }
        if (items.isEmpty()) {
            Text("本层未触发条目", fontSize = 11.5.sp, color = palette.labelTertiary)
        } else {
            for (line in items) {
                Text("• $line", fontSize = 12.sp, color = palette.labelSecondary, maxLines = 3, overflow = TextOverflow.Ellipsis, lineHeight = 17.sp)
            }
        }
    }
}

// MARK: - 5. In-Chat Role / Creation Welcome Hero, Composer Bar & Timeline Character Call Cards

@Composable
fun ActiveRoleCreationComposerBar(
    binding: SessionCreationBinding,
    studioState: CreationStudioUiState,
    hasMessages: Boolean,
    onOpenCharacterCard: (CharacterCard) -> Unit,
    onExtractCharacterMemory: (String) -> Unit,
    onOpenWorldbook: (CreationGroup) -> Unit,
    onMentionCharacter: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val palette = LocalNuwaPalette.current
    val group = studioState.groupById(binding.groupId)

    Row(
        modifier = modifier
            .widthIn(max = 760.dp)
            .fillMaxWidth()
            .padding(horizontal = 16.dp)
            .padding(bottom = 6.dp)
            .horizontalScroll(rememberScrollState()),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        when (binding.mode) {
            SessionRoleMode.CHARACTER_CHAT -> {
                val charCard = studioState.characterById(binding.characterId) ?: return
                val isExtracting = studioState.extractingMemoryCharacterId == charCard.id
                Row(
                    modifier = Modifier
                        .nuwaGlassSurface(palette, CircleShape, elevation = 3.dp)
                        .clickable { onOpenCharacterCard(charCard) }
                        .padding(start = 5.dp, end = 11.dp, top = 4.dp, bottom = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    CharacterAvatarBadge(name = charCard.name, preset = charCard.avatarPreset, avatarUri = charCard.avatarUri, size = 22.dp)
                    Text(charCard.name, fontSize = 12.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                    Text("记忆 ${charCard.memories.size} · 知识库", fontSize = 11.sp, color = palette.brandText)
                }
                if (hasMessages) {
                    Row(
                        modifier = Modifier
                            .nuwaGlassSurface(palette, CircleShape, elevation = 3.dp)
                            .clickable(enabled = !isExtracting) { onExtractCharacterMemory(charCard.id) }
                            .padding(horizontal = 10.dp, vertical = 5.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(4.dp),
                    ) {
                        if (isExtracting) {
                            CircularProgressIndicator(modifier = Modifier.size(11.dp), strokeWidth = 1.6.dp, color = palette.brand)
                        } else {
                            Icon(Icons.Rounded.AutoAwesome, contentDescription = null, tint = palette.brand, modifier = Modifier.size(13.dp))
                        }
                        Text(if (isExtracting) "整理记忆中…" else "提炼关键记忆", fontSize = 11.5.sp, fontWeight = FontWeight.Medium, color = palette.brandText)
                    }
                }
                if (group != null) {
                    Row(
                        modifier = Modifier
                            .nuwaGlassSurface(palette, CircleShape, elevation = 3.dp)
                            .clickable { onOpenWorldbook(group) }
                            .padding(horizontal = 10.dp, vertical = 5.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(4.dp),
                    ) {
                        Icon(Icons.Rounded.Book, contentDescription = null, tint = palette.labelSecondary, modifier = Modifier.size(13.dp))
                        Text(group.name, fontSize = 11.5.sp, color = palette.labelSecondary)
                    }
                }
            }

            SessionRoleMode.CREATION_SESSION -> {
                if (group == null) return
                val loreCount = studioState.worldbookByGroupId[group.id]?.size ?: 0
                val cast = studioState.castFor(group)
                Row(
                    modifier = Modifier
                        .nuwaGlassSurface(palette, CircleShape, elevation = 3.dp)
                        .clickable { onOpenWorldbook(group) }
                        .padding(horizontal = 11.dp, vertical = 5.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(5.dp),
                ) {
                    Icon(Icons.AutoMirrored.Rounded.MenuBook, contentDescription = null, tint = palette.brand, modifier = Modifier.size(13.5.dp))
                    Text(group.name, fontSize = 12.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                    Text("世界书 $loreCount", fontSize = 11.sp, color = palette.brandText)
                }
                for (c in cast) {
                    Row(
                        modifier = Modifier
                            .nuwaGlassSurface(palette, CircleShape, elevation = 3.dp)
                            .clickable { onMentionCharacter(c.name) }
                            .padding(start = 4.dp, end = 9.dp, top = 3.5.dp, bottom = 3.5.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(5.dp),
                    ) {
                        CharacterAvatarBadge(name = c.name, preset = c.avatarPreset, avatarUri = c.avatarUri, size = 20.dp)
                        Text("@${c.name}", fontSize = 11.5.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary)
                    }
                }
            }
        }
    }
}

@Composable
fun RoleCreationWelcomeOverlay(
    binding: SessionCreationBinding,
    studioState: CreationStudioUiState,
    topClearance: Dp,
    bottomClearance: Dp,
    onFillStarterPrompt: (String) -> Unit,
    onOpenCharacterCard: (CharacterCard) -> Unit,
    onOpenWorldbook: (CreationGroup) -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val group = studioState.groupById(binding.groupId)

    Box(
        modifier = Modifier
            .fillMaxWidth()
            .fillMaxHeight()
            .padding(top = topClearance + 16.dp, bottom = bottomClearance + 44.dp, start = 20.dp, end = 20.dp),
        contentAlignment = Alignment.Center,
    ) {
        Column(
            modifier = Modifier
                .widthIn(max = 520.dp)
                .fillMaxWidth()
                .clip(RoundedCornerShape(22.dp))
                .background(palette.cardBg)
                .border(0.75.dp, palette.controlBorder, RoundedCornerShape(22.dp))
                .padding(22.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            when (binding.mode) {
                SessionRoleMode.CHARACTER_CHAT -> {
                    val charCard = studioState.characterById(binding.characterId) ?: return@Box
                    CharacterAvatarBadge(
                        name = charCard.name,
                        preset = charCard.avatarPreset,
                        avatarUri = charCard.avatarUri,
                        size = 64.dp,
                        modifier = Modifier
                            .clip(CircleShape)
                            .clickable { onOpenCharacterCard(charCard) },
                    )
                    Text(charCard.name, fontSize = 20.sp, fontWeight = FontWeight.Bold, color = palette.labelPrimary, textAlign = TextAlign.Center)
                    Text(
                        text = charCard.combinedPersona,
                        fontSize = 13.sp,
                        color = palette.labelSecondary,
                        textAlign = TextAlign.Center,
                        maxLines = 3,
                        overflow = TextOverflow.Ellipsis,
                        lineHeight = 19.sp,
                    )
                    if (charCard.openingGreeting.isNotBlank()) {
                        Column(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(RoundedCornerShape(14.dp))
                                .background(palette.sheetBg)
                                .border(0.75.dp, palette.controlBorder, RoundedCornerShape(14.dp))
                                .padding(horizontal = 14.dp, vertical = 11.dp),
                            verticalArrangement = Arrangement.spacedBy(4.dp),
                        ) {
                            Text(
                                text = "${charCard.name} · 开场白",
                                fontSize = 11.sp,
                                fontWeight = FontWeight.SemiBold,
                                color = palette.brandText,
                            )
                            Text(
                                text = charCard.openingGreeting,
                                fontSize = 13.5.sp,
                                color = palette.labelPrimary,
                                lineHeight = 20.sp,
                            )
                        }
                    }
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Text(
                            text = "已载入记忆 ${charCard.memories.size} 条 · 查看角色卡",
                            fontSize = 12.sp,
                            fontWeight = FontWeight.Medium,
                            color = palette.brandText,
                            modifier = Modifier
                                .clip(CircleShape)
                                .background(palette.toggleActiveFill)
                                .clickable { onOpenCharacterCard(charCard) }
                                .padding(horizontal = 13.dp, vertical = 6.dp),
                        )
                    }
                    if (charCard.openingGreeting.isBlank()) {
                        val prompt1 = "你好，${charCard.name}，现在情况怎么样？"
                        StarterPromptChip(text = prompt1, onClick = { onFillStarterPrompt(prompt1) })
                    }
                }

                SessionRoleMode.CREATION_SESSION -> {
                    if (group == null) return@Box
                    val cast = studioState.castFor(group)
                    val groupLore = studioState.worldbookByGroupId[group.id].orEmpty()
                    val loreCount = groupLore.count { it.enabled }
                    Icon(Icons.Rounded.AutoAwesome, contentDescription = null, tint = palette.brand, modifier = Modifier.size(34.dp))
                    Text(group.name, fontSize = 19.sp, fontWeight = FontWeight.Bold, color = palette.labelPrimary, textAlign = TextAlign.Center)
                    if (group.description.isNotBlank()) {
                        Text(group.description, fontSize = 12.5.sp, color = palette.labelSecondary, textAlign = TextAlign.Center, maxLines = 2, lineHeight = 18.sp)
                    }
                    Text(
                        text = "世界书 $loreCount 条 · 角色 ${cast.size} 位 · 管理世界书",
                        fontSize = 12.sp,
                        fontWeight = FontWeight.Medium,
                        color = palette.brandText,
                        modifier = Modifier
                            .clip(CircleShape)
                            .background(palette.toggleActiveFill)
                            .clickable { onOpenWorldbook(group) }
                            .padding(horizontal = 13.dp, vertical = 6.dp),
                    )
                    if (cast.size >= 2) {
                        val c1 = cast[0].name
                        val c2 = cast[1].name
                        val focusTopic = groupLore.firstOrNull { it.enabled }?.title ?: group.name
                        val sample1 = "围绕「$focusTopic」推进一段冲突对手戏，先调用 @$c1 与 @$c2 的角色对话接口分别获取真实反应，再融合成正文。"
                        StarterPromptChip(text = "一键实测多角色调度：@$c1 × @$c2", leadingIcon = Icons.Rounded.PlayArrow, onClick = { onFillStarterPrompt(sample1) })
                    } else if (cast.size == 1) {
                        val c1 = cast[0].name
                        val sample1 = "推进一段危机降临的剧情，调用 @$c1 的角色对话接口看看TA在只知晓局部线索时的第一反应。"
                        StarterPromptChip(text = "一键实测调用 @$c1 角色接口", leadingIcon = Icons.Rounded.PlayArrow, onClick = { onFillStarterPrompt(sample1) })
                    }
                }
            }
        }
    }
}

@Composable
private fun StarterPromptChip(
    text: String,
    leadingIcon: ImageVector? = null,
    onClick: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(12.dp))
            .background(palette.sheetBg)
            .border(0.75.dp, palette.brand.copy(alpha = 0.30f), RoundedCornerShape(12.dp))
            .clickable(onClick = onClick)
            .padding(horizontal = 12.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        if (leadingIcon != null) {
            Icon(leadingIcon, contentDescription = null, tint = palette.brand, modifier = Modifier.size(16.dp))
        }
        Text(text, fontSize = 12.5.sp, color = palette.labelPrimary, lineHeight = 18.sp, modifier = Modifier.weight(1f))
    }
}

@Composable
fun CharacterInvocationTimelineList(
    records: List<CharacterInvocationRecord>,
    extractingCharacterId: String?,
    onExtractMemoryFromRecord: (CharacterInvocationRecord) -> Unit,
    modifier: Modifier = Modifier,
) {
    if (records.isEmpty()) return
    val palette = LocalNuwaPalette.current

    Column(
        modifier = modifier.fillMaxWidth().padding(bottom = 8.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        for (rec in records) {
            val isLive = rec.status == CharacterCallStatus.STREAMING
            var expanded by remember(rec.id) { mutableStateOf(false) }
            val showDetail = isLive || expanded

            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(14.dp))
                    .background(palette.cardBg)
                    .border(
                        width = 0.8.dp,
                        color = if (isLive) palette.brand.copy(alpha = 0.55f) else palette.controlBorder,
                        shape = RoundedCornerShape(14.dp),
                    )
                    .clickable { expanded = !expanded }
                    .padding(horizontal = 12.dp, vertical = 10.dp),
                verticalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    CharacterAvatarBadge(
                        name = rec.characterName,
                        preset = rec.avatarPreset,
                        avatarUri = rec.avatarUri,
                        size = 28.dp,
                    )
                    Column(modifier = Modifier.weight(1f)) {
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            Text(
                                text = "调用角色接口 · ${rec.characterName}",
                                fontSize = 13.sp,
                                fontWeight = FontWeight.SemiBold,
                                color = palette.labelPrimary,
                            )
                            if (isLive) {
                                CircularProgressIndicator(modifier = Modifier.size(12.dp), strokeWidth = 1.8.dp, color = palette.brand)
                            }
                        }
                        val meta = if (isLive) {
                            "主会话已注入局部背景，等待角色本色回应…"
                        } else {
                            val sec = ((rec.elapsedMs ?: 0L) / 100.0).toInt() / 10.0
                            "耗时 ${sec}s · 唤醒记忆 ${rec.recalledMemoriesUsed} 条" +
                                if (rec.triggeredLoreTitles.isNotEmpty()) " · 世界书 ${rec.triggeredLoreTitles.size} 条" else ""
                        }
                        Text(meta, fontSize = 11.sp, color = palette.labelTertiary, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    }
                    Icon(
                        imageVector = if (showDetail) Icons.Rounded.ExpandLess else Icons.Rounded.ExpandMore,
                        contentDescription = null,
                        tint = palette.labelTertiary,
                        modifier = Modifier.size(18.dp),
                    )
                }

                if (!showDetail && rec.characterReply.isNotBlank()) {
                    Text(
                        text = "「${rec.characterName}」：${rec.characterReply.replace('\n', ' ')}",
                        fontSize = 12.5.sp,
                        color = palette.labelSecondary,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                        lineHeight = 18.sp,
                    )
                }

                if (showDetail) {
                    if (rec.injectedKnowledge.isNotBlank()) {
                        Column(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(RoundedCornerShape(9.dp))
                                .background(palette.brand.copy(alpha = 0.09f))
                                .padding(8.dp),
                        ) {
                            Text("主会话选择性透传的知识与背景：", fontSize = 11.sp, fontWeight = FontWeight.SemiBold, color = palette.brandText)
                            Text(rec.injectedKnowledge, fontSize = 12.sp, color = palette.labelSecondary, lineHeight = 17.sp)
                        }
                    }
                    if (rec.promptToCharacter.isNotBlank()) {
                        Text(
                            text = "情境提问：${rec.promptToCharacter}",
                            fontSize = 11.5.sp,
                            color = palette.labelTertiary,
                            lineHeight = 16.5.sp,
                        )
                    }
                    if (rec.characterReply.isNotBlank()) {
                        Column(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(RoundedCornerShape(10.dp))
                                .background(palette.sheetBg)
                                .border(0.6.dp, palette.controlBorder, RoundedCornerShape(10.dp))
                                .padding(10.dp),
                            verticalArrangement = Arrangement.spacedBy(6.dp),
                        ) {
                            Text("「${rec.characterName}」原始回复：", fontSize = 11.5.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                            Text(rec.characterReply, fontSize = 13.sp, color = palette.labelPrimary, lineHeight = 19.sp)
                            if (!isLive && rec.status == CharacterCallStatus.DONE) {
                                val isExtracting = extractingCharacterId == rec.characterId
                                Row(
                                    modifier = Modifier
                                        .align(Alignment.End)
                                        .clip(CircleShape)
                                        .background(palette.brand.copy(alpha = 0.14f))
                                        .clickable(enabled = !isExtracting) { onExtractMemoryFromRecord(rec) }
                                        .padding(horizontal = 10.dp, vertical = 4.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                                ) {
                                    Icon(Icons.Rounded.AutoAwesome, contentDescription = null, tint = palette.brand, modifier = Modifier.size(12.dp))
                                    Text(
                                        text = if (isExtracting) "整理入库中…" else "提炼进角色记忆",
                                        fontSize = 11.sp,
                                        fontWeight = FontWeight.SemiBold,
                                        color = palette.brandText,
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

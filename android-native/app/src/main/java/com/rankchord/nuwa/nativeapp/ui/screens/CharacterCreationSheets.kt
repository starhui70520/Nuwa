package com.rankchord.nuwa.nativeapp.ui.screens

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
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Add
import androidx.compose.material.icons.rounded.AutoAwesome
import androidx.compose.material.icons.rounded.Book
import androidx.compose.material.icons.rounded.Check
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.Delete
import androidx.compose.material.icons.rounded.Edit
import androidx.compose.material.icons.rounded.ExpandLess
import androidx.compose.material.icons.rounded.ExpandMore
import androidx.compose.material.icons.rounded.Forum
import androidx.compose.material.icons.rounded.MenuBook
import androidx.compose.material.icons.rounded.Person
import androidx.compose.material.icons.rounded.PersonAdd
import androidx.compose.material.icons.rounded.PhotoLibrary
import androidx.compose.material.icons.rounded.PushPin
import androidx.compose.material.icons.rounded.Search
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilterChip
import androidx.compose.material3.Icon
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.font.FontWeight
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
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaGlassSurface
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.File
import java.util.UUID

private val avatarBitmapCache = object : LinkedHashMap<String, ImageBitmap>(32, 0.75f, true) {
    override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, ImageBitmap>?): Boolean = size > 48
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
                val opts = BitmapFactory.Options().apply { inSampleSize = 2 }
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
            val glyph = name.trim().firstOrNull()?.toString() ?: preset.badgeEmoji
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
    onSeedDemoProject: () -> Unit,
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

    val cardBg = if (palette.isDark) Color(0x18FFFFFF) else Color(0x0B000000)
    val borderCol = if (palette.isDark) Color(0x22FFFFFF) else Color(0x14000000)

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
                                    .clickable(onClick = onSeedDemoProject)
                                    .padding(horizontal = 12.dp, vertical = 6.dp),
                            ) {
                                Text("✨ 一键载入示例企划", fontSize = 12.sp, fontWeight = FontWeight.SemiBold, color = Color.White)
                            }
                            Box(
                                modifier = Modifier
                                    .clip(CircleShape)
                                    .border(0.75.dp, palette.controlBorder, CircleShape)
                                    .clickable { onCreateCharacter(null) }
                                    .padding(horizontal = 11.dp, vertical = 6.dp),
                            ) {
                                Text("+ 新建角色", fontSize = 12.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary)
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
                                        imageVector = Icons.Rounded.MenuBook,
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
                                                val cname = studioState.characterById(binding.characterId)?.name ?: "角色"
                                                "🎭 $cname"
                                            } else {
                                                "✍️ 创作主控"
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
    val candidates = if (charactersInGroup.isNotEmpty()) charactersInGroup else allCharacters

    AlertDialog(
        onDismissRequest = onDismiss,
        title = {
            Text("在「${group.name}」中新建", fontSize = 17.sp, fontWeight = FontWeight.SemiBold)
        },
        text = {
            Column(
                modifier = Modifier.verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                // Option A: Main Creation Session (normal session + Worldbook + can call Character Dialogue API!)
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(14.dp))
                        .background(palette.brand.copy(alpha = 0.12f))
                        .border(1.dp, palette.brand.copy(alpha = 0.45f), RoundedCornerShape(14.dp))
                        .clickable {
                            onDismiss()
                            onStartCreationSession(group.id)
                        }
                        .padding(12.dp),
                    verticalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        Icon(Icons.Rounded.Forum, contentDescription = null, tint = palette.brand, modifier = Modifier.size(18.dp))
                        Text("新建创作主会话（可调用角色接口）", fontSize = 14.5.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                    }
                    Text(
                        text = "挂载本分组世界书定义；会话 Agent 可选择性向角色透传背景知识、调用角色对话接口并整合输出正文。",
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
                        .background(if (palette.isDark) Color(0x14FFFFFF) else Color(0x08000000))
                        .border(0.8.dp, palette.controlBorder, RoundedCornerShape(14.dp))
                        .padding(12.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.SpaceBetween,
                    ) {
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            Icon(Icons.Rounded.Person, contentDescription = null, tint = palette.labelPrimary, modifier = Modifier.size(18.dp))
                            Text("角色（配置角色卡 / 1v1 角色对话）", fontSize = 14.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                        }
                        Text(
                            text = "+ 创建新角色",
                            fontSize = 12.sp,
                            fontWeight = FontWeight.SemiBold,
                            color = palette.brandText,
                            modifier = Modifier
                                .clip(CircleShape)
                                .background(palette.brand.copy(alpha = 0.14f))
                                .clickable {
                                    onDismiss()
                                    onCreateNewCharacterForGroup(group.id)
                                }
                                .padding(horizontal = 9.dp, vertical = 4.dp),
                        )
                    }

                    if (candidates.isEmpty()) {
                        Text("当前暂无角色卡，点击右上「+ 创建新角色」立即定义。", fontSize = 12.sp, color = palette.labelTertiary)
                    } else {
                        for (c in candidates) {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clip(RoundedCornerShape(10.dp))
                                    .background(if (palette.isDark) Color(0x18FFFFFF) else Color.White)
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
                                    Text(c.name, fontSize = 13.5.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                                    Text(c.personality, fontSize = 11.5.sp, color = palette.labelSecondary, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                }
                                Text("直聊", fontSize = 12.sp, fontWeight = FontWeight.SemiBold, color = palette.brandText)
                            }
                        }
                    }
                }
            }
        },
        confirmButton = {
            TextButton(onClick = onDismiss) { Text("关闭") }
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
    onSaveCharacter: (CharacterCard, String?) -> Unit,
    onDeleteCharacter: (String) -> Unit,
    onImportAvatarUri: (Uri, (String) -> Unit) -> Unit,
    onSaveMemory: (CharacterMemoryEntry) -> Unit,
    onDeleteMemory: (String) -> Unit,
    onExtractMemoriesFromSession: (String) -> Unit,
    onStartChatWithCharacter: (String) -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)

    var editingCardId by remember(initialEditingCharacter, createNewImmediately) {
        mutableStateOf(
            when {
                initialEditingCharacter != null -> initialEditingCharacter.id
                createNewImmediately -> "__new__"
                else -> null
            }
        )
    }

    val liveEditingCard = remember(editingCardId, studioState.characters, initialEditingCharacter) {
        when (editingCardId) {
            null -> null
            "__new__" -> CharacterCard(name = "", personality = "", persona = "")
            else -> studioState.characters.firstOrNull { it.id == editingCardId } ?: initialEditingCharacter
        }
    }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        containerColor = palette.sheetBg,
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .fillMaxHeight(0.90f)
                .navigationBarsPadding()
                .padding(horizontal = 16.dp),
        ) {
            if (editingCardId == null) {
                // Character Roster List View
                Row(
                    modifier = Modifier.fillMaxWidth().padding(bottom = 12.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween,
                ) {
                    Column {
                        Text("独立角色卡中心", fontSize = 18.sp, fontWeight = FontWeight.Bold, color = palette.labelPrimary)
                        Text("配置角色性格、头像、设定与长期关键记忆", fontSize = 12.5.sp, color = palette.labelSecondary)
                    }
                    Row(
                        modifier = Modifier
                            .clip(CircleShape)
                            .background(palette.brand)
                            .clickable { editingCardId = "__new__" }
                            .padding(horizontal = 13.dp, vertical = 7.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(4.dp),
                    ) {
                        Icon(Icons.Rounded.PersonAdd, contentDescription = null, tint = Color.White, modifier = Modifier.size(16.dp))
                        Text("新建角色", fontSize = 13.sp, fontWeight = FontWeight.SemiBold, color = Color.White)
                    }
                }

                if (studioState.characters.isEmpty()) {
                    Box(
                        modifier = Modifier.fillMaxWidth().weight(1f),
                        contentAlignment = Alignment.Center,
                    ) {
                        Text("暂无角色卡，点击右上角「新建角色」创建第一位角色。", fontSize = 14.sp, color = palette.labelTertiary)
                    }
                } else {
                    LazyColumn(
                        modifier = Modifier.weight(1f),
                        verticalArrangement = Arrangement.spacedBy(10.dp),
                        contentPadding = PaddingValues(bottom = 24.dp),
                    ) {
                        items(studioState.characters, key = { it.id }) { card ->
                            Column(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clip(RoundedCornerShape(16.dp))
                                    .background(if (palette.isDark) Color(0x16FFFFFF) else Color(0x08000000))
                                    .border(0.75.dp, palette.controlBorder, RoundedCornerShape(16.dp))
                                    .padding(13.dp),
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
                                        size = 46.dp,
                                    )
                                    Column(modifier = Modifier.weight(1f)) {
                                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                            Text(card.name, fontSize = 16.sp, fontWeight = FontWeight.Bold, color = palette.labelPrimary)
                                            if (card.aliases.isNotEmpty()) {
                                                Text(
                                                    text = card.aliases.take(2).joinToString("/"),
                                                    fontSize = 11.5.sp,
                                                    color = palette.labelTertiary,
                                                )
                                            }
                                        }
                                        Text(
                                            text = "关键记忆 ${card.memories.size} 条（常驻 ${card.pinnedMemoryCount} 条）",
                                            fontSize = 12.sp,
                                            color = palette.brandText,
                                        )
                                    }
                                    Box(
                                        modifier = Modifier
                                            .clip(CircleShape)
                                            .border(0.75.dp, palette.controlBorder, CircleShape)
                                            .clickable { editingCardId = card.id }
                                            .padding(horizontal = 11.dp, vertical = 6.dp),
                                    ) {
                                        Text("配置/记忆", fontSize = 12.5.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary)
                                    }
                                    Box(
                                        modifier = Modifier
                                            .clip(CircleShape)
                                            .background(palette.brand)
                                            .clickable {
                                                onDismiss()
                                                onStartChatWithCharacter(card.id)
                                            }
                                            .padding(horizontal = 12.dp, vertical = 6.dp),
                                    ) {
                                        Text("对话", fontSize = 12.5.sp, fontWeight = FontWeight.SemiBold, color = Color.White)
                                    }
                                }
                                Text(
                                    text = "性格：${card.personality}",
                                    fontSize = 12.5.sp,
                                    color = palette.labelSecondary,
                                    maxLines = 2,
                                    overflow = TextOverflow.Ellipsis,
                                )
                                Text(
                                    text = "设定：${card.persona}",
                                    fontSize = 12.sp,
                                    color = palette.labelTertiary,
                                    maxLines = 2,
                                    overflow = TextOverflow.Ellipsis,
                                )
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
                var personality by remember(cardId) { mutableStateOf(liveEditingCard.personality) }
                var persona by remember(cardId) { mutableStateOf(liveEditingCard.persona) }
                var localNewMemories by remember(cardId) { mutableStateOf(liveEditingCard.memories) }

                // Sync live memories when already persisted in DB (e.g. after AI extraction completes!)
                val displayedMemories = if (isNew) localNewMemories else liveEditingCard.memories
                var newMemoryDraft by remember { mutableStateOf("") }
                var newMemoryKeywordsDraft by remember { mutableStateOf("") }
                var newMemoryPinned by remember { mutableStateOf(false) }
                var editingMemoryItem by remember { mutableStateOf<CharacterMemoryEntry?>(null) }

                val photoPicker = rememberLauncherForActivityResult(ActivityResultContracts.GetContent()) { uri: Uri? ->
                    if (uri != null) {
                        onImportAvatarUri(uri) { savedPath -> avatarUri = savedPath }
                    }
                }

                // Editor Top Bar
                Row(
                    modifier = Modifier.fillMaxWidth().padding(bottom = 10.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween,
                ) {
                    TextButton(onClick = {
                        if (initialEditingCharacter != null || createNewImmediately) onDismiss() else editingCardId = null
                    }) {
                        Text("返回列表")
                    }
                    Text(
                        text = if (isNew) "创建角色卡" else "编辑角色卡 · ${liveEditingCard.name}",
                        fontSize = 16.5.sp,
                        fontWeight = FontWeight.Bold,
                        color = palette.labelPrimary,
                    )
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        if (!isNew) {
                            Icon(
                                imageVector = Icons.Rounded.Delete,
                                contentDescription = "删除角色",
                                tint = palette.error,
                                modifier = Modifier
                                    .padding(end = 10.dp)
                                    .size(20.dp)
                                    .clickable {
                                        onDeleteCharacter(cardId)
                                        if (initialEditingCharacter != null) onDismiss() else editingCardId = null
                                    },
                            )
                        }
                        Box(
                            modifier = Modifier
                                .clip(CircleShape)
                                .background(if (name.trim().isNotEmpty()) palette.brand else palette.controlBorder)
                                .clickable(enabled = name.trim().isNotEmpty()) {
                                    val aliases = aliasesRaw.split(Regex("""[、,，/｜|\s]+""")).map { it.trim() }.filter { it.isNotEmpty() }
                                    val built = CharacterCard(
                                        id = cardId,
                                        name = name.trim(),
                                        aliases = aliases,
                                        avatarPreset = avatarPreset,
                                        avatarUri = avatarUri,
                                        personality = personality.trim(),
                                        persona = persona.trim(),
                                        memories = displayedMemories,
                                        createdAt = liveEditingCard.createdAt,
                                        updatedAt = System.currentTimeMillis(),
                                    )
                                    onSaveCharacter(built, attachToGroupIdOnSave)
                                    if (initialEditingCharacter != null || createNewImmediately) onDismiss() else editingCardId = null
                                }
                                .padding(horizontal = 14.dp, vertical = 6.5.dp),
                        ) {
                            Text("保存", fontSize = 13.sp, fontWeight = FontWeight.SemiBold, color = Color.White)
                        }
                    }
                }

                Column(
                    modifier = Modifier
                        .weight(1f)
                        .verticalScroll(rememberScrollState()),
                    verticalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    // 1. Avatar Section
                    Column(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(14.dp))
                            .background(if (palette.isDark) Color(0x14FFFFFF) else Color(0x08000000))
                            .padding(12.dp),
                        verticalArrangement = Arrangement.spacedBy(10.dp),
                    ) {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(12.dp),
                        ) {
                            CharacterAvatarBadge(
                                name = name.ifBlank { "角" },
                                preset = avatarPreset,
                                avatarUri = avatarUri,
                                size = 58.dp,
                            )
                            Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                                Text("角色头像", fontSize = 14.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                    Row(
                                        modifier = Modifier
                                            .clip(CircleShape)
                                            .background(palette.brand.copy(alpha = 0.14f))
                                            .clickable { photoPicker.launch("image/*") }
                                            .padding(horizontal = 10.dp, vertical = 5.dp),
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.spacedBy(4.dp),
                                    ) {
                                        Icon(Icons.Rounded.PhotoLibrary, contentDescription = null, tint = palette.brand, modifier = Modifier.size(14.dp))
                                        Text("从相册选图", fontSize = 12.sp, fontWeight = FontWeight.Medium, color = palette.brandText)
                                    }
                                    if (!avatarUri.isNullOrBlank()) {
                                        Text(
                                            text = "恢复预设徽章",
                                            fontSize = 12.sp,
                                            color = palette.labelSecondary,
                                            modifier = Modifier
                                                .clip(CircleShape)
                                                .border(0.75.dp, palette.controlBorder, CircleShape)
                                                .clickable { avatarUri = null }
                                                .padding(horizontal = 10.dp, vertical = 5.dp),
                                        )
                                    }
                                }
                            }
                        }

                        FlowRow(
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                            verticalArrangement = Arrangement.spacedBy(6.dp),
                        ) {
                            for (preset in CharacterAvatarPreset.entries) {
                                val selected = avatarUri.isNullOrBlank() && avatarPreset == preset
                                Row(
                                    modifier = Modifier
                                        .clip(CircleShape)
                                        .background(if (selected) palette.brand.copy(alpha = 0.18f) else Color.Transparent)
                                        .border(
                                            width = if (selected) 1.dp else 0.75.dp,
                                            color = if (selected) palette.brand else palette.controlBorder,
                                            shape = CircleShape,
                                        )
                                        .clickable {
                                            avatarUri = null
                                            avatarPreset = preset
                                        }
                                        .padding(horizontal = 9.dp, vertical = 4.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                                ) {
                                    Text(preset.badgeEmoji, fontSize = 12.sp)
                                    Text(preset.labelZh, fontSize = 11.5.sp, color = palette.labelPrimary)
                                }
                            }
                        }
                    }

                    // 2. Name & Aliases
                    OutlinedTextField(
                        value = name,
                        onValueChange = { name = it },
                        label = { Text("角色名称（必填）") },
                        placeholder = { Text("例如：沈清河") },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth(),
                    )
                    OutlinedTextField(
                        value = aliasesRaw,
                        onValueChange = { aliasesRaw = it },
                        label = { Text("别名 / 触发称呼（选填，顿号分隔）") },
                        placeholder = { Text("例如：沈帅、沈大人、不良帅") },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth(),
                    )

                    // 3. Personality
                    OutlinedTextField(
                        value = personality,
                        onValueChange = { personality = it },
                        label = { Text("角色性格（性格特征、说话语气、口癖习惯）") },
                        placeholder = { Text("描述角色的性格底色、说话长短节奏、标志性小动作或口头禅…") },
                        minLines = 3,
                        maxLines = 6,
                        modifier = Modifier.fillMaxWidth(),
                    )

                    // 4. Persona / Backstory
                    OutlinedTextField(
                        value = persona,
                        onValueChange = { persona = it },
                        label = { Text("角色设定（身世背景、能力定位、行为底线）") },
                        placeholder = { Text("描述角色的身份来历、人际关系与核心行为动机…") },
                        minLines = 3,
                        maxLines = 7,
                        modifier = Modifier.fillMaxWidth(),
                    )

                    // 5. Character Memories ("角色记忆：用户可改 + 关键记忆整理能力")
                    Column(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(14.dp))
                            .background(if (palette.isDark) Color(0x14FFFFFF) else Color(0x08000000))
                            .border(0.75.dp, palette.controlBorder, RoundedCornerShape(14.dp))
                            .padding(12.dp),
                        verticalArrangement = Arrangement.spacedBy(10.dp),
                    ) {
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.SpaceBetween,
                        ) {
                            Column(modifier = Modifier.weight(1f)) {
                                Text(
                                    text = "角色记忆（${displayedMemories.size} 条）",
                                    fontSize = 14.5.sp,
                                    fontWeight = FontWeight.Bold,
                                    color = palette.labelPrimary,
                                )
                                Text(
                                    text = "常驻记忆每次必带；普通记忆由本地 FTS4 引擎按需检索唤醒",
                                    fontSize = 11.5.sp,
                                    color = palette.labelSecondary,
                                )
                            }
                            if (!isNew && hasActiveSessionMessages) {
                                val isExtracting = studioState.extractingMemoryCharacterId == cardId
                                Row(
                                    modifier = Modifier
                                        .clip(CircleShape)
                                        .background(palette.brand)
                                        .clickable(enabled = !isExtracting) { onExtractMemoriesFromSession(cardId) }
                                        .padding(horizontal = 10.dp, vertical = 6.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                                ) {
                                    if (isExtracting) {
                                        CircularProgressIndicator(modifier = Modifier.size(12.dp), strokeWidth = 1.8.dp, color = Color.White)
                                    } else {
                                        Icon(Icons.Rounded.AutoAwesome, contentDescription = null, tint = Color.White, modifier = Modifier.size(13.dp))
                                    }
                                    Text(
                                        text = if (isExtracting) "提炼中…" else "从当前会话提炼",
                                        fontSize = 11.5.sp,
                                        fontWeight = FontWeight.SemiBold,
                                        color = Color.White,
                                    )
                                }
                            }
                        }

                        // Quick Add New Memory Box
                        Column(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(RoundedCornerShape(10.dp))
                                .background(if (palette.isDark) Color(0x16000000) else Color.White)
                                .padding(10.dp),
                            verticalArrangement = Arrangement.spacedBy(6.dp),
                        ) {
                            OutlinedTextField(
                                value = newMemoryDraft,
                                onValueChange = { newMemoryDraft = it },
                                label = { Text("新增角色关键记忆") },
                                placeholder = { Text("例如：曾答应在长安雪夜与主角共饮梨花白…") },
                                minLines = 2,
                                maxLines = 4,
                                modifier = Modifier.fillMaxWidth(),
                            )
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                            ) {
                                OutlinedTextField(
                                    value = newMemoryKeywordsDraft,
                                    onValueChange = { newMemoryKeywordsDraft = it },
                                    label = { Text("检索关键词（顿号分隔）") },
                                    singleLine = true,
                                    modifier = Modifier.weight(1f),
                                )
                                FilterChip(
                                    selected = newMemoryPinned,
                                    onClick = { newMemoryPinned = !newMemoryPinned },
                                    label = { Text(if (newMemoryPinned) "常驻" else "按需", fontSize = 12.sp) },
                                )
                                Box(
                                    modifier = Modifier
                                        .clip(CircleShape)
                                        .background(if (newMemoryDraft.trim().isNotEmpty()) palette.brand else palette.controlBorder)
                                        .clickable(enabled = newMemoryDraft.trim().isNotEmpty()) {
                                            val kws = newMemoryKeywordsDraft.split(Regex("""[、,，/｜|\s]+""")).map { it.trim() }.filter { it.isNotEmpty() }
                                            val entry = CharacterMemoryEntry(
                                                characterId = cardId,
                                                content = newMemoryDraft.trim(),
                                                keywords = kws,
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
                                        .padding(horizontal = 12.dp, vertical = 8.dp),
                                ) {
                                    Text("添加", fontSize = 12.5.sp, fontWeight = FontWeight.SemiBold, color = Color.White)
                                }
                            }
                        }

                        // Memory List (Editable & Deletable by User)
                        for (mem in displayedMemories) {
                            Column(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clip(RoundedCornerShape(10.dp))
                                    .background(if (palette.isDark) Color(0x18FFFFFF) else Color.White)
                                    .border(0.6.dp, palette.controlBorder, RoundedCornerShape(10.dp))
                                    .padding(10.dp),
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
                                        Icon(
                                            imageVector = Icons.Rounded.PushPin,
                                            contentDescription = null,
                                            tint = if (mem.isPinned) palette.brand else palette.labelTertiary,
                                            modifier = Modifier.size(13.dp),
                                        )
                                        Text(
                                            text = if (mem.isPinned) "常驻核心记忆" else "FTS4 按需唤醒记忆",
                                            fontSize = 11.sp,
                                            fontWeight = FontWeight.SemiBold,
                                            color = if (mem.isPinned) palette.brandText else palette.labelTertiary,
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

                // Inline Memory Edit Dialog
                editingMemoryItem?.let { targetMem ->
                    var editContent by remember(targetMem.id) { mutableStateOf(targetMem.content) }
                    var editKws by remember(targetMem.id) { mutableStateOf(targetMem.keywords.joinToString("、")) }
                    AlertDialog(
                        onDismissRequest = { editingMemoryItem = null },
                        title = { Text("修改角色记忆", fontSize = 16.sp, fontWeight = FontWeight.SemiBold) },
                        text = {
                            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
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
                        },
                        confirmButton = {
                            TextButton(
                                enabled = editContent.trim().isNotEmpty(),
                                onClick = {
                                    val kws = editKws.split(Regex("""[、,，/｜|\s]+""")).map { it.trim() }.filter { it.isNotEmpty() }
                                    val updated = targetMem.copy(content = editContent.trim(), keywords = kws)
                                    if (isNew) {
                                        localNewMemories = localNewMemories.map { if (it.id == updated.id) updated else it }
                                    } else {
                                        onSaveMemory(updated)
                                    }
                                    editingMemoryItem = null
                                },
                            ) { Text("保存") }
                        },
                        dismissButton = {
                            TextButton(onClick = { editingMemoryItem = null }) { Text("取消") }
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
) {
    val palette = LocalNuwaPalette.current
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)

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

    // Live Knowledge Engine Test Sandbox state
    var sandboxQuery by remember { mutableStateOf("苏晚晴提起昨夜黑衣哑仆求购寒鸦散解药，沈清河是否收到过密信？太液池真凶是谁？") }
    var sandboxPerspectiveCharId by remember { mutableStateOf<String?>(null) } // null = Director Main Session
    var sandboxResult by remember { mutableStateOf<KnowledgeRetrievalResult?>(null) }

    LaunchedEffect(activeTab, sandboxQuery, sandboxPerspectiveCharId, entries) {
        if (activeTab == 2 && !isCreatingNewGroup) {
            sandboxResult = onPreviewKnowledge(groupId, sandboxQuery, sandboxPerspectiveCharId)
        }
    }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        containerColor = palette.sheetBg,
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .fillMaxHeight(0.92f)
                .navigationBarsPadding()
                .padding(horizontal = 16.dp),
        ) {
            // Header
            Row(
                modifier = Modifier.fillMaxWidth().padding(bottom = 10.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        text = if (isCreatingNewGroup && liveGroup == null) "新建「创作」会话分组" else (liveGroup?.name ?: groupName),
                        fontSize = 17.5.sp,
                        fontWeight = FontWeight.Bold,
                        color = palette.labelPrimary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    Text(
                        text = "配置世界书定义、登场角色与视角隔离权限",
                        fontSize = 12.sp,
                        color = palette.labelSecondary,
                    )
                }
                if (liveGroup != null) {
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                        Icon(
                            imageVector = Icons.Rounded.Delete,
                            contentDescription = "删除创作分组",
                            tint = palette.error,
                            modifier = Modifier
                                .size(20.dp)
                                .clickable {
                                    onDeleteGroup(groupId)
                                    onDismiss()
                                },
                        )
                        Box(
                            modifier = Modifier
                                .clip(CircleShape)
                                .background(palette.brand)
                                .clickable {
                                    onDismiss()
                                    onStartCreationSession(groupId)
                                }
                                .padding(horizontal = 12.dp, vertical = 6.5.dp),
                        ) {
                            Text("开启创作会话", fontSize = 12.5.sp, fontWeight = FontWeight.SemiBold, color = Color.White)
                        }
                    }
                }
            }

            // Segmented Tabs
            if (liveGroup != null) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(bottom = 12.dp)
                        .clip(RoundedCornerShape(12.dp))
                        .background(if (palette.isDark) Color(0x16FFFFFF) else Color(0x0A000000))
                        .padding(3.dp),
                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    val tabs = listOf("创作分组与角色", "世界书 (${entries.size})", "知识库引擎实测")
                    tabs.forEachIndexed { idx, title ->
                        val sel = activeTab == idx
                        Box(
                            modifier = Modifier
                                .weight(1f)
                                .clip(RoundedCornerShape(9.dp))
                                .background(if (sel) palette.brand else Color.Transparent)
                                .clickable { activeTab = idx }
                                .padding(vertical = 7.dp),
                            contentAlignment = Alignment.Center,
                        ) {
                            Text(
                                text = title,
                                fontSize = 12.5.sp,
                                fontWeight = if (sel) FontWeight.SemiBold else FontWeight.Medium,
                                color = if (sel) Color.White else palette.labelSecondary,
                            )
                        }
                    }
                }
            }

            when (activeTab) {
                0 -> {
                    Column(
                        modifier = Modifier.weight(1f).verticalScroll(rememberScrollState()),
                        verticalArrangement = Arrangement.spacedBy(12.dp),
                    ) {
                        OutlinedTextField(
                            value = groupName,
                            onValueChange = { groupName = it },
                            label = { Text("创作分组名称（必填）") },
                            placeholder = { Text("例如：《长安夜雨 · 诡案录》") },
                            singleLine = true,
                            modifier = Modifier.fillMaxWidth(),
                        )
                        OutlinedTextField(
                            value = groupDesc,
                            onValueChange = { groupDesc = it },
                            label = { Text("世界观基调 / 创作企划简介") },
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
                            Text("挂载至本创作分组的角色接口", fontSize = 14.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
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

                        if (studioState.characters.isEmpty()) {
                            Text("暂无角色卡，保存分组后可随时新建角色并挂载。", fontSize = 12.5.sp, color = palette.labelTertiary)
                        } else {
                            for (c in studioState.characters) {
                                val checked = c.id in selectedCharIds
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .clip(RoundedCornerShape(12.dp))
                                        .background(if (checked) palette.brand.copy(alpha = 0.12f) else if (palette.isDark) Color(0x14FFFFFF) else Color(0x08000000))
                                        .border(
                                            width = if (checked) 1.dp else 0.75.dp,
                                            color = if (checked) palette.brand else palette.controlBorder,
                                            shape = RoundedCornerShape(12.dp),
                                        )
                                        .clickable {
                                            selectedCharIds = if (checked) selectedCharIds - c.id else selectedCharIds + c.id
                                        }
                                        .padding(10.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                                ) {
                                    CharacterAvatarBadge(name = c.name, preset = c.avatarPreset, avatarUri = c.avatarUri, size = 36.dp)
                                    Column(modifier = Modifier.weight(1f)) {
                                        Text(c.name, fontSize = 14.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                                        Text(c.personality, fontSize = 12.sp, color = palette.labelSecondary, maxLines = 1, overflow = TextOverflow.Ellipsis)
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
                                text = if (liveGroup == null) "创建创作分组并进入世界书配置" else "保存分组设置",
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

                        Column(
                            modifier = Modifier.weight(1f).verticalScroll(rememberScrollState()),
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
                                Text(if (base == null) "新增世界书设定" else "编辑世界书设定", fontSize = 15.5.sp, fontWeight = FontWeight.Bold)
                                TextButton(
                                    enabled = title.trim().isNotEmpty() && content.trim().isNotEmpty(),
                                    onClick = {
                                        val kws = keywordsRaw.split(Regex("""[、,，/｜|\s]+""")).map { it.trim() }.filter { it.isNotEmpty() }
                                        onSaveWorldbookEntry(
                                            WorldbookEntry(
                                                id = base?.id ?: UUID.randomUUID().toString(),
                                                groupId = groupId,
                                                title = title.trim(),
                                                category = category.trim().ifEmpty { "设定" },
                                                content = content.trim(),
                                                keywords = kws,
                                                activationMode = activation,
                                                visibilityScope = visibility,
                                                allowedCharacterIds = allowedChars.toList(),
                                                priority = base?.priority ?: 70,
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

                            Text("触发与装载策略", fontSize = 13.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                for (mode in LoreActivationMode.entries) {
                                    FilterChip(
                                        selected = activation == mode,
                                        onClick = { activation = mode },
                                        label = { Text(mode.labelZh, fontSize = 12.sp) },
                                    )
                                }
                            }

                            if (activation != LoreActivationMode.ALWAYS) {
                                OutlinedTextField(
                                    value = keywordsRaw,
                                    onValueChange = { keywordsRaw = it },
                                    label = { Text("触发关键词 / 别名（顿号分隔）") },
                                    placeholder = { Text("例如：青鸾、残玉、大明宫地库") },
                                    singleLine = true,
                                    modifier = Modifier.fillMaxWidth(),
                                )
                            }

                            Text("角色知情权限（信息迷雾隔离）", fontSize = 13.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                for (scope in LoreVisibilityScope.entries) {
                                    FilterChip(
                                        selected = visibility == scope,
                                        onClick = { visibility = scope },
                                        label = { Text(scope.labelZh, fontSize = 12.sp) },
                                    )
                                }
                            }

                            if (visibility == LoreVisibilityScope.SPECIFIC_CHARACTERS) {
                                FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                    for (c in studioState.characters) {
                                        val ok = c.id in allowedChars
                                        FilterChip(
                                            selected = ok,
                                            onClick = { allowedChars = if (ok) allowedChars - c.id else allowedChars + c.id },
                                            label = { Text(c.name, fontSize = 12.sp) },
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
                        Row(
                            modifier = Modifier.fillMaxWidth().padding(bottom = 8.dp),
                            horizontalArrangement = Arrangement.SpaceBetween,
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Text("共 ${entries.size} 条设定（已接入本地 FTS4 倒排索引）", fontSize = 12.5.sp, color = palette.labelSecondary)
                            Row(
                                modifier = Modifier
                                    .clip(CircleShape)
                                    .background(palette.brand)
                                    .clickable { creatingNewLore = true }
                                    .padding(horizontal = 12.dp, vertical = 6.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(4.dp),
                            ) {
                                Icon(Icons.Rounded.Add, contentDescription = null, tint = Color.White, modifier = Modifier.size(15.dp))
                                Text("新增词条", fontSize = 12.5.sp, fontWeight = FontWeight.SemiBold, color = Color.White)
                            }
                        }

                        LazyColumn(
                            modifier = Modifier.weight(1f),
                            verticalArrangement = Arrangement.spacedBy(8.dp),
                            contentPadding = PaddingValues(bottom = 24.dp),
                        ) {
                            items(entries, key = { it.id }) { entry ->
                                Column(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .clip(RoundedCornerShape(14.dp))
                                        .background(if (palette.isDark) Color(0x16FFFFFF) else Color(0x08000000))
                                        .border(0.75.dp, palette.controlBorder, RoundedCornerShape(14.dp))
                                        .clickable { editingLore = entry }
                                        .padding(12.dp),
                                    verticalArrangement = Arrangement.spacedBy(5.dp),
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
                                                    .background(palette.brand.copy(alpha = 0.14f))
                                                    .padding(horizontal = 6.dp, vertical = 2.dp),
                                            )
                                            Text(entry.title, fontSize = 14.5.sp, fontWeight = FontWeight.Bold, color = palette.labelPrimary, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                        }
                                        Icon(
                                            imageVector = Icons.Rounded.Delete,
                                            contentDescription = "删除词条",
                                            tint = palette.error,
                                            modifier = Modifier.size(16.dp).clickable { onDeleteWorldbookEntry(entry.id) },
                                        )
                                    }
                                    Text(
                                        text = "${entry.activationMode.labelZh} · ${entry.visibilityScope.labelZh}" +
                                            if (entry.keywords.isNotEmpty()) " · 触发词：${entry.keywords.joinToString("、")}" else "",
                                        fontSize = 11.5.sp,
                                        color = palette.labelTertiary,
                                    )
                                    Text(entry.content, fontSize = 12.5.sp, color = palette.labelSecondary, maxLines = 3, overflow = TextOverflow.Ellipsis, lineHeight = 18.sp)
                                }
                            }
                        }
                    }
                }

                2 -> {
                    // Live Local Knowledge Engine Sandbox
                    Column(
                        modifier = Modifier.weight(1f).verticalScroll(rememberScrollState()),
                        verticalArrangement = Arrangement.spacedBy(10.dp),
                    ) {
                        Text(
                            text = "输入任意剧情句子，切换不同角色视角，实时检验本地轻量知识库（常驻 + Lorebook 规则 + SQLite FTS4）的召回结果与机密隔离：",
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

                        Text("检视视角切换：", fontSize = 12.5.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            FilterChip(
                                selected = sandboxPerspectiveCharId == null,
                                onClick = { sandboxPerspectiveCharId = null },
                                label = { Text("🎬 主会话(导演全局视角)", fontSize = 12.sp) },
                            )
                            val groupChars = studioState.characters.filter { it.id in selectedCharIds }
                            for (c in groupChars) {
                                FilterChip(
                                    selected = sandboxPerspectiveCharId == c.id,
                                    onClick = { sandboxPerspectiveCharId = c.id },
                                    label = { Text("🎭 ${c.name}视角", fontSize = 12.sp) },
                                )
                            }
                        }

                        val res = sandboxResult
                        if (res != null) {
                            KnowledgeBucketCard(
                                title = "① 常驻核心层（Prefix Cache 固定命中：${res.pinnedLore.size + res.pinnedMemories.size} 项）",
                                items = res.pinnedLore.map { "【世界书】${it.title}：${it.content}" } +
                                    res.pinnedMemories.map { "【角色常驻记忆】${it.content}" },
                                accentColor = palette.brand,
                            )
                            KnowledgeBucketCard(
                                title = "② Lorebook 规则与关联触发（${res.triggeredLore.size} 项）",
                                items = res.triggeredLore.map { "【${it.category}】${it.title}：${it.content}" },
                                accentColor = Color(0xFF0D9488),
                            )
                            KnowledgeBucketCard(
                                title = "③ SQLite FTS4 + IDF 检索唤醒（${res.ftsRecalledLore.size + res.recalledMemories.size} 项）",
                                items = res.ftsRecalledLore.map { "【世界书检索】${it.title}：${it.content}" } +
                                    res.recalledMemories.map { "【角色记忆唤醒】${it.content}" },
                                accentColor = Color(0xFF7C3AED),
                            )
                            if (res.blockedSecretTitles.isNotEmpty()) {
                                KnowledgeBucketCard(
                                    title = "🔒 信息迷雾已拦截（该角色无权获知的机密：${res.blockedSecretTitles.size} 项）",
                                    items = res.blockedSecretTitles.map { "已对当前角色屏蔽：《$it》（防上帝视角串戏）" },
                                    accentColor = palette.error,
                                )
                            }
                        }
                        Spacer(modifier = Modifier.height(24.dp))
                    }
                }
            }
        }
    }
}

@Composable
private fun KnowledgeBucketCard(
    title: String,
    items: List<String>,
    accentColor: Color,
) {
    val palette = LocalNuwaPalette.current
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(12.dp))
            .background(accentColor.copy(alpha = if (palette.isDark) 0.14f else 0.08f))
            .border(0.75.dp, accentColor.copy(alpha = 0.35f), RoundedCornerShape(12.dp))
            .padding(10.dp),
        verticalArrangement = Arrangement.spacedBy(5.dp),
    ) {
        Text(title, fontSize = 12.5.sp, fontWeight = FontWeight.Bold, color = palette.labelPrimary)
        if (items.isEmpty()) {
            Text("（本层未触发条目）", fontSize = 11.5.sp, color = palette.labelTertiary)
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
                    Text("角色扮演 · ${charCard.name}", fontSize = 12.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                    Text("记忆 ${charCard.memories.size}", fontSize = 11.sp, color = palette.brandText)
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
                val cast = group.characterIds.mapNotNull { studioState.characterById(it) }
                Row(
                    modifier = Modifier
                        .nuwaGlassSurface(palette, CircleShape, elevation = 3.dp)
                        .clickable { onOpenWorldbook(group) }
                        .padding(horizontal = 11.dp, vertical = 5.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(5.dp),
                ) {
                    Icon(Icons.Rounded.MenuBook, contentDescription = null, tint = palette.brand, modifier = Modifier.size(13.5.dp))
                    Text("创作 · ${group.name}", fontSize = 12.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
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
                .background(if (palette.isDark) Color(0x18FFFFFF) else Color(0x09000000))
                .border(0.8.dp, palette.controlBorder, RoundedCornerShape(22.dp))
                .padding(20.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            when (binding.mode) {
                SessionRoleMode.CHARACTER_CHAT -> {
                    val charCard = studioState.characterById(binding.characterId) ?: return@Box
                    CharacterAvatarBadge(name = charCard.name, preset = charCard.avatarPreset, avatarUri = charCard.avatarUri, size = 64.dp)
                    Text(charCard.name, fontSize = 20.sp, fontWeight = FontWeight.Bold, color = palette.labelPrimary)
                    Text(
                        text = charCard.personality,
                        fontSize = 13.sp,
                        color = palette.labelSecondary,
                        maxLines = 3,
                        overflow = TextOverflow.Ellipsis,
                        lineHeight = 19.sp,
                    )
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Text(
                            text = "已载入关键记忆 ${charCard.memories.size} 条 · 查看角色卡",
                            fontSize = 12.sp,
                            fontWeight = FontWeight.Medium,
                            color = palette.brandText,
                            modifier = Modifier
                                .clip(CircleShape)
                                .background(palette.brand.copy(alpha = 0.13f))
                                .clickable { onOpenCharacterCard(charCard) }
                                .padding(horizontal = 12.dp, vertical = 5.dp),
                        )
                    }
                    val prompt1 = "（推门走进屋内，目光落在你身上）这么晚了还没歇息，在想什么？"
                    StarterPromptChip(text = prompt1, onClick = { onFillStarterPrompt(prompt1) })
                }

                SessionRoleMode.CREATION_SESSION -> {
                    if (group == null) return@Box
                    val cast = group.characterIds.mapNotNull { studioState.characterById(it) }
                    val loreCount = studioState.worldbookByGroupId[group.id]?.size ?: 0
                    Icon(Icons.Rounded.AutoAwesome, contentDescription = null, tint = palette.brand, modifier = Modifier.size(34.dp))
                    Text(group.name, fontSize = 19.sp, fontWeight = FontWeight.Bold, color = palette.labelPrimary)
                    if (group.description.isNotBlank()) {
                        Text(group.description, fontSize = 12.5.sp, color = palette.labelSecondary, maxLines = 2, lineHeight = 18.sp)
                    }
                    Text(
                        text = "世界书 $loreCount 条 · 可调度角色接口 ${cast.size} 位（点击配置世界书）",
                        fontSize = 12.sp,
                        fontWeight = FontWeight.Medium,
                        color = palette.brandText,
                        modifier = Modifier
                            .clip(CircleShape)
                            .background(palette.brand.copy(alpha = 0.13f))
                            .clickable { onOpenWorldbook(group) }
                            .padding(horizontal = 12.dp, vertical = 5.dp),
                    )
                    if (cast.size >= 2) {
                        val c1 = cast[0].name
                        val c2 = cast[1].name
                        val sample1 = "夜雨入鬼市，写一段 @$c1 带着残玉登门试探 @$c2 昨夜黑衣人求药之事的对手戏，先调用两人角色接口获取真实反应。"
                        StarterPromptChip(text = "🎬 一键实测多角色接口调度：@$c1 试探 @$c2", onClick = { onFillStarterPrompt(sample1) })
                    } else if (cast.size == 1) {
                        val c1 = cast[0].name
                        val sample1 = "推进一段危机降临的剧情，调用 @$c1 的角色对话接口看看TA在只知晓局部线索时的第一反应。"
                        StarterPromptChip(text = "🎬 一键实测调用 @$c1 角色对话接口", onClick = { onFillStarterPrompt(sample1) })
                    }
                }
            }
        }
    }
}

@Composable
private fun StarterPromptChip(text: String, onClick: () -> Unit) {
    val palette = LocalNuwaPalette.current
    Box(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(12.dp))
            .background(if (palette.isDark) Color(0x1AFFFFFF) else Color.White)
            .border(0.75.dp, palette.brand.copy(alpha = 0.35f), RoundedCornerShape(12.dp))
            .clickable(onClick = onClick)
            .padding(horizontal = 12.dp, vertical = 9.dp),
    ) {
        Text(text, fontSize = 12.5.sp, color = palette.labelPrimary, lineHeight = 18.sp)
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
                    .background(if (palette.isDark) Color(0x18FFFFFF) else Color(0x09000000))
                    .border(
                        width = 0.8.dp,
                        color = if (isLive) palette.brand.copy(alpha = 0.55f) else palette.controlBorder,
                        shape = RoundedCornerShape(14.dp),
                    )
                    .clickable { expanded = !expanded }
                    .padding(horizontal = 12.dp, vertical = 9.dp),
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
                                .clip(RoundedCornerShape(9.dp))
                                .background(if (palette.isDark) Color(0x16000000) else Color.White)
                                .padding(9.dp),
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

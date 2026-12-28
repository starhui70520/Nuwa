package com.rankchord.nuwa.nativeapp.model

/** Sharing is an explicit decision for one attachment occurrence. Nothing is inferred from a filename. */
enum class ImageVisibility { SESSION, CHARACTER, USER, OFF }

data class ImageMemoryRow(
    val sessionId: String,
    val messageId: String,
    val file: FileAttachment,
    val round: Int,
    val alias: String,
    val caption: String,
    val description: String,
    val visibility: ImageVisibility,
    val canShareCharacter: Boolean,
    val external: Boolean,
    val available: Boolean,
    val excluded: Boolean,
)

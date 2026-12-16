package com.rankchord.nuwa.nativeapp.service

/** A file reader or model may finish long after the user has resumed typing. */
internal data class CardDraftFields(
    val name: String,
    val aliases: String,
    val persona: String,
    val greeting: String,
) {
    fun fillUnchanged(start: CardDraftFields, result: ImportedCharacterDraft): CardDraftFields {
        fun fill(now: String, was: String, incoming: String): String =
            if (now == was && incoming.isNotBlank()) incoming else now
        return CardDraftFields(
            fill(name, start.name, result.name),
            fill(aliases, start.aliases, result.aliases.joinToString("、")),
            fill(persona, start.persona, result.persona),
            fill(greeting, start.greeting, result.openingGreeting),
        )
    }
}

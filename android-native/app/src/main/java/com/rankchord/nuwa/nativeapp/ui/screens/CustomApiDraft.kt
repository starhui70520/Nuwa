package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.ProviderDraft
import com.rankchord.nuwa.nativeapp.ui.components.ApiVerification
import kotlinx.coroutines.CoroutineScope

/** One visit to the custom provider form. Never put the key in saved instance state. */
@Stable
internal class CustomApiDraft {
    var protocol by mutableStateOf(ApiProtocol.OPENAI)
        private set
    var provider by mutableStateOf(ProviderDraft("", "").forProtocol(protocol, thirdParty = true))
        private set
    var key by mutableStateOf("")
        private set
    var keyCleared by mutableStateOf(false)
        private set
    private val verification = ApiVerification()
    val busy get() = verification.busy
    val error get() = verification.error
    val ready get() = key.isNotBlank() && !busy

    fun choose(next: ApiProtocol) {
        if (next == protocol) return
        replace(provider.forProtocol(next, thirdParty = true))
        protocol = next
    }

    fun editAddress(value: String) = replace(provider.copy(baseUrl = value))

    private fun replace(next: ProviderDraft) {
        verification.reset()
        if (key.isNotEmpty() && !provider.canCarryKeyTo(next.baseUrl)) {
            key = ""
            keyCleared = true
        }
        provider = next
    }

    fun editModel(value: String) {
        verification.reset()
        provider = provider.copy(model = value)
    }

    fun editKey(value: String) {
        verification.reset()
        key = value
        keyCleared = false
    }

    fun submit(scope: CoroutineScope, verify: suspend (ApiProtocol, String, String, String) -> Unit) {
        if (!ready) return
        val selected = protocol
        val endpoint = provider
        val entered = key
        verification.start(scope) { verify(selected, endpoint.baseUrl, endpoint.model, entered) }
    }

    fun discard() = editKey("")
}

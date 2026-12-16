package com.rankchord.nuwa.nativeapp.service

import org.json.JSONArray
import org.json.JSONObject

/** Android's optString may stringify JSONObject.NULL. Keep genuine user text "null". */
internal fun JSONObject.textOr(key: String, fallback: String = ""): String =
    if (isNull(key)) fallback else optString(key, fallback)

internal fun JSONArray.textOr(index: Int, fallback: String = ""): String =
    if (isNull(index)) fallback else optString(index, fallback)

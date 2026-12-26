package com.branchdam.mobile

import androidx.annotation.StringRes

// The core's handshake error ends with the response's status ("... handshake
// failed: http error 401"); a request that got no response has none. Anchored,
// so digits elsewhere in a message (a port, a host) never count.
private val CORE_HTTP_STATUS = Regex("""\bhttp error (\d{3})$""")

/** The HTTP status in a core error message, or null when the server never answered. */
fun coreHttpStatus(message: String?): Int? =
    message?.let { CORE_HTTP_STATUS.find(it)?.groupValues?.get(1)?.toInt() }

/**
 * The localized text for a failed handshake that has no status-specific
 * wording, or null to show [rawError] as it is.
 */
@StringRes
fun handshakeFailureRes(rawError: String): Int? = when {
    rawError == EngineHolder.ENGINE_NOT_INITIALIZED -> R.string.sync_engine_not_initialized
    rawError == EngineHolder.HANDSHAKE_FAILED -> R.string.sync_handshake_failed
    coreErrorCode(rawError) == CoreErrorCodes.NETWORK_ERROR && coreHttpStatus(rawError) == null ->
        R.string.sync_server_unreachable
    else -> null
}

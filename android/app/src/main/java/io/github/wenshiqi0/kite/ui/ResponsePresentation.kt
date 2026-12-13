package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.core.ItemInfo
import io.github.wenshiqi0.kite.core.ItemRole
import io.github.wenshiqi0.kite.core.ResponsePhase

/** Attention shown to the user is separate from a nonblocking model task's activity. */
internal fun responsePresentationPhase(phase: ResponsePhase, sending: Boolean, hasQuestion: Boolean, hasApproval: Boolean): ResponsePhase = when {
    hasQuestion || hasApproval -> ResponsePhase.WAITING
    sending && phase == ResponsePhase.IDLE -> ResponsePhase.SENDING
    else -> phase
}

internal fun responseFailureDetails(phase: ResponsePhase, details: String): String? =
    details.trim().takeIf { phase == ResponsePhase.FAILED && it.isNotEmpty() }

internal fun showResponseFeedback(
    phase: ResponsePhase,
    failureItemId: String?,
    messages: List<ItemInfo>,
): Boolean = when {
    phase == ResponsePhase.IDLE -> false
    phase == ResponsePhase.FAILED && failureItemId != null ->
        messages.none { it.role == ItemRole.ERROR && it.id == failureItemId }
    else -> true
}

internal fun responseIsModelCapacity(details: String): Boolean =
    details.contains("serverOverloaded", ignoreCase = true) ||
        details.contains("server_overloaded", ignoreCase = true) ||
        details.contains("Selected model is at capacity", ignoreCase = true)

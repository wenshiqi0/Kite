package io.github.wenshiqi0.kite.ui

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.ui.theme.KiteColors

/** Compact one-tap chip shown on GUI/desktop tool cards or blocked GUI turns to jump into takeover. */
@Composable
internal fun DesktopTakeoverChip(
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
) {
    val label = stringResource(R.string.takeover_desktop)
    Surface(
        onClick = onClick,
        enabled = enabled,
        color = KiteColors.AccentSurface,
        shape = RoundedCornerShape(10.dp),
        border = BorderStroke(1.dp, KiteColors.Accent.copy(alpha = if (enabled) 0.45f else 0.2f)),
        modifier = modifier.heightIn(min = 32.dp).semantics { contentDescription = label },
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 10.dp, vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(5.dp),
        ) {
            ProductIcon(
                Mark.Monitor,
                color = if (enabled) KiteColors.Accent else KiteColors.Muted,
                modifier = Modifier.size(14.dp),
            )
            Text(
                text = label,
                fontSize = 12.sp,
                fontWeight = FontWeight.Medium,
                color = if (enabled) KiteColors.Accent else KiteColors.Muted,
                maxLines = 1,
            )
        }
    }
}

/**
 * Sleek non-intrusive Agent Context Capsule shown in Fullscreen Desktop / Takeover mode.
 * Displays live Agent status, an independent 1-tap Pause/Resume button, and a 1-tap "交回 Agent" button.
 */
@Composable
internal fun AgentContextCapsule(
    agentTitle: String,
    activitySummary: String?,
    capsuleState: CapsuleAgentState,
    canPause: Boolean,
    paused: Boolean,
    canHandoff: Boolean,
    handoffBusy: Boolean,
    onReturnToChat: () -> Unit,
    onTogglePause: () -> Unit,
    onHandoffToAgent: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val dotColor = when (capsuleState) {
        CapsuleAgentState.Working -> KiteColors.Running
        CapsuleAgentState.WaitingApproval, CapsuleAgentState.WaitingAnswer, CapsuleAgentState.Paused -> KiteColors.Warning
        CapsuleAgentState.Completed -> KiteColors.Success
        CapsuleAgentState.Idle -> KiteColors.Muted
    }
    val statusText = stringResource(capsuleState.label)
    val returnLabel = stringResource(R.string.return_chat)
    val pauseLabel = stringResource(if (paused) R.string.capsule_resume_agent else R.string.capsule_pause_agent)
    val handoffLabel = stringResource(if (handoffBusy) R.string.handoff_capturing else R.string.handoff_to_agent)

    Surface(
        color = KiteColors.Background.copy(alpha = 0.92f),
        shape = RoundedCornerShape(22.dp),
        border = BorderStroke(1.dp, KiteColors.Line),
        modifier = modifier,
    ) {
        Row(
            modifier = Modifier.padding(start = 10.dp, end = 6.dp, top = 4.dp, bottom = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Row(
                modifier = Modifier
                    .weight(1f, fill = false)
                    .clickable(role = Role.Button, onClickLabel = returnLabel, onClick = onReturnToChat)
                    .padding(vertical = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(7.dp),
            ) {
                Box(Modifier.size(8.dp).background(dotColor, RoundedCornerShape(8.dp)))
                Column(Modifier.weight(1f, fill = false)) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        Text(
                            text = statusText,
                            fontSize = 11.sp,
                            fontWeight = FontWeight.SemiBold,
                            color = dotColor,
                            maxLines = 1,
                        )
                        if (agentTitle.isNotBlank()) {
                            Text(
                                text = agentTitle,
                                fontSize = 11.sp,
                                color = KiteColors.Text,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                    }
                    if (!activitySummary.isNullOrBlank()) {
                        Text(
                            text = activitySummary,
                            fontSize = 10.sp,
                            color = KiteColors.Muted,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
            }
            if (canPause) {
                Surface(
                    onClick = onTogglePause,
                    color = if (paused) KiteColors.WarningSurface else KiteColors.Raised,
                    shape = RoundedCornerShape(16.dp),
                    modifier = Modifier.size(32.dp).semantics { contentDescription = pauseLabel },
                ) {
                    Box(contentAlignment = Alignment.Center) {
                        ProductIcon(
                            mark = if (paused) Mark.Play else Mark.Pause,
                            color = if (paused) KiteColors.Warning else KiteColors.Text,
                            modifier = Modifier.size(15.dp),
                        )
                    }
                }
            }
            if (canHandoff) {
                Surface(
                    onClick = onHandoffToAgent,
                    enabled = !handoffBusy,
                    color = KiteColors.AccentSurface,
                    shape = RoundedCornerShape(16.dp),
                    border = BorderStroke(1.dp, KiteColors.Accent.copy(alpha = 0.5f)),
                    modifier = Modifier.height(32.dp).semantics { contentDescription = handoffLabel },
                ) {
                    Row(
                        modifier = Modifier.padding(horizontal = 10.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(5.dp),
                    ) {
                        if (handoffBusy) {
                            CircularProgressIndicator(
                                modifier = Modifier.size(12.dp),
                                strokeWidth = 1.5.dp,
                                color = KiteColors.Running,
                            )
                        } else {
                            ProductIcon(Mark.Chat, KiteColors.Accent, Modifier.size(14.dp))
                        }
                        Text(
                            text = handoffLabel,
                            fontSize = 11.sp,
                            fontWeight = FontWeight.SemiBold,
                            color = KiteColors.Accent,
                            maxLines = 1,
                        )
                    }
                }
            }
        }
    }
}

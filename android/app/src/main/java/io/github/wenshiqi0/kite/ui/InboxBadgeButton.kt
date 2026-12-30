package io.github.wenshiqi0.kite.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.IconButton
import androidx.compose.material3.LocalTextStyle
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.ui.theme.KiteColors

/** First-class Inbox icon button with pending-action (`Warning`) or unread (`Link`) badge (§3.2). */
@Composable
internal fun InboxBadgeButton(
    badge: InboxBadge,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val description = when {
        badge.pendingActionCount > 0 -> stringResource(R.string.inbox_badge_description, badge.pendingActionCount)
        badge.visible -> stringResource(R.string.inbox_unread_badge_description, badge.total)
        else -> stringResource(R.string.inbox_title)
    }
    val iconColor = when (badge.tone) {
        InboxBadgeTone.WARNING -> KiteColors.Warning
        InboxBadgeTone.LINK -> KiteColors.Link
        InboxBadgeTone.NONE -> KiteColors.Muted
    }
    Box(modifier.size(48.dp), contentAlignment = Alignment.Center) {
        IconButton(
            onClick = onClick,
            modifier = Modifier.semantics { contentDescription = description },
        ) {
            ProductIcon(
                mark = Mark.Bell,
                color = iconColor,
                modifier = Modifier.size(21.dp),
            )
        }
        if (badge.visible) InboxCount(badge, Modifier.align(Alignment.TopEnd).padding(end = 3.dp, top = 2.dp))
    }
}

@Composable
internal fun InboxCount(badge: InboxBadge, modifier: Modifier = Modifier) {
    val fillColor = if (badge.tone == InboxBadgeTone.LINK) KiteColors.Link else KiteColors.Warning
    val textColor = if (badge.tone == InboxBadgeTone.LINK) KiteColors.Background else KiteColors.OnWarning
    Box(
        modifier = modifier
            .height(16.dp)
            .widthIn(min = 16.dp)
            .background(fillColor, RoundedCornerShape(8.dp))
            .padding(horizontal = 5.dp),
        contentAlignment = Alignment.Center,
    ) {
        Text(
            text = badge.label,
            color = textColor,
            fontSize = 10.sp,
            lineHeight = 12.sp,
            fontWeight = FontWeight.SemiBold,
            maxLines = 1,
            softWrap = false,
            style = LocalTextStyle.current.copy(fontFeatureSettings = "tnum"),
        )
    }
}

/**
 * §1.5 / §2.1 / §3.2 unread count badge (`1..99`, `99+`): `Link` fill + `Background` text,
 * 16dp height, >=16dp width, 5dp horizontal padding, wrapped in a 2dp ring matching the surrounding surface.
 * Semantics attach to the inner `Link` pill so accessibility bounds reflect the exact 16dp blue pill.
 */
@Composable
internal fun UnreadCountBadge(
    label: String,
    ringColor: Color,
    contentDescription: String? = null,
    modifier: Modifier = Modifier,
) {
    val outerShape = RoundedCornerShape(10.dp)
    val innerShape = RoundedCornerShape(8.dp)
    Box(
        modifier = modifier
            .background(ringColor, outerShape)
            .padding(2.dp),
        contentAlignment = Alignment.Center,
    ) {
        Box(
            modifier = Modifier
                .height(16.dp)
                .widthIn(min = 16.dp)
                .background(KiteColors.Link, innerShape)
                .semantics {
                    if (contentDescription != null) this.contentDescription = contentDescription
                }
                .padding(horizontal = 5.dp),
            contentAlignment = Alignment.Center,
        ) {
            Text(
                text = label,
                color = KiteColors.Background,
                fontSize = 10.sp,
                lineHeight = 12.sp,
                fontWeight = FontWeight.SemiBold,
                maxLines = 1,
                softWrap = false,
                style = LocalTextStyle.current.copy(fontFeatureSettings = "tnum"),
            )
        }
    }
}

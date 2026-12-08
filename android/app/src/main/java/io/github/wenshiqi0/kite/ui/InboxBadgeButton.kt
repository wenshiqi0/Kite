package io.github.wenshiqi0.kite.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.IconButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.ui.theme.KiteColors

/** First-class Inbox icon button with live pending-action + unread badge from Core snapshot. */
@Composable
internal fun InboxBadgeButton(
    badge: InboxBadge,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val description = if (badge.visible) {
        stringResource(R.string.inbox_badge_description, badge.total)
    } else {
        stringResource(R.string.inbox_title)
    }
    IconButton(
        onClick = onClick,
        modifier = modifier.semantics { contentDescription = description },
    ) {
        Box(modifier = Modifier.size(32.dp), contentAlignment = Alignment.Center) {
            ProductIcon(
                mark = Mark.Bell,
                color = when {
                    badge.urgent -> KiteColors.Warning
                    badge.visible -> KiteColors.Accent
                    else -> KiteColors.Muted
                },
                modifier = Modifier.size(21.dp),
            )
            if (badge.visible) {
                val pillColor = if (badge.urgent) KiteColors.Warning else KiteColors.Accent
                Box(
                    modifier = Modifier
                        .align(Alignment.TopEnd)
                        .heightIn(min = 16.dp)
                        .widthIn(min = 16.dp)
                        .background(pillColor, RoundedCornerShape(8.dp))
                        .padding(horizontal = 4.dp),
                    contentAlignment = Alignment.Center,
                ) {
                    Text(
                        text = badge.label,
                        color = KiteColors.OnAccent,
                        fontSize = 9.sp,
                        fontWeight = FontWeight.Bold,
                        maxLines = 1,
                    )
                }
            }
        }
    }
}

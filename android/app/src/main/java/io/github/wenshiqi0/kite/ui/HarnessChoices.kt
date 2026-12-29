package io.github.wenshiqi0.kite.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.ProviderInfo
import io.github.wenshiqi0.kite.ui.theme.KiteColors

/**
 * Native radio list for verified harness providers (§5.6 — zero ExposedDropdownMenu/DropdownMenu).
 * The host has already verified availability; presentation never invents providers.
 */
@Composable
fun HarnessChoices(
    providers: List<ProviderInfo>,
    selected: String,
    select: (String) -> Unit,
    enabled: Boolean = true,
) {
    if (providers.isEmpty()) {
        Text(
            text = stringResource(R.string.no_available_harness),
            fontSize = 13.sp,
            color = KiteColors.Muted,
        )
        return
    }
    Column(
        modifier = Modifier.fillMaxWidth(),
        verticalArrangement = Arrangement.spacedBy(2.dp),
    ) {
        Text(
            text = stringResource(R.string.harness_selector),
            fontSize = 12.sp,
            fontWeight = FontWeight.SemiBold,
            color = KiteColors.Muted,
            modifier = Modifier.padding(bottom = 4.dp),
        )
        providers.forEach { provider ->
            val isSelected = provider.id == selected
            val shape = RoundedCornerShape(10.dp)
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = 48.dp)
                    .clip(shape)
                    .background(if (isSelected) KiteColors.Selected else Color.Transparent, shape)
                    .selectable(
                        selected = isSelected,
                        enabled = enabled,
                        role = Role.RadioButton,
                        onClick = { select(provider.id) },
                    )
                    .padding(horizontal = 12.dp, vertical = 10.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                HarnessIcon(provider.id, Modifier.size(20.dp), decorative = true)
                Text(
                    text = providerLabel(provider.id),
                    fontSize = 14.sp,
                    fontWeight = if (isSelected) FontWeight.SemiBold else FontWeight.Normal,
                    color = KiteColors.Text,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f),
                )
                if (isSelected) {
                    ProductIcon(Mark.Check, KiteColors.Link, Modifier.size(18.dp))
                }
            }
        }
    }
}

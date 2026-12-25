package io.github.wenshiqi0.kite.ui

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.input.key.KeyEvent
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.disabled
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.ChatSkillInfo
import io.github.wenshiqi0.kite.ui.theme.KiteColors

@Composable
fun ChatDraftField(
    value: String,
    onValue: (String) -> Unit,
    modifier: Modifier = Modifier,
    onFocus: () -> Unit = {},
    enabled: Boolean = true,
    selectedSkills: List<ChatSkillInfo> = emptyList(),
    skillsEnabled: Boolean = enabled,
    onRemoveSkill: (ChatSkillInfo) -> Unit = {},
    onPreviewKey: (KeyEvent) -> Boolean = { false },
    focusRequester: FocusRequester? = null,
) {
    var fieldValue by remember { mutableStateOf(TextFieldValue(value, TextRange(value.length))) }
    if (fieldValue.text != value) {
        fieldValue = TextFieldValue(value, TextRange(value.length))
    }
    ChatDraftField(
        value = fieldValue,
        onValueChange = { next ->
            fieldValue = next
            if (next.text != value) onValue(next.text)
        },
        modifier = modifier,
        onFocus = onFocus,
        enabled = enabled,
        selectedSkills = selectedSkills,
        skillsEnabled = skillsEnabled,
        onRemoveSkill = onRemoveSkill,
        onPreviewKey = onPreviewKey,
        focusRequester = focusRequester,
    )
}

@Composable
fun ChatDraftField(
    value: TextFieldValue,
    onValueChange: (TextFieldValue) -> Unit,
    modifier: Modifier = Modifier,
    onFocus: () -> Unit = {},
    enabled: Boolean = true,
    selectedSkills: List<ChatSkillInfo> = emptyList(),
    skillsEnabled: Boolean = enabled,
    onRemoveSkill: (ChatSkillInfo) -> Unit = {},
    onPreviewKey: (KeyEvent) -> Boolean = { false },
    focusRequester: FocusRequester? = null,
) {
    var focused by remember { mutableStateOf(false) }
    val description = stringResource(R.string.message_input)
    Surface(
        modifier = modifier.heightIn(min = 44.dp, max = if (selectedSkills.isEmpty()) 132.dp else 212.dp),
        shape = RoundedCornerShape(20.dp),
        color = KiteColors.Field,
        border = BorderStroke(1.dp, if (focused) KiteColors.Focus else KiteColors.Outline),
    ) {
        Column(Modifier.fillMaxWidth()) {
            if (selectedSkills.isNotEmpty()) {
                InBoxSkillChips(
                    skills = selectedSkills,
                    enabled = skillsEnabled,
                    remove = onRemoveSkill,
                    modifier = Modifier.padding(start = 10.dp, end = 10.dp, top = 8.dp),
                )
            }
            BasicTextField(
                value = value,
                onValueChange = onValueChange,
                enabled = enabled,
                maxLines = 4,
                textStyle = TextStyle(color = KiteColors.Text, fontSize = 15.sp, lineHeight = 22.sp),
                cursorBrush = SolidColor(KiteColors.Focus),
                modifier = Modifier
                    .fillMaxWidth()
                    .let { if (focusRequester != null) it.focusRequester(focusRequester) else it }
                    .onPreviewKeyEvent(onPreviewKey)
                    .semantics {
                        contentDescription = description
                        if (!enabled) disabled()
                    }
                    .padding(
                        start = 14.dp,
                        end = 14.dp,
                        top = if (selectedSkills.isEmpty()) 11.dp else 6.dp,
                        bottom = 11.dp,
                    )
                    .onFocusChanged {
                        focused = it.isFocused
                        if (it.isFocused) onFocus()
                    },
                decorationBox = { input ->
                    Box {
                        if (value.text.isEmpty()) {
                            Text(
                                stringResource(R.string.composer_hint),
                                color = KiteColors.Muted,
                                fontSize = 15.sp,
                                lineHeight = 22.sp,
                            )
                        }
                        input()
                    }
                },
            )
        }
    }
}

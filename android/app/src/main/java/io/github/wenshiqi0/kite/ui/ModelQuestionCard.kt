package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.ui.theme.KiteColors

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.*

@Composable
fun ModelQuestionCard(vm: HostCheckViewModel, question: QuestionInfo, enabled: Boolean, onDismiss: (() -> Unit)? = null) {
    val values = vm.questionValues(question.id)
    val snapshot by vm.engine.state.collectAsState()
    val context = snapshot?.conversationContext
    var page by rememberSaveable(context, question.id) { mutableIntStateOf(0) }
    var expanded by rememberSaveable(context, question.id) { mutableStateOf(true) }
    val interactive = enabled && !vm.sending && !vm.interrupting
    val field = question.fields.getOrNull(page) ?: question.fields.firstOrNull() ?: return
    val focus = LocalFocusManager.current
    Surface(color = KiteColors.Raised, shape = RoundedCornerShape(16.dp), border = BorderStroke(1.dp, KiteColors.Line), modifier = Modifier.fillMaxWidth()) {
        Column(Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Text(stringResource(R.string.model_question_title), color = KiteColors.Warning, fontWeight = FontWeight.SemiBold, fontSize = 15.sp, modifier = Modifier.weight(1f))
                if (expanded) {
                    if (question.fields.size > 1) Text(stringResource(R.string.question_progress, page + 1, question.fields.size), color = KiteColors.Muted, fontSize = 12.sp)
                    TextButton(onClick = { focus.clearFocus(); if (onDismiss != null) onDismiss() else expanded = false }) {
                        Text(stringResource(R.string.question_answer_later))
                    }
                } else TextButton(onClick = { expanded = true }) { Text(stringResource(R.string.go_answer)) }
            }
            if (expanded) {
            Text(stringResource(R.string.question_continue_hint), fontSize = 12.sp, color = KiteColors.Muted)
            if (!question.blocking) Text(stringResource(R.string.question_async_hint), fontSize = 12.sp, color = KiteColors.Muted)
            key(field.id) {
            Column(Modifier.fillMaxWidth().heightIn(max = 300.dp).verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(16.dp)) {
                listOf(field).forEach { field ->
                    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        if (question.fields.size > 1) Text(field.header, color = KiteColors.Muted, fontSize = 12.sp)
                        MarkdownMessage(field.text, size = 14f)
                        val optionLabels = field.options.map { it.label }.toSet()
                        val selectedParts = values[field.id].orEmpty().split("\n").filter { it.isNotEmpty() }
                        val selectedOptions = if (field.multiSelect) selectedParts.filter { it in optionLabels } else listOfNotNull(values[field.id]?.takeIf { it in optionLabels })
                        val customParts = if (field.multiSelect) selectedParts.filter { it !in optionLabels } else listOfNotNull(values[field.id]?.takeIf { it.isNotEmpty() && it !in optionLabels })
                        field.options.forEach { option ->
                            val selected = if (field.multiSelect) option.label in selectedOptions else values[field.id] == option.label
                            Surface(color = if (selected) KiteColors.Selected else KiteColors.Surface, shape = RoundedCornerShape(10.dp), border = if (selected) BorderStroke(1.dp, KiteColors.Accent) else null, modifier = Modifier.fillMaxWidth().clickable(enabled = interactive && !vm.answeringQuestion) {
                                if (field.multiSelect) {
                                    val nextOptions = if (selected) selectedOptions - option.label else selectedOptions + option.label
                                    vm.setQuestionValue(question.id, field.id, (nextOptions + customParts).joinToString("\n"))
                                } else {
                                    vm.setQuestionValue(question.id, field.id, option.label)
                                }
                            }) {
                                Row(Modifier.padding(10.dp), verticalAlignment = Alignment.CenterVertically) {
                                    if (field.multiSelect) Checkbox(checked = selected, onCheckedChange = null, modifier = Modifier.size(26.dp))
                                    else RadioButton(selected = selected, onClick = null, modifier = Modifier.size(26.dp))
                                    Column(Modifier.weight(1f).padding(start = 8.dp)) { MarkdownLabel(option.label); if (option.description.isNotBlank()) MarkdownLabel(option.description, size = 11f, color = KiteColors.Muted) }
                                }
                            }
                        }
                        if (field.options.isEmpty() || field.allowOther) {
                            val answerDescription = stringResource(R.string.question_field_description, field.header)
                            val typed = if (field.multiSelect) customParts.joinToString("\n") else values[field.id].orEmpty().takeUnless { value -> value in optionLabels }.orEmpty()
                            OutlinedTextField(value = typed, onValueChange = { input ->
                                if (field.multiSelect) {
                                    val next = if (input.isEmpty()) selectedOptions else selectedOptions + input
                                    vm.setQuestionValue(question.id, field.id, next.joinToString("\n"))
                                } else {
                                    vm.setQuestionValue(question.id, field.id, input)
                                }
                            }, label = { Text(stringResource(if (field.options.isEmpty()) R.string.question_answer else R.string.question_custom_answer)) }, enabled = interactive && !vm.answeringQuestion, visualTransformation = if (field.secret) PasswordVisualTransformation() else VisualTransformation.None, keyboardOptions = KeyboardOptions(keyboardType = if (field.secret) KeyboardType.Password else KeyboardType.Text), singleLine = field.secret, maxLines = if (field.secret) 1 else 4, modifier = Modifier.fillMaxWidth().semantics { contentDescription = answerDescription }, shape = RoundedCornerShape(11.dp))
                        }
                    }
                }
            }
            }
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(10.dp), verticalAlignment = Alignment.CenterVertically) {
                if (page > 0) TextButton(onClick = { focus.clearFocus(); page-- }, enabled = !vm.answeringQuestion) { Text(stringResource(R.string.question_previous)) }
                val last = page == question.fields.lastIndex
                Button(onClick = { focus.clearFocus(); if (last) vm.answerQuestion(question) else page++ }, enabled = interactive && !vm.answeringQuestion && if (last) question.fields.all { !values[it.id].isNullOrBlank() } else !values[field.id].isNullOrBlank(), modifier = Modifier.weight(1f), shape = RoundedCornerShape(11.dp)) {
                    if (vm.answeringQuestion) { CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 1.5.dp, color = KiteColors.OnAccent); Spacer(Modifier.width(8.dp)) }
                    Text(stringResource(if (vm.answeringQuestion) R.string.question_submitting else if (last) R.string.question_submit else R.string.question_next))
                }
            }
            }
        }
    }
}

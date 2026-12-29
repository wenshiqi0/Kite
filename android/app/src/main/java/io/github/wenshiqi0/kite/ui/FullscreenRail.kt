package io.github.wenshiqi0.kite.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.AgentPauseStatus
import io.github.wenshiqi0.kite.core.DesktopStatus
import io.github.wenshiqi0.kite.ui.theme.KiteColors

/** Quiet right-hand controls matching the fullscreen mouse reference. */
@Composable
fun FullscreenRail(
    vm:HostCheckViewModel,height:Dp,keyboard:()->Unit,chat:()->Unit,rotate:()->Unit,
    help:()->Unit,pip:()->Unit,modifier:Modifier=Modifier,
) {
    val state by vm.engine.state.collectAsState()
    val operating=state?.desktop?.takeover==true
    val enabled=state?.desktop?.status==DesktopStatus.STREAMING
    var menu by remember{mutableStateOf(false)}
    val modeLabel = stringResource(if (operating) R.string.mode_operate else R.string.mode_watch)
    Box(modifier.width(64.dp).height(height).background(KiteColors.Background)){
        Column(Modifier.align(Alignment.Center).heightIn(max=height).verticalScroll(rememberScrollState()).padding(vertical=8.dp),verticalArrangement=Arrangement.spacedBy(8.dp),horizontalAlignment=Alignment.CenterHorizontally){
            Box{
                RailAction(Mark.Settings,modeLabel,true){menu=true}
                DropdownMenu(menu,{menu=false}){
                    DropdownMenuItem(text={Text(stringResource(R.string.mode_watch))},leadingIcon={ProductIcon(Mark.Eye)},onClick={menu=false;vm.takeOver(false)})
                    DropdownMenuItem(text={Text(stringResource(R.string.mode_operate))},leadingIcon={ProductIcon(Mark.Pointer)},enabled=enabled,onClick={menu=false;vm.takeOver(true)})
                    state?.selectedAgent?.let { id ->
                        DropdownMenuItem(text={Text(stringResource(if(state?.agentPause==AgentPauseStatus.PAUSED)R.string.rail_resume_agent else R.string.rail_pause_agent))},onClick={menu=false;vm.pauseAgent(id)})
                    }
                    HorizontalDivider()
                    Row(Modifier.padding(horizontal=12.dp),verticalAlignment=Alignment.CenterVertically){ZoomControl(vm)}
                    DropdownMenuItem(
                        text = { Text(stringResource(if (vm.engine.desktopAudioEnabled) R.string.desktop_audio_mute else R.string.desktop_audio_enable)) },
                        leadingIcon = { ProductIcon(if (vm.engine.desktopAudioEnabled) Mark.AudioMute else Mark.Audio) },
                        onClick = { menu = false; vm.engine.setDesktopAudio(!vm.engine.desktopAudioEnabled) },
                    )
                    DropdownMenuItem(text={Text(stringResource(R.string.rotate_desktop))},leadingIcon={ProductIcon(Mark.Rotate)},onClick={menu=false;rotate()})
                    DropdownMenuItem(text={Text(stringResource(R.string.gesture_help))},onClick={menu=false;help()})
                    DropdownMenuItem(text={Text(stringResource(R.string.rail_pip))},onClick={menu=false;pip()})
                    DropdownMenuItem(text={Text(stringResource(R.string.close_desktop))},onClick={menu=false;vm.closeDesktop()})
                }
            }
            RailAction(Mark.Keyboard,stringResource(R.string.keyboard),operating,keyboard)
            RailAction(Mark.Monitor,stringResource(R.string.rail_show_desktop),operating){vm.desktopChord(91,68,8)}
            RailAction(Mark.Windows,stringResource(R.string.rail_switch_window),operating){vm.desktopChord(164,9,4)}
            RailAction(Mark.Chat,stringResource(R.string.rail_chat),true,chat)
        }
    }
}
@Composable
private fun RailAction(mark:Mark,label:String,enabled:Boolean,action:()->Unit) {
    Column(Modifier.size(56.dp,52.dp).clickable(enabled=enabled,onClick=action).semantics{contentDescription=label},
        horizontalAlignment=Alignment.CenterHorizontally,verticalArrangement=Arrangement.Center){
        val color=if(enabled)KiteColors.Text else KiteColors.Muted.copy(alpha=.4f)
        ProductIcon(mark,color,Modifier.size(21.dp));Spacer(Modifier.height(4.dp));Text(label,color=color,fontSize=10.sp)
    }
}
@Composable
fun RemoteKeyStrip(vm:HostCheckViewModel,modifier:Modifier=Modifier) {
    Row(modifier.background(KiteColors.Background.copy(alpha=.94f)).padding(horizontal=6.dp),horizontalArrangement=Arrangement.spacedBy(4.dp)){
        @Composable fun Key(label:String,active:Boolean=false,action:()->Unit){
            TextButton(onClick=action,modifier=Modifier.height(48.dp).widthIn(min=48.dp),colors=ButtonDefaults.textButtonColors(contentColor=if(active)KiteColors.Accent else KiteColors.Text)){Text(label,fontSize=12.sp)}
        }
        Key(stringResource(R.string.shortcut_esc)){vm.shortcut(27)}
        Key(stringResource(R.string.shortcut_tab)){vm.shortcut(9)}
        Key(stringResource(R.string.key_ctrl),vm.ctrlHeld){vm.modifier(true)}
        Key(stringResource(R.string.key_cmd),vm.metaHeld){vm.modifier(false)}
        Key(stringResource(R.string.rail_paste)){if(!vm.pasteSynchronized())vm.shortcut(86,true)}
        Key("↵"){vm.shortcut(13)}
    }
}

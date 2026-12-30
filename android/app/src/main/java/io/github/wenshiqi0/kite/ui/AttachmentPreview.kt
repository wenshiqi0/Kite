package io.github.wenshiqi0.kite.ui

import android.graphics.Bitmap
import android.graphics.drawable.Animatable
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaPlayer
import android.content.Context
import android.widget.ImageView
import android.widget.Toast
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.rememberTransformableState
import androidx.compose.foundation.gestures.transformable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.AttachmentInfo
import io.github.wenshiqi0.kite.ui.theme.KiteColors
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File

internal enum class AttachmentPreviewKind { Image, Audio, Video, Text, Other }

private val imageExtensions = setOf("png", "jpg", "jpeg", "jfif", "webp", "gif", "bmp", "heic", "heif", "avif", "ico")
private val videoExtensions = setOf("mp4", "webm", "mov", "mkv", "m4v", "3gp", "3g2", "avi", "mpeg", "mpg", "ogv")
private val audioExtensions = setOf("mp3", "m4a", "aac", "wav", "ogg", "oga", "opus", "flac", "amr", "aif", "aiff", "caf", "weba")
private val svgFallbackTypes = setOf("", "application/octet-stream", "application/xml", "text/xml", "text/plain", "image/*")

internal fun attachmentMimeType(mime: String) = mime.substringBefore(';').trim().lowercase()

internal fun isSvgAttachment(mime: String, name: String): Boolean {
    val type = attachmentMimeType(mime)
    return type == "image/svg+xml" || name.endsWith(".svg", ignoreCase = true) && type in svgFallbackTypes
}

internal fun attachmentPreviewKind(mime: String, name: String): AttachmentPreviewKind {
    val type = attachmentMimeType(mime)
    val extension = name.substringAfterLast('.', "").lowercase()
    val generic = type.isEmpty() || type == "application/octet-stream"
    return when {
        type.startsWith("image/") || isSvgAttachment(mime, name) || generic && extension in imageExtensions -> AttachmentPreviewKind.Image
        type.startsWith("video/") || (generic || type == "application/ogg") && extension in videoExtensions -> AttachmentPreviewKind.Video
        type.startsWith("audio/") || type == "application/ogg" || generic && extension in audioExtensions -> AttachmentPreviewKind.Audio
        type.startsWith("text/") || type in listOf("application/json", "application/xml", "application/yaml") || extension in setOf("txt","md","log","json","yaml","yml","csv","tsv","xml","html","css","js","ts","py","rs","kt","sh","toml","ini","conf") -> AttachmentPreviewKind.Text
        else -> AttachmentPreviewKind.Other
    }
}

internal fun previewTime(ms: Int): String = "%d:%02d".format(ms.coerceAtLeast(0)/60000, ms.coerceAtLeast(0)/1000%60)

@Composable
fun MessageAttachments(vm: HostCheckViewModel, files: List<AttachmentInfo>, onExternalActivityChanged: () -> Unit, inspect: () -> Unit, conversation: String = vm.engine.timeline.context, inlineMarkdown: String? = null, streaming: Boolean = false) {
    var selected by remember(conversation) { mutableStateOf<AttachmentInfo?>(null) }
    val revealCoordinator = LocalStreamingRevealCoordinator.current
    val previewOpen = selected != null
    DisposableEffect(previewOpen, revealCoordinator) {
        if (previewOpen && revealCoordinator != null) {
            revealCoordinator.setModalInspectActive(true)
            onDispose { revealCoordinator.setModalInspectActive(false) }
        } else {
            onDispose {}
        }
    }
    if (inlineMarkdown != null) {
        MarkdownMessage(inlineMarkdown, streaming = streaming, attachments = files, onInspect = inspect, onAttachmentClick = { inspect(); selected = it })
    } else {
        var index = 0
        while (index < files.size) {
            val start = index
            if (attachmentPreviewKind(files[index].mime, files[index].name) == AttachmentPreviewKind.Image) {
                while (index < files.size && attachmentPreviewKind(files[index].mime, files[index].name) == AttachmentPreviewKind.Image) index++
                val images = files.subList(start, index)
                key(conversation, start) {
                    AttachmentImageGrid(vm, conversation, images) { file -> inspect(); selected = file }
                }
            } else {
                val file = files[index++]
                key(conversation, start, file.id) {
                    Row(Modifier.fillMaxWidth().clickable { inspect(); selected = file }.padding(vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                        if (attachmentPreviewKind(file.mime, file.name) == AttachmentPreviewKind.Video) {
                            InlineVideoPoster(vm, conversation, file)
                        } else {
                            ProductIcon(attachmentMark(file.mime, file.name), KiteColors.Accent, Modifier.size(20.dp))
                        }
                        Column(Modifier.weight(1f).padding(start = 8.dp)) {
                            Text(file.name, fontSize = 13.sp, maxLines = 2, overflow = TextOverflow.Ellipsis)
                            Text(stringResource(R.string.attachment_open_preview), fontSize = 11.sp, color = KiteColors.Link)
                        }
                    }
                }
            }
        }
    }
    selected?.let { AttachmentPreview(vm, conversation, it, onExternalActivityChanged) { selected = null } }
}

@Composable
private fun AttachmentImageGrid(vm: HostCheckViewModel, conversation: String, files: List<AttachmentInfo>, preview: (AttachmentInfo) -> Unit) {
    Column(Modifier.fillMaxWidth().padding(vertical = 4.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        if (files.size == 1) {
            InlineAttachmentImage(vm, conversation, files.single(), preview = { preview(files.single()) })
        } else {
            val columns = if (files.size == 2 || files.size == 4) 2 else 3
            files.chunked(columns).forEachIndexed { row, images ->
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                    images.forEachIndexed { column, image ->
                        key(row, column, image.id) {
                            InlineAttachmentImage(vm, conversation, image, Modifier.weight(1f).aspectRatio(1f), albumCell = true) { preview(image) }
                        }
                    }
                    repeat(columns - images.size) { Spacer(Modifier.weight(1f)) }
                }
            }
        }
    }
}

@Composable
private fun rememberAttachmentCover(vm: HostCheckViewModel, conversation: String, attachment: AttachmentInfo): Result<Bitmap?>? {
    var result by remember(conversation, attachment) { mutableStateOf<Result<Bitmap?>?>(null) }
    LaunchedEffect(conversation, attachment) {
        try {
            val cover = vm.engine.messageCover(conversation, attachment)
            val bitmap = withContext(Dispatchers.IO) {
                when {
                    !cover.original -> decodeAttachmentBitmap(cover.file, 512)
                    attachmentPreviewKind(attachment.mime, attachment.name) == AttachmentPreviewKind.Video -> readAttachmentVideo(cover.file).poster
                    else -> decodeAttachmentImage(cover.file, attachment, 512)
                }
            }
            result = Result.success(bitmap)
        } catch (cancel: CancellationException) { throw cancel }
        catch (error: Exception) { result = Result.failure(error) }
    }
    return result
}

@Composable
private fun InlineVideoPoster(vm: HostCheckViewModel, conversation: String, attachment: AttachmentInfo) {
    val poster = rememberAttachmentCover(vm, conversation, attachment)?.getOrNull()
    Box(Modifier.size(96.dp, 56.dp).clip(androidx.compose.foundation.shape.RoundedCornerShape(8.dp))
        .background(KiteColors.Raised), contentAlignment = Alignment.Center) {
        if (poster != null) {
            Image(poster.asImageBitmap(), stringResource(R.string.attachment_video_poster),
                contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize())
        }
        ProductIcon(Mark.Play, Color.White, Modifier.size(28.dp)
            .background(Color.Black.copy(alpha = .55f), androidx.compose.foundation.shape.CircleShape).padding(4.dp))
    }
}

@Composable
private fun InlineAttachmentImage(vm: HostCheckViewModel, conversation: String, attachment: AttachmentInfo, modifier: Modifier = Modifier, albumCell: Boolean = false, preview: () -> Unit) {
    val cover = rememberAttachmentCover(vm, conversation, attachment)
    val svg = isSvgAttachment(attachment.mime, attachment.name)
    BoxWithConstraints(modifier.fillMaxWidth()) {
        val image = cover?.getOrNull()
        val naturalHeight = image?.let { maxWidth / (it.width.toFloat() / it.height) }
        val height = if (albumCell) maxWidth else (naturalHeight ?: 160.dp).coerceAtMost(240.dp)
        val cropped = albumCell || naturalHeight != null && naturalHeight > height
        val longImage = image != null && image.height.toLong() > image.width.toLong() * 2
        Box(Modifier.fillMaxWidth().height(height).clip(androidx.compose.foundation.shape.RoundedCornerShape(if (albumCell) 8.dp else 12.dp))
            .background(if (svg && image != null) Color.White else KiteColors.Raised)
            .clickable(onClick = preview), contentAlignment = Alignment.Center) {
            when {
                image != null -> {
                    Image(image.asImageBitmap(), attachment.name,
                        contentScale = if (cropped) ContentScale.Crop else ContentScale.Fit,
                        alignment = if (longImage && !albumCell) Alignment.TopCenter else Alignment.Center, modifier = Modifier.fillMaxSize())
                    if (longImage && cropped && !albumCell) Surface(color = androidx.compose.ui.graphics.Color.Black.copy(alpha = .55f),
                        shape = androidx.compose.foundation.shape.RoundedCornerShape(4.dp), modifier = Modifier.align(Alignment.BottomEnd).padding(8.dp)) {
                        Text(stringResource(R.string.attachment_long_image), color = androidx.compose.ui.graphics.Color.White, fontSize = 11.sp, modifier = Modifier.padding(horizontal = 6.dp, vertical = 3.dp))
                    }
                }
                cover != null -> Column(Modifier.padding(8.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                    Text(attachment.name, fontSize = 12.sp, maxLines = 2, overflow = TextOverflow.Ellipsis, textAlign = TextAlign.Center)
                    Text(stringResource(R.string.attachment_open_preview), fontSize = 11.sp, color = KiteColors.Link)
                }
                else -> CircularProgressIndicator(Modifier.size(22.dp), strokeWidth = 2.dp)
            }
        }
    }
}

@Composable
internal fun AttachmentPreview(vm: HostCheckViewModel, conversation: String, attachment: AttachmentInfo, updatePip: () -> Unit, localFile: File? = null, close: () -> Unit) {
    val context=LocalContext.current
    val scope=rememberCoroutineScope()
    val kind=remember(attachment.mime,attachment.name){attachmentPreviewKind(attachment.mime,attachment.name)}
    var local by remember(conversation,attachment.id){mutableStateOf<File?>(null)}
    var loading by remember(conversation,attachment.id){mutableStateOf(true)}
    var image by remember(conversation,attachment.id){mutableStateOf<AttachmentImage?>(null)}
    var text by remember(conversation,attachment.id){mutableStateOf<String?>(null)}
    var truncated by remember(conversation,attachment.id){mutableStateOf(false)}
    var failed by remember(conversation,attachment.id){mutableStateOf(false)}
    var attempt by remember(conversation,attachment.id){mutableIntStateOf(0)}
    LaunchedEffect(conversation,attachment.id,attempt,localFile?.path) {
        loading=true;failed=false
        try {
            val file=localFile?.takeIf { it.isFile } ?: vm.engine.messageAttachment(conversation,attachment)
            local=file
            withContext(Dispatchers.IO) {
                if(kind==AttachmentPreviewKind.Image) image=decodeFullAttachmentImage(file, attachment)
                if(kind==AttachmentPreviewKind.Text) {
                    val preview=readAttachmentText(file)
                    truncated=preview.truncated;text=preview.text
                }
            }
        } catch(cancel:CancellationException){throw cancel}
        catch(_:Exception){failed=true}
        loading=false
    }
    var saving by remember {mutableStateOf<File?>(null)}
    val saveMime = if (isSvgAttachment(attachment.mime, attachment.name)) "image/svg+xml"
        else attachmentMimeType(attachment.mime).ifEmpty { "application/octet-stream" }
    val save=rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument(saveMime)) { uri ->
        vm.externalActivity=false;updatePip()
        val source=saving;saving=null
        if(uri!=null&&source!=null)scope.launch {
            val success=runCatching{withContext(Dispatchers.IO){requireNotNull(context.contentResolver.openOutputStream(uri)).use{destination->source.inputStream().use{it.copyTo(destination)}}}}.isSuccess
            Toast.makeText(context,if(success)R.string.attachment_saved else R.string.attachment_save_failed,Toast.LENGTH_SHORT).show()
        }
    }
    Dialog(onDismissRequest=close,properties=DialogProperties(usePlatformDefaultWidth=false)) {
        Surface(color=KiteColors.Background,modifier=Modifier.fillMaxSize()) {
            Column(Modifier.fillMaxSize().safeDrawingPadding()) {
                Row(Modifier.fillMaxWidth(),verticalAlignment=Alignment.CenterVertically) {
                    Text(attachment.name,Modifier.weight(1f).padding(start=16.dp),maxLines=2,overflow=TextOverflow.Ellipsis)
                    TextButton(onClick={saving=local;vm.externalActivity=true;updatePip();runCatching{save.launch(attachment.name)}.onFailure{saving=null;vm.externalActivity=false;updatePip()}},enabled=local!=null){Text(stringResource(R.string.attachment_save))}
                    TextButton(onClick=close){Text(stringResource(R.string.dismiss))}
                }
                Box(Modifier.weight(1f).fillMaxWidth().clipToBounds(),contentAlignment=Alignment.Center) {
                    when {
                        failed -> Column(horizontalAlignment=Alignment.CenterHorizontally) {
                            Text(stringResource(R.string.attachment_preview_failed),color=MaterialTheme.colorScheme.error)
                            TextButton(onClick={attempt++}){Text(stringResource(R.string.retry))}
                        }
                        loading -> CircularProgressIndicator()
                        kind==AttachmentPreviewKind.Image && image!=null -> PreviewImage(requireNotNull(image), attachment)
                        kind==AttachmentPreviewKind.Audio -> PreviewAudio(requireNotNull(local))
                        kind==AttachmentPreviewKind.Video -> PreviewVideo(requireNotNull(local))
                        kind==AttachmentPreviewKind.Text -> {
                            val chunks=remember(text){literalChunks(text.orEmpty())}
                            Column(Modifier.fillMaxSize().padding(horizontal=12.dp)) {
                                if(truncated)Text(stringResource(R.string.attachment_text_truncated),fontSize=12.sp,color=KiteColors.Warning)
                                SelectionContainer { LazyColumn(Modifier.fillMaxSize()) { itemsIndexed(chunks,key={index,_->index}) {_,chunk->Text(chunk,fontFamily=FontFamily.Monospace,fontSize=14.sp)} } }
                            }
                        }
                        else -> Text(stringResource(R.string.attachment_preview_unsupported),Modifier.padding(20.dp),color=KiteColors.Muted)
                    }
                }
            }
        }
    }
}

@Composable
private fun PreviewImage(image: AttachmentImage, attachment: AttachmentInfo) {
    var scale by remember(image){mutableFloatStateOf(1f)}
    var offset by remember(image){mutableStateOf(Offset.Zero)}
    val transform=rememberTransformableState { zoom,pan,_->scale=(scale*zoom).coerceIn(1f,8f);offset=if(scale==1f)Offset.Zero else offset+pan}
    val modifier = Modifier.fillMaxSize().transformable(transform).graphicsLayer {
        scaleX = scale; scaleY = scale; translationX = offset.x; translationY = offset.y
    }
    when (image) {
        is AttachmentImage.Still -> {
            val bitmap = image.bitmap.asImageBitmap()
            if (isSvgAttachment(attachment.mime, attachment.name)) {
                BoxWithConstraints(modifier, contentAlignment = Alignment.Center) {
                    val aspect = bitmap.width.toFloat() / bitmap.height
                    val width = minOf(maxWidth, maxHeight * aspect)
                    Image(bitmap, attachment.name, contentScale = ContentScale.Fit,
                        modifier = Modifier.width(width).aspectRatio(aspect).background(Color.White))
                }
            } else {
                Image(bitmap, attachment.name, contentScale = ContentScale.Fit, modifier = modifier)
            }
        }
        is AttachmentImage.Animated -> {
            val lifecycle = LocalLifecycleOwner.current.lifecycle
            AndroidView(
                factory = { ImageView(it).apply { scaleType = ImageView.ScaleType.FIT_CENTER } },
                update = { view ->
                    view.contentDescription = attachment.name
                    if (view.drawable !== image.drawable) view.setImageDrawable(image.drawable)
                },
                modifier = modifier,
            )
            DisposableEffect(image, lifecycle) {
                val animation = image.drawable as Animatable
                val observer = LifecycleEventObserver { _, event ->
                    if (event == Lifecycle.Event.ON_RESUME) animation.start()
                    if (event == Lifecycle.Event.ON_PAUSE) animation.stop()
                }
                lifecycle.addObserver(observer)
                onDispose { lifecycle.removeObserver(observer); animation.stop() }
            }
        }
    }
}

@Composable
private fun PreviewAudio(file: File) {
    val context=LocalContext.current
    val lifecycle=LocalLifecycleOwner.current.lifecycle
    val manager=remember(context){context.getSystemService(Context.AUDIO_SERVICE) as AudioManager}
    var player by remember{mutableStateOf<MediaPlayer?>(null)}
    var ready by remember{mutableStateOf(false)}
    var playing by remember{mutableStateOf(false)}
    var failed by remember{mutableStateOf(false)}
    var duration by remember{mutableIntStateOf(0)}
    var position by remember{mutableIntStateOf(0)}
    var seeking by remember{mutableStateOf(false)}
    var retry by remember{mutableIntStateOf(0)}
    val attributes=remember{AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA).setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build()}
    val focus=remember(manager){AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK).setAudioAttributes(attributes).setOnAudioFocusChangeListener{change->if(change==AudioManager.AUDIOFOCUS_LOSS||change==AudioManager.AUDIOFOCUS_LOSS_TRANSIENT){runCatching{player?.pause()};playing=false}}.build()}
    DisposableEffect(file.path,retry) {
        ready=false;failed=false;playing=false;position=0;duration=0;seeking=false
        val media=MediaPlayer();player=media
        media.setAudioAttributes(attributes)
        media.setOnPreparedListener{duration=it.duration.coerceAtLeast(0);ready=true}
        media.setOnCompletionListener{playing=false;position=duration;manager.abandonAudioFocusRequest(focus)}
        media.setOnErrorListener{_,_,_->failed=true;playing=false;ready=false;manager.abandonAudioFocusRequest(focus);true}
        try{file.inputStream().use { media.setDataSource(it.fd) };media.prepareAsync()}catch(_:Exception){failed=true}
        val observer=LifecycleEventObserver{_,event->if(event==Lifecycle.Event.ON_PAUSE){if(playing)runCatching{media.pause()};playing=false;manager.abandonAudioFocusRequest(focus)}}
        lifecycle.addObserver(observer)
        onDispose{lifecycle.removeObserver(observer);playing=false;player=null;media.release();manager.abandonAudioFocusRequest(focus)}
    }
    LaunchedEffect(playing,player){while(playing){if(!seeking)position=runCatching{player?.currentPosition?:0}.getOrDefault(0);delay(250)}}
    Column(Modifier.fillMaxWidth().padding(24.dp),horizontalAlignment=Alignment.CenterHorizontally,verticalArrangement=Arrangement.spacedBy(16.dp)) {
        if(failed){Text(stringResource(R.string.attachment_audio_failed));TextButton(onClick={retry++}){Text(stringResource(R.string.retry))}}
        else {
            Text(previewTime(position)+" / "+previewTime(duration))
            Slider(value=position.toFloat().coerceIn(0f,duration.toFloat().coerceAtLeast(1f)),onValueChange={seeking=true;position=it.toInt()},onValueChangeFinished={runCatching{player?.seekTo(position)};seeking=false},valueRange=0f..duration.toFloat().coerceAtLeast(1f),enabled=ready)
            Button(onClick={
                val media=player?:return@Button
                if(playing){media.pause();playing=false;manager.abandonAudioFocusRequest(focus)}
                else if(manager.requestAudioFocus(focus)==AudioManager.AUDIOFOCUS_REQUEST_GRANTED){if(duration>0&&position>=duration){media.seekTo(0);position=0};media.start();playing=true}
            },enabled=ready){Text(stringResource(if(playing)R.string.attachment_audio_pause else R.string.attachment_audio_play))}
        }
    }
}

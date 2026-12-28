package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.tween
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.RoundRect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.FilterQuality
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.drawscope.clipPath
import androidx.compose.ui.graphics.drawscope.scale
import androidx.compose.ui.graphics.drawscope.translate
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.lerp as lerpColor
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.findRootCoordinates
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.res.colorResource
import androidx.compose.ui.res.imageResource
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.util.lerp
import androidx.lifecycle.compose.LifecycleEventEffect
import androidx.lifecycle.Lifecycle
import com.rankchord.nuwa.nativeapp.R
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import kotlin.math.PI
import kotlin.math.roundToInt
import kotlin.math.sin

/** Coordinates are in the same edge-to-edge root as the launch canvas. */
internal class NuwaLaunch(val returning: Boolean) {
    data class Anchor(val rootSize: IntSize, val bounds: Rect)

    val time = Animatable(-StarIntroMs.toFloat())
    // Preserve the rotation-safe first beat. Only shorten the landing for a returning user.
    val endMs = if (returning) 535 else 720
    val handoff = if (returning) 510f else 644f
    var logo by mutableStateOf<Anchor?>(null)
    var title by mutableStateOf<Anchor?>(null)
    var chatLogo by mutableStateOf<Anchor?>(null)
    private fun anchor(place: (Anchor) -> Unit) = Modifier
        .onGloballyPositioned { place(Anchor(it.findRootCoordinates().size, it.boundsInRoot())) }
        .graphicsLayer { alpha = if (time.value < handoff) 0f else 1f }

    val logoAnchor = anchor { logo = it }
    val titleAnchor = anchor { title = it }
    val chatLogoAnchor = anchor { chatLogo = it }
    // The moving silhouette occupies the greeting's line in the first part of the shrink.
    // Keep the text measured so hiding it cannot move the target itself.
    val greetingReveal = Modifier.graphicsLayer { alpha = time.value.ease(handoff - 156f, handoff) }
}

// Keep the first beat symmetric while a portrait launcher hands off to auto-rotation.
private const val StarIntroMs = 445

private fun Float.part(start: Float, end: Float) = ((this - start) / (end - start)).coerceIn(0f, 1f)
private fun Float.ease(start: Float, end: Float): Float {
    val x = part(start, end)
    return x * x * (3 - 2 * x)
}
private fun Float.glide(start: Float, end: Float): Float {
    val x = part(start, end)
    val a = 1 - x
    return 1 - a * a * a * (1 + 3 * x)
}

@Composable
internal fun NuwaSignInReveal(onFinish: () -> Unit) {
    // Auth forms can contain credentials. Drop them immediately, then uncover the chat once.
    val cover = remember { Animatable(.70f) }
    val background = LocalNuwaPalette.current.bgBase
    LaunchedEffect(Unit) {
        cover.animateTo(0f, tween(165))
        onFinish()
    }
    Canvas(Modifier.fillMaxSize()) { drawRect(background, alpha = cover.value) }
}

@Composable
internal fun NuwaLaunchOverlay(launch: NuwaLaunch, onboarding: Boolean, onFinish: () -> Unit) {
    val palette = LocalNuwaPalette.current
    val firstFrame = painterResource(R.drawable.nuwa_launch_star)
    val tile = if (onboarding) ImageBitmap.imageResource(R.drawable.nuwa_logo) else null
    val profile = if (onboarding) ImageBitmap.imageResource(R.drawable.nuwa_launch_blue) else null
    val windowColor = colorResource(R.color.nuwa_launch_background)
    val destinationColor = if (onboarding) palette.bgBase else palette.chatBackground
    val wordmark = painterResource(
        if (palette.isDark) R.drawable.nuwa_wordmark_lumen_dark else R.drawable.nuwa_wordmark_lumen,
    )
    val mask = remember { Path() }
    val iris = remember { Path() }
    val sparkle = remember {
        Path().apply {
            moveTo(0f, -16f)
            cubicTo(1f, -2f, 2f, -1f, 12f, 0f)
            cubicTo(2f, 1f, 1f, 2f, 0f, 16f)
            cubicTo(-1f, 2f, -2f, 1f, -12f, 0f)
            cubicTo(-2f, -1f, -1f, -2f, 0f, -16f)
            close()
        }
    }
    val glow = remember { Brush.radialGradient(
        listOf(Color(0xB0459AFF), Color(0x00459AFF)), Offset.Zero, 30f
    ) }
    LifecycleEventEffect(Lifecycle.Event.ON_PAUSE) { onFinish() }
    LaunchedEffect(launch) {
        launch.time.animateTo(launch.endMs.toFloat(), tween(launch.endMs + StarIntroMs, easing = LinearEasing))
        onFinish()
    }
    Canvas(Modifier.fillMaxSize().pointerInput(launch) { detectTapGestures { onFinish() } }) {
        val t = launch.time.value
        // A resize can reach this canvas before both landing positions are updated.
        val viewport = IntSize(size.width.roundToInt(), size.height.roundToInt())
        // A chat can be composed briefly before the initial catalogue resolves to login.
        // Never combine the two screens' anchors, even when they have the same root size.
        val logo = if (onboarding) launch.logo else launch.chatLogo
        val target = logo?.takeIf { it.rootSize == viewport && !it.bounds.isEmpty }?.bounds
        val label = launch.title?.takeIf { onboarding && it.rootSize == viewport }?.bounds
        val dock = target != null && (!onboarding || label != null)
        val move = if (dock) t.glide(if (launch.returning) 132f else 235f, launch.handoff) else 0f
        val reveal = if (onboarding) t.glide(186f, 540f) else 0f
        val enter = t.glide(if (launch.returning) 253f else 325f, launch.endMs.toFloat())
        // Android chooses the first frame using the system theme. If the user
        // selected a different app theme, blend once before the wordmark appears.
        val background = lerpColor(windowColor, destinationColor, t.ease(-StarIntroMs.toFloat(), -100f))
        drawRect(background, alpha = 1f - enter)
        if (t >= launch.handoff) return@Canvas
        val opacity = t.ease(-100f, 50f) * (if (dock) 1f else 1f - t.ease(launch.handoff - 240f, launch.handoff))
        val landscape = size.width > size.height
        val startY = center.y - minOf((if (landscape) 36.dp else 48.dp).toPx(), size.height * .13f)
        val x = lerp(center.x, target?.center?.x ?: center.x, move)
        val y = lerp(startY, target?.center?.y ?: startY, move)
        val initialSide = minOf((if (landscape) 114.dp else 142.dp).toPx(),
            size.width * .48f, size.height * .39f)
        val side = lerp(initialSide * (1f + .026f * t.ease(0f, 280f)), target?.width ?: 72.dp.toPx(), move)
        val square = Rect(Offset(x, y), side / 2)
        val offset = IntOffset(square.left.roundToInt(), square.top.roundToInt())
        val pixels = IntSize(side.roundToInt(), side.roundToInt())
        // The star is a cutout in the master SVG, whose artboard is 1328 units wide.
        val star = Offset(x + side * 104 / 1328f, y - side * 307 / 1328f)
        if (reveal < 1f && opacity > 0f) {
            if (profile != null) {
                val wash = Brush.radialGradient(listOf(Color(0x1FA5DAFF), Color(0x00A5DAFF)),
                    Offset(x, y), initialSide * 1.2f)
                drawRect(wash, alpha = (1f - reveal) * opacity)
                drawImage(profile, dstOffset = offset, dstSize = pixels, alpha = opacity,
                    filterQuality = FilterQuality.Medium)
            } else {
                drawWelcomeProfile(Offset(x, y), side, opacity)
            }
        }
        if (tile != null && reveal > 0f) {
            mask.reset()
            mask.addRoundRect(RoundRect(square, CornerRadius(side / 4)))
            iris.reset()
            iris.addOval(Rect(star, side * 1.1f * reveal))
            clipPath(mask) {
                clipPath(iris) {
                    drawImage(tile, dstOffset = offset, dstSize = pixels, alpha = opacity,
                        filterQuality = FilterQuality.Medium)
                }
            }
        }
        // The system window and the first app frame have the same centered star.
        // Only introduce directional artwork once the app owns the surface.
        if (t < 65f) {
            val bloom = t.ease(-StarIntroMs.toFloat(), -155f)
            val travel = t.ease(-155f, 65f)
            val point = center + (star - center) * travel
            val extent = firstFrame.intrinsicSize
            translate(point.x - extent.width / 2, point.y - extent.height / 2) {
                scale(1f + .18f * bloom - .74f * travel, Offset(extent.width / 2, extent.height / 2)) {
                    with(firstFrame) { draw(extent, 1f - t.ease(-50f, 65f)) }
                }
            }
        }
        if (t > 0f && t < 295f) {
            val wave = sin(PI.toFloat() * t / 295f)
            translate(star.x, star.y) {
                scale(side / 145 * wave * wave, Offset.Zero) {
                    drawCircle(glow, radius = 30f, center = Offset.Zero)
                    drawPath(sparkle, Color(0xFF459AFF))
                }
            }
        }
        // Use the same vector and measured bounds as the destination, including pixel rounding.
        val startWidth = minOf((if (landscape) 72.dp else 81.dp).toPx(), initialSide * .64f)
        val startHeight = startWidth * wordmark.intrinsicSize.height / wordmark.intrinsicSize.width
        if (!onboarding) {
            // The welcome page has a greeting, not a second wordmark. Retire the type
            // before revealing that line, while the silhouette keeps moving.
            val dismiss = t.ease(100f, 274f)
            if (dismiss < 1f && opacity > 0f) {
                val k = 1f - .08f * dismiss
                val extent = Size(startWidth * k, startHeight * k)
                val wordY = startY + initialSide * .725f - 6.dp.toPx() * dismiss
                translate(x - extent.width / 2, wordY - extent.height / 2) {
                    with(wordmark) { draw(extent, opacity * (1f - dismiss)) }
                }
            }
            return@Canvas
        }
        val wordSize = Size(
            lerp(startWidth, label?.width ?: startWidth, move),
            lerp(startHeight, label?.height ?: startHeight, move),
        )
        val wordX = lerp(center.x, label?.center?.x ?: center.x, move)
        val wordY = lerp(startY + initialSide * .725f, label?.center?.y ?: startY, move)
        translate(wordX - wordSize.width / 2, wordY - wordSize.height / 2) {
            with(wordmark) { draw(wordSize, opacity) }
        }
    }
}

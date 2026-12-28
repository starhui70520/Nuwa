package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.width
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.PathFillType
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.scale
import androidx.compose.ui.graphics.drawscope.translate
import androidx.compose.ui.graphics.vector.PathParser
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.unit.Dp
import com.rankchord.nuwa.nativeapp.R
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette

// Nuwa.svg, viewBox="-40 -36 1328 1328". The cutouts reveal the actual chat background.
private const val ProfileOutline =
    "M231 453 C250 369 351 267 409 217 C513 127 612 97 703 97 C803 97 897 134 946 196 C1030 235 1169 397 " +
    "1127 552 C1124 498 1105 450 1073 412 C1095 502 1076 584 1026 642 C1039 589 1029 554 1010 518 C999 " +
    "559 962 602 1031 689 C1040 700 1017 711 1000 717 C980 724 979 733 977 749 C976 758 967 762 946 770 " +
    "C955 782 952 787 942 794 C919 811 918 829 910 849 C903 867 892 870 865 859 C838 848 817 837 800 832 " +
    "C777 825 769 835 763 862 C755 898 737 929 730 953 C721 984 726 1010 757 1020 C797 1033 918 997 1004 " +
    "920 C888 1115 641 1223 408 1101 C222 1004 186 855 313 771 C198 806 131 877 161 954 C104 886 106 796 " +
    "153 740 C258 605 484 709 607 473 C554 536 448 578 344 595 C247 611 180 633 134 703 C153 650 215 604 " +
    "271 570 C196 581 119 542 77 487 C185 547 305 467 379 360 C394 338 405 317 419 302 C344 332 261 387 " +
    "231 453Z " +
    "M728 230 C736 292 758 313 823 321 C759 327 736 350 728 412 C720 350 698 327 634 321 C698 313 720 292 " +
    "728 230Z " +
    "M782 540 C836 490 878 415 899 346 C915 396 947 463 978 518 C948 488 918 447 900 408 C875 460 830 514 " +
    "782 540Z " +
    "M833 529 C867 556 911 578 938 580 L962 546 L945 585 Q942 592 962 609 C903 603 861 574 833 529Z " +
    "M774 430 C716 546 726 680 807 788 C744 742 703 656 697 590 Q677 622 669 672 C665 605 711 514 774 " +
    "430Z " +
    "M623 694 C516 817 376 825 363 887 C346 960 541 1074 717 1046 C635 1041 552 1008 502 973 C467 948 468 " +
    "930 495 895 C551 822 595 749 623 694Z"

private val profileShape = PathParser().parsePathString(ProfileOutline).toPath().apply {
    fillType = PathFillType.EvenOdd
}
private val profileCenter = Offset(624f, 628f)
private const val GlowRadius = 1328f * 1.08f
private val profileWash = Brush.radialGradient(
    listOf(Color(0x1FA5DAFF), Color(0x00A5DAFF)), profileCenter, GlowRadius,
)
private val profileBlue = Brush.linearGradient(
    0f to Color(0xFF85CEFF),
    .55f to Color(0xFF51A6F8),
    1f to Color(0xFF438AF1),
    start = Offset(160f, 140f),
    end = Offset(800f, 1090f),
)

/** Render the same vector at every launch size and at its final chat position. */
internal fun DrawScope.drawWelcomeProfile(origin: Offset, side: Float, opacity: Float = 1f) {
    if (size.isEmpty() || side <= 0f || opacity <= 0f) return
    translate(origin.x, origin.y) {
        scale(side / 1328f, Offset.Zero) {
            translate(-profileCenter.x, -profileCenter.y) {
                drawCircle(profileWash, GlowRadius, profileCenter, opacity)
                drawPath(profileShape, profileBlue, opacity)
            }
        }
    }
}

@Composable
internal fun LumenWordmark(width: Dp, modifier: Modifier = Modifier) {
    // The app can override the system theme. Keep the two approved colours intact.
    val dark = LocalNuwaPalette.current.isDark
    val artwork = painterResource(
        if (dark) R.drawable.nuwa_wordmark_lumen_dark else R.drawable.nuwa_wordmark_lumen
    )
    Image(
        painter = artwork,
        contentDescription = "Nuwa",
        contentScale = ContentScale.FillBounds,
        modifier = modifier.width(width).aspectRatio(artwork.intrinsicSize.width / artwork.intrinsicSize.height),
    )
}

package com.bluebubbles.messaging

import android.app.Activity
import android.view.Gravity
import android.view.ViewGroup
import android.widget.FrameLayout
import android.widget.ImageView
import androidx.core.content.ContextCompat

/** Matches Android's static launch logo until usable content has painted. */
class Opening(private val activity: Activity, private val onGone: () -> Unit) {
    private val view = FrameLayout(activity).apply {
        setBackgroundColor(ContextCompat.getColor(activity, R.color.opening_launch))
        isClickable = true
        val logoSize = (288 * resources.displayMetrics.density).toInt()
        addView(ImageView(activity).apply {
            setImageResource(R.drawable.ic_launcher_monochrome)
            scaleType = ImageView.ScaleType.FIT_CENTER
        }, FrameLayout.LayoutParams(logoSize, logoSize, Gravity.CENTER))
    }
    private var gone = false

    fun show() {
        (activity.window.decorView as ViewGroup).addView(
            view, ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
    }

    /** MainActivity acknowledges dismissal only after the cover is removed. */
    fun dispose() {
        if (gone) return
        gone = true
        (view.parent as? ViewGroup)?.removeView(view)
        onGone()
    }
}

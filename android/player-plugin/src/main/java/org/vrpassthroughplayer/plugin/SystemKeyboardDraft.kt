package org.vrpassthroughplayer.plugin

import android.app.Activity
import android.text.Editable
import android.text.TextWatcher
import android.view.View
import android.view.ViewGroup
import java.util.concurrent.atomic.AtomicInteger
import org.godotengine.godot.input.GodotEditText
import org.json.JSONObject

/** The Android field owns both the text and its caret. Godot's replayed key events do not. */
internal class SystemKeyboardDraft(private val activity: () -> Activity?) {
    private data class Draft(val id: Int, val text: String, val state: String)

    private val ids = AtomicInteger()
    private var draft: Draft? = null
    private var attached: GodotEditText? = null // Android UI thread only.
    private var watcher: TextWatcher? = null

    @Synchronized
    fun open(text: String, limit: Int, url: Boolean): Int {
        val host = activity() ?: return 0
        if (limit !in 1..2048 || text.length > limit) return 0
        val id = ids.incrementAndGet()
        draft = Draft(id, text, "opening")
        host.runOnUiThread {
            synchronized(this) {
                if (draft?.id != id) return@runOnUiThread
                detach()
                val edit = find(host.window.decorView)
                if (edit == null) {
                    draft = Draft(id, text, "unavailable")
                    return@runOnUiThread
                }
                val listener =
                    object : TextWatcher {
                        override fun beforeTextChanged(
                            s: CharSequence?,
                            start: Int,
                            count: Int,
                            after: Int,
                        ) = Unit

                        override fun onTextChanged(
                            s: CharSequence?,
                            start: Int,
                            before: Int,
                            count: Int,
                        ) {
                            synchronized(this@SystemKeyboardDraft) {
                                if (draft?.id == id)
                                    draft = Draft(id, s?.toString().orEmpty(), "ready")
                            }
                        }

                        override fun afterTextChanged(s: Editable?) = Unit
                    }
                attached = edit
                watcher = listener
                edit.addTextChangedListener(listener)
                val type =
                    if (url) GodotEditText.VirtualKeyboardType.KEYBOARD_TYPE_URL
                    else GodotEditText.VirtualKeyboardType.KEYBOARD_TYPE_DEFAULT
                edit.showKeyboard(text, type, limit, text.length, text.length)
                if (draft?.state == "opening") draft = Draft(id, text, "ready")
            }
        }
        return id
    }

    @Synchronized
    fun read(id: Int): String {
        val current = draft?.takeIf { it.id == id } ?: return "{}"
        return JSONObject().put("state", current.state).put("text", current.text).toString()
    }

    @Synchronized
    fun close(id: Int = 0) {
        val previous = draft ?: return
        if (id != 0 && previous.id != id) return
        draft = null
        activity()?.runOnUiThread {
            synchronized(this) {
                if (draft == null) detach()
            }
        }
    }

    private fun detach() {
        val edit = attached ?: return
        watcher?.let(edit::removeTextChangedListener)
        edit.hideKeyboard()
        watcher = null
        attached = null
    }

    private fun find(view: View): GodotEditText? {
        if (view is GodotEditText) return view
        if (view is ViewGroup)
            for (index in 0 until view.childCount) find(view.getChildAt(index))?.let {
                return it
            }
        return null
    }
}

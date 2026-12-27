package org.vrpassthroughplayer.plugin

import android.app.Activity
import android.hardware.input.InputManager
import android.os.Handler
import android.os.Looper
import android.view.InputDevice
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.Window
import org.json.JSONArray
import org.json.JSONObject

/** Observe before Godot dispatch. Do not consume keys, log typed text or retain device names. */
internal class ExternalInputProbe
private constructor(
    private val window: Window,
    private val inner: Window.Callback,
    private val input: InputManager?,
    private val emit: (String) -> Unit,
) : Window.Callback by inner, InputManager.InputDeviceListener {
    private val axes = HashMap<String, Int>()
    private val analog = HashMap<String, Int>()
    private val hovered = HashMap<Int, Long>()
    private val positions = HashMap<Int, Pair<Float, Float>>()

    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        if (event.repeatCount == 0 && event.action in KeyEvent.ACTION_DOWN..KeyEvent.ACTION_UP)
            runCatching { emit(key(event).toString()) }
        return inner.dispatchKeyEvent(event)
    }

    override fun dispatchGenericMotionEvent(event: MotionEvent): Boolean {
        runCatching { motion(event) }
        return inner.dispatchGenericMotionEvent(event)
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        if (!hasFocus) {
            positions.clear()
            axes.clear()
            analog.clear()
            emit("""{"kind":"reset","layer":"android"}""")
        }
        inner.onWindowFocusChanged(hasFocus)
    }

    override fun dispatchTouchEvent(event: MotionEvent): Boolean {
        if (event.mouseSource()) runCatching { mouse(event) }
        return inner.dispatchTouchEvent(event)
    }

    private fun MotionEvent.mouseSource() =
        isFromSource(InputDevice.SOURCE_MOUSE) || isFromSource(InputDevice.SOURCE_MOUSE_RELATIVE)

    private fun note(id: Int, action: String) {
        val pad = input?.getInputDevice(id) ?: return
        runCatching { emit(device(pad, action).toString()) }
    }

    override fun onInputDeviceAdded(deviceId: Int) = note(deviceId, "added")

    override fun onInputDeviceChanged(deviceId: Int) = note(deviceId, "changed")

    override fun onInputDeviceRemoved(deviceId: Int) {
        positions.remove(deviceId)
        hovered.remove(deviceId)
        axes.keys.removeAll { it.startsWith("$deviceId/") }
        analog.keys.removeAll { it.startsWith("$deviceId/") }
        emit(
            JSONObject()
                .put("kind", "device")
                .put("layer", "android")
                .put("event", "removed")
                .put("device", deviceId)
                .toString()
        )
    }

    fun close() {
        if (window.callback === this) window.callback = inner
        input?.unregisterInputDeviceListener(this)
    }

    private fun key(event: KeyEvent): JSONObject =
        JSONObject()
            .put("kind", "key")
            .put("layer", "android")
            .put("action", if (event.action == KeyEvent.ACTION_DOWN) "down" else "up")
            .put("code", keyCode(KeyEvent.keyCodeToString(event.keyCode), event.isPrintingKey))
            .put("keycode", if (event.isPrintingKey) 0 else event.keyCode)
            .put("scan", if (event.isPrintingKey) 0 else event.scanCode)
            .put("source", sourceNames(event.source))
            .put("device", event.deviceId)
            .put("external", event.device?.isExternal == true)
            .put("canceled", event.isCanceled)
            .put("system", event.isSystem)

    private fun motion(event: MotionEvent) {
        if (event.mouseSource()) return mouse(event)
        if (event.actionMasked != MotionEvent.ACTION_MOVE) return
        if (
            !event.isFromSource(InputDevice.SOURCE_JOYSTICK) &&
                !event.isFromSource(InputDevice.SOURCE_GAMEPAD)
        )
            return
        for (axis in AXES) {
            val id = "${event.deviceId}/$axis"
            val previous = axes[id] ?: 0
            val value = event.getAxisValue(axis).takeIf { it.isFinite() }?.coerceIn(-1f, 1f) ?: 0f
            val state = axisState(previous, value)
            val level = (value * 100).toInt()
            if (state == previous && level == (analog[id] ?: 0)) continue
            analog[id] = level
            axes[id] = state
            emit(
                JSONObject()
                    .put("kind", "axis")
                    .put("layer", "android")
                    .put("axis", MotionEvent.axisToString(axis))
                    .put("state", state)
                    .put("value", value.toDouble())
                    .put("source", sourceNames(event.source))
                    .put("device", event.deviceId)
                    .toString()
            )
        }
    }

    /**
     * Buttons and every move drive the in-app mouse cursor; the evidence record of a move ("mouse")
     * only proves a pointer exists, at most every two seconds.
     */
    private fun mouse(event: MotionEvent) {
        val action =
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> "down"
                MotionEvent.ACTION_UP -> "up"
                MotionEvent.ACTION_CANCEL -> "cancel"
                MotionEvent.ACTION_BUTTON_PRESS -> "button_press"
                MotionEvent.ACTION_BUTTON_RELEASE -> "button_release"
                MotionEvent.ACTION_SCROLL -> "scroll"
                MotionEvent.ACTION_HOVER_MOVE,
                MotionEvent.ACTION_MOVE -> "move"
                else -> return
            }
        if (action == "scroll") {
            val vertical = event.getAxisValue(MotionEvent.AXIS_VSCROLL)
            val horizontal = event.getAxisValue(MotionEvent.AXIS_HSCROLL)
            if (
                vertical.isFinite() && horizontal.isFinite() && (vertical != 0f || horizontal != 0f)
            )
                emit(
                    JSONObject()
                        .put("kind", "mouse_scroll")
                        .put("layer", "android")
                        .put("vertical", vertical.toDouble())
                        .put("horizontal", horizontal.toDouble())
                        .put("device", event.deviceId)
                        .toString()
                )
        }
        if (action == "move") {
            val (dx, dy) = delta(event)
            if (dx != 0f || dy != 0f)
                emit(
                    JSONObject()
                        .put("kind", "mouse_motion")
                        .put("layer", "android")
                        .put("dx", dx.toDouble())
                        .put("dy", dy.toDouble())
                        .put("buttons", event.buttonState)
                        .put("device", event.deviceId)
                        .toString()
                )
            val now = android.os.SystemClock.uptimeMillis()
            if (now - (hovered[event.deviceId] ?: Long.MIN_VALUE / 2) < MOVE_INTERVAL_MS) return
            hovered[event.deviceId] = now
        }
        // A touchpad presented as a mouse may deliver a tap as DOWN/UP with an empty mask.
        val buttons =
            when {
                action == "cancel" -> 0
                action == "down" && event.buttonState == 0 -> MotionEvent.BUTTON_PRIMARY
                else -> event.buttonState
            }
        emit(
            JSONObject()
                .put("kind", "mouse")
                .put("layer", "android")
                .put("action", action)
                .put("buttons", buttons)
                .put("source", sourceNames(event.source))
                .put("device", event.deviceId)
                .toString()
        )
    }

    /**
     * Relative counts of this batched move: they keep coming when the system cursor has hit the
     * window edge. Without them the change in position stands in.
     */
    private fun delta(event: MotionEvent): Pair<Float, Float> {
        var dx = 0f
        var dy = 0f
        for (i in 0 until event.historySize) {
            dx += event.getHistoricalAxisValue(MotionEvent.AXIS_RELATIVE_X, i)
            dy += event.getHistoricalAxisValue(MotionEvent.AXIS_RELATIVE_Y, i)
        }
        dx += event.getAxisValue(MotionEvent.AXIS_RELATIVE_X)
        dy += event.getAxisValue(MotionEvent.AXIS_RELATIVE_Y)
        if (event.isFromSource(InputDevice.SOURCE_MOUSE_RELATIVE) && dx == 0f && dy == 0f) {
            dx = event.x
            dy = event.y
            for (i in 0 until event.historySize) {
                dx += event.getHistoricalX(i)
                dy += event.getHistoricalY(i)
            }
            return relativeOrPosition(dx, dy, null, 0f, 0f)
        }
        val previous = positions.put(event.deviceId, event.x to event.y)
        return relativeOrPosition(dx, dy, previous, event.x, event.y)
    }

    companion object {
        fun relativeOrPosition(
            dx: Float,
            dy: Float,
            previous: Pair<Float, Float>?,
            x: Float,
            y: Float,
        ): Pair<Float, Float> =
            when {
                !dx.isFinite() || !dy.isFinite() -> 0f to 0f
                dx != 0f || dy != 0f -> dx to dy
                previous == null ||
                    !previous.first.isFinite() ||
                    !previous.second.isFinite() ||
                    !x.isFinite() ||
                    !y.isFinite() -> 0f to 0f
                else -> (x - previous.first) to (y - previous.second)
            }

        private val AXES =
            intArrayOf(
                MotionEvent.AXIS_X,
                MotionEvent.AXIS_Y,
                MotionEvent.AXIS_Z,
                MotionEvent.AXIS_RZ,
                MotionEvent.AXIS_RX,
                MotionEvent.AXIS_RY,
                MotionEvent.AXIS_HAT_X,
                MotionEvent.AXIS_HAT_Y,
                MotionEvent.AXIS_LTRIGGER,
                MotionEvent.AXIS_RTRIGGER,
                MotionEvent.AXIS_BRAKE,
                MotionEvent.AXIS_GAS,
            )
        private const val MOVE_INTERVAL_MS = 2000L
        private val SOURCES =
            listOf(
                InputDevice.SOURCE_KEYBOARD to "keyboard",
                InputDevice.SOURCE_DPAD to "dpad",
                InputDevice.SOURCE_GAMEPAD to "gamepad",
                InputDevice.SOURCE_JOYSTICK to "joystick",
                InputDevice.SOURCE_MOUSE to "mouse",
                InputDevice.SOURCE_MOUSE_RELATIVE to "mouse_relative",
                InputDevice.SOURCE_TOUCHSCREEN to "touchscreen",
                InputDevice.SOURCE_TOUCHPAD to "touchpad",
                InputDevice.SOURCE_TRACKBALL to "trackball",
                InputDevice.SOURCE_STYLUS to "stylus",
                InputDevice.SOURCE_ROTARY_ENCODER to "rotary",
            )

        fun sourceNames(source: Int): JSONArray {
            val names = JSONArray()
            for ((mask, name) in SOURCES) if (source and mask == mask) names.put(name)
            return names
        }

        /** Unknown vendor codes stay numeric ("1001"); a printing key could be typed text. */
        fun keyCode(name: String, printing: Boolean): String = if (printing) "printable" else name

        /** Hysteresis keeps a resting stick near the threshold from flooding the log. */
        fun axisState(previous: Int, value: Float): Int =
            when {
                !value.isFinite() -> 0
                value > 0.6f -> 1
                value < -0.6f -> -1
                previous != 0 && value * previous > 0.4f -> previous
                else -> 0
            }

        private fun device(device: InputDevice, event: String): JSONObject {
            val record =
                JSONObject()
                    .put("kind", "device")
                    .put("layer", "android")
                    .put("event", event)
                    .put("device", device.id)
                    .put("source", sourceNames(device.sources))
                    .put("vendor", device.vendorId)
                    .put("product", device.productId)
                    .put("external", device.isExternal)
                    .put("virtual", device.isVirtual)
                    .put(
                        "keyboard",
                        when (device.keyboardType) {
                            InputDevice.KEYBOARD_TYPE_ALPHABETIC -> "alphabetic"
                            InputDevice.KEYBOARD_TYPE_NON_ALPHABETIC -> "non_alphabetic"
                            else -> "none"
                        },
                    )
            return record
        }

        // All callback installation and removal happens on the Activity thread.
        fun install(activity: Activity, emit: (String) -> Unit): ExternalInputProbe? {
            val window = activity.window ?: return null
            val inner = window.callback ?: return null
            val input = activity.getSystemService(InputManager::class.java)
            val probe = ExternalInputProbe(window, inner, input, emit)
            window.callback = probe
            input?.registerInputDeviceListener(probe, Handler(Looper.getMainLooper()))
            input?.inputDeviceIds?.forEach { probe.note(it, "present") }
            return probe
        }
    }
}

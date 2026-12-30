package io.github.ccch1mneyyy.dsh_app.phone

import java.util.concurrent.ConcurrentHashMap

/**
 * The selected conversation's DSH permission preset, as the app's Dart side reports it.
 * `danger-full-access` (完全权限) lets the Android Shell run ordinary commands without a
 * confirmation card; risky commands and the dangerous-rule block still apply.
 */
object PhoneSessionPermissions {
    private val presets = ConcurrentHashMap<String, String>()

    fun set(sessionId: String, preset: String?) {
        if (preset == null) presets.remove(sessionId) else presets[sessionId] = preset
    }

    fun get(sessionId: String?): String? = sessionId?.let { presets[it] }
}

package com.agvoice.android.ui

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.view.inputmethod.InputMethodManager
import androidx.core.content.ContextCompat
import com.agvoice.android.service.AGVoiceAccessibilityService

data class PermissionStatus(
    val hasMic: Boolean,
    val hasOverlay: Boolean,
    val hasAccessibility: Boolean,
    val isVoiceKeyboardEnabled: Boolean,
    val hasNotification: Boolean
)

object PermissionUtils {
    fun checkStatus(context: Context): PermissionStatus {
        val hasMic = ContextCompat.checkSelfPermission(
            context,
            Manifest.permission.RECORD_AUDIO
        ) == PackageManager.PERMISSION_GRANTED

        val hasOverlay = Settings.canDrawOverlays(context)

        val hasAccessibility = AGVoiceAccessibilityService.isConnected.value ||
            isAccessibilityEnabledInSettings(context)

        val isVoiceKeyboardEnabled = isImeEnabled(context)

        val hasNotification = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            ContextCompat.checkSelfPermission(
                context,
                Manifest.permission.POST_NOTIFICATIONS
            ) == PackageManager.PERMISSION_GRANTED
        } else {
            true
        }

        return PermissionStatus(
            hasMic = hasMic,
            hasOverlay = hasOverlay,
            hasAccessibility = hasAccessibility,
            isVoiceKeyboardEnabled = isVoiceKeyboardEnabled,
            hasNotification = hasNotification
        )
    }

    private fun isAccessibilityEnabledInSettings(context: Context): Boolean {
        val enabled = Settings.Secure.getString(
            context.contentResolver,
            Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES
        ).orEmpty()
        val expectedFull = "${context.packageName}/${AGVoiceAccessibilityService::class.java.name}"
        val expectedShort = "${context.packageName}/.service.AGVoiceAccessibilityService"
        return enabled.split(':').any {
            it.equals(expectedFull, ignoreCase = true) || it.equals(expectedShort, ignoreCase = true)
        }
    }

    private fun isImeEnabled(context: Context): Boolean {
        val imm = context.getSystemService(Context.INPUT_METHOD_SERVICE) as? InputMethodManager
            ?: return false
        return imm.enabledInputMethodList.any { it.packageName == context.packageName }
    }

    fun openOverlaySettings(context: Context) {
        val intent = Intent(
            Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
            Uri.parse("package:${context.packageName}")
        ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        context.startActivity(intent)
    }

    fun openAccessibilitySettings(context: Context) {
        val intent = Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        context.startActivity(intent)
    }

    fun openAppDetailsSettings(context: Context) {
        val intent = Intent(
            Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
            Uri.parse("package:${context.packageName}")
        ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        context.startActivity(intent)
    }

    fun openInputMethodSettings(context: Context) {
        val intent = Intent(Settings.ACTION_INPUT_METHOD_SETTINGS)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        context.startActivity(intent)
    }

    fun showInputMethodPicker(context: Context) {
        val imm = context.getSystemService(Context.INPUT_METHOD_SERVICE) as? InputMethodManager
        imm?.showInputMethodPicker()
    }
}

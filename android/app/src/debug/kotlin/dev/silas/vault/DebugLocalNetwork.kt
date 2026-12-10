// SPDX-License-Identifier: MIT
package dev.silas.vault

import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner

/**
 * Debug builds only (src/release has a stub that declares and does nothing): on
 * Android 17+ the app asks for ACCESS_LOCAL_NETWORK once when the vault list first
 * shows, and while it is denied the list shows a notice, so a LAN relay or replica
 * that then times out has a visible cause. Nothing is stored: the system keeps the
 * permission, the app keeps no record of it.
 */
object DebugLocalNetwork {
    @Volatile
    private var askedThisProcess = false

    @Composable
    fun Notice() {
        val context = LocalContext.current
        fun current() = LocalNetworkPermission.state(
            Build.VERSION.SDK_INT,
            context.checkSelfPermission(LocalNetworkPermission.NAME) == PackageManager.PERMISSION_GRANTED,
        )
        var state by remember { mutableStateOf(current()) }
        val request = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { state = current() }

        // Back from the system settings (or the dialog): re-read the permission.
        val owner = LocalLifecycleOwner.current
        DisposableEffect(owner) {
            val observer = LifecycleEventObserver { _, event -> if (event == Lifecycle.Event.ON_RESUME) state = current() }
            owner.lifecycle.addObserver(observer)
            onDispose { owner.lifecycle.removeObserver(observer) }
        }
        LaunchedEffect(Unit) {
            if (LocalNetworkPermission.shouldAskAtStart(state, askedThisProcess)) {
                askedThisProcess = true
                request.launch(LocalNetworkPermission.NAME)
            }
        }

        if (state != LocalNetworkPermission.State.Denied) return
        Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Text(LocalNetworkPermission.DENIED_TITLE, style = MaterialTheme.typography.titleSmall, color = MaterialTheme.colorScheme.error)
            Text(LocalNetworkPermission.DENIED_BODY, style = MaterialTheme.typography.bodySmall)
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                OutlinedButton(onClick = { request.launch(LocalNetworkPermission.NAME) }) { Text("Ask again") }
                OutlinedButton(onClick = {
                    context.startActivity(
                        Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", context.packageName, null))
                            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                    )
                }) { Text("Open settings") }
            }
        }
    }
}

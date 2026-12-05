// SPDX-License-Identifier: MIT
package dev.silas.vault

/**
 * Debug builds only: the Android 17 local network permission. Pure decisions
 * here; the request and the notice are in [DebugLocalNetwork].
 */
internal object LocalNetworkPermission {
    /** A string, not Manifest.permission: the constant needs the API 37 platform. */
    const val NAME = "android.permission.ACCESS_LOCAL_NETWORK"

    /** Android 17: local network protection is enforced for apps that target 37 (the app does). */
    const val FIRST_ENFORCED_SDK = 37

    /** The notice's title; check-apks.sh looks for it in the dex files (debug: present, release: absent). */
    const val DENIED_TITLE = "Local network access is off"

    const val DENIED_BODY =
        "A relay or replica on a LAN address (192.168.x.x, 10.x.x.x, .local) will not connect, " +
            "it only times out. Allow Nearby devices for this app in Settings."

    enum class State { NotNeeded, Granted, Denied }

    fun state(sdkInt: Int, granted: Boolean): State = when {
        sdkInt < FIRST_ENFORCED_SDK -> State.NotNeeded
        granted -> State.Granted
        else -> State.Denied
    }

    /** Ask once per process at start; a denied state is shown, never re-prompted in a loop. */
    fun shouldAskAtStart(state: State, alreadyAsked: Boolean): Boolean = state == State.Denied && !alreadyAsked
}

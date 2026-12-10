// SPDX-License-Identifier: MIT
package dev.silas.vault

import dev.silas.vault.LocalNetworkPermission.State
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class LocalNetworkPermissionTest {
    @Test
    fun beforeAndroid17NothingIsNeeded() {
        assertEquals(State.NotNeeded, LocalNetworkPermission.state(36, granted = false))
        assertEquals(State.NotNeeded, LocalNetworkPermission.state(30, granted = false))
    }

    @Test
    fun onAndroid17TheGrantDecides() {
        assertEquals(State.Denied, LocalNetworkPermission.state(37, granted = false))
        assertEquals(State.Granted, LocalNetworkPermission.state(37, granted = true))
        assertEquals(State.Denied, LocalNetworkPermission.state(40, granted = false))
    }

    @Test
    fun asksOnlyOnceAndOnlyWhenDenied() {
        assertTrue(LocalNetworkPermission.shouldAskAtStart(State.Denied, alreadyAsked = false))
        assertFalse(LocalNetworkPermission.shouldAskAtStart(State.Denied, alreadyAsked = true))
        assertFalse(LocalNetworkPermission.shouldAskAtStart(State.Granted, alreadyAsked = false))
        assertFalse(LocalNetworkPermission.shouldAskAtStart(State.NotNeeded, alreadyAsked = false))
    }

    @Test
    fun theDeniedNoticeNamesTheCauseAndTheFix() {
        assertTrue(LocalNetworkPermission.DENIED_BODY.contains("times out"))
        assertTrue(LocalNetworkPermission.DENIED_BODY.contains("Settings"))
    }

    // CI's apk-assertions.sh greps the debug dex for this exact title (and the release dex must lack it).
    @Test
    fun theDeniedTitleIsTheMarkerCiChecksFor() {
        assertEquals("Local network access is off", LocalNetworkPermission.DENIED_TITLE)
    }
}

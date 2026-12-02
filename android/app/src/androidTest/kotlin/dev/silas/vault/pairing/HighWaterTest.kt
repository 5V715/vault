// SPDX-License-Identifier: MIT
package dev.silas.vault.pairing

import androidx.test.ext.junit.runners.AndroidJUnit4
import dev.silas.vault.storage.VaultStorage
import dev.silas.vault.vault.VaultManager
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.BeforeClass
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.vault_ffi.FfiException
import uniffi.vault_ffi.HighWaterStore

/**
 * The anti-rollback state on a device (final review I1): every mark a
 * session committed is saved before its vault goes to the next handle, and
 * marks that could not be saved while K_bg was unavailable are saved once the
 * phone is unlocked.
 *
 * The emulator's keyguard can't be driven reliably in CI (and screen off
 * locks every vault by default), so the locked phone is simulated: a
 * stand-in around the sealed store refuses loads and saves as K_bg
 * (`setUnlockedDeviceRequired`) does while the phone is locked, or makes
 * saves slow, as a StrongBox seal can be. The app's unlock handler
 * (ACTION_USER_PRESENT in VaultApp) calls the same
 * [VaultManager.flushPendingStates] this test calls.
 */
@RunWith(AndroidJUnit4::class)
class HighWaterTest {
    private val h = PairingHarness()
    private val gate = Gate()

    /** The K_bg stand-in. */
    class Gate {
        @Volatile
        var delayMs = 0L

        @Volatile
        var down = false

        fun wrap(store: HighWaterStore): HighWaterStore = object : HighWaterStore {
            override fun load(): ByteArray? {
                refuse()
                return store.load()
            }

            override fun save(state: ByteArray) {
                Thread.sleep(delayMs)
                refuse()
                store.save(state)
            }
        }

        private fun refuse() {
            if (down) throw FfiException.Callback("K_bg unavailable (simulated locked phone)")
        }
    }

    companion object {
        @BeforeClass
        @JvmStatic
        fun awake() = keepScreenOn()
    }

    @Before
    fun setUp() = h.open(fresh = true, wrapHighWater = gate::wrap)

    @After
    fun tearDown() = h.close()

    /** The seq saved on disk, as a new process (its own vault-ffi factory) reads it. */
    private fun savedSeq(): Long = VaultManager(VaultStorage(h.context, h.keys), h.keys).use { m ->
        checkNotNull(runBlocking { m.stats(h.dir) }.seq).toLong()
    }

    /** The first moment another handle (a replication run) could open the vault. */
    private fun awaitVaultReleased() = h.awaitTrue("the session's handle released") {
        val lock = h.locks.of(h.dir.id)
        lock.tryLock().also { if (it) lock.unlock() }
    }

    @Test
    fun session_marks_are_saved_before_the_vault_is_released() {
        val before = savedSeq()
        // A slow seal: the last commit's save outlives the session's end.
        gate.delayMs = 1_500
        h.toRunning()
        h.standIn.ok("/put?k=a&v=${enc("committed")}")
        assertTrue(h.standIn.ok("/lock").startsWith("closed"))
        awaitVaultReleased()
        assertTrue("the session's last mark is saved", savedSeq() > before)
    }

    @Test
    fun marks_not_saved_while_kbg_is_unavailable_are_saved_after_unlock() {
        val before = savedSeq()
        h.toRunning()
        // The phone locks; the session goes on ("lock on screen off" is off).
        gate.down = true
        h.standIn.ok("/put?k=a&v=${enc("committed while locked")}")
        assertTrue(h.standIn.ok("/lock").startsWith("closed"))
        h.awaitServiceStopped()
        awaitVaultReleased()
        assertEquals("nothing could be saved while locked", before, savedSeq())
        assertFalse("still refused", runBlocking { h.manager.flushPendingStates() })
        // Unlocked: the kept mark is saved, although its session is over.
        gate.down = false
        assertTrue(runBlocking { h.manager.flushPendingStates() })
        assertTrue("the session's mark is saved", savedSeq() > before)
    }

    @Test
    fun a_running_session_shows_the_vault_size() {
        h.toRunning()
        h.standIn.ok("/put?k=a&v=${enc("some data")}")
        val st = checkNotNull(runBlocking { h.coordinator.runningStats(h.dir.id) })
        assertFalse(st.locked)
        assertNotNull(st.segments)
        assertNotNull(st.storedBytes)
        assertTrue(h.standIn.ok("/lock").startsWith("closed"))
        h.awaitServiceStopped()
        assertNull(runBlocking { h.coordinator.runningStats(h.dir.id) })
    }
}

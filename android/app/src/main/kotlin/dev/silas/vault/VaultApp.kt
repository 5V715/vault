// SPDX-License-Identifier: MIT
package dev.silas.vault

import android.app.Application
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Build
import java.util.concurrent.atomic.AtomicBoolean
import dev.silas.vault.keys.VaultKeys
import dev.silas.vault.pairing.PairingCoordinator
import dev.silas.vault.replication.JobSchedulerJobs
import dev.silas.vault.replication.ReplicationSessionHooks
import dev.silas.vault.replication.Replicator
import dev.silas.vault.settings.SettingsStore
import dev.silas.vault.storage.VaultStorage
import dev.silas.vault.vault.VaultLocks
import dev.silas.vault.vault.VaultManager
import dev.silas.vault.core.LockSettings
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch

/** Process-wide objects: one VaultFactory (one Rust runtime) for the app. */
class VaultApp : Application() {
    val keys: VaultKeys by lazy { VaultKeys(this) }
    val storage: VaultStorage by lazy { VaultStorage(this, keys) }
    val settings: SettingsStore by lazy { SettingsStore(this, keys, storage) }

    /**
     * App-wide lock settings (auto-lock on screen off, idle timeout), sealed.
     * Each pairing applies the idle timeout as it is then ([VaultManager.applyLockSettings]).
     */
    val lockSettings: LockSettings get() = settings.lockSettings()

    /** One handle per container: shared by pairing, replication, re-wrap, compaction and delete. */
    val locks = VaultLocks()

    /** Background replication jobs on JobScheduler (no app-side job database). */
    val jobs: JobSchedulerJobs by lazy { JobSchedulerJobs(this) }

    /** Debug builds may trust one extra CA for the LAN showcase (release: never). */
    private val managerLazy = lazy {
        VaultManager(storage, keys, lockSettings, DebugCa.extraCaPem(this, keys), locks) { jobs.cancelAll(it) }
    }
    val manager: VaultManager by managerLazy

    private val appScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    /**
     * The phone was unlocked: anti-rollback state that could not be saved
     * while it was locked (K_bg needs an unlocked device; sessions go on with
     * the screen off when "lock on screen off" is off) is saved now, also for
     * vaults whose session has ended meanwhile. Nothing to do before the
     * vault-ffi factory exists in this process.
     */
    private val unlocked = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (intent.action != Intent.ACTION_USER_PRESENT || !managerLazy.isInitialized()) return
            appScope.launch { manager.flushPendingStates() }
        }
    }

    override fun onCreate() {
        super.onCreate()
        val filter = IntentFilter(Intent.ACTION_USER_PRESENT)
        if (Build.VERSION.SDK_INT >= 33) {
            registerReceiver(unlocked, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            registerReceiver(unlocked, filter)
        }
    }

    private val defaultPairing: PairingCoordinator by lazy {
        PairingCoordinator(this, manager, storage, { lockSettings }, locks, ReplicationSessionHooks { replicator })
    }

    private val defaultReplicator: Replicator by lazy {
        Replicator(this, storage, manager, settings, locks, jobs) { pairing.holds(it) }
    }

    /** Background replication (debug builds: tests may substitute one, [DebugHooks]). */
    val replicator: Replicator get() = DebugHooks.replicatorOverride ?: defaultReplicator

    /**
     * Pairings and sessions (held while [dev.silas.vault.pairing.SessionService]
     * runs). Debug builds let instrumented tests substitute a coordinator over
     * test keys ([DebugHooks]); in release the override is the constant null.
     */
    val pairing: PairingCoordinator get() = DebugHooks.pairingOverride ?: defaultPairing

    private val swept = AtomicBoolean(false)

    /**
     * Removes leftovers of an interrupted create or restore, once per process
     * and before the first vault list loads (so before any create or restore of
     * this process can be running). Call off the main thread.
     */
    fun sweepOnce() {
        if (swept.compareAndSet(false, true)) storage.sweepIncomplete()
    }
}

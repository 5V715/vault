// SPDX-License-Identifier: MIT
package dev.silas.vault

import dev.silas.vault.pairing.PairingCoordinator
import dev.silas.vault.replication.Replicator

/**
 * Debug builds only (instrumented tests run on debug): hooks the release
 * source set does not have (check-apks.sh asserts their absence there).
 */
object DebugHooks {
    @Volatile
    var pairingOverride: PairingCoordinator? = null

    @Volatile
    var replicatorOverride: Replicator? = null
}

/** Instrumented tests: the replicator the JobScheduler jobs run (null restores the app's own). */
fun VaultApp.replaceReplicatorForTest(replicator: Replicator?) {
    DebugHooks.replicatorOverride = replicator
}

/**
 * Instrumented tests: route the service and the screens to a coordinator
 * built over test keys (null restores the app's own). It changes which keys
 * and vaults are used; it cannot approve anything.
 */
fun VaultApp.replacePairingForTest(coordinator: PairingCoordinator?) {
    DebugHooks.pairingOverride = coordinator
}

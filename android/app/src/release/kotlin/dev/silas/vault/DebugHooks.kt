// SPDX-License-Identifier: MIT
package dev.silas.vault

import dev.silas.vault.pairing.PairingCoordinator
import dev.silas.vault.replication.Replicator

/** Release builds have no test hooks: nothing can replace the app's coordinator. */
object DebugHooks {
    val pairingOverride: PairingCoordinator? get() = null
    val replicatorOverride: Replicator? get() = null
}

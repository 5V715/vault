// SPDX-License-Identifier: MIT
package dev.silas.vault.core

/** After "No vault for this app" and a create: may the same scanned code carry on? */
object ScanToCreate {
    /**
     * Returns [code] when both [code] and [offer] are present and the offer's
     * normalized identity is valid and equals [created] (the user may have
     * edited the fields); otherwise null.
     */
    fun continuation(code: String?, offer: Offer?, created: VaultIdentity): String? {
        if (code == null || offer == null) return null
        val id = VaultIdentity.of(offer.appId, offer.origin) as? Checked.Valid ?: return null
        return code.takeIf { id.value == created }
    }
}

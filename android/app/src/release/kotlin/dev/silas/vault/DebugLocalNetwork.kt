// SPDX-License-Identifier: MIT
package dev.silas.vault

import androidx.compose.runtime.Composable

/**
 * Release builds do not declare or request ACCESS_LOCAL_NETWORK (public hosts only,
 * docs/play-store.md; check-apks.sh asserts the permission list and that the debug
 * code is absent).
 */
object DebugLocalNetwork {
    @Composable
    fun Notice() {
    }
}

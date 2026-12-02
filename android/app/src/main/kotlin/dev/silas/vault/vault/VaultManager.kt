// SPDX-License-Identifier: MIT
package dev.silas.vault.vault

import dev.silas.vault.keys.AuthKeyInvalidatedException
import dev.silas.vault.keys.VaultKeys
import dev.silas.vault.storage.ReplicaConfig
import dev.silas.vault.storage.VaultDir
import dev.silas.vault.storage.VaultStorage
import dev.silas.vault.storage.writeAtomically
import dev.silas.vault.core.Checked
import dev.silas.vault.core.DeleteConfirmation
import dev.silas.vault.core.LockSettings
import dev.silas.vault.core.VaultIdentity
import javax.crypto.Cipher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext
import uniffi.vault_ffi.CreatedVault
import uniffi.vault_ffi.FactoryConfig
import uniffi.vault_ffi.FfiException
import uniffi.vault_ffi.NamedReplica
import uniffi.vault_ffi.ReplicaTarget
import uniffi.vault_ffi.VaultFactory
import uniffi.vault_ffi.VaultHandle
import uniffi.vault_ffi.VaultStats

/**
 * Shows the BiometricPrompt with [cipher] as its CryptoObject and returns the
 * authenticated cipher, or null if the user cancelled or authentication failed.
 */
interface UserPresence {
    suspend fun authenticate(title: String, cipher: Cipher): Cipher?

    /** The same prompt without a key, for confirmations (delete); true if passed. */
    suspend fun confirm(title: String): Boolean
}

/** The user cancelled the BiometricPrompt: nothing was changed or kept. */
class PresenceCancelledException : Exception("cancelled at the unlock prompt")

/** The prompt can't be passed now: [locked] after too many attempts, else no screen lock. */
class PresenceUnavailableException(val locked: Boolean) :
    Exception(if (locked) "too many attempts" else "no screen lock")

/** A vault for this app and origin already exists on the phone. */
class DuplicateVaultException(val identity: VaultIdentity) :
    IllegalStateException("a vault for ${identity.appId} at ${identity.origin} already exists")

/**
 * Creates, restores, re-wraps and unlocks vaults: vault-ffi plus the Keystore
 * keys and sealed files. Every plaintext secret (CRK, manifest key) is wiped as
 * soon as it has been wrapped or handed over.
 */
class VaultManager(
    private val storage: VaultStorage,
    private val keys: VaultKeys,
    lockSettings: LockSettings = LockSettings(),
    extraCaPem: String? = null,
    /** Shared with pairing and replication: one handle per container. */
    val locks: VaultLocks = VaultLocks(),
    /** A vault was deleted (its background jobs go too). */
    private val onDeleted: (vaultId: String) -> Unit = {},
) : AutoCloseable {
    val factory = VaultFactory(
        FactoryConfig(
            extraCaPem = extraCaPem,
            approvalTimeoutSecs = 60uL,
            idleTimeoutSecs = lockSettings.idleTimeoutSecs.toULong(),
        ),
    )

    /**
     * The app-wide idle timeout for sessions from now on: every pairing opens
     * its own handle, so a change applies to the next session at once, while
     * a running session keeps the timeout it started with.
     */
    fun applyLockSettings(s: LockSettings) = factory.setIdleTimeoutSecs(s.idleTimeoutSecs.toULong())

    /**
     * A new vault whose recovery key is being shown and checked. It is not
     * complete (not listed, swept at the next start) until [confirmCreated].
     */
    class Created(val dir: VaultDir, val identity: VaultIdentity, val recoveryKey: String)

    /**
     * Creates a vault for [identity]. Order: K_bg (vault-ffi saves the first
     * high-water mark during create), K_auth and the BiometricPrompt for its
     * cipher, then the container (its CRK wrapped at once: the plaintext CRK
     * never waits for the user) and the manifest key sealed. The identity
     * file, which marks the vault complete, is written by [confirmCreated]
     * once the user has confirmed the recovery key. Any failure or
     * cancellation deletes everything written so far.
     */
    suspend fun create(identity: VaultIdentity, presence: UserPresence): Created = withContext(Dispatchers.IO) {
        if (storage.exists(identity)) throw DuplicateVaultException(identity)
        val dir = storage.newVaultDir()
        try {
            keys.createBackgroundKey(dir.id)
            var created: CreatedVault? = null
            try {
                wrapCrkAfterPrompt(dir, presence) {
                    factory.create(dir.container.path, identity.appId, identity.origin, storage.highWaterStore(dir))
                        .also { created = it }
                        .crk
                }
                val c = checkNotNull(created)
                c.handle.lock()
                storage.writeSealed(dir, VaultDir.KIND_MANIFEST_KEY, c.manifestKey)
                Created(dir, identity, c.recoveryKey)
            } finally {
                created?.let {
                    it.crk.fill(0)
                    it.manifestKey.fill(0)
                    it.handle.close()
                }
            }
        } catch (t: Throwable) {
            discard(dir)
            throw t
        }
    }

    /** The user confirmed the recovery key: the vault becomes complete and listed. */
    suspend fun confirmCreated(created: Created) = withContext(Dispatchers.IO) {
        if (storage.exists(created.identity)) throw DuplicateVaultException(created.identity)
        storage.writeIdentity(created.dir, created.identity)
    }

    /** The user gave up on a new vault before confirming its recovery key. */
    suspend fun discardCreated(created: Created) {
        discard(created.dir)
    }

    /** Deletes a partial vault; never replaces the error that led here. */
    private suspend fun discard(dir: VaultDir) = withContext(NonCancellable + Dispatchers.IO) {
        runCatching { storage.delete(dir) }
    }

    /**
     * Restores a vault from [source] with [recoveryKey]. Cancelling the
     * coroutine aborts vault-ffi's restore (it removes its staging directory)
     * and deletes the vault directory and keys. The container is complete
     * before K_auth is created; K_bg exists from the start because vault-ffi
     * saves the high-water mark during the restore. The CRK is taken from the
     * recovery key only after the BiometricPrompt passed.
     */
    suspend fun restore(source: ReplicaTarget, recoveryKey: String, presence: UserPresence): VaultIdentity = withContext(Dispatchers.IO) {
        val dir = storage.newVaultDir()
        // The replica's stable id: its anti-rollback mark and config entry use it.
        val sourceId = storage.newReplicaId()
        try {
            keys.createBackgroundKey(dir.id)
            val restored = factory.restore(dir.container.path, source, sourceId, recoveryKey, storage.highWaterStore(dir))
            val identity = restored.handle.use { handle ->
                val b = handle.binding()
                val id = (VaultIdentity.of(b.appId, b.origin) as? Checked.Valid)?.value
                    ?: throw IllegalStateException("the restored vault has an invalid binding")
                if (storage.exists(id)) throw DuplicateVaultException(id)
                storage.writeSealed(dir, VaultDir.KIND_MANIFEST_KEY, handle.exportManifestKey())
                // The credentials typed for this restore, kept for background replication.
                storage.writeSealed(dir, VaultDir.KIND_REPLICAS, ReplicaConfig.encode(listOf(NamedReplica(sourceId, source))))
                handle.lock()
                id
            }
            // The CRK from the recovery key, wrapped under a new K_auth.
            wrapCrkAfterPrompt(dir, presence) {
                factory.rewrapWithRecoveryKey(dir.container.path, recoveryKey, storage.highWaterStore(dir))
            }
            storage.writeIdentity(dir, identity)
            identity
        } catch (t: Throwable) {
            discard(dir)
            throw t
        }
    }

    /** Whether [dir]'s K_auth is gone or invalidated: "Re-wrap with recovery key". */
    suspend fun needsRewrap(dir: VaultDir): Boolean = withContext(Dispatchers.IO) {
        // A re-wrap that never finished (process killed at the prompt) left a
        // new K_auth that does not open the old wrapped file.
        dir.rewrapPending.exists() || !keys.isAuthKeyUsable(dir.id)
    }

    /**
     * Re-wrap after K_auth was invalidated: the recovery key opens the local
     * container (against its high-water mark), then a new K_auth (replacing the
     * invalidated one) wraps the CRK. The prompt comes first: the CRK is taken
     * from the recovery key only once it passed (a wrong recovery key is
     * therefore reported after the prompt). If the prompt is cancelled or
     * anything fails, the new K_auth is deleted again, so the vault still
     * shows "Re-wrap" (the wrapped file is replaced only on success).
     */
    suspend fun rewrap(dir: VaultDir, recoveryKey: String, presence: UserPresence) = withContext(Dispatchers.IO) {
        // Under the vault's lock: one handle per container at a time.
        locks.of(dir.id).withLock {
            wrapCrkAfterPrompt(dir, presence) {
                factory.rewrapWithRecoveryKey(dir.container.path, recoveryKey, storage.highWaterStore(dir))
            }
        }
    }

    /**
     * The CRK, after a BiometricPrompt on K_auth. The caller hands it to
     * vault-ffi and wipes it at once. Throws [AuthKeyInvalidatedException] when
     * a re-wrap is needed, [PresenceCancelledException] on cancel.
     */
    suspend fun unwrapCrk(dir: VaultDir, presence: UserPresence): ByteArray {
        // Held outside withContext: if the caller is cancelled after the
        // decryption, withContext throws on the way back and its result
        // would be dropped without being wiped.
        var crk: ByteArray? = null
        try {
            withContext(Dispatchers.IO) {
                val wrapped = dir.wrappedCrk.readBytes()
                val cipher = presence.authenticate(UNLOCK_TITLE, keys.authCipherForUnwrap(dir.id, wrapped))
                    ?: throw PresenceCancelledException()
                crk = keys.unwrapCrk(dir.id, cipher, wrapped)
            }
            return checkNotNull(crk)
        } catch (t: Throwable) {
            crk?.fill(0)
            throw t
        }
    }

    /**
     * Opens [dir] locked. The caller holds the vault's lock and gives the
     * handle back with [closeSaved] before releasing it (or uses [withHandle]).
     */
    suspend fun open(dir: VaultDir): VaultHandle = factory.open(dir.container.path, storage.highWaterStore(dir))

    /**
     * Locks [handle], saves its anti-rollback state and closes it: call it
     * before the vault's lock is released, so the next handle reads every
     * mark this one saw. Returns false if the state could not be saved (K_bg
     * refuses while the phone is locked): vault-ffi keeps it in memory and
     * saves it with the next handle's save or at [flushPendingStates].
     */
    suspend fun closeSaved(handle: VaultHandle): Boolean = withContext(NonCancellable) {
        try {
            handle.lock()
            try {
                handle.flushState()
                true
            } catch (e: FfiException) {
                false
            }
        } finally {
            handle.close()
        }
    }

    /** Opens [dir] locked for [block], then [closeSaved] (also when cancelled). */
    suspend fun <T> withHandle(dir: VaultDir, block: suspend (VaultHandle) -> T): T {
        val handle = open(dir)
        try {
            return block(handle)
        } finally {
            closeSaved(handle)
        }
    }

    /**
     * Saves every vault state whose save failed while the phone was locked
     * (the app calls it when the phone is unlocked). True if nothing is left
     * unsaved.
     */
    suspend fun flushPendingStates(): Boolean = withContext(Dispatchers.IO) {
        try {
            factory.flushPendingStates()
            true
        } catch (e: FfiException) {
            false
        }
    }

    /** Throws [VaultBusyException] while a session or replication holds the vault. */
    suspend fun stats(dir: VaultDir): VaultStats = withVault(dir) { withHandle(dir) { it.stats() } }

    /**
     * "Compact now": after the fingerprint/PIN prompt (the approval's unlock
     * path: a vault that needs a re-wrap shows no prompt), the vault is
     * unlocked only for the compaction, then locked; the CRK is wiped.
     * Refused ([VaultBusyException]) while a session or replication holds it.
     * Returns the new manifest seq.
     */
    suspend fun compactNow(dir: VaultDir, presence: UserPresence): Long = withVault(dir) {
        if (needsRewrap(dir)) throw AuthKeyInvalidatedException()
        val crk = unwrapCrk(dir, presence)
        try {
            withHandle(dir) { it.compactWithCrk(crk) }.toLong()
        } finally {
            crk.fill(0)
        }
    }

    /** Runs [block] holding the vault's lock, or throws [VaultBusyException] at once. */
    private suspend fun <T> withVault(dir: VaultDir, block: suspend () -> T): T {
        val lock = locks.of(dir.id)
        if (!lock.tryLock()) throw VaultBusyException()
        try {
            return block()
        } finally {
            lock.unlock()
        }
    }

    /** Deletes a vault and its keys. Users go through [deleteConfirmed]. */
    suspend fun delete(dir: VaultDir) = withContext(Dispatchers.IO) { storage.delete(dir) }

    enum class DeleteResult { Deleted, AppIdNotTyped, NotConfirmed, Busy }

    /**
     * The vault screen's delete: only with the app id typed exactly, and then
     * only after the screen-lock prompt passes ([presence]). A mistyped app id
     * shows no prompt at all.
     */
    suspend fun deleteConfirmed(dir: VaultDir, identity: VaultIdentity, typedAppId: String, presence: UserPresence): DeleteResult {
        if (!DeleteConfirmation.matches(typedAppId, identity.appId)) return DeleteResult.AppIdNotTyped
        // Never under an open handle (a session, a pairing, a replication run).
        return try {
            withVault(dir) {
                if (!presence.confirm("Delete ${identity.appId}")) return@withVault DeleteResult.NotConfirmed
                delete(dir)
                onDeleted(dir.id)
                DeleteResult.Deleted
            }
        } catch (e: VaultBusyException) {
            DeleteResult.Busy
        }
    }

    /**
     * A new K_auth and the BiometricPrompt for its cipher first; only then
     * [obtainCrk] (vault-ffi hands out the CRK), wrapped and stored at once
     * and wiped. So the plaintext CRK never sits in memory while the prompt
     * waits for the user.
     */
    private suspend fun wrapCrkAfterPrompt(dir: VaultDir, presence: UserPresence, obtainCrk: suspend () -> ByteArray) {
        // Marks "K_auth and crk.wrapped may not match" until the new file is in
        // place, even if the process dies in between (then needsRewrap is true).
        writeAtomically(dir.rewrapPending, ByteArray(0))
        keys.createAuthKey(dir.id)
        try {
            val cipher = presence.authenticate(PROTECT_TITLE, keys.authCipherForWrap(dir.id))
                ?: throw PresenceCancelledException()
            // Wiped on every path, a failed wrap included.
            var crk: ByteArray? = null
            try {
                crk = obtainCrk()
                writeAtomically(dir.wrappedCrk, keys.wrapCrk(dir.id, cipher, crk))
            } finally {
                crk?.fill(0)
            }
            if (!dir.rewrapPending.delete()) throw java.io.IOException("cannot clear the re-wrap marker")
        } catch (t: Throwable) {
            // The wrapped file (if any) is under the old key: K_auth must not
            // look usable, or the vault would hide its re-wrap entry.
            withContext(NonCancellable) { runCatching { keys.deleteAuthKey(dir.id) } }
            throw t
        }
    }

    override fun close() = factory.close()

    companion object {
        const val PROTECT_TITLE = "Protect the vault with your screen lock"
        const val UNLOCK_TITLE = "Unlock the vault"
    }
}

// SPDX-License-Identifier: MIT
package dev.silas.vault.ui

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.input.KeyboardType
import dev.silas.vault.vault.UserPresence
import dev.silas.vault.vault.VaultManager
import dev.silas.vault.core.Checked
import dev.silas.vault.core.Offer
import dev.silas.vault.core.RecoveryConfirmation
import dev.silas.vault.core.ScanToCreate
import dev.silas.vault.core.VaultCatalog
import dev.silas.vault.core.VaultIdentity
import java.security.SecureRandom
import kotlin.random.asKotlinRandom
import kotlinx.coroutines.launch

private sealed interface CreateStep {
    data object Form : CreateStep

    data object Working : CreateStep

    /** The recovery key, shown once. */
    class ShowKey(val created: VaultManager.Created) : CreateStep

    class Confirm(val created: VaultManager.Created, val check: RecoveryConfirmation) : CreateStep

    class Done(val created: VaultIdentity) : CreateStep
}

/**
 * Create: app id + origin (pre-filled after a "No vault for this app" scan) →
 * screen-lock prompt that wraps the CRK → recovery key display → re-enter 4
 * random groups → done. The whole app window is FLAG_SECURE.
 */
@Composable
fun CreateScreen(
    manager: VaultManager,
    catalog: VaultCatalog,
    presence: UserPresence,
    prefillAppId: String,
    prefillOrigin: String,
    offer: Offer? = null,
    code: String? = null,
    onContinue: suspend (code: String) -> String? = { null },
    onDone: () -> Unit,
    onBack: () -> Unit,
) {
    var step by remember { mutableStateOf<CreateStep>(CreateStep.Form) }
    var appId by remember { mutableStateOf(prefillAppId) }
    var origin by remember { mutableStateOf(prefillOrigin) }
    var error by remember { mutableStateOf<String?>(null) }
    val scope = rememberCoroutineScope()

    // Leaving is allowed only on the form and when done. While working, and
    // while the key is shown and checked, Back (button and system) does nothing:
    // the vault becomes complete only after the check (confirmCreated); an
    // abandoned one is removed at the next start.
    // Hoisted so Back can wait: while "Connecting to the browser" runs, Back does nothing
    // (the scan returns at once; it never races with leaving).
    var continueFailure by remember { mutableStateOf<String?>(null) }
    val done = step as? CreateStep.Done
    val continuing = done != null && continueFailure == null && ScanToCreate.continuation(code, offer, done.created) != null
    val back = if (step == CreateStep.Form || (done != null && !continuing)) onBack else null
    BackHandler(enabled = back == null) {}
    VaultScaffold("Create a vault", back) {
        when (val s = step) {
            CreateStep.Form -> {
                Text("The app and the web address it runs at. Only this exact pair can use the vault.")
                PlainField("App id", appId, { appId = it }, KeyboardType.Ascii)
                PlainField("Origin (e.g. https://todo.example)", origin, { origin = it })
                error?.let { ErrorText(it) }
                Button(
                    onClick = {
                        when (val id = catalog.checkNew(appId, origin)) {
                            is Checked.Invalid -> error = id.reason
                            is Checked.Valid -> {
                                error = null
                                step = CreateStep.Working
                                scope.launch {
                                    step = try {
                                        CreateStep.ShowKey(manager.create(id.value, presence))
                                    } catch (e: Exception) {
                                        error = e.userMessage()
                                        CreateStep.Form
                                    }
                                }
                            }
                        }
                    },
                    modifier = Modifier.fillMaxWidth(),
                ) { Text("Create") }
            }
            CreateStep.Working -> Working("Creating the vault…")
            is CreateStep.ShowKey -> {
                Text("Recovery key", style = MaterialTheme.typography.titleLarge)
                Text(
                    "Write it down on paper and keep it safe. It is the only way to restore this vault on " +
                        "another phone, or after the screen lock was removed. It is shown only now.",
                )
                Text(
                    s.created.recoveryKey.split('-').chunked(4).joinToString("\n") { it.joinToString("  ") },
                    style = MaterialTheme.typography.titleMedium.copy(fontFamily = FontFamily.Monospace),
                )
                Button(
                    onClick = {
                        // vault-container always shows 16 groups of 4; anything else is a bug.
                        val check = checkNotNull(RecoveryConfirmation.start(s.created.recoveryKey, SecureRandom().asKotlinRandom())) {
                            "unexpected recovery key format"
                        }
                        step = CreateStep.Confirm(s.created, check)
                    },
                    modifier = Modifier.fillMaxWidth(),
                ) { Text("I wrote it down") }
            }
            is CreateStep.Confirm -> ConfirmGroups(
                check = s.check,
                onBackToKey = { step = CreateStep.ShowKey(s.created) },
                onConfirmed = {
                    step = CreateStep.Working
                    scope.launch {
                        step = try {
                            manager.confirmCreated(s.created)
                            CreateStep.Done(s.created.identity)
                        } catch (e: Exception) {
                            if (e is kotlinx.coroutines.CancellationException) throw e
                            error = e.userMessage()
                            CreateStep.Confirm(s.created, s.check)
                        }
                    }
                },
                error = error,
                onDiscard = {
                    // A way out if confirming keeps failing (Back is blocked here).
                    step = CreateStep.Working
                    scope.launch {
                        manager.discardCreated(s.created)
                        error = null
                        onBack()
                    }
                },
            )
            is CreateStep.Done -> {
                // Same code, same identity as created: pairing goes on without a second scan.
                val next = remember(s) { ScanToCreate.continuation(code, offer, s.created) }
                if (next != null && continueFailure == null) {
                    Text("Vault created. Connecting to the browser…", style = MaterialTheme.typography.titleLarge)
                    LaunchedEffect(s) { continueFailure = onContinue(next) ?: "" }
                } else {
                    Text("The vault is ready.", style = MaterialTheme.typography.titleLarge)
                    continueFailure?.takeIf { it.isNotEmpty() }?.let { ErrorText(it) }
                    Text("Scan a pairing code in the browser app to use it.")
                    Button(onClick = onDone, modifier = Modifier.fillMaxWidth()) { Text("Done") }
                }
            }
        }
    }
}

@Composable
private fun ConfirmGroups(
    check: RecoveryConfirmation,
    onBackToKey: (() -> Unit)?,
    onConfirmed: () -> Unit,
    error: String?,
    onDiscard: () -> Unit,
) {
    val answers = remember(check) { mutableStateListOf(*Array(check.indices.size) { "" }) }
    var wrong by remember(check) { mutableStateOf(false) }
    Text("Check your copy", style = MaterialTheme.typography.titleLarge)
    Text("Enter these groups from the recovery key you wrote down.")
    check.indices.forEachIndexed { i, idx ->
        RecoveryKeyField("Group ${idx + 1}", answers[i]) { answers[i] = it.take(8) }
    }
    if (wrong) ErrorText("That does not match. Check your copy of the recovery key.")
    Button(
        onClick = { if (check.check(answers.toList())) onConfirmed() else wrong = true },
        modifier = Modifier.fillMaxWidth(),
    ) { Text("Check") }
    onBackToKey?.let { Button(onClick = it) { Text("Show the key again") } }
    if (error != null) {
        ErrorText(error)
        OutlinedButton(onClick = onDiscard, modifier = Modifier.fillMaxWidth()) { Text("Discard this vault") }
    }
}

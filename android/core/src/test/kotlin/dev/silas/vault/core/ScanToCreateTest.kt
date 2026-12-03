// SPDX-License-Identifier: MIT
package dev.silas.vault.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class ScanToCreateTest {
    private val code = "vault-pair:v1:abc"
    private val offer = Offer("todo", "https://todo.example", "relay.example")
    private fun id(app: String, origin: String) = (VaultIdentity.of(app, origin) as Checked.Valid).value

    @Test
    fun matching_identity_continues() {
        assertEquals(code, ScanToCreate.continuation(code, offer, id("todo", "https://todo.example")))
    }

    @Test
    fun edited_identity_does_not_continue() {
        assertNull(ScanToCreate.continuation(code, offer, id("todo", "https://other.example")))
        assertNull(ScanToCreate.continuation(code, offer, id("notes", "https://todo.example")))
    }

    @Test
    fun no_code_does_not_continue() {
        assertNull(ScanToCreate.continuation(null, offer, id("todo", "https://todo.example")))
        assertNull(ScanToCreate.continuation(code, null, id("todo", "https://todo.example")))
    }

    @Test
    fun invalid_offer_identity_does_not_continue() {
        val bad = Offer("Not Valid!", "nope", "relay.example")
        assertNull(ScanToCreate.continuation(code, bad, id("todo", "https://todo.example")))
    }

    @Test
    fun wrong_app_offer_continues_when_identity_matches() {
        // The offer's origin is spelled non-canonically; the normalized pair still equals the created one.
        val wrongApp = Offer("todo", "HTTPS://Todo.Example:443", "relay.example")
        assertEquals(code, ScanToCreate.continuation(code, wrongApp, id("todo", "https://todo.example")))
    }
}

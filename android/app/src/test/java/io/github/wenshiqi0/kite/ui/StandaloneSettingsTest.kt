package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.core.ChatModelInfo
import io.github.wenshiqi0.kite.core.StandaloneDefaultsInfo
import io.github.wenshiqi0.kite.core.StandaloneProviderInfo
import io.github.wenshiqi0.kite.core.StandaloneSettingsInfo
import org.junit.Assert.*
import org.junit.Test

class StandaloneSettingsTest {
    private val empty = StandaloneDefaultsInfo(null, null, null, null)
    private val carbon = ChatModelInfo("gemini-4-carbon", "Gemini Carbon", "",
        listOf("low", "medium", "high"), "medium", emptyList())
    private val settings = StandaloneSettingsInfo(empty, "antigravity", listOf(
        StandaloneProviderInfo("antigravity", "gemini-4-neon", "xhigh", listOf(carbon)),
        StandaloneProviderInfo("pi", null, null, emptyList()),
    ))

    @Test fun followingKiteDisplaysModelsWithoutSavingOverrides() {
        assertEquals(listOf(carbon), settings.providerFor(empty)?.models)
        assertEquals(empty, empty.withModel(null, settings.defaultProvider).withEffort(null, settings.defaultProvider))
        assertEquals("antigravity", empty.withEffort("high", settings.defaultProvider).provider)
        assertNull(empty.withEffort("high", settings.defaultProvider).model)
    }

    @Test fun choosingAModelPinsTheEffectiveProviderAndOnlyModelChangesClearEffort() {
        val selected = empty.withModel(carbon.model, settings.defaultProvider).withEffort("high", settings.defaultProvider)
        assertEquals(StandaloneDefaultsInfo("antigravity", carbon.model, "high", null), selected)
        assertEquals(selected, selected.withModel(carbon.model, settings.defaultProvider))
        assertNull(selected.withModel(null, settings.defaultProvider).effort)
        val manual = selected.withModel("custom", settings.defaultProvider)
        assertEquals("custom", manual.model)
        assertNull(manual.effort)
    }

    @Test fun pinningOrFollowingTheSameModelKeepsEffortAndIgnoresChatDefaults() {
        val provider = settings.providers.first()
        val high = empty.withEffort("high", settings.defaultProvider)
        val pinned = high.withModel(provider.model, settings.defaultProvider, provider.model)
        assertEquals("high", pinned.effort)
        assertEquals(high, pinned.withModel(null, settings.defaultProvider, provider.model))
        assertNull(pinned.withModel(carbon.model, settings.defaultProvider, provider.model).effort)
        assertEquals("xhigh", provider.defaultReasoning(null))
        assertNull(provider.defaultReasoning(carbon.model))
    }

    @Test fun changingHarnessPreservesOnlyTheIndependentSessionPolicy() {
        val saved = StandaloneDefaultsInfo("antigravity", "saved-model", "previous-effort", "strict")
        assertEquals(saved, saved.withProvider("antigravity"))
        val pi = saved.withProvider("pi")
        assertTrue(settings.providerFor(pi)!!.models.isEmpty())
        assertEquals(StandaloneDefaultsInfo("pi", null, null, "strict"), pi)
        assertEquals(empty.copy(policy = "strict"), pi.withProvider(null))
    }
}

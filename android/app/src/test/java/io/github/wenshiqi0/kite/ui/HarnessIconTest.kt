package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.R
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class HarnessIconTest {
    @Test fun providerIconsMapAllSupportedHarnessesIncludingPi() {
        assertEquals(R.drawable.harness_codex, harnessIconRes("codex"))
        assertEquals(R.drawable.harness_antigravity, harnessIconRes("antigravity"))
        assertEquals(R.drawable.harness_claude, harnessIconRes("claude"))
        assertEquals(R.drawable.harness_dsh, harnessIconRes("dsh"))
        assertEquals(R.drawable.harness_ply, harnessIconRes("ply"))
        assertEquals(R.drawable.harness_pi, harnessIconRes("pi"))
        assertNull(harnessIconRes("custom-agent"))
    }

    @Test fun providerLabelsMapAllSupportedHarnessesIncludingPi() {
        assertEquals(R.string.provider_codex, providerLabelRes("codex"))
        assertEquals(R.string.provider_claude, providerLabelRes("claude"))
        assertEquals(R.string.provider_dsh, providerLabelRes("dsh"))
        assertEquals(R.string.provider_ply, providerLabelRes("ply"))
        assertEquals(R.string.provider_antigravity, providerLabelRes("antigravity"))
        assertEquals(R.string.provider_pi, providerLabelRes("pi"))
        assertNull(providerLabelRes("custom-agent"))
    }
}

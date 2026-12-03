package com.earhop.logger

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class ClipboardProbeTest {
    @Test fun acceptsOnlyAContactedPeerWithTheMatchingTokenAndSupportedRoutes() {
        val nonce = "a12345678901234567890"
        val probe = ClipboardProbe.Probe(nonce, quiet = false)
        probe.contacted.add("mac")

        assertNull(probe.route("other-mac", "$nonce|Bluetooth", "Bluetooth"))
        assertNull(probe.route("mac", "different-token|Bluetooth", "Bluetooth"))
        assertNull(probe.route("mac", "$nonce|Ethernet", "Bluetooth"))
        assertNull(probe.route("mac", "$nonce|Bluetooth", "Ethernet"))
        assertEquals("Bluetooth", probe.route("mac", "$nonce|Bluetooth", "Bluetooth"))
        assertEquals("Wi-Fi out, Bluetooth back", probe.route("mac", "$nonce|Wi-Fi", "Bluetooth"))
    }
}

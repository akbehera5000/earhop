package com.earhop.logger

import org.junit.Assert.assertEquals
import org.junit.Test

/** Device kinds guessed from names and the names shown, the same rules as Devices.swift on the Mac. */
class DevicesTest {
    @Test fun kindGuesses() {
        assertEquals(DeviceKind.PHONE, DeviceKind.guess("phone2"))
        assertEquals(DeviceKind.TABLET, DeviceKind.guess("tab"))
        assertEquals(DeviceKind.WINDOWS, DeviceKind.guess("work-pc"))
        assertEquals(DeviceKind.IPHONE, DeviceKind.guess("iphone"))
        assertEquals(DeviceKind.MAC, DeviceKind.guess("mac-mini"))
        assertEquals(DeviceKind.OTHER, DeviceKind.guess("kitchen"))
    }

    @Test fun kindIdsMatchTheMac() {
        assertEquals(listOf("mac", "phone", "tablet", "iphone", "ipad", "windows", "linux", "other"), DeviceKind.values().map { it.id })
        assertEquals(DeviceKind.WINDOWS, DeviceKind.of("windows"))
        assertEquals(null, DeviceKind.of("toaster"))
    }

    @Test fun prettyNames() {
        assertEquals("iPhone-2", DeviceBook.pretty("iphone-2"))
        assertEquals("Tablet", DeviceBook.pretty("tab"))
        assertEquals("Work-pc", DeviceBook.pretty("work-pc"))
    }

    /** Automatic earbuds, the same order as AutoPair on the Mac: connected here, then the holder's pair, else keep. */
    @Test fun autoPick() {
        assertEquals(true, Earbuds.autoPick(true, budsHere = true, airpodsHere = false, holderProf = "airpods"))
        assertEquals(true, Earbuds.autoPick(false, budsHere = false, airpodsHere = false, holderProf = "buds"))
        assertEquals(false, Earbuds.autoPick(true, budsHere = false, airpodsHere = false, holderProf = null, airpodsWorn = true))
        assertEquals(null, Earbuds.autoPick(true, budsHere = false, airpodsHere = false, holderProf = null))
        // No reading of the AirPods is not a reason to change: this flip-flopped every 2 to 4 s (2026-12-01).
        assertEquals(false, Earbuds.autoPick(false, budsHere = true, airpodsHere = true, holderProf = null))
        assertEquals(false, Earbuds.autoPick(false, budsHere = true, airpodsHere = true, holderProf = null, airpodsWorn = true))
        assertEquals(false, Earbuds.autoPick(true, budsHere = true, airpodsHere = true, holderProf = null, airpodsWorn = true))
        assertEquals(true, Earbuds.autoPick(true, budsHere = true, airpodsHere = true, holderProf = null, budsWorn = true, airpodsWorn = true))
        // AirPods connected here but out, the Mac holds the Buds and you wear them: the Buds.
        assertEquals(true, Earbuds.autoPick(false, budsHere = false, airpodsHere = true, holderProf = "buds", holderWorn = true, nobodyHolds = false))
        assertEquals(false, Earbuds.autoPick(false, budsHere = false, airpodsHere = true, holderProf = "buds", airpodsWorn = true, holderWorn = true, nobodyHolds = false))
        // The Buds are moving to another device; the AirPods connected here are out of your ears: no change.
        assertEquals(null, Earbuds.autoPick(true, budsHere = false, airpodsHere = true, holderProf = null, airpodsOut = true))
        assertEquals(false, Earbuds.autoPick(true, budsHere = false, airpodsHere = true, holderProf = null))
        assertEquals(true, Earbuds.autoPick(true, budsHere = false, airpodsHere = true, holderProf = "buds", nobodyHolds = false))
        // Someone else's AirPods nearby do not take you off Buds held elsewhere.
        assertEquals(true, Earbuds.autoPick(true, budsHere = false, airpodsHere = false, holderProf = "buds", airpodsWorn = true, nobodyHolds = false))
        assertEquals(true, Earbuds.autoPick(false, budsHere = false, airpodsHere = true,
            holderProf = "buds", nobodyHolds = false, airpodsOut = true))
        assertEquals(null, Earbuds.autoPick(false, budsHere = false, airpodsHere = false, holderProf = "unknown"))
    }

    /** Clipboard addresses only on a network this device is on now (same rule as LocalNets on the Mac). */
    @Test fun localNets() {
        val nets = listOf(0xC0A80105.toInt() to 24, 0x0A000001 to 8)
        assertEquals(true, LocalNets.matches(0xC0A80142.toInt(), nets))
        assertEquals(true, LocalNets.matches(0x0A631201, nets))
        assertEquals(false, LocalNets.matches(0xC0A81F31.toInt(), nets))
        assertEquals(false, LocalNets.matches(0xC0A80142.toInt(), emptyList()))
    }
}

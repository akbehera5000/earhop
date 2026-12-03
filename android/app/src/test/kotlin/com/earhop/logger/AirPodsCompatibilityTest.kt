package com.earhop.logger

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class AirPodsCompatibilityTest {
    @Test fun onlyTheOwnerBluetoothProcessIsAccepted() {
        val bluetooth = "com.android.bluetooth" to 0
        assertTrue(AirPodsCompatibility.bluetoothOnly(listOf(bluetooth)))
        assertFalse(AirPodsCompatibility.bluetoothOnly(emptyList()))
        assertFalse(AirPodsCompatibility.bluetoothOnly(listOf("com.android.bluetooth" to 10)))
        assertFalse(AirPodsCompatibility.bluetoothOnly(listOf(bluetooth, "com.android.settings" to 0)))
    }
}

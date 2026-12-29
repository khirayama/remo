package com.remo.app

import org.junit.Assert.assertEquals
import org.junit.Test

class LicensesTest {
    @Test
    fun `open source licenses are read by byte range and sorted by name`() {
        val texts = "Apache ©\nMIT\n"
        val licenses = Licenses.parseOpenSource("0:9 zxing\n10:3 AndroidX Core\n", texts.toByteArray())

        assertEquals(listOf("AndroidX Core" to "MIT", "zxing" to "Apache ©"), licenses.map { it.name to it.text })
    }
}

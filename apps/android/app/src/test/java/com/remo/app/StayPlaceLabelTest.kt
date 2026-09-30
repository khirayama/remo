package com.remo.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class StayPlaceLabelTest {
    @Test
    fun displayAddressDropsCountryPostalCodeAndPrefecture() {
        assertEquals(
            "千代田区丸の内1丁目9-1 見本ビル",
            displayAddress("日本、〒100-0005 東京都千代田区丸の内１丁目９-１ 見本ビル", "日本", "東京都"),
        )
    }

    @Test
    fun displayAddressKeepsLinesWithoutKnownPrefixes() {
        assertEquals("1600 Amphitheatre Pkwy, Mountain View, CA 94043, USA", displayAddress("1600 Amphitheatre Pkwy, Mountain View, CA 94043, USA", "United States", "California"))
        assertEquals(null, displayAddress("  ", null))
    }

    @Test
    fun houseNumbersAreNotPlaceNames() {
        assertTrue(isHouseNumber("13"))
        assertTrue(isHouseNumber("１５−１３"))
        assertTrue(isHouseNumber("3丁目"))
        assertFalse(isHouseNumber("見本荘"))
        assertFalse(isHouseNumber("丸の内1丁目"))
    }
}

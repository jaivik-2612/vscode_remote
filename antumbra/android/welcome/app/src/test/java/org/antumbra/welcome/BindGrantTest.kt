package org.antumbra.welcome

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class BindGrantTest {
    @Test
    fun aPackageAndAUser() {
        assertEquals("app.lawnchair" to 0, BindGrant.parse(arrayOf("app.lawnchair", "0")))
        assertEquals("app.lawnchair" to 10, BindGrant.parse(arrayOf("app.lawnchair", "10")))
    }

    @Test
    fun nothingElseIsTaken() {
        assertNull(BindGrant.parse(arrayOf()))
        assertNull(BindGrant.parse(arrayOf("app.lawnchair")))
        assertNull(BindGrant.parse(arrayOf("app.lawnchair", "0", "1")))
        assertNull(BindGrant.parse(arrayOf("lawnchair", "0")))
        assertNull(BindGrant.parse(arrayOf("app.lawnchair;id", "0")))
        assertNull(BindGrant.parse(arrayOf("app.lawnchair", "-1")))
        assertNull(BindGrant.parse(arrayOf("app.lawnchair", "")))
        assertNull(BindGrant.parse(arrayOf("app.lawnchair", "1234567")))
    }
}

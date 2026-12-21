package ren.onekb.openuu

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class SystemAudioEncoderTest {

    @Test
    fun floatToPcm16SoftLimitAvoidsHardClippingAndPreservesSilence() {
        val silence = FloatArray(16) { 0.0f }
        val outSilence = ByteArray(32)
        val silencePeak = SystemAudioEncoder.floatToPcm16LeWithSoftLimit(silence, silence.size, outSilence, 0)
        assertEquals(0, silencePeak)
        assertEquals(0, SystemAudioEncoder.computePcm16LePeak(outSilence, outSilence.size))

        // Over-range music peaks (> 1.0f after resampler/DSP) should be smoothly bounded within Int16
        val hot = floatArrayOf(0.5f, -0.5f, 1.0f, -1.0f, 1.4f, -1.4f)
        val outHot = ByteArray(hot.size * 2)
        val hotPeak = SystemAudioEncoder.floatToPcm16LeWithSoftLimit(hot, hot.size, outHot, 0)
        assertTrue("expected loud peak > 28000, got $hotPeak", hotPeak > 28_000)
        assertTrue("expected soft-limited peak <= 32767, got $hotPeak", hotPeak <= 32_767)
        assertEquals(hotPeak, SystemAudioEncoder.computePcm16LePeak(outHot, outHot.size))

        // Verify monotonic ordering: 1.4f should map >= 1.0f without wrapping negative
        val s10 = ((outHot[5].toInt() shl 8) or (outHot[4].toInt() and 0xFF))
        val s14 = ((outHot[9].toInt() shl 8) or (outHot[8].toInt() and 0xFF))
        assertTrue("expected s10 > 0, got $s10", s10 > 0)
        assertTrue("expected s14 >= s10, got s14=$s14 s10=$s10", s14 >= s10)
    }
}

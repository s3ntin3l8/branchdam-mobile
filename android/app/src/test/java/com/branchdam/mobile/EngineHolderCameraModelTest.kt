package com.branchdam.mobile

import androidx.exifinterface.media.ExifInterface
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.awt.image.BufferedImage
import javax.imageio.ImageIO

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class EngineHolderCameraModelTest {
    @get:Rule
    val temporaryFolder = TemporaryFolder()

    @After
    fun tearDown() {
        EngineHolder.resetStateForTest()
    }

    @Test
    fun enqueueMediaPassesTheJpegModelAndSkipsVideoNames() {
        EngineHolder.setStateForTest(nativeAvailable = true, initialized = true)
        val cameraModels = mutableListOf<String>()
        EngineHolder.enqueueMediaBinding = { _, _, _, cameraModel, _, _, _, _ ->
            cameraModels.add(cameraModel)
            7L
        }

        val model = "Canon EOS R6"
        val tagged = temporaryFolder.newFile("tagged.JPG")
        val untagged = temporaryFolder.newFile("untagged.jpg")
        val image = BufferedImage(2, 2, BufferedImage.TYPE_INT_RGB)
        assertTrue(ImageIO.write(image, "jpeg", tagged))
        assertTrue(ImageIO.write(image, "jpeg", untagged))
        ExifInterface(tagged.absolutePath).apply {
            setAttribute(ExifInterface.TAG_MODEL, model)
            saveAttributes()
        }

        for (file in listOf(tagged, untagged)) {
            assertEquals(7L, EngineHolder.enqueueMedia(file.absolutePath, file.name, 1000L, file.name))
        }
        // Use readable EXIF bytes to prove that a video name bypasses the parser.
        assertEquals(7L, EngineHolder.enqueueMedia(tagged.absolutePath, "motion.MP4", 1000L, "video"))
        assertEquals(listOf(model, "", ""), cameraModels)
    }
}

import base64
import unittest

from sparkle import settings


class SparkleSettingsTests(unittest.TestCase):
    feed = "https://updates.example.org/force-hidpi-multi/appcast.xml"
    key = base64.b64encode(bytes(range(32))).decode()

    def test_signed_interactive_updates(self):
        info = settings(self.feed, self.key)
        self.assertEqual(info["SUFeedURL"], self.feed)
        self.assertEqual(info["SUPublicEDKey"], self.key)
        self.assertNotIn("SUEnableAutomaticChecks", info)
        self.assertFalse(info["SUAllowsAutomaticUpdates"])
        for field in ("SUVerifyUpdateBeforeExtraction", "SURequireSignedFeed",
                      "SURequireFeedBundleIdentifier"):
            self.assertTrue(info[field])

    def test_invalid_feed(self):
        for feed in ("", "http://updates.example.org/appcast.xml", "https:///appcast.xml",
                     "https://user@updates.example.org/appcast.xml", self.feed + "?test",
                     self.feed + "#section", self.feed[:-4], "https://../appcast.xml"):
            with self.subTest(feed=feed), self.assertRaises(ValueError):
                settings(feed, self.key)

    def test_invalid_key(self):
        for key in ("", "invalid", self.key[:-1], "!" * 43 + "="):
            with self.subTest(key=key), self.assertRaises(ValueError):
                settings(self.feed, key)

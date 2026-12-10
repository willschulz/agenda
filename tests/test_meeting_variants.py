"""Possible corrections: near misses of terms earlier meeting reviews fixed."""
import tempfile
import unittest
from pathlib import Path

import db
import meeting_store


class PossibleCorrectionTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.old_path, self.old_conn = db.DB_PATH, db._conn
        db.DB_PATH = Path(self.temp.name) / "agenda.db"
        db._conn = db._connect(db.DB_PATH)
        db.init_schema()
        self.conn = db.get_conn()

    def tearDown(self):
        self.conn.close()
        db._conn, db.DB_PATH = self.old_conn, self.old_path
        self.temp.cleanup()

    def _meeting(self, transcript, started="2026-03-04T10:00:00-05:00"):
        return meeting_store.create(
            self.conn, title="Sync", started_at=started, duration_seconds=1800,
            folder=self.temp.name, transcript=transcript,
        )

    def _reviewed(self):
        old = self._meeting(
            "[0:00:01] Alex: K-Trax data, from Oscar Inn. Quora… the mythology part. Gravel Board.\n"
            "[0:00:05] Sam: Both its money stays."
        )
        meeting_store.apply_corrections(self.conn, old, [
            {"from": "K-Trax", "to": "KTRaX"},
            {"from": "Oscar Inn", "to": "Oskarine"},
            {"from": "Quora…", "to": "Or…"},  # capital only from the sentence start: not a term
            {"from": "mythology", "to": "methodology"},  # an ordinary word: not a term
            {"from": "Gravel Board", "to": "GB"},  # a short term: only case variants
            {"from": "Both its money", "to": "Bellamy money"},
        ])
        return old

    def _possible(self, transcript):
        new = self._meeting(transcript, started="2026-03-05T10:00:00-05:00")
        return new, meeting_store.get(self.conn, new)["possible_corrections"]

    def test_suggests_near_misses_of_corrected_terms(self):
        old = self._reviewed()
        new, got = self._possible(
            "[0:00:02] Sam: The K-Tracks panel and KTRAX are fine.\n"
            "[0:00:04] Alex: Oscar Ine agreed. KTRaX is right. K-Trax again, and the K-TR survey.\n"
            "[0:00:06] Sam: or maybe the gb data, or the GB data, or the Gb data. Bellami paid."
        )
        by_from = {g["from"]: g for g in got}
        self.assertEqual(set(by_from), {"KTRAX", "K-Tracks", "Oscar Ine", "Bellami", "K-TR", "Gb"})
        self.assertEqual(by_from["KTRAX"]["to"], "KTRaX")
        self.assertEqual(by_from["KTRAX"]["score"], 1.0)  # case alone
        self.assertEqual(by_from["Oscar Ine"]["to"], "Oskarine")
        self.assertEqual(by_from["Bellami"]["to"], "Bellamy")
        self.assertEqual(by_from["Gb"]["to"], "GB")  # a short term: case alone, never lowercase
        self.assertEqual(by_from["K-Tracks"]["example"],
                         "[0:00:02] Sam: The K-Tracks panel and KTRAX are fine.")
        self.assertTrue(all(g["meeting_id"] == old and g["count"] == 1 for g in got))
        # Highest similarity first; a spelled-out start of the term comes last.
        scores = [g["score"] for g in got]
        self.assertEqual(scores, sorted(scores, reverse=True))
        self.assertEqual(got[-1]["from"], "K-TR")
        # The exact earlier wrong form is known_corrections' job, not this one's.
        known = meeting_store.get(self.conn, new)["known_corrections"]
        self.assertEqual([k["from"] for k in known], ["K-Trax"])

    def test_counts_and_overlaps(self):
        self._reviewed()
        _, got = self._possible(
            "[0:00:02] Sam: Oscar Ine and Oscar Ine. Oskarin too, said Oskarin."
        )
        self.assertEqual(
            sorted((g["from"], g["count"]) for g in got),
            [("Oscar Ine", 2), ("Oskarin", 2)],  # the pair, not "Ine" or "Oscar" alone
        )

    def test_ordinary_words_need_a_close_spelling(self):
        self._reviewed()
        # Lowercase words are compared by spelling with the term only, not by
        # sound or with its wrong forms, and need to be closer.
        _, got = self._possible(
            "[0:00:02] Sam: oscar in the lab, bellows, oskarine, both its funds, oscarinn."
        )
        self.assertEqual([g["from"] for g in got], ["oskarine"])

    def test_nothing_without_earlier_corrections(self):
        _, got = self._possible("[0:00:02] Sam: KTRAX and Oscar Ine.")
        self.assertEqual(got, [])
        old = self._reviewed()
        # A meeting never gets its own corrections back.
        self.assertEqual(meeting_store.get(self.conn, old)["possible_corrections"], [])
        # Nor a trashed meeting's.
        meeting_store.trash(self.conn, old)
        _, got = self._possible("[0:00:02] Sam: KTRAX and Oscar Ine.")
        self.assertEqual(got, [])

    def test_outlive_the_source_transcript(self):
        old = self._reviewed()
        self.conn.execute(
            "UPDATE meetings SET transcript = '', transcript_original = NULL, review_json = '{}' WHERE id = ?",
            (old,),
        )
        _, got = self._possible("[0:00:02] Sam: KTRAX and Oscar Ine.")
        self.assertEqual(sorted(g["from"] for g in got), ["KTRAX", "Oscar Ine"])

    def test_reads_corrections_through_one_function(self):
        # The matching depends only on correction_pairs, so a glossary that
        # outlives the transcripts can back it.
        new = self._meeting("[0:00:02] Sam: The Zephyrine data.")
        pairs = [{"from": "Zephyr Inn", "to": "Zefferine", "count": 1, "meeting_id": 99}]
        original = meeting_store.correction_pairs
        meeting_store.correction_pairs = lambda conn, mid: pairs
        try:
            got = meeting_store.possible_corrections(self.conn, new, "[0:00:02] Sam: The Zephyrine data.")
        finally:
            meeting_store.correction_pairs = original
        self.assertEqual([(g["from"], g["to"], g["meeting_id"]) for g in got],
                         [("Zephyrine", "Zefferine", 99)])

    def test_helpers(self):
        self.assertEqual(meeting_store._squash("X-Ab's"), "xab")
        self.assertEqual(meeting_store._sound("ktracks"), meeting_store._sound("ktrax"))
        self.assertEqual(meeting_store._core("Cloud has", "Clode has"), ("Cloud", "Clode"))
        self.assertAlmostEqual(meeting_store._similar("abcde", "abcdf"), 0.8)
        self.assertEqual(meeting_store._similar("abcdefgh", "zz", 0.5), 0.0)


if __name__ == "__main__":
    unittest.main()

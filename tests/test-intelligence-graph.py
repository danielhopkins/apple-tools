#!/usr/bin/env python3
"""util/intelligence-graph against a synthetic store.

HOME points at a temporary folder, so nothing here reads the user's graph or
index. Every name and id below is invented.
"""

import hashlib
import json
import os
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPT = os.path.join(REPO, "util", "intelligence-graph")

GRAPH_COLUMNS = ["subject", "predicate", "relationshipId",
                 "relationshipPredicate", "object", "sources", "confidence",
                 "sourceDuplicates", "timestamp"]
TAGS = ["mother", "father", "parent", "sister", "brother", "sibling", "family",
        "friend", "familyAndFriends", "partner", "coworker", "alumni", "child",
        "son", "daughter", "myself", "unknown"]


class Store(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.home = self._tmp.name
        self.store = os.path.join(self.home, "Library/IntelligencePlatform")
        self.support = os.path.join(
            self.home, "Library/Application Support/apple-tools")
        self.tagging = os.path.join(self.store, "Artifacts/entityTagging")
        os.makedirs(self.tagging)
        os.makedirs(self.support)
        self.index = os.path.join(self.support, "lab-index.db")

    def sql(self, path, *statements):
        con = sqlite3.connect(path)
        for statement in statements:
            con.execute(*statement) if isinstance(statement, tuple) \
                else con.execute(statement)
        con.commit()
        con.close()

    def build(self, graph=GRAPH_COLUMNS, tags=TAGS, classes=181, label="label",
              mask=1):
        def row(subject, predicate, value, rid=None, field=None, sources=mask):
            values = dict(zip(GRAPH_COLUMNS, (subject, predicate, rid, field,
                                              value, sources, 1.0, 0, 0)))
            return ("INSERT INTO stable_graph VALUES (%s)"
                    % ",".join("?" * len(graph)),
                    [values.get(c) for c in graph])

        self.sql(os.path.join(self.store, "graph.db"),
                 "CREATE TABLE stable_graph (%s)" % ",".join(graph),
                 row(1, "PS1", "SB104"), row(1, "PS33", "Test Owner"),
                 row(1, "nm_isCurrentUser", "1"),
                 row(2, "PS1", "SB104"), row(2, "PS33", "Test Person"),
                 row(2, "PS102", "cnContact:CARD-2:ABPerson"),
                 row(1, "PS598", "md:2", 7, "nm_personIdentifier"),
                 row(1, "PS598", "_$!<Friend>!$_", 7,
                     "nm_unlocalizedRelationshipLabel"),
                 # The same kind of edge from another source is not a card.
                 row(1, "PS598", "md:2", 8, "nm_personIdentifier", 32),
                 row(1, "PS598", "Colleague", 8,
                     "nm_unlocalizedRelationshipLabel", 32))
        self.sql(os.path.join(self.store, "ontology.db"),
                 "CREATE TABLE class (id, %s)" % label,
                 "CREATE TABLE predicate (id, label, maxCount)",
                 *[("INSERT INTO class VALUES (?, '')", (i,))
                   for i in range(classes)],
                 *[("INSERT INTO predicate VALUES (?, '', 1)", (i,))
                   for i in range(278)])
        self.sql(os.path.join(self.tagging, "entityTagging.db"),
                 "CREATE TABLE entity_tagging (mdid, %s, eventid)"
                 % ",".join(tags),
                 ("INSERT INTO entity_tagging VALUES (2, %s, 0)"
                  % ",".join("0" for _ in tags), ()))

    def build_index(self, age=None):
        self.sql(self.index, "CREATE TABLE people_cache (one INTEGER PRIMARY "
                 "KEY, computed_at REAL, payload TEXT)")
        if age is not None:
            report = {"directory": [{"id": "CARD-2:ABPerson", "days": 42}]}
            self.sql(self.index, ("INSERT INTO people_cache VALUES (1, ?, ?)",
                                  (time.time() - age, json.dumps(report))))

    def run_tool(self, *args):
        # A stub on PATH fails the test if anything starts apple-index.
        stub = os.path.join(self.home, "bin")
        os.makedirs(stub, exist_ok=True)
        tool = os.path.join(stub, "apple-index")
        with open(tool, "w") as f:
            f.write('#!/bin/sh\ntouch "%s/started"\nexit 1\n' % self.home)
        os.chmod(tool, 0o755)
        env = {"HOME": self.home, "PATH": stub + ":/usr/bin:/bin",
               "PYTHONDONTWRITEBYTECODE": "1"}
        done = subprocess.run([sys.executable, SCRIPT, *args], env=env,
                              capture_output=True, text=True, timeout=30)
        self.assertFalse(os.path.exists(os.path.join(self.home, "started")),
                         "it started apple-index")
        return done

    # -- check ------------------------------------------------------------

    def assert_changed(self, *words):
        done = self.run_tool("check")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("CHANGED", done.stdout)
        for word in words:
            self.assertIn(word, done.stdout)

    def test_expected_store_is_unchanged(self):
        self.build()
        done = self.run_tool("check")
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)

    def test_every_missing_graph_column_is_a_change(self):
        for gone in GRAPH_COLUMNS:
            with self.subTest(gone):
                self.build(graph=[c for c in GRAPH_COLUMNS if c != gone])
                self.assert_changed("stable_graph columns")
            for name in ("graph.db", "ontology.db",
                         "Artifacts/entityTagging/entityTagging.db"):
                os.unlink(os.path.join(self.store, name))

    def test_renamed_sources_column_is_a_change(self):
        self.build(graph=["origins" if c == "sources" else c
                          for c in GRAPH_COLUMNS])
        self.assert_changed("origins")

    def test_missing_tag_column_is_a_change(self):
        self.build(tags=TAGS[1:])
        self.assert_changed("entity_tagging columns")

    def test_renamed_ontology_column_is_a_change(self):
        self.build(label="title")
        self.assert_changed("class columns")

    def test_missing_table_is_a_change(self):
        self.build()
        self.sql(os.path.join(self.store, "ontology.db"), "DROP TABLE class")
        self.assert_changed("class: no such table")

    def test_ontology_size_and_new_source_bit_are_changes(self):
        self.build(classes=180, mask=1 | 4)
        self.assert_changed("classes: 180", "[4]")

    def test_absent_store_is_unreadable(self):
        self.assertEqual(self.run_tool("check").returncode, 2)

    def test_file_that_is_not_a_database_is_unreadable(self):
        self.build()
        with open(os.path.join(self.store, "graph.db"), "wb") as f:
            f.write(b"not a database" * 100)
        self.assertEqual(self.run_tool("check").returncode, 2)

    # -- the stored apple-index report --------------------------------------

    def person(self):
        done = self.run_tool("people", "--json")
        self.assertEqual(done.returncode, 0, done.stderr)
        rows = {r["mdid"]: r for r in json.loads(done.stdout)}
        return rows["2"], done.stderr

    def test_fresh_report_is_used_and_nothing_is_written(self):
        self.build()
        self.build_index(age=60)

        def digest():
            with open(self.index, "rb") as f:
                return hashlib.sha256(f.read()).hexdigest()

        before = digest(), os.stat(self.index).st_mtime_ns, os.stat(self.index).st_mode
        row, err = self.person()
        self.assertEqual(self.run_tool("compare").returncode, 0)
        after = digest(), os.stat(self.index).st_mtime_ns, os.stat(self.index).st_mode
        self.assertEqual(row["ours"]["days"], 42)
        self.assertEqual(err, "")
        self.assertEqual(before, after)

    def test_old_report_is_used_with_a_note(self):
        self.build()
        self.build_index(age=3 * 86400)
        row, err = self.person()
        self.assertEqual(row["ours"]["days"], 42)
        self.assertIn("3.0 days old", err)
        self.assertIn("apple-index people --ensure", err)

    def test_missing_report_is_named(self):
        self.build()
        self.build_index()
        row, err = self.person()
        self.assertIsNone(row["ours"])
        self.assertIn("apple-index people --ensure", err)

    def test_index_without_the_table_is_named(self):
        self.build()
        self.sql(self.index, "CREATE TABLE record (id)")
        self.assertIn("no stored people report", self.person()[1])

    def test_missing_index_is_not_created(self):
        self.build()
        row, err = self.person()
        self.assertIsNone(row["ours"])
        self.assertIn("no apple-index database", err)
        self.assertEqual(os.listdir(self.support), [])

    def test_locked_index_is_named(self):
        self.build()
        os.makedirs(os.path.join(self.support, "index.sparsebundle"))
        self.assertIn("locked", self.person()[1])

    def test_only_contacts_relations_count_as_a_card(self):
        self.build()
        self.assertEqual(self.person()[0]["my_card_says"], ["friend"])


if __name__ == "__main__":
    unittest.main()
